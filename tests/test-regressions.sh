#!/bin/bash
#---------------------------------------------------------------------
# tests/test-regressions.sh — RalphClip regression tests
#
# Runs orchestrate.rex for real (not --dry-run) against throwaway Fossil
# repos, with a STUB `podman` on PATH standing in for the sandbox, and
# asserts on defects that were once live:
#
#   1. Agent output reaching a host shell   (story title injection)
#   2. Parked tickets re-dispatched forever (ticket left in-progress)
#   3. Agent suspension that moved nothing  (bogus `fossil ticket list`)
#   4. Concurrent agents sharing settings   (process-environment race)
#   5. Promise-only output rejected         (30-character minimum)
#   6. Sandbox failures all "Unknown error" (stderr never read)
#   7. cron: triggers never evaluated       (agent ran every invocation)
#   8. Stopped proxy / rc-ollama passing    ("exists" instead of running)
#   9. Fallback runtime in the wrong image  (and handed the primary's key)
#  10. Quality-gate rework with no cap      (reopened forever)
#  11. One failed image build aborting setup
#  12. Budgets priced from hard-coded guesses (company.toml rates ignored,
#      Claude cost always $0)
#  13. agent-entry usage reporting for Claude Code and Mistral Vibe
#
# Prerequisites: fossil, rexx (ooRexx) on PATH. No podman, API keys or
# LLM runtimes needed.
#
# Usage:  bash tests/test-regressions.sh [path-to-ralphclip-dir]
#---------------------------------------------------------------------
set -euo pipefail

RALPHCLIP_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
FIXTURE_DIR="$(cd "$(dirname "$0")/fixtures" && pwd)"
TMPROOT=$(mktemp -d)
PASS=0
FAIL=0

# Fossil refuses to run without a user name (cron, containers, CI).
export USER="${USER:-ralphclip-test}"

cleanup() { [ -n "${KEEP_TMP:-}" ] && echo "kept: $TMPROOT" || rm -rf "$TMPROOT"; }
trap cleanup EXIT

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "  PASS: $label"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $label (expected '$expected', got '$actual')"; FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if echo "$haystack" | grep -qF -- "$needle"; then
    echo "  PASS: $label"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $label (did not contain '$needle')"; FAIL=$((FAIL + 1))
  fi
}

echo "=== RalphClip Regression Tests ==="
command -v fossil >/dev/null 2>&1 || { echo "  SKIP: fossil not found on PATH."; exit 77; }
command -v rexx   >/dev/null 2>&1 || { echo "  SKIP: rexx (ooRexx) not found on PATH."; exit 77; }

#--- Stub podman: answers the launcher's preflight, records each `run` ---
STUB_BIN="$TMPROOT/stubbin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/podman" <<'EOF'
#!/usr/bin/env bash
# Stub container runtime for tests. STUB_MODE: ok | terse | file | fail | auth
case "${1:-}" in
  container)
    # `container inspect -f {{.State.Running}} NAME`: true unless "stopped"
    if [ "${2:-}" = "inspect" ]; then
      [ -n "${STUB_STOPPED:-}" ] && echo false || echo true
    fi
    exit 0 ;;
  build)
    tag=""; prev=""
    for a in "$@"; do [ "$prev" = "-t" ] && tag="$a"; prev="$a"; done
    echo "build $tag" >> "$STUB_LOG"
    [ "$tag" = "${STUB_BUILD_FAIL:-none}" ] && exit 125
    exit 0 ;;
  run)
    name=""; prev=""; rt=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; rt="$a"; done
    if [ "${2:-}" = "-d" ]; then echo "daemon $*" >> "$STUB_LOG"; exit 0; fi
    echo "run name=$name model=${RC_MODEL:-} passenv=${RC_PASSENV:-} skip=${RC_SKIP_PERMS:-}" >> "$STUB_LOG"
    echo "args $*" >> "$STUB_LOG"
    mode="${STUB_MODE:-ok}"
    [ "$rt" = "${STUB_FAIL_RUNTIME:-none}" ] && mode=fail
    case "$mode" in
      ok)   echo "Work finished exactly as the task asked."; echo "<promise>COMPLETE</promise>" ;;
      file) cat "$STUB_OUTPUT_FILE" ;;
      terse) echo "<promise>COMPLETE</promise>" ;;
      usage) echo "Work finished exactly as the task asked."; echo "<promise>COMPLETE</promise>"
             echo "RALPHCLIP_USAGE: cost_usd=0.1234 input_tokens=1000 output_tokens=200" ;;
      json)  echo '{"choices":[{"message":{"content":"All done. <promise>COMPLETE</promise>"}}],"usage":{"prompt_tokens":1000,"completion_tokens":2000}}' ;;
      auth) echo "zerostack: provider returned 401 unauthorized" >&2; exit 1 ;;
      fail) echo "stub: provider error" >&2; exit 1 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$STUB_BIN/podman"

# new_company <dir>: fresh Fossil repo + workspace with the RalphClip schema
new_company() {
  mkdir -p "$1" && cd "$1"
  fossil init company.fossil --project-name "TestCo" >/dev/null 2>&1
  mkdir workspace && cd workspace
  fossil open ../company.fossil >/dev/null 2>&1
  cp "$FIXTURE_DIR/company.toml" .
  mkdir -p agents scripts skills runs
  for col in project goal_id goal_chain assignee depends acceptance gate_type \
             resource expected_by outcome part_revision profile printer_id; do
    fossil sql "ALTER TABLE ticket ADD COLUMN $col TEXT DEFAULT '';" 2>/dev/null || true
  done
  fossil sql "ALTER TABLE ticket ADD COLUMN cost_usd REAL DEFAULT 0.0;" 2>/dev/null || true
}

# llm_agent <name> <runtime> <model>
llm_agent() {
  cat > "agents/$1.toml" <<EOF
role = "test agent $1"
runtime = "$2"
model = "$3"
budget_usd = 0.00
projects = ["testproj"]
max_retries = 1
fail_action = "park"
EOF
}

add_ticket() {   # add_ticket <type> <assignee> <title>
  fossil ticket add type "$1" title "$3" status open assignee "$2" project testproj >/dev/null 2>&1
}

commit_setup() { fossil addremove >/dev/null 2>&1; fossil commit -m "test setup" --no-warnings >/dev/null 2>&1 || true; }

run_orch() {     # run_orch [extra env assignments...]
  env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" "$@" \
      rexx "$RALPHCLIP_DIR/orchestrate.rex" company.toml 2>&1 || true
}

status_of() { fossil sql "SELECT status FROM ticket WHERE title='$1';" 2>/dev/null | tr -d "'"; }

#---------------------------------------------------------------------
echo ""
echo "--- 1. Story titles from agent output never reach a shell ---"
new_company "$TMPROOT/inject"
STUB_LOG="$TMPROOT/inject/stub.log"
MARKER="$TMPROOT/inject/INJECTED"
llm_agent planner zerostack-local test-model
add_ticket epic planner "Plan the feature"
commit_setup
cat > "$TMPROOT/inject/out.txt" <<EOF
## Story: First story \$(touch $MARKER) \`touch $MARKER\`
- assignee: planner

## Story: Second story
- assignee: planner
- depends: story:First story \$(touch $MARKER) \`touch $MARKER\`

<promise>COMPLETE</promise>
EOF
OUT=$(run_orch STUB_MODE=file STUB_OUTPUT_FILE="$TMPROOT/inject/out.txt")
assert_contains "epic produced stories" "Created 2 stories" "$OUT"
if [ -e "$MARKER" ]; then
  echo "  FAIL: story title was executed by the host shell"; FAIL=$((FAIL + 1))
else
  echo "  PASS: story title was not executed"; PASS=$((PASS + 1))
fi
FIRST_ID=$(fossil sql "SELECT tkt_uuid FROM ticket WHERE title LIKE 'First story%';" 2>/dev/null | tr -d "'")
SECOND_DEP=$(fossil sql "SELECT depends FROM ticket WHERE title='Second story';" 2>/dev/null | tr -d "'")
assert_eq "story: dependency resolved to the new ticket id" "$FIRST_ID" "$SECOND_DEP"

#---------------------------------------------------------------------
echo ""
echo "--- 2. A parked ticket is not re-dispatched on the next run ---"
new_company "$TMPROOT/park"
STUB_LOG="$TMPROOT/park/stub.log"
llm_agent worker zerostack-local test-model
add_ticket story worker "Doomed task"
commit_setup
run_orch STUB_MODE=fail >/dev/null
assert_eq "failed ticket is parked" "parked" "$(status_of 'Doomed task')"
OUT=$(run_orch STUB_MODE=fail)
assert_eq "second run dispatched nothing" "1" "$(grep -c '^run ' "$STUB_LOG")"
assert_contains "second run is idle" "no work to dispatch" "$OUT"

#---------------------------------------------------------------------
echo ""
echo "--- 3. Suspension escalates the agent's remaining open tickets ---"
new_company "$TMPROOT/suspend"
STUB_LOG="$TMPROOT/suspend/stub.log"
llm_agent worker zerostack-local test-model
for n in 1 2 3 4 5; do add_ticket story worker "Task $n"; done
commit_setup
OUT=""
for n in 1 2 3; do OUT=$(run_orch STUB_MODE=fail); done   # fixture: max_consecutive_failures = 3
assert_contains "third failure triggers suspension" "ESCALATION" "$OUT"
assert_eq "three tickets parked" "3" "$(fossil sql "SELECT count(*) FROM ticket WHERE status='parked';" 2>/dev/null)"
assert_eq "remaining open tickets escalated" "2" "$(fossil sql "SELECT count(*) FROM ticket WHERE status='escalated';" 2>/dev/null)"
OUT=$(run_orch STUB_MODE=fail)
assert_eq "suspended agent gets no further dispatches" "3" "$(grep -c '^run ' "$STUB_LOG")"

#---------------------------------------------------------------------
echo ""
echo "--- 4. Concurrent agents keep their own model / key var / flags ---"
new_company "$TMPROOT/race"
STUB_LOG="$TMPROOT/race/stub.log"
llm_agent alpha zerostack-local model-alpha
llm_agent beta  zerostack       model-beta
llm_agent gamma claude          model-gamma
echo 'skip_permissions = true' >> agents/gamma.toml
# Several tickets each: every run dispatches all three agents in one wave.
for n in 1 2 3 4 5 6; do
  add_ticket story alpha "Alpha $n"; add_ticket story beta "Beta $n"; add_ticket story gamma "Gamma $n"
done
commit_setup
for n in 1 2 3 4 5 6; do
  run_orch STUB_MODE=ok OPENROUTER_API_KEY=dummy ANTHROPIC_API_KEY=dummy \
           RC_MODEL=stale-host-model RC_SKIP_PERMS=1 >/dev/null
done
assert_eq "all 18 dispatches ran" "18" "$(grep -c '^run ' "$STUB_LOG")"
assert_eq "alpha: own model, no key var, no skip flag" "6" \
  "$(grep -c '^run name=rc-alpha-[0-9]* model=model-alpha passenv= skip=$' "$STUB_LOG")"
assert_eq "beta: own model and key var, no skip flag" "6" \
  "$(grep -c '^run name=rc-beta-[0-9]* model=model-beta passenv=OPENROUTER_API_KEY skip=$' "$STUB_LOG")"
assert_eq "gamma: own model, key var and skip flag" "6" \
  "$(grep -c '^run name=rc-gamma-[0-9]* model=model-gamma passenv=ANTHROPIC_API_KEY skip=1$' "$STUB_LOG")"

#---------------------------------------------------------------------
echo ""
echo "--- 5. Output that is only the promise counts as complete ---"
new_company "$TMPROOT/terse"
STUB_LOG="$TMPROOT/terse/stub.log"
llm_agent worker zerostack-local test-model
add_ticket story worker "Quiet task"
commit_setup
run_orch STUB_MODE=terse >/dev/null
assert_eq "terse success closes the ticket" "closed" "$(status_of 'Quiet task')"

#---------------------------------------------------------------------
echo ""
echo "--- 6. Sandbox failures are classified and explained from stderr ---"
new_company "$TMPROOT/diag"
STUB_LOG="$TMPROOT/diag/stub.log"
llm_agent worker zerostack-local test-model
sed -i 's/max_retries = 1/max_retries = 3/' agents/worker.toml
llm_agent keyless zerostack test-model
add_ticket story worker "Auth task"
add_ticket story keyless "Keyless task"
commit_setup
OUT=$(env -u OPENROUTER_API_KEY RALPHCLIP_SECRETS="$TMPROOT/diag/nosecrets" \
      PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" STUB_MODE=auth \
      rexx "$RALPHCLIP_DIR/orchestrate.rex" company.toml 2>&1 || true)
assert_contains "CLI auth error is fatal with its message" \
  "fatal:zerostack: provider returned 401 unauthorized" "$OUT"
assert_eq "fatal error is not retried" "1" "$(grep -c '^run name=rc-worker-' "$STUB_LOG")"
assert_contains "missing key is fatal with the launcher's message" \
  "fatal:sandbox: no key for 'keyless'" "$OUT"
assert_contains "run log keeps the stderr diagnostics" "sandbox-manifest: agent=worker" \
  "$(cat runs/*/worker-testproj.log)"
assert_eq "no stderr temp files left behind" "0" "$(ls /tmp/sbxerr_* 2>/dev/null | wc -l)"

#---------------------------------------------------------------------
echo ""
echo "--- 7. cron: triggers are evaluated ---"
new_company "$TMPROOT/cron"
STUB_LOG="$TMPROOT/cron/stub.log"
llm_agent never zerostack-local test-model
echo 'trigger = "cron:0 0 31 2 *"' >> agents/never.toml      # 31 February
llm_agent always zerostack-local test-model
echo 'trigger = "cron:* * * * *"' >> agents/always.toml
add_ticket story never "Never task"
add_ticket story always "Always task"
commit_setup
run_orch STUB_MODE=ok >/dev/null
assert_eq "non-matching cron agent is not dispatched" "open" "$(status_of 'Never task')"
assert_eq "matching cron agent is dispatched" "closed" "$(status_of 'Always task')"

#---------------------------------------------------------------------
echo ""
echo "--- 8. A stopped proxy / rc-ollama is detected ---"
new_company "$TMPROOT/stopped"
STUB_LOG="$TMPROOT/stopped/stub.log"
llm_agent local zerostack-local test-model
llm_agent cloud zerostack test-model
add_ticket story local "Local task"
add_ticket story cloud "Cloud task"
commit_setup
PRE=$(env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" STUB_STOPPED=1 OPENROUTER_API_KEY=dummy \
      rexx "$RALPHCLIP_DIR/orchestrate.rex" company.toml --preflight 2>&1 || true)
assert_contains "preflight fails on stopped rc-ollama" "local — rc-ollama not running" "$PRE"
assert_contains "preflight fails on stopped egress proxy" "egress-proxy-standard not running" "$PRE"
PRE=$(env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" OPENROUTER_API_KEY=dummy \
      rexx "$RALPHCLIP_DIR/orchestrate.rex" company.toml --preflight 2>&1 || true)
assert_contains "preflight passes when both are running" "All checks passed" "$PRE"
OUT=$(run_orch STUB_MODE=ok STUB_STOPPED=1 OPENROUTER_API_KEY=dummy)
assert_contains "dispatch fails closed on stopped rc-ollama" "fatal:sandbox: rc-ollama not running" "$OUT"
assert_contains "dispatch fails closed on stopped proxy" "fatal:sandbox: egress proxy 'egress-proxy-standard' not running" "$OUT"
STARTED=$(grep -c '^run ' "$STUB_LOG" 2>/dev/null || true)
assert_eq "no container was started" "0" "${STARTED:-0}"

#---------------------------------------------------------------------
echo ""
echo "--- 9. A fallback runtime gets its own image and key ---"
new_company "$TMPROOT/fallback"
STUB_LOG="$TMPROOT/fallback/stub.log"
SECRETS="$TMPROOT/fallback/secrets"; mkdir -p "$SECRETS"
echo "PRIMARY_KEY=x" > "$SECRETS/worker.env"
llm_agent worker zerostack-local test-model
sed -i 's/max_retries = 1/max_retries = 2/' agents/worker.toml
printf '%s\n' 'fallback_adapters = ["zerostack"]' '' '[sandbox]' 'image = "custom:primary-image"' >> agents/worker.toml
add_ticket story worker "Fallback task"
commit_setup
run_orch STUB_MODE=ok STUB_FAIL_RUNTIME=zerostack-local RALPHCLIP_SECRETS="$SECRETS" OPENROUTER_API_KEY=dummy >/dev/null
PRIMARY=$(grep '^args ' "$STUB_LOG" | sed -n 1p)
FALLBACK=$(grep '^args ' "$STUB_LOG" | sed -n 2p)
assert_contains "primary uses the agent's image override" "custom:primary-image zerostack-local" "$PRIMARY"
assert_contains "primary uses the agent's key file" "--env-file $SECRETS/worker.env" "$PRIMARY"
assert_contains "fallback uses its own runtime's image" "ralphclip-agent:zerostack zerostack" "$FALLBACK"
assert_contains "fallback passes its own provider key var" "--env OPENROUTER_API_KEY" "$FALLBACK"
if echo "$FALLBACK" | grep -qF "worker.env"; then
  echo "  FAIL: fallback was handed the primary's key file"; FAIL=$((FAIL + 1))
else
  echo "  PASS: fallback is not handed the primary's key file"; PASS=$((PASS + 1))
fi
assert_eq "ticket completed via the fallback" "closed" "$(status_of 'Fallback task')"
# a scoped fallback key file <agent>.<runtime>.env wins over the host var
echo "FALLBACK_KEY=y" > "$SECRETS/worker.zerostack.env"
add_ticket story worker "Fallback task two"
run_orch STUB_MODE=ok STUB_FAIL_RUNTIME=zerostack-local RALPHCLIP_SECRETS="$SECRETS" OPENROUTER_API_KEY=dummy >/dev/null
assert_contains "fallback prefers <agent>.<runtime>.env" "--env-file $SECRETS/worker.zerostack.env" \
  "$(grep '^args ' "$STUB_LOG" | sed -n 4p)"

#---------------------------------------------------------------------
echo ""
echo "--- 10. Repeated quality-gate failures escalate instead of looping ---"
new_company "$TMPROOT/gate"
STUB_LOG="$TMPROOT/gate/stub.log"
sed -i 's/^pipeline = ""/pipeline = "checker"/' company.toml
llm_agent worker zerostack-local test-model
printf '%s\n' 'runtime = "script"' 'script = "scripts/never-passes.sh"' 'role = "gate"' \
       'projects = "testproj"' 'trigger = "manual"' > agents/checker.toml
echo 'echo "gate says no"' > scripts/never-passes.sh
fossil ticket add type story title "Gated task" status open assignee worker project testproj gate_type code >/dev/null 2>&1
commit_setup
for n in 1 2; do run_orch STUB_MODE=ok >/dev/null; done
assert_eq "gate failure reopens the ticket at first" "open" "$(status_of 'Gated task')"
OUT=$(run_orch STUB_MODE=ok)                              # default max_gate_failures = 3
assert_contains "third gate failure escalates" "Gate failed 3 times" "$OUT"
assert_eq "ticket is escalated" "escalated" "$(status_of 'Gated task')"
assert_eq "an escalation document was written" "1" "$(ls escalations/*.md 2>/dev/null | wc -l)"
run_orch STUB_MODE=ok >/dev/null
assert_eq "no further rework after escalation" "3" "$(grep -c '^run ' "$STUB_LOG")"

#---------------------------------------------------------------------
echo ""
echo "--- 11. One failed runtime image build does not abort sandbox setup ---"
STUB_LOG="$TMPROOT/setup.log"
set +e
OUT=$(env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" STUB_BUILD_FAIL=ralphclip-agent:grok \
      RALPHCLIP_LOGS="$TMPROOT/setup/logs" RALPHCLIP_SECRETS="$TMPROOT/setup/secrets" \
      bash "$RALPHCLIP_DIR/sandbox/setup-sandbox.sh" 2>&1)
RC=$?
set -e
assert_eq "setup completes" "0" "$RC"
assert_contains "failed image is reported" "did NOT build: grok" "$OUT"
assert_contains "later images still built" "build ralphclip-agent:zerostack" "$(cat "$STUB_LOG")"
assert_eq "all three egress proxies started" "3" "$(grep -c '^daemon ' "$STUB_LOG")"
set +e
env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" STUB_BUILD_FAIL=ralphclip-agent:base \
    RALPHCLIP_LOGS="$TMPROOT/setup/logs" RALPHCLIP_SECRETS="$TMPROOT/setup/secrets" \
    bash "$RALPHCLIP_DIR/sandbox/setup-sandbox.sh" >/dev/null 2>&1
RC=$?
set -e
assert_eq "a failed BASE image still aborts setup" "125" "$RC"

#---------------------------------------------------------------------
echo ""
echo "--- 12. Spend is priced from one table, and a reported cost wins ---"
new_company "$TMPROOT/price"
STUB_LOG="$TMPROOT/price/stub.log"
printf '%s\n' '' '[cost_per_million_tokens.trinity-test]' 'input = 10.00' 'output = 20.00' >> company.toml
llm_agent reporter claude sonnet
llm_agent counter trinity trinity-test
llm_agent guesser zerostack some/model
llm_agent unknown fugu fugu
add_ticket story reporter "Reported task"
commit_setup
KEYS="ANTHROPIC_API_KEY=dummy OPENROUTER_API_KEY=dummy SAKANA_API_KEY=dummy"
run_orch STUB_MODE=usage $KEYS >/dev/null
BUDGET=$(fossil wiki export Budget 2>/dev/null || true)
assert_contains "CLI-reported cost is recorded as spend" "spent: 0.1234" "$BUDGET"
LOG=$(cat runs/*/reporter-testproj.log)
assert_contains "run log shows the cost was reported" "(reported)" "$LOG"
assert_contains "run log shows reported tokens" "1000 in / 200 out" "$LOG"
if echo "$LOG" | grep -q "RALPHCLIP_USAGE"; then
  echo "  FAIL: usage line leaked into the agent output"; FAIL=$((FAIL + 1))
else
  echo "  PASS: usage line is removed from the agent output"; PASS=$((PASS + 1))
fi
add_ticket story counter "Counted task"
run_orch STUB_MODE=json $KEYS >/dev/null
# 1000 in x $10/M + 2000 out x $20/M = 0.05, on top of 0.1234
assert_contains "company.toml rate keyed by model prices real tokens" "counter: 0.0500" "$(fossil wiki export Budget 2>/dev/null || true)"
assert_contains "run log shows token pricing" "(tokens)" "$(cat runs/*/counter-testproj.log)"
add_ticket story guesser "Guessed task"
run_orch STUB_MODE=ok $KEYS >/dev/null
assert_contains "no usage data falls back to an estimate" "(estimated)" "$(cat runs/*/guesser-testproj.log)"
add_ticket story unknown "Unpriced task"
OUT=$(run_orch STUB_MODE=json $KEYS)
assert_contains "a runtime with no rate is flagged at dispatch" "no rate configured for fugu" "$OUT"
PRE=$(env PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" $KEYS \
      rexx "$RALPHCLIP_DIR/orchestrate.rex" company.toml --preflight 2>&1 || true)
assert_contains "preflight warns about the unpriced agent" "WARN: unknown — no rate for runtime fugu" "$PRE"
if echo "$PRE" | grep -q "WARN: counter"; then
  echo "  FAIL: preflight warned about a priced agent"; FAIL=$((FAIL + 1))
else
  echo "  PASS: preflight does not warn about priced agents"; PASS=$((PASS + 1))
fi

#---------------------------------------------------------------------
echo ""
echo "--- 13. agent-entry reports usage for Claude Code and Mistral Vibe ---"
if ! command -v jq >/dev/null 2>&1; then
  echo "  SKIP: jq not found (it is in the agent base image)"
else
  FAKE="$TMPROOT/fakecli"; mkdir -p "$FAKE"
  cat > "$FAKE/claude" <<'FAKECLI'
#!/usr/bin/env bash
echo "claude $*" > "$FAKE_ARGS"
cat >/dev/null
if [ -n "${FAKE_PLAIN:-}" ]; then echo "plain text answer"; exit 0; fi
echo '{"type":"result","subtype":"success","is_error":false,"result":"Hello \"world\"\n<promise>COMPLETE</promise>","total_cost_usd":0.0421,"usage":{"input_tokens":10,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000,"output_tokens":50}}'
FAKECLI
  cat > "$FAKE/vibe" <<'FAKECLI'
#!/usr/bin/env bash
echo "vibe $*" > "$FAKE_ARGS"
dir=""; prev=""
for a in "$@"; do [ "$prev" = "--output-dir" ] && dir="$a"; prev="$a"; done
echo '{"outcome":"finished","cost_usd":0.25,"usage":{"input_tokens":500,"output_tokens":40},"subagents":[{"cost_usd":0.5,"usage":{"input_tokens":100,"output_tokens":10}}]}' > "$dir/export.json"
echo "Vibe finished the task."
exit "${FAKE_RC:-0}"
FAKECLI
  chmod +x "$FAKE/claude" "$FAKE/vibe"
  echo "do the thing" > "$TMPROOT/fake.prompt"
  ENTRY="$RALPHCLIP_DIR/sandbox/images/agent-entry"
  entry() { env PATH="$FAKE:$PATH" FAKE_ARGS="$TMPROOT/fake.args" RC_PROMPT_FILE="$TMPROOT/fake.prompt" "$@"; }

  OUT=$(entry RC_MODEL=sonnet bash "$ENTRY" claude)
  assert_eq "claude: answer text, then the usage line" \
    'Hello "world"|<promise>COMPLETE</promise>|RALPHCLIP_USAGE: cost_usd=0.0421 input_tokens=1110 output_tokens=50' \
    "$(echo "$OUT" | paste -sd'|')"
  assert_contains "claude: JSON output requested with the agent's model" \
    "-p --model sonnet --output-format json" "$(cat "$TMPROOT/fake.args")"
  OUT=$(entry RC_MODEL=sonnet FAKE_PLAIN=1 bash "$ENTRY" claude)
  assert_eq "claude: non-JSON output passes through untouched" "plain text answer" "$OUT"

  OUT=$(entry RC_MODEL=devstral-2 bash "$ENTRY" mistral)
  assert_eq "mistral: output, then usage including subagents" \
    'Vibe finished the task.|RALPHCLIP_USAGE: cost_usd=0.75 input_tokens=600 output_tokens=50' \
    "$(echo "$OUT" | paste -sd'|')"
  ARGS=$(cat "$TMPROOT/fake.args")
  assert_contains "mistral: prompt file and approval flags" "--auto-approve --trust" "$ARGS"
  assert_contains "mistral: limits passed" "--max-turns 50 --max-price 0.50" "$ARGS"
  assert_contains "mistral: model passed" "--model devstral-2" "$ARGS"
  set +e
  entry FAKE_RC=3 bash "$ENTRY" mistral >/dev/null; RC=$?
  set -e
  assert_eq "mistral: the CLI's exit code is preserved" "3" "$RC"
fi

#---------------------------------------------------------------------
echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
