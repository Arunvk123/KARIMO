#!/bin/bash

# Tests for the polling worker (worker/). A fake curl stands in for ClickUp and a
# stub stands in for `claude`, so no network, token or Claude account is needed.
# Needs flock (Linux): on other systems this skips, run it with run-in-docker.sh.

TEST_NAME="ClickUp worker"
PASS_COUNT=0
FAIL_COUNT=0
GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'

pass_test() { echo -e "${GREEN}✓${NC} $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_test() { echo -e "${RED}✗${NC} $1"; echo "  $2"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
check() {
    if [ "$2" = "$3" ]; then pass_test "$1"; else fail_test "$1" "expected [$2], got [$3]"; fi
}

echo "=== Test: $TEST_NAME ==="

if ! command -v flock > /dev/null 2>&1; then
    echo "SKIP: flock is not available here (run tests/clickup/run-in-docker.sh)"
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
WORKER="$REPO_ROOT/worker/karimo-worker.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"; kill $(jobs -p) 2> /dev/null' EXIT
FAKE="$WORK/fake"; mkdir -p "$FAKE/bin" "$FAKE/state"

# --- Fake curl ---------------------------------------------------------------------
cat > "$FAKE/bin/curl" <<'EOF'
#!/bin/bash
method=GET; out=""; headers=""; body=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift 2 ;;
        -o) out="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -K) shift 2 ;;
        --data-binary) body="${2#@}"; shift 2 ;;
        -w) shift 2 ;;
        -s) shift ;;
        *) url="$1"; shift ;;
    esac
done
path="${url#http://fake}"
: > "$headers"
echo "$method $path" >> "$FAKE_STATE/log"
[ -n "$body" ] && { echo "--- $method $path"; cat "$body"; echo; } >> "$FAKE_STATE/bodies"
if [ -n "${FAKE_FAIL:-}" ]; then echo '{"err":"down"}' > "$out"; printf '%s' "$FAKE_FAIL"; exit 0; fi
id="${path#/task/}"; id="${id%%/*}"; id="${id%%\?*}"
case "$method $path" in
    "GET /team/"*"/task"*) r=$(cat "$FAKE_STATE/pickup" 2>/dev/null || echo '{"tasks":[]}') ;;
    "GET /task/"*"/comment"*) r='{"comments":[]}' ;;
    "GET /task/"*) r=$(cat "$FAKE_STATE/task-$id" 2>/dev/null || echo '{"status":{"status":"to do","type":"open"}}') ;;
    "POST /task/"*"/comment") r='{"id":"C1"}' ;;
    *) r='{}' ;;
esac
printf '%s' "$r" > "$out"
printf 200
EOF
chmod +x "$FAKE/bin/curl"

# --- Stub claude -------------------------------------------------------------------
cat > "$FAKE/bin/claude" <<'EOF'
#!/bin/bash
echo "$* | HEADLESS=${KARIMO_HEADLESS:-} | PWD=$(basename "$PWD")" >> "$FAKE_STATE/claude-calls"
echo '{"type":"system","note":"token pk_abcdefghij1234 and sk-ant-abcdefgh12345678"}'
exit "$(cat "$FAKE_STATE/claude-exit" 2>/dev/null || echo 0)"
EOF
chmod +x "$FAKE/bin/claude"

export CLICKUP_API_TOKEN="pk_test" CLICKUP_API_BASE="http://fake" FAKE_STATE="$FAKE/state"
export KARIMO_CLICKUP_RETRY_WAIT=0 KARIMO_CLICKUP_MAX_ATTEMPTS=1
export PATH="$FAKE/bin:$PATH"

# --- A repository with KARIMO installed and a remote ------------------------------------
git init -q --bare "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/repo" 2> /dev/null
REPO="$WORK/repo"
cd "$REPO" || exit 1
git config user.email t@example.com; git config user.name tester
git checkout -q -b main 2> /dev/null
mkdir -p .claude/plugins .karimo/prds
cp -r "$REPO_ROOT/.claude/plugins/karimo" .claude/plugins/
cat > .karimo/config.yaml <<'EOF'
integrations:
  clickup:
    enabled: true
    workspace_id: "W1"
    space_id: "S1"
    karimo_user_id: "77"
    statuses:
      todo: "to do"
EOF
mkprd() {
    local slug="$1" status="${2:-}"
    mkdir -p ".karimo/prds/$slug"
    echo "tasks: []" > ".karimo/prds/$slug/tasks.yaml"
    echo "{\"version\":1,\"prd_slug\":\"$slug\",\"prd_task_id\":\"P-$slug\",\"tasks\":{\"1a\":{\"clickup_task_id\":\"K-$slug-1a\"},\"2a\":{\"clickup_task_id\":\"K-$slug-2a\"}}}" > ".karimo/prds/$slug/clickup.json"
    [ -z "$status" ] || echo "{\"status\":\"$status\"}" > ".karimo/prds/$slug/status.json"
}
mkprd demo active
mkprd waiting active
mkprd finished complete
echo '{"version":1,"items":[{"id":"Q-1a-001","scope":"task","task_id":"1a","status":"open"}]}' > .karimo/prds/waiting/clarifications.json
git add -A && git commit -q -m init && git push -q origin main 2> /dev/null
git branch -q --set-upstream-to=origin/main main 2> /dev/null

cat > "$WORK/worker.yaml" <<EOF
worker:
  max_concurrent_sessions: 2
  lock_ttl_minutes: 240
  log_dir: $WORK/logs
  log_retention_days: 30
  claude:
    binary: $FAKE/bin/claude
    settings: $WORK/none.json
    output_format: stream-json
repos:
  - name: testrepo
    path: $REPO
    default_branch: main
    space_id: "S1"
    enabled: true
EOF
export KARIMO_WORKER_CONFIG="$WORK/worker.yaml" KARIMO_WORKER_STATE="$WORK/state" KARIMO_WORKER_FOREGROUND=1

task_json() { # id created
    echo "{\"id\":\"$1\",\"name\":\"Task $1\",\"status\":{\"status\":\"to do\"},\"creator\":{\"id\":55},\"list\":{\"id\":\"L1\"},\"date_created\":\"$2\"}"
}
pickup() { # ids...
    local n=0 items=()
    for id in "$@"; do n=$((n + 1)); items+=("$(task_json "$id" "17000000$n")"); done
    printf '{"tasks":[%s]}' "$(IFS=,; echo "${items[*]}")" > "$FAKE/state/pickup"
}
reset() {
    : > "$FAKE/state/log"; : > "$FAKE/state/bodies"; : > "$FAKE/state/claude-calls"
    rm -f "$FAKE/state/claude-exit" "$FAKE/state/pickup" "$FAKE"/state/task-* "$REPO/.karimo/locks"/*.lock
    rm -rf "$WORK/state/sessions" "$WORK/logs"
    FAKE_FAIL=""; export FAKE_FAIL
}
run_cycle() { bash "$WORKER" cycle 2> "$WORK/cycle.err"; }
calls() { wc -l < "$FAKE/state/claude-calls" | tr -d ' '; }
log_count() { grep -c "$1" "$FAKE/state/log" | tr -d ' '; }

# --- An unknown task is an intake --------------------------------------------------------
reset; pickup T1
run_cycle
check "intake runs one session" "1" "$(calls)"
check "intake runs the intake command" "1" "$(grep -c '/karimo:clickup intake T1 --claimed' "$FAKE/state/claude-calls" | tr -d ' ')"
check "the session is headless" "1" "$(grep -c 'HEADLESS=1' "$FAKE/state/claude-calls" | tr -d ' ')"
check "the session runs in the repository" "1" "$(grep -c 'PWD=repo' "$FAKE/state/claude-calls" | tr -d ' ')"
check "the task is claimed" "1" "$(grep -c '"status": *"in progress"' "$FAKE/state/bodies" | tr -d ' ')"
check "the claim names the host" "1" "$(grep -c "Picked up by KARIMO" "$FAKE/state/bodies" | tr -d ' ')"
check "the lock is released afterwards" "0" "$(ls "$REPO/.karimo/locks" 2> /dev/null | wc -l | tr -d ' ')"
check "stream-json runs with --verbose" "1" "$(grep -c -- '--verbose' "$FAKE/state/claude-calls" | tr -d ' ')"
LOG=$(ls "$WORK"/logs/testrepo/*.jsonl 2> /dev/null | head -1)
check "the session output is logged" "1" "$([ -s "$LOG" ] && echo 1 || echo 0)"
check "ClickUp tokens are masked in the log" "0" "$(grep -c 'pk_abcdefghij' "$LOG" | tr -d ' ')"
check "Anthropic keys are masked in the log" "0" "$(grep -c 'sk-ant-abcdefgh' "$LOG" | tr -d ' ')"
check "masking leaves a marker" "1" "$(grep -c 'pk_\*\*\*' "$LOG" | tr -d ' ')"
check "a clean session does not block the task" "0" "$(grep -c '"status": *"blocked"' "$FAKE/state/bodies" | tr -d ' ')"

# --- A task in an existing PRD resumes that PRD --------------------------------------------
reset; pickup K-waiting-1a
run_cycle
check "an answered task resumes the run" "1" "$(grep -c '/karimo:run --prd waiting --resume' "$FAKE/state/claude-calls" | tr -d ' ')"
reset; pickup P-demo
run_cycle
check "the control task resumes its PRD" "1" "$(grep -c '/karimo:run --prd demo --resume' "$FAKE/state/claude-calls" | tr -d ' ')"

# --- A finished PRD is not rerun --------------------------------------------------------------
reset; pickup K-finished-1a
run_cycle
check "a complete PRD starts no session" "0" "$(calls)"
check "a complete PRD task is blocked" "1" "$(grep -c '"status": *"blocked"' "$FAKE/state/bodies" | tr -d ' ')"
check "the block explains why" "1" "$(grep -c 'already complete' "$FAKE/state/bodies" | tr -d ' ')"

# --- Failures become Blocked with a log reference -----------------------------------------------
reset; pickup T2; echo 3 > "$FAKE/state/claude-exit"
run_cycle
check "a failed session blocks the task" "1" "$(grep -c '"status": *"blocked"' "$FAKE/state/bodies" | tr -d ' ')"
check "the failure comment has the exit code" "1" "$(grep -c 'exit 3' "$FAKE/state/bodies" | tr -d ' ')"
check "the failure comment points at the log" "1" "$(grep -c 'Log on' "$FAKE/state/bodies" | tr -d ' ')"
check "a failed session still releases its lock" "0" "$(ls "$REPO/.karimo/locks" 2> /dev/null | wc -l | tr -d ' ')"
check "a failed session removes its pid file" "0" "$(ls "$WORK/state/sessions" 2> /dev/null | wc -l | tr -d ' ')"

# --- Never two sessions on one PRD ------------------------------------------------------------------
reset; pickup T3
mkdir -p "$REPO/.karimo/locks"
sleep 60 & HOLDER=$!
printf '{"host":"%s","pid":%s,"session":"terminal","mode":"companion","started_at":"%s"}\n' "$(hostname)" "$HOLDER" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$REPO/.karimo/locks/intake-T3.lock"
run_cycle
check "a locked task starts no session" "0" "$(calls)"
check "a locked task is not claimed" "0" "$(log_count 'PUT')"
kill "$HOLDER" 2> /dev/null

reset; pickup K-demo-1a K-demo-2a
run_cycle
check "two tasks of one PRD share one session" "1" "$(calls)"

# --- Limits and races -------------------------------------------------------------------------------
reset; pickup T4 T5
sed -i 's/max_concurrent_sessions: 2/max_concurrent_sessions: 1/' "$WORK/worker.yaml"
mkdir -p "$WORK/state/sessions"
sleep 60 & BUSY=$!
echo "$BUSY" > "$WORK/state/sessions/other-busy.pid"
run_cycle
check "the session limit holds tasks back" "0" "$(calls)"
kill "$BUSY" 2> /dev/null
reset; pickup T4 T5
run_cycle
check "a limit of one starts one session per cycle" "1" "$(calls)"
sed -i 's/max_concurrent_sessions: 1/max_concurrent_sessions: 2/' "$WORK/worker.yaml"

reset; pickup T6
echo '{"status":{"status":"in progress","type":"custom"}}' > "$FAKE/state/task-T6"
run_cycle
check "a task someone else claimed is left alone" "0" "$(calls)"
check "a lost claim does not block the task" "0" "$(grep -c '"status": *"blocked"' "$FAKE/state/bodies" | tr -d ' ')"

reset; pickup T7
echo dirty >> "$REPO/.karimo/config.yaml"
run_cycle
check "a dirty working tree starts no session" "0" "$(calls)"
check "a dirty working tree blocks the task with a reason" "1" "$(grep -c 'uncommitted changes' "$FAKE/state/bodies" | tr -d ' ')"
git -C "$REPO" checkout -q -- .karimo/config.yaml

reset; pickup T8
FAKE_FAIL=503; export FAKE_FAIL
run_cycle
check "a ClickUp outage ends the cycle quietly" "0" "$?"
check "a ClickUp outage starts nothing" "0" "$(calls)"

# --- Repos can be turned off ------------------------------------------------------------------------
reset; pickup T9
sed -i 's/enabled: true/enabled: false/' "$WORK/worker.yaml"
run_cycle
check "a disabled repo is not polled" "0" "$(log_count 'GET')"
sed -i 's/enabled: false/enabled: true/' "$WORK/worker.yaml"

# --- Check ------------------------------------------------------------------------------------------
OUT=$(CLAUDE_CODE_OAUTH_TOKEN="" ANTHROPIC_API_KEY="" bash "$WORKER" check 2>&1)
check "check flags missing Claude credentials" "1" "$(echo "$OUT" | grep -c 'FAIL ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN')"
check "check finds the claude binary" "1" "$(echo "$OUT" | grep -c 'OK   claude')"
check "check never prints a secret" "0" "$(echo "$OUT" | grep -c 'pk_test')"

echo ""
echo "=== Test Summary ==="
echo -e "Passed: ${GREEN}$PASS_COUNT${NC}"
echo -e "Failed: ${RED}$FAIL_COUNT${NC}"
[ "$FAIL_COUNT" -eq 0 ]
