# Review log

Standing guidance for every monthly review: do not stop at incremental model swaps. Always also look for
creative or emerging solutions to the underlying problem (independent failure modes at low token cost),
for example non-LLM checkers (static analysis, fuzzing, property tests, mutation tests), test-first agent
loops, adversarial or debate-style review, multi-vendor routing through an aggregator, local open-weight
reviewers, review-quality evals with seeded bugs, and new harness features. Raise these as category B proposals.

## 2026-11-02

Checked: README, review scripts, rules, settings; open `needs-approval` issues (none); current model strings
(`gpt-6.1-sol` OpenAI default, `claude-sonnet-5-5` Anthropic fallback); Claude pricing (claude.com/pricing,
primary: Opus 5.5 $4/$20, Sonnet 5.5 $2/$10, Haiku 5.5 $0.10/$0.50 per MTok, batch -50%, Pro $20/mo);
OpenAI pricing and Cursor plans (secondary sources only).

Applied: nothing. Model strings are current; no drop-in successor verified.

Proposed: nothing opened. Findings were not verifiable against primary sources:
- cursor.com and openai.com are not reachable from the routine sandbox (network allowlist), so claims
  from third-party pages could not be confirmed. Those pages report that Cursor restructured plans around
  2026-10-12 (the $20 Pro plan closed to new buyers, Claude/GPT billed at API rates on top) and that OpenAI
  may wind down its Cursor model contract from 2026-11-12. The owner should check cursor.com/pricing.
- Secondary sources list a cheaper GPT-6.1 Terra ($1/$5 per MTok vs Sol $2/$10) as a possible review model.
  Worth a category B proposal once confirmed on OpenAI's pricing page.
- `audits/` is mentioned in the README but does not exist in the repo.

Next run: allow cursor.com and openai.com in the routine's network settings so these can be verified.

### 2026-11-02 rerun

Domains were added to the allowlist, but cursor.com, openai.com and openrouter.ai still did not resolve in
this session (the proxy shows 403 denials; the policy change likely applies to new sessions only). Nothing
further could be verified, so no changes or proposals. Retry in a fresh session.

## 2026-11-02 (third pass, fresh session)

Checked: open needs-approval issues (none); model strings; live prices via the OpenRouter catalog
(openrouter.ai was reachable; cursor.com and openai.com still blocked). Cursor plan change reports
(Pro closed to new buyers, third-party models billed at API rates, possible OpenAI contract end
2026-11-12) remain unverified by a primary source; owner should check cursor.com/pricing.

Applied: nothing (no drop-in changes found).

Proposed: #1 two-tier GPT review (Terra first pass, escalate to Sol); #2 optional third-vendor
milestone review through OpenRouter. Both labeled needs-approval.

## 2026-12-01

Checked: open needs-approval issues (#1 two-tier GPT review, #2 third-vendor milestone review; both still
pending, no comments, left alone); model strings; OpenRouter catalog prices; web search for OpenAI and Cursor
pricing news.

Applied: nothing.

Not applied, needs owner check: the OpenRouter catalog lists `gpt-6.2-sol` at the same price as `gpt-6.1-sol`
($2/$10 per MTok), and third-party pages say it launched 2026-11-17. It is a likely drop-in successor, but
direct OpenAI API availability and the quality claim could not be confirmed on openai.com from this sandbox.
To try it: `REVIEW_MODEL=gpt-6.2-sol` then run the kit's doctor probe. If it passes, the default string can be
bumped in `scripts/review-call.sh`, `shell/functions.sh`, `kit-audit.sh` and `scripts/cross-review.ps1`.

Cursor: third-party sources (not cursor.com) report the individual plans are now Plus $8, Premium $30, Super $100
and Ultra $200, with the $20 Pro plan legacy for existing customers only and third-party models billed per token.
Still unverified against a primary source; check cursor.com/pricing. No money proposal opened until confirmed.

Proposed: nothing new.
