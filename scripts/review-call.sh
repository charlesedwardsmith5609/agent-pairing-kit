# shellcheck shell=bash
# Shared by plan-review.sh and cross-review.sh: send a review request to the chosen provider.
# Source this file, then call:  review_call SYSTEM_FILE USER_FILE
# It prints the review on stdout and sets REVIEW_USED_PROVIDER and REVIEW_USED_MODEL.
#
# Providers:
#   cursor     Cursor's CLI agent (`agent -p --mode=ask`), billed to your Cursor plan.
#              Model from --model or CURSOR_REVIEW_MODEL (set it with: setreviewer cursor).
#   openai     OpenAI API with OPENAI_API_KEY. Model from --model or REVIEW_MODEL.
#   anthropic  Anthropic API with ANTHROPIC_API_KEY. Model from --model or REVIEW_MODEL.
#   auto       (default) cursor if it is configured, else openai, else anthropic.
# If cursor was chosen by REVIEW_PROVIDER or auto (not by --provider) and the call fails, the
# review falls back to openai when OPENAI_API_KEY is set.
#
# Optional third reviewer (cross-review.sh only): THIRD_REVIEW_MODEL plus OPENROUTER_API_KEY send the
# same scanned text to one more model through OpenRouter. See review_third_resolve.
#
# Before anything is sent, the request text is scanned with gitleaks (see review_scan_secrets).
# If the scan cannot run or fails, nothing is sent.

# Read the saved reviewer settings on every run, so a terminal opened before setreviewer or setkey
# changed them can't send a stale model or key. --provider and --model still override them.
_review_env="${PAIRING_KIT_ENV:-$HOME/.config/pairing-kit.env}"
# shellcheck source=/dev/null
[ -f "$_review_env" ] && . "$_review_env"

REVIEW_CURSOR_TIMEOUT="${REVIEW_CURSOR_TIMEOUT:-480}"
REVIEW_MAX_PROMPT_BYTES="${REVIEW_MAX_PROMPT_BYTES:-120000}"
THIRD_REVIEW_MAX_TOKENS="${THIRD_REVIEW_MAX_TOKENS:-2000}"

# Models the third reviewer may never be: the coding agent's vendor, the main reviewer's vendor and
# routers that could pick either. Lowercased glob patterns (keep identical to $thirdDeny in cross-review.ps1).
third_deny=('anthropic/*' 'openai/*' 'openrouter/*' '~*' '@*' '*claude*' '*gpt*' '*sonnet*' '*opus*' '*haiku*' '*o[0-9]*')

_review_cursor_bin() {
  if [ -n "${CURSOR_AGENT_BIN:-}" ]; then echo "$CURSOR_AGENT_BIN"
  elif command -v agent >/dev/null 2>&1; then echo agent
  elif command -v cursor-agent >/dev/null 2>&1; then echo cursor-agent
  fi
}

# Resolve provider and model. $1 = provider (may be empty or auto), $2 = model (may be empty).
review_resolve() {
  local provider="${1:-auto}" model="${2:-}"
  if [ "$provider" = auto ]; then
    if [ -n "$(_review_cursor_bin)" ] && [ -n "${CURSOR_REVIEW_MODEL:-}" ]; then provider=cursor
    elif [ -n "${OPENAI_API_KEY:-}" ]; then provider=openai
    elif [ -n "${ANTHROPIC_API_KEY:-}" ]; then provider=anthropic
    else
      echo "No reviewer configured. Run 'setreviewer cursor' (uses your Cursor plan) or 'setkey' (OpenAI API key)." >&2
      return 2
    fi
  fi
  case "$provider" in
    cursor) model="${model:-${CURSOR_REVIEW_MODEL:-}}" ;;
    openai) model="${model:-${REVIEW_MODEL:-gpt-6.1-sol}}" ;;
    anthropic) model="${model:-claude-sonnet-5-5}" ;;
    *) echo "provider must be cursor, openai, anthropic or auto" >&2; return 2 ;;
  esac
  REVIEW_USED_PROVIDER="$provider" REVIEW_USED_MODEL="$model"
}

# Resolve the optional third reviewer. Sets THIRD_ENABLED (0 or 1) and THIRD_MODEL.
# Neither THIRD_REVIEW_MODEL nor a key: disabled, silent. Model without key: one stderr line, disabled.
# Returns 2 (fails closed, before anything is sent) when the model matches third_deny.
review_third_resolve() {
  local m pat
  THIRD_ENABLED=0
  THIRD_MODEL="${THIRD_REVIEW_MODEL:-}"
  [ -n "$THIRD_MODEL" ] || return 0
  m=$(printf '%s' "$THIRD_MODEL" | tr '[:upper:]' '[:lower:]')
  for pat in "${third_deny[@]}"; do
    # shellcheck disable=SC2053  # the pattern is meant to glob
    if [[ "$m" == $pat ]]; then
      echo "THIRD_REVIEW_MODEL '$THIRD_MODEL' is refused: the third reviewer must come from a vendor other than Anthropic and OpenAI, and not be a router. Nothing was sent." >&2
      return 2
    fi
  done
  if [ -z "${OPENROUTER_API_KEY:-}" ]; then
    echo "THIRD_REVIEW_MODEL is set but OPENROUTER_API_KEY is not; skipping the third reviewer." >&2
    return 0
  fi
  THIRD_ENABLED=1
}

_review_cursor() {
  local system_file="$1" user_file="$2" bin prompt out rc
  bin=$(_review_cursor_bin)
  [ -n "$bin" ] || { echo "Cursor CLI not found. Install it: curl https://cursor.com/install -fsS | bash" >&2; return 1; }
  [ -n "$REVIEW_USED_MODEL" ] || { echo "No Cursor review model set. Run: setreviewer cursor" >&2; return 1; }
  case "$(printf '%s' "$REVIEW_USED_MODEL" | tr '[:upper:]' '[:lower:]')" in
    *claude*|*sonnet*|*opus*|*haiku*)
      echo "WARNING: $REVIEW_USED_MODEL is an Anthropic model, the same family as your coding agent. Pick a different provider's model for an independent review." >&2 ;;
  esac
  prompt=$(
    printf 'You are an independent reviewer. Do not modify any files and do not run commands. You may read files in this repository for context. Reply with the review only.\n\n'
    cat "$system_file"
    printf '\n\n==========\n\n'
    cat "$user_file"
  )
  if [ "${#prompt}" -gt "$REVIEW_MAX_PROMPT_BYTES" ]; then
    echo "WARNING: review input is ${#prompt} chars; truncating to $REVIEW_MAX_PROMPT_BYTES." >&2
    prompt="${prompt:0:$REVIEW_MAX_PROMPT_BYTES}
[truncated]"
  fi
  local trust=()
  [ "${CURSOR_REVIEW_TRUST:-0}" = 1 ] && trust=(--trust)
  local errf said
  errf=$(mktemp)
  rc=0
  out=$(timeout -k 5 "$REVIEW_CURSOR_TIMEOUT" "$bin" -p --mode=ask --output-format text \
    "${trust[@]}" --model "$REVIEW_USED_MODEL" "$prompt" </dev/null 2>"$errf") || rc=$?
  said="$(cat "$errf")"; rm -f "$errf"
  if [ "$rc" -ne 0 ] || [ -z "$(printf '%s' "$out" | tr -d '[:space:]')" ]; then
    [ "$rc" = 124 ] && echo "Cursor review timed out after ${REVIEW_CURSOR_TIMEOUT}s." >&2
    echo "Cursor review failed (exit $rc). Cursor said:" >&2
    printf '%s\n%s\n' "$said" "$out" | grep -v '^[[:space:]]*$' | tail -n 5 >&2
    if printf '%s %s' "$said" "$out" | grep -qi 'trust'; then
      echo "Fix: trust your projects folder once: cd $(dirname "$PWD") && $bin  (accept, then exit)." >&2
      echo "Or set CURSOR_REVIEW_TRUST=1 to pass --trust on every review." >&2
    else
      echo "Check: $bin status   and   $bin models" >&2
    fi
    return 1
  fi
  printf '%s\n' "$out"
}

_review_api() {
  local system_file="$1" user_file="$2" key url body resp
  case "$REVIEW_USED_PROVIDER" in
    openai) key="${OPENAI_API_KEY:-}"; url="${OPENAI_BASE_URL:-https://api.openai.com}/v1/chat/completions" ;;
    anthropic) key="${ANTHROPIC_API_KEY:-}"; url="${ANTHROPIC_BASE_URL:-https://api.anthropic.com}/v1/messages" ;;
    openrouter) key="${OPENROUTER_API_KEY:-}"; url="${OPENROUTER_BASE_URL:-https://openrouter.ai/api}/v1/chat/completions" ;;
  esac
  [ -n "$key" ] || { echo "missing API key for $REVIEW_USED_PROVIDER" >&2; return 2; }
  body=$(python3 - "$system_file" "$user_file" "$REVIEW_USED_PROVIDER" "$REVIEW_USED_MODEL" "${THIRD_REVIEW_MAX_TOKENS}" <<'PY'
import json, sys
system = open(sys.argv[1], encoding="utf-8").read()
user = open(sys.argv[2], encoding="utf-8").read()
provider, model = sys.argv[3], sys.argv[4]
if provider == "openai":
    req = {"model": model, "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
elif provider == "openrouter":
    try:
        max_tokens = int(sys.argv[5])
    except ValueError:
        max_tokens = 2000
    req = {"model": model, "max_tokens": max_tokens,
           "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
           "provider": {"data_collection": "deny", "allow_fallbacks": False}}
else:
    req = {"model": model, "max_tokens": 2000, "system": system, "messages": [{"role": "user", "content": user}]}
print(json.dumps(req))
PY
)
  if [ "$REVIEW_USED_PROVIDER" = openrouter ]; then
    # The key goes in a 0600 header file, never on the command line (visible in process lists).
    local hf
    # The key and the scanned diff go only to https://openrouter.ai (no userinfo, no port). A loopback
    # endpoint is accepted only when PAIRING_TEST_ALLOW_LOOPBACK=1 (the offline tests set it).
    local authority="${url#*://}"; authority="${authority%%/*}"
    case "$url" in
      https://openrouter.ai|https://openrouter.ai/*) ;;
      http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*)
        [ "${PAIRING_TEST_ALLOW_LOOPBACK:-0}" = 1 ] && [[ "$authority" != *@* ]] || {
          echo "OPENROUTER_BASE_URL must be https://openrouter.ai (loopback only with PAIRING_TEST_ALLOW_LOOPBACK=1). Nothing was sent." >&2; return 2; } ;;
      *) echo "OPENROUTER_BASE_URL must be https://openrouter.ai (no other host, port or userinfo). Nothing was sent." >&2; return 2 ;;
    esac
    hf=$(mktemp) || return 1
    trap 'rm -f "$hf"; trap - INT TERM HUP; exit 143' INT TERM HUP
    printf 'Authorization: Bearer %s\n' "$key" > "$hf"
    resp=$(printf '%s' "$body" | curl -sS --connect-timeout 15 --max-time "${REVIEW_CURL_MAX_TIME:-300}" --max-redirs 0 "$url" -H "@$hf" -H "Content-Type: application/json" --data-binary @-) || true
    rm -f "$hf"; trap - INT TERM HUP
  elif [ "$REVIEW_USED_PROVIDER" = openai ]; then
    resp=$(printf '%s' "$body" | curl -sS --connect-timeout 15 --max-time "${REVIEW_CURL_MAX_TIME:-300}" "$url" -H "Authorization: Bearer $key" -H "Content-Type: application/json" --data-binary @-)
  else
    resp=$(printf '%s' "$body" | curl -sS --connect-timeout 15 --max-time "${REVIEW_CURL_MAX_TIME:-300}" "$url" -H "x-api-key: $key" -H "anthropic-version: 2023-06-01" -H "Content-Type: application/json" --data-binary @-)
  fi
  REVIEW_RESP="$resp" REVIEW_P="$REVIEW_USED_PROVIDER" REVIEW_M="$REVIEW_USED_MODEL" python3 - <<'PY'
import json, os, sys
try:
    r = json.loads(os.environ["REVIEW_RESP"])
except ValueError:
    sys.exit("API returned a non-JSON response")
if "error" in r:
    sys.exit("API error: " + json.dumps(r["error"]))
if os.environ.get("REVIEW_P") == "openrouter":
    # A response from a different vendor than requested (a fallback or reroute) is not the third opinion we asked for.
    want = os.environ["REVIEW_M"].lower()
    vendor = want.split("/")[0] + "/" if "/" in want else want
    got = str(r.get("model", "")).lower()
    if not got.startswith(vendor):
        sys.exit("OpenRouter answered with model %r, not the requested vendor %r" % (r.get("model"), vendor))
if "choices" in r:
    print(r["choices"][0]["message"]["content"])
else:
    print("".join(b.get("text", "") for b in r.get("content", [])))
PY
}

# Record which provider and model actually answered. review_call usually runs inside $(...), so
# callers read this file (REVIEW_META_FILE) rather than variables.
_review_meta() { [ -z "${REVIEW_META_FILE:-}" ] || printf '%s %s\n' "$REVIEW_USED_PROVIDER" "$REVIEW_USED_MODEL" > "$REVIEW_META_FILE"; }

# Run gitleaks on FILE. Prints the tool's output.
# Returns 0 when the text is clean, 7 when it matches, 127 when gitleaks is not installed,
# or gitleaks' own exit code when the scanner fails.
# `gitleaks stdin` is the current form; older 8.x releases only have `detect --pipe`.
review_gitleaks_scan() {
  local file="$1" out rc=0
  if ! command -v gitleaks >/dev/null 2>&1; then
    return 127
  fi
  if gitleaks stdin --help 2>&1 | grep -q 'gitleaks stdin'; then
    out=$(gitleaks stdin --no-banner --no-color --redact --verbose --exit-code 7 < "$file" 2>&1) || rc=$?
  else
    out=$(gitleaks detect --pipe --no-banner --no-color --redact --verbose --exit-code 7 < "$file" 2>&1) || rc=$?
  fi
  printf '%s\n' "$out"
  return "$rc"
}

# Scan the text about to leave this machine (the diff, or the plan plus requirements) for secrets.
# Fails closed: a finding, a missing gitleaks, or a scanner failure all refuse the review and
# nothing is sent (install: https://github.com/gitleaks/gitleaks).
# Exit code 7 is ours: it tells "secrets found" apart from gitleaks failing for another reason.
review_scan_secrets() {
  local file="$1" out rc=0
  out=$(review_gitleaks_scan "$file") || rc=$?
  if [ "$rc" -eq 127 ]; then
    echo "gitleaks is not installed, so the secret scan cannot run. Nothing was sent." >&2
    return 1
  fi
  [ "$rc" -eq 0 ] && return 0
  printf '%s\n' "$out" | tail -n 25 >&2
  if [ "$rc" -eq 7 ]; then
    echo "Secret scan found possible secrets (redacted above). Nothing was sent. Remove them from the change and rerun." >&2
  else
    echo "Secret scan failed (gitleaks exit $rc). Nothing was sent." >&2
  fi
  return 1
}

# review_call SYSTEM_FILE USER_FILE [explicit]   explicit=1 means --provider was given (no fallback)
review_call() {
  local system_file="$1" user_file="$2" explicit="${3:-0}"
  review_scan_secrets "$user_file" || return 1
  echo "Requesting review from $REVIEW_USED_PROVIDER ($REVIEW_USED_MODEL)..." >&2
  if [ "$REVIEW_USED_PROVIDER" = cursor ]; then
    if _review_cursor "$system_file" "$user_file"; then _review_meta; return 0; fi
    if [ "$explicit" = 1 ] || [ -z "${OPENAI_API_KEY:-}" ]; then return 1; fi
    REVIEW_USED_PROVIDER=openai REVIEW_USED_MODEL="${REVIEW_MODEL:-gpt-6.1-sol}"
    case "$REVIEW_USED_MODEL" in gpt-*|o[0-9]*) ;; *) REVIEW_USED_MODEL=gpt-6.1-sol ;; esac
    echo "Falling back to openai ($REVIEW_USED_MODEL)..." >&2
  fi
  _review_api "$system_file" "$user_file" || return 1
  _review_meta
}

# review_call_third SYSTEM_FILE USER_FILE: the optional third review through OpenRouter. Prints the
# review. Needs review_third_resolve to have set THIRD_ENABLED=1. Re-scans the text (fail-closed)
# and re-checks the deny list before the request; writes "openrouter MODEL" to THIRD_META_FILE.
review_call_third() {
  local system_file="$1" user_file="$2" m pat
  [ "${THIRD_ENABLED:-0}" = 1 ] || { echo "third reviewer is not configured" >&2; return 2; }
  m=$(printf '%s' "$THIRD_MODEL" | tr '[:upper:]' '[:lower:]')
  for pat in "${third_deny[@]}"; do
    # shellcheck disable=SC2053  # the pattern is meant to glob
    [[ "$m" == $pat ]] && { echo "third reviewer model refused: $THIRD_MODEL" >&2; return 2; }
  done
  review_scan_secrets "$user_file" || return 1
  echo "Requesting third review from openrouter ($THIRD_MODEL)..." >&2
  local REVIEW_USED_PROVIDER=openrouter REVIEW_USED_MODEL="$THIRD_MODEL"
  _review_api "$system_file" "$user_file" || return 1
  [ -z "${THIRD_META_FILE:-}" ] || printf '%s %s\n' openrouter "$THIRD_MODEL" > "$THIRD_META_FILE"
}
