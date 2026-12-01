#!/usr/bin/env bash
# Tests that scripts/cross-review.sh fails closed: no gitleaks, a scanner failure or a finding
# sends nothing; untracked and secret-looking files are never sent; --include of a deny-listed
# file exits 2. Uses a temp git repo, a fake gitleaks and a loopback stub API (python3).
# Usage: bash tests/test-cross-review.sh
# shellcheck disable=SC2012,SC2015  # the third-reviewer tests use the A && ok || bad report idiom
set -uo pipefail
kit="$(cd "$(dirname "$0")/.." && pwd)"
for tool in git python3 curl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not available"; exit 0; }
done
work=$(mktemp -d)
srv_pid=""
trap '[ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/empty-bin" "$work/home"

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() { # name expected_rc actual_rc
  if [ "$2" -eq "$3" ]; then ok "$1"; else bad "$1 (want rc=$2, got rc=$3)"; fi
}

# Stub OpenAI endpoint on 127.0.0.1: appends each request body to requests.log and answers.
cat > "$work/stub.py" <<'PY'
import http.server, json, sys
log, portfile = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(log, "ab") as f:
            f.write(body + b"\n")
        try:
            model = json.loads(body).get("model", "")
        except ValueError:
            model = ""
        if "redirect" in model:
            self.send_response(307)
            self.send_header("Location", "http://127.0.0.1:%d/followed" % self.server.server_address[1])
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if "fail" in model:
            out = b'{"error":{"message":"stub failure"}}'
        else:
            echo = "deepseek/other" if "wrongecho" in model else model
            out = json.dumps({"model": echo, "choices": [{"message": {"content": "looks fine from " + model}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
: > "$work/requests.log"
python3 "$work/stub.py" "$work/requests.log" "$work/port" &
srv_pid=$!
for _ in $(seq 1 50); do [ -s "$work/port" ] && break; sleep 0.1; done
[ -s "$work/port" ] || { echo "FAIL stub server did not start"; exit 1; }
port=$(cat "$work/port")

sent() { cat "$work/requests.log"; }
reset_log() { : > "$work/requests.log"; }

repo="$work/repo"
init_repo() {
  rm -rf "$repo"; mkdir -p "$repo/scripts" "$repo/skills"
  cp "$kit/scripts/cross-review.sh" "$kit/scripts/review-call.sh" "$repo/scripts/"
  cp "$kit/base/review-checklist.md" "$repo/skills/review-checklist.md"
  git -C "$repo" init -q
  printf 'one\n' > "$repo/app.txt"
  printf 'key v1\n' > "$repo/server.key"
  printf '.reviews/\n' > "$repo/.gitignore"
  git -C "$repo" add app.txt server.key .gitignore scripts skills
  git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m init
  printf 'one\nTRACKED_CHANGE_MARKER\n' > "$repo/app.txt"
  printf 'key v2 TRACKED_KEY_MARKER\n' > "$repo/server.key"
  reset_log
}
fake() { # fake gitleaks exiting with $1
  printf '#!/bin/sh\nexit %s\n' "$1" > "$work/bin/gitleaks"
  chmod +x "$work/bin/gitleaks"
}
# run_review ARGS...: prints output to $work/out, returns the script's exit code. PATH holds only
# the fake bin dir (or none) plus system dirs.
run_review() {
  ( cd "$repo" || exit 99
    env -i PATH="$work/${BIN_DIR:-bin}:/usr/bin:/bin" HOME="$work/home" PAIRING_KIT_ENV="$work/none.env" \
      OPENAI_API_KEY=test-key OPENAI_BASE_URL="http://127.0.0.1:$port" ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} \
      timeout 60 bash scripts/cross-review.sh --provider openai "$@" ) > "$work/out" 2>&1
}
EXTRA_ENV=()
nreq() { sent | grep -c .; }
has_sent() { # label marker present|absent
  local found=absent
  sent | grep -qF -- "$2" && found=present
  if [ "$found" = "$3" ]; then ok "$1"; else bad "$1 (marker is $found)"; fi
}
nothing_sent() { if [ -s "$work/requests.log" ] && [ "$(sent | tr -d '\n')" != "" ]; then bad "$1 (a request was received)"; else ok "$1"; fi; }

# A gitleaks in /usr/bin or /bin would defeat the missing-scanner case.
if [ -x /usr/bin/gitleaks ] || [ -x /bin/gitleaks ]; then
  echo "skip: missing-gitleaks case (gitleaks is in a system directory)"
else
  init_repo; rm -f "$work/bin/gitleaks"
  BIN_DIR=empty-bin run_review; rc=$?
  if [ "$rc" -ne 0 ]; then ok "missing gitleaks exits nonzero"; else bad "missing gitleaks exits nonzero"; fi
  nothing_sent "missing gitleaks sends nothing"
  if grep -q "Nothing was sent" "$work/out"; then ok "missing gitleaks explains itself"; else bad "missing gitleaks explains itself"; fi
fi

for code in 7 3; do
  init_repo; fake "$code"
  run_review; rc=$?
  if [ "$rc" -ne 0 ]; then ok "gitleaks exit $code exits nonzero"; else bad "gitleaks exit $code exits nonzero"; fi
  nothing_sent "gitleaks exit $code sends nothing"
done

init_repo; fake 0
printf 'API_TOKEN=UNTRACKED_ENV_MARKER\n' > "$repo/.env"
printf 'UNTRACKED_KEY_MARKER\n' > "$repo/id_ed25519"
printf 'UNTRACKED_NOTES_MARKER\n' > "$repo/notes.txt"
run_review; check "clean default run succeeds" 0 $?
has_sent "tracked diff is sent when clean" TRACKED_CHANGE_MARKER present
has_sent "untracked .env is not sent" UNTRACKED_ENV_MARKER absent
has_sent "untracked key file is not sent" UNTRACKED_KEY_MARKER absent
has_sent "untracked notes are not sent without --include" UNTRACKED_NOTES_MARKER absent
has_sent "modified tracked key file is not sent" TRACKED_KEY_MARKER absent
if git -C "$repo" status --porcelain | grep -q '^?? notes.txt'; then ok "index left alone (notes.txt still untracked)"; else bad "index left alone (notes.txt still untracked)"; fi

init_repo; fake 0
printf 'UNTRACKED_ENV_MARKER\n' > "$repo/.env"
printf 'UNTRACKED_NOTES_MARKER\n' > "$repo/notes.txt"
run_review --include notes.txt; check "--include of a plain untracked file succeeds" 0 $?
has_sent "--include sends the named file" UNTRACKED_NOTES_MARKER present
has_sent "--include does not send .env" UNTRACKED_ENV_MARKER absent

init_repo; fake 0
mkdir -p "$repo/deploy" "$repo/.aws"
for f in .env .env.local deploy/id_ed25519 aws-credentials.txt .aws/config; do printf 'UNTRACKED_ENV_MARKER\n' > "$repo/$f"; done
printf 'ok\n' > "$repo/notes.txt"
ln -s notes.txt "$repo/link.txt"
for p in .env ./.env.local deploy/id_ed25519 aws-credentials.txt .aws/config server.key link.txt ../outside.txt; do
  reset_log
  run_review --include "$p"; rc=$?
  check "--include $p exits 2" 2 "$rc"
  nothing_sent "--include $p sends nothing"
done

# The .sh and .ps1 deny lists must stay identical (compared as text).
list() { # file name: the words inside NAME=( ... ) or $name = @( ... ), one per line
  tr -d '\r' < "$1" | awk -v n="$2" '
    $0 ~ n"=\\(" || $0 ~ "\\$"n" = @\\(" { on=1 }
    on { print }
    on && /\)/ { exit }' | sed -e 's/^[^(]*(//' -e 's/)[^)]*$//' | tr -s ', \t' '\n' | sed '/^$/d' | tr -d "'"
}
for pair in "deny_names:denyNames" "deny_dirs:denyDirs"; do
  a=$(list "$kit/scripts/cross-review.sh" "${pair%%:*}")
  b=$(list "$kit/scripts/cross-review.ps1" "${pair#*:}")
  if [ -n "$a" ] && [ "$a" = "$b" ]; then ok "${pair%%:*} matches ${pair#*:} in .ps1"; else bad "${pair%%:*} differs from ${pair#*:} in .ps1"; fi
done

# The third-reviewer deny list must match $thirdDeny in the .ps1.
a=$(list "$kit/scripts/review-call.sh" third_deny); b=$(list "$kit/scripts/cross-review.ps1" thirdDeny)
if [ -n "$a" ] && [ "$a" = "$b" ]; then ok "third_deny matches thirdDeny in .ps1"; else bad "third_deny differs from thirdDeny in .ps1"; fi

# Third reviewer (REQUIREMENTS T1-T7). Offline: OpenRouter is the same loopback stub.
ORMARK=or-marker-marker-marker
third_env() { EXTRA_ENV=(OPENROUTER_API_KEY="$ORMARK" OPENROUTER_BASE_URL="http://127.0.0.1:$port" PAIRING_TEST_ALLOW_LOOPBACK=1 THIRD_REVIEW_MODEL="$1" ${2:+THIRD_REVIEW_MAX_TOKENS=$2}); }
revs() { ls "$repo"/.reviews 2>/dev/null | wc -l; }

init_repo; fake 0; EXTRA_ENV=()
run_review; check "T1 no third settings: exit 0" 0 $?
[ "$(nreq)" = 1 ] && ok "T1 one request" || bad "T1 one request ($(nreq))"
grep -q 'Third' "$work/out" && bad "T1 no Third in output" || ok "T1 no Third in output"
[ "$(revs)" = 1 ] && ok "T1 one .reviews file" || bad "T1 one .reviews file ($(revs))"

init_repo; fake 0; EXTRA_ENV=(OPENROUTER_API_KEY="$ORMARK" OPENROUTER_BASE_URL="http://127.0.0.1:$port" PAIRING_TEST_ALLOW_LOOPBACK=1)
run_review; check "T1 key only: exit 0" 0 $?
[ "$(nreq)" = 1 ] && ok "T1 key only: one request" || bad "T1 key only: one request"
err=$(cd "$repo" && env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work/home" PAIRING_KIT_ENV="$work/none.env" OPENAI_API_KEY=test-key OPENAI_BASE_URL="http://127.0.0.1:$port" OPENROUTER_API_KEY="$ORMARK" bash scripts/cross-review.sh --provider openai 2>&1 >/dev/null)
[ "$err" = "Requesting review from openai (gpt-6.1-sol)..." ] && ok "T1 key only: nothing extra on stderr" || bad "T1 key only: stderr was: $err"

init_repo; fake 0; third_env google/gemini-x 777
mkdir -p "$work/curlbin"; cp "$work/bin/gitleaks" "$work/curlbin/gitleaks"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.args"\nexec "%s" "$@"\n' "$work" "$(command -v curl)" > "$work/curlbin/curl"
chmod +x "$work/curlbin/curl"; : > "$work/curl.args"; BIN_DIR=curlbin
run_review; check "T2 configured: exit 0" 0 $?
BIN_DIR=bin
[ "$(nreq)" = 2 ] && ok "T2 two requests" || bad "T2 two requests ($(nreq))"
second=$(sent | sed -n 2p)
case "$second" in *'"model": "google/gemini-x"'*) ok "T2 second request has third model";; *) bad "T2 second request has third model";; esac
case "$second" in *'"max_tokens": 777'*) ok "T2 max_tokens honoured";; *) bad "T2 max_tokens honoured";; esac
case "$second" in *'"data_collection": "deny"'*'"allow_fallbacks": false'*) ok "T2 data_collection deny, no fallbacks";; *) bad "T2 data_collection deny, no fallbacks";; esac
grep -q '^# Third reviewer (openrouter, google/gemini-x)' "$work/out" && ok "T2 stdout labels third review" || bad "T2 stdout labels third review"
[ "$(revs)" = 2 ] && ok "T2 two .reviews files" || bad "T2 two .reviews files"
grep -lq '^# Cross-model review, third reviewer (openrouter, google/gemini-x' "$repo"/.reviews/*-openrouter.md && ok "T2 third file header" || bad "T2 third file header"
if grep -rqF "$ORMARK" "$work/curl.args" "$work/out" "$repo/.reviews"; then bad "T2 key marker leaked"; else ok "T2 key marker absent from curl args, stdout, .reviews"; fi
grep -q -- '-H @' "$work/curl.args" && ok "T2 key passed as -H @file" || bad "T2 key passed as -H @file"

for code in 7 3; do
  init_repo; fake "$code"; third_env google/gemini-x
  run_review; rc=$?
  { [ "$rc" -ne 0 ] && [ "$(nreq)" = 0 ]; } && ok "T3 gitleaks $code with third: nothing sent" || bad "T3 gitleaks $code with third: nothing sent"
done

for m in openai/x anthropic/claude-x openrouter/auto '~google/gemini-latest' '@preset/reviewer' google/claude-like vendor/o3-mini; do
  init_repo; fake 0; third_env "$m"
  run_review; rc=$?
  { [ "$rc" = 2 ] && [ "$(nreq)" = 0 ]; } && ok "T4 $m refused (exit 2, no request)" || bad "T4 $m refused (rc=$rc, requests=$(nreq))"
done

init_repo; fake 0; third_env google/fail-model
run_review; check "T5 third error: exit 0" 0 $?
[ "$(revs)" = 1 ] && grep -q 'looks fine' "$work/out" && ok "T5 main review kept" || bad "T5 main review kept"
run_review --third; check "T5 --third with third error: exit 1" 1 $?
init_repo; fake 0; third_env google/wrongecho
run_review --third; check "T5 wrong model echo counts as failure" 1 $?
init_repo; fake 0; third_env google/gemini-x
run_review --no-third; check "T6 --no-third: exit 0" 0 $?
[ "$(nreq)" = 1 ] && ok "T6 --no-third: one request" || bad "T6 --no-third: one request"
init_repo; fake 0; EXTRA_ENV=()
run_review --third; check "T6 --third unconfigured: exit 2" 2 $?
[ "$(nreq)" = 0 ] && ok "T6 --third unconfigured: nothing sent" || bad "T6 --third unconfigured: nothing sent"

for u in "https://example.invalid" "https://openrouter.ai:8443/api" "https://openrouter.ai@example.invalid" "https://openrouter.ai.example.invalid/api" "http://openrouter.ai" "http://localhost:x@example.invalid"; do
  init_repo; fake 0
  EXTRA_ENV=(OPENROUTER_API_KEY="$ORMARK" OPENROUTER_BASE_URL="$u" PAIRING_TEST_ALLOW_LOOPBACK=1 THIRD_REVIEW_MODEL=google/gemini-x)
  run_review; rc=$?
  { [ "$rc" = 0 ] && [ "$(nreq)" = 1 ] && grep -q 'Nothing was sent' "$work/out"; } && ok "T4 URL $u refused: third not sent" || bad "T4 URL $u refused (rc=$rc, requests=$(nreq))"
done
init_repo; fake 0
EXTRA_ENV=(OPENROUTER_API_KEY="$ORMARK" OPENROUTER_BASE_URL="http://127.0.0.1:$port" THIRD_REVIEW_MODEL=google/gemini-x)
run_review; rc=$?
{ [ "$rc" = 0 ] && [ "$(nreq)" = 1 ]; } && ok "T4 loopback refused without PAIRING_TEST_ALLOW_LOOPBACK" || bad "T4 loopback refused without the test variable (requests=$(nreq))"
init_repo; fake 0; third_env google/redirect-me
run_review; rc=$?
{ [ "$rc" = 0 ] && [ "$(nreq)" = 2 ]; } && ok "T5 redirect not followed (2 requests, exit 0)" || bad "T5 redirect not followed (rc=$rc, requests=$(nreq))"

# T7: plan-review.sh never runs the third reviewer.
init_repo; fake 0; third_env google/gemini-x
cp "$kit/scripts/plan-review.sh" "$repo/scripts/"; cp "$kit/base/plan-review-checklist.md" "$repo/skills/"
mkdir -p "$repo/plans"; printf '# Plan\n' > "$repo/plans/step-1.md"; printf 'req\n' > "$repo/REQUIREMENTS.md"; printf 'agree\n' > "$repo/CLAUDE.md"
( cd "$repo" && env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work/home" PAIRING_KIT_ENV="$work/none.env" OPENAI_API_KEY=test-key \
  OPENAI_BASE_URL="http://127.0.0.1:$port" "${EXTRA_ENV[@]}" timeout 60 bash scripts/plan-review.sh --provider openai ) > "$work/out" 2>&1
[ "$(nreq)" = 1 ] && ok "T7 plan-review sends one request with third configured" || bad "T7 plan-review requests: $(nreq) ($(tail -3 "$work/out"))"
EXTRA_ENV=()

# cross-review.ps1 under real PowerShell, when pwsh is installed: it must parse, refuse a
# deny-listed -Include with exit 2, and send nothing when gitleaks is missing.
if command -v pwsh >/dev/null 2>&1; then
  export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1
  ps="$work/ps"; mkdir -p "$ps/scripts" "$ps/skills"
  cp "$kit/scripts/cross-review.ps1" "$ps/scripts/"; cp "$kit/base/review-checklist.md" "$ps/skills/"
  ( cd "$ps" && git init -q && git config user.email t@example.com && git config user.name t \
    && echo one > app.txt && git add -A && git commit -qm init && echo two >> app.txt && echo X=1 > .env )
  cat > "$work/parse.ps1" <<'PS'
param([string]$Path)
$e = $null; $t = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$t, [ref]$e)
$e.Count
PS
  perr=$(pwsh -NoProfile -File "$work/parse.ps1" "$kit/scripts/cross-review.ps1" 2>&1 | tail -1)
  if [ "$perr" = 0 ]; then ok "cross-review.ps1 parses under pwsh"; else bad "cross-review.ps1 has parse errors under pwsh ($perr)"; fi
  pnogl="$work/pwsh-path"; mkdir -p "$pnogl"
  PS_ENV=()
  run_ps() { ( cd "$ps" && env -i HOME="$work/home" PATH="/usr/bin:/bin:$(dirname "$(command -v pwsh)")" DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    OPENAI_API_KEY=dummy OPENAI_BASE_URL=http://127.0.0.1:9 ${PS_ENV[@]+"${PS_ENV[@]}"} pwsh -NoProfile -File scripts/cross-review.ps1 "$@" 2>&1 ); }
  out=$(run_ps -Include .env); rc=$?
  check "ps1 -Include .env exits 2" 2 "$rc"
  out=$(run_ps); rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'gitleaks is not installed'; then ok "ps1 without gitleaks sends nothing"; else bad "ps1 without gitleaks did not refuse (rc=$rc)"; fi
  # With a gitleaks that records its arguments, the scan must be `gitleaks stdin ...` (a bare
  # string splatted by @gl once became `gitleaks s t d i n` and every run failed).
  PS_ENV=(THIRD_REVIEW_MODEL=openai/x OPENROUTER_API_KEY=k)
  out=$(run_ps); rc=$?; PS_ENV=()
  check "ps1 refuses a denied third model (exit 2)" 2 "$rc"
  glbin="$work/gl-ps"; mkdir -p "$glbin"
  cat > "$glbin/gitleaks" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = stdin ] && [ "${2:-}" = --help ]; then echo "gitleaks stdin"; exit 0; fi
printf '%s\n' "$*" >> "${GL_LOG:?}"; cat >/dev/null; exit 0
SH
  chmod +x "$glbin/gitleaks"; : > "$work/gl.log"
  ( cd "$ps" && env -i HOME="$work/home" PATH="$glbin:/usr/bin:/bin:$(dirname "$(command -v pwsh)")" GL_LOG="$work/gl.log" \
    DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 OPENAI_API_KEY=dummy OPENAI_BASE_URL=http://127.0.0.1:9 \
    pwsh -NoProfile -File scripts/cross-review.ps1 >/dev/null 2>&1 )
  if grep -q '^stdin --no-banner' "$work/gl.log"; then ok "ps1 invokes gitleaks as 'stdin ...'"; else bad "ps1 gitleaks arguments wrong: $(head -1 "$work/gl.log")"; fi
else
  echo "skip: pwsh not installed; cross-review.ps1 was only compared as text"
fi

# curl must be called with connect and total timeouts so a stalled API cannot hang a review.
init_repo; fake 0
real_curl=$(command -v curl); mkdir -p "$work/curlbin"; cp "$work/bin/gitleaks" "$work/curlbin/gitleaks"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.args"\nexec "%s" "$@"\n' "$work" "$real_curl" > "$work/curlbin/curl"
chmod +x "$work/curlbin/curl"; : > "$work/curl.args"
BIN_DIR=curlbin run_review
if grep -q -- '--connect-timeout' "$work/curl.args" && grep -q -- '--max-time' "$work/curl.args"; then ok "curl is called with timeouts"; else bad "curl missing timeouts: $(head -c 200 "$work/curl.args")"; fi

exit "$fail"
