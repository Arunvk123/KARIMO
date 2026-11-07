#!/bin/bash

# Unit tests for the ClickUp CLI (.claude/plugins/karimo/bin/karimo-clickup).
# A fake curl stands in for ClickUp, so these run offline and create nothing.

TEST_NAME="ClickUp CLI"
PASS_COUNT=0
FAIL_COUNT=0

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

pass_test() {
    echo -e "${GREEN}✓${NC} $1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail_test() {
    echo -e "${RED}✗${NC} $1"
    echo "  $2"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

check() {
    local name="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        pass_test "$name"
    else
        fail_test "$name" "expected [$expected], got [$actual]"
    fi
}

echo "=== Unit Test: $TEST_NAME ==="
echo ""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CLI="$REPO_ROOT/.claude/plugins/karimo/bin/karimo-clickup"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PROJECT="$WORK/project"
FAKE="$WORK/fake"
mkdir -p "$PROJECT/.karimo/prds/demo" "$FAKE/bin" "$FAKE/state"

# Fake curl: logs "METHOD PATH" and the body, answers from a small route table.
# FAKE_FAIL=503 fails every request; FAKE_FAIL_MATCH limits that to matching paths.
cat > "$FAKE/bin/curl" <<'EOF'
#!/bin/bash
method=GET; out=""; headers=""; body=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift 2 ;;
        -o) out="$2"; shift 2 ;;
        -D) headers="$2"; shift 2 ;;
        -K) grep -q 'Authorization: pk_test' "$2" || { echo "bad token" >&2; exit 7; }; shift 2 ;;
        --data-binary) body="${2#@}"; shift 2 ;;
        -w) shift 2 ;;
        -s) shift ;;
        *) url="$1"; shift ;;
    esac
done
path="${url#http://fake}"
: > "$headers"
echo "$method $path" >> "$FAKE_STATE/log"
if [ -n "$FAKE_FAIL" ] && [[ "$path" == *"$FAKE_FAIL_MATCH"* ]]; then
    echo '{"err":"fake failure"}' > "$out"
    printf '%s' "$FAKE_FAIL"
    exit 0
fi
if [ -n "${FAKE_REJECT_PUT:-}" ] && [ "$method" = "PUT" ]; then
    echo '{"err":"Status does not exist"}' > "$out"
    printf 400
    exit 0
fi
[ -n "$body" ] && { echo "--- $method $path"; cat "$body"; echo; } >> "$FAKE_STATE/bodies"
next_id() {
    local n
    n=$(cat "$FAKE_STATE/seq" 2>/dev/null || echo 100)
    n=$((n + 1)); echo "$n" > "$FAKE_STATE/seq"; echo "$n"
}
case "$method $path" in
    "GET /user") r='{"user":{"id":77,"username":"karimo","email":"k@example.com"}}' ;;
    "GET /space/S1/folder"*) r='{"folders":[]}' ;;
    "POST /space/S1/folder") r="{\"id\":\"F$(next_id)\"}" ;;
    "GET /folder/"*"/list"*) r='{"lists":[]}' ;;
    "POST /folder/"*"/list") r="{\"id\":\"L$(next_id)\"}" ;;
    "GET /list/"*"/task"*) r=$(cat "$FAKE_STATE/list_tasks" 2>/dev/null || echo '{"tasks":[]}') ;;
    "POST /list/"*"/task") r="{\"id\":\"T$(next_id)\",\"custom_id\":null,\"creator\":{\"id\":77}}" ;;
    "GET /task/"*) r=$(cat "$FAKE_STATE/task" 2>/dev/null || echo '{"status":{"status":"to do","type":"open"}}') ;;
    "GET /space/S1") r=$(cat "$FAKE_STATE/space") ;;
    *) r='{}' ;;
esac
printf '%s' "$r" > "$out"
printf 200
EOF
chmod +x "$FAKE/bin/curl"

cat > "$PROJECT/.karimo/config.yaml" <<'EOF'
project:
  name: "demo"
integrations:
  clickup:
    enabled: true
    workspace_id: "W1"
    space_id: "S1"           # linked space
    karimo_user_id: "77"
    mentions:
      fallback_user_id: "55"
    statuses:
      todo: "to do"
      awaiting_response: "Awaiting Response"
    sync:
      progress_comments: milestones
EOF

cat > "$PROJECT/.karimo/prds/demo/tasks.yaml" <<'EOF'
metadata:
  prd_slug: "demo"
  task_count: 2

tasks:
  - id: "1a"
    title: "Create \"profile\" page"
    description: |
      First line with café and a C:\temp path.

      Third line.
    depends_on: []
    complexity: 4
    wave: 1
    priority: "must"
    success_criteria:
      - "Renders: name and avatar"
      - "Has tests"
    files_affected:
      - "src/profile.ts"
    agent_context: |
      Internal note.
  - id: "2a"
    title: "Add settings"
    description: "One line"
    depends_on: ["1a"]
    complexity: 2
    wave: 2
    success_criteria:
      - "Works"
EOF

export KARIMO_PROJECT_DIR="$PROJECT"
export CLICKUP_API_TOKEN="pk_test"
export CLICKUP_API_BASE="http://fake"
export PATH="$FAKE/bin:$PATH"
export FAKE_STATE="$FAKE/state"
export KARIMO_CLICKUP_RETRY_WAIT=0
export FAKE_FAIL="" FAKE_FAIL_MATCH=""

reset_log() {
    : > "$FAKE/state/log"
    : > "$FAKE/state/bodies"
}

log_count() {
    grep -c "$1" "$FAKE/state/log" | tr -d ' '
}

LINK="$PROJECT/.karimo/prds/demo/clickup.json"
OUTBOX="$PROJECT/.karimo/prds/demo/clickup-outbox.jsonl"

# --- Config and parsing --------------------------------------------------------

cfg_probe() {
    bash -c "source '$REPO_ROOT/.claude/plugins/karimo/lib/clickup/config.sh'; $1"
}

check "cfg reads nested value and strips comment" "S1" "$(cfg_probe 'cfg space_id')"
check "cfg reads deep value" "Awaiting Response" "$(cfg_probe 'status_name awaiting_response')"
check "cfg falls back to default status name" "in draft" "$(cfg_probe 'status_name draft')"
check "cfg does not read other sections" "fallback" "$(cfg_probe 'cfg name fallback')"
check "needs-revision maps to review" "in_review" "$(cfg_probe 'state_key needs-revision')"
check "awaiting-human maps to review" "in_review" "$(cfg_probe 'state_key awaiting-human')"
check "paused is left alone" "unmapped" "$(cfg_probe 'state_key paused || echo unmapped')"

PARSED=$(cfg_probe "tasks_jsonl '$PROJECT/.karimo/prds/demo/tasks.yaml'")
check "parser finds both tasks" "2" "$(echo "$PARSED" | wc -l | tr -d ' ')"
check "parser output is valid JSON" "1a,2a" "$(echo "$PARSED" | jq -sr 'map(.id) | join(",")' | tr -d '\r')"
check "parser keeps quotes in titles" 'Create "profile" page' "$(echo "$PARSED" | head -1 | jq -r .title | tr -d '\r')"
check "parser keeps block text and blank lines" "3" "$(echo "$PARSED" | head -1 | jq -r '.description | rtrimstr("\n") | split("\n") | map(select(. != "")) | length + 1' | tr -d '\r')"
check "parser keeps backslashes" "true" "$(echo "$PARSED" | head -1 | jq -r '.description | contains("C:\\temp")' | tr -d '\r')"
check "parser reads list with colon" "Renders: name and avatar" "$(echo "$PARSED" | head -1 | jq -r '.success_criteria[0]' | tr -d '\r')"
check "parser reads inline list" "1a" "$(echo "$PARSED" | tail -1 | jq -r '.depends_on[0]' | tr -d '\r')"

# --- PRD and tasks -------------------------------------------------------------

reset_log
"$CLI" prd init demo --title "Demo feature" > /dev/null
check "prd init writes mapping" "S1" "$(jq -r .space_id "$LINK" | tr -d '\r')"
check "prd init records owner from config" "55" "$(jq -r .owner_user_id "$LINK" | tr -d '\r')"
check "prd init names the folder with the slug" "1" "$(grep -c 'Demo feature (demo)' "$FAKE/state/bodies" | tr -d ' ')"

reset_log
"$CLI" prd init demo > /dev/null
check "prd init is safe to repeat" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"

reset_log
"$CLI" tasks sync demo
check "tasks sync creates each task" "2" "$(log_count 'POST /list/.*/task')"
check "tasks sync adds the dependency" "1" "$(log_count 'POST /task/.*/dependency')"
check "tasks sync maps ids" "1a,2a" "$(jq -r '.tasks | keys | join(",")' "$LINK" | tr -d '\r')"
check "task name has id prefix" "1" "$(grep -c '\[1a\] Create' "$FAKE/state/bodies" | tr -d ' ')"
check "task is assigned to the KARIMO member" "2" "$(grep -c '"assignees":\[77\]\|"assignees": \[' "$FAKE/state/bodies" | tr -d ' ')"
check "task has wave tag" "1" "$(grep -c 'wave:2' "$FAKE/state/bodies" | tr -d ' ')"
check "agent_context stays private" "0" "$(grep -c 'Internal note' "$FAKE/state/bodies" | tr -d ' ')"
check "non-ASCII text survives" "1" "$(grep -c 'café' "$FAKE/state/bodies" | tr -d ' ')"

reset_log
"$CLI" tasks sync demo
check "second sync creates nothing" "0" "$(log_count 'POST /list/.*/task')"
check "second sync updates in place" "2" "$(log_count 'PUT /task/')"
check "second sync adds no dependency" "0" "$(log_count 'dependency')"

# An interrupted run: the task exists in ClickUp but the mapping was lost
cp "$LINK" "$WORK/link.bak"
jq 'del(.tasks["2a"])' "$WORK/link.bak" | tr -d '\r' > "$LINK"
echo '{"tasks":[{"id":"T900","name":"[2a] Add settings","custom_id":null}]}' > "$FAKE/state/list_tasks"
reset_log
"$CLI" tasks sync demo
check "sync recovers mapping instead of duplicating" "T900" "$(jq -r '.tasks["2a"].clickup_task_id' "$LINK" | tr -d '\r')"
check "recovery creates no duplicate" "0" "$(log_count 'POST /list/.*/task')"
rm "$FAKE/state/list_tasks"

# --- Status --------------------------------------------------------------------

reset_log
"$CLI" status demo 1a running
check "status maps KARIMO state to ClickUp" "1" "$(grep -c '"in_progress"\|"status": *"in progress"\|"status":"in progress"' "$FAKE/state/bodies" | tr -d ' ')"

echo '{"status":{"status":"in progress","type":"custom"}}' > "$FAKE/state/task"
reset_log
"$CLI" status demo 1a running
check "status skips the write when already correct" "0" "$(log_count 'PUT /task/')"

echo '{"status":{"status":"complete","type":"done"}}' > "$FAKE/state/task"
reset_log
"$CLI" status demo 1a running
check "early Complete is restored" "1" "$(log_count 'PUT /task/')"
check "restore explains itself" "1" "$(grep -c 'Status restored' "$FAKE/state/bodies" | tr -d ' ')"
rm "$FAKE/state/task"

reset_log
"$CLI" status demo 1a no-such-state 2> /dev/null
check "unknown state makes no call" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"

# --- Comments and PRs ----------------------------------------------------------

printf 'Progress note ✓\n' > "$WORK/note.md"
reset_log
"$CLI" comment demo 1a --file "$WORK/note.md" --level progress
check "progress comment is filtered at milestones" "0" "$(log_count 'comment')"
"$CLI" comment demo 1a --file "$WORK/note.md"
check "milestone comment is posted" "1" "$(log_count 'comment')"

reset_log
"$CLI" pr demo 1a "https://github.com/acme/web/pull/9"
check "pr records the url" "https://github.com/acme/web/pull/9" "$(jq -r '.tasks["1a"].pr_url' "$LINK" | tr -d '\r')"
check "pr comments the link" "1" "$(grep -c 'pull/9' "$FAKE/state/bodies" | tr -d ' ')"
"$CLI" pr demo 1a "https://github.com/acme/web/pull/9"
check "repeating pr does not comment twice" "1" "$(grep -c 'pull/9' "$FAKE/state/bodies" | tr -d ' ')"

ID=$(jq -r '.tasks["1a"].clickup_task_id' "$LINK" | tr -d '\r')
check "pr-ref uses CU id" "[CU-$ID]" "$("$CLI" pr-ref demo 1a)"
cp "$LINK" "$WORK/link.bak"
jq '.tasks["1a"].custom_id = "WEB-12"' "$WORK/link.bak" | tr -d '\r' > "$LINK"
check "pr-ref prefers custom id" "[WEB-12]" "$("$CLI" pr-ref demo 1a)"

# --- Failure handling ----------------------------------------------------------

export FAKE_FAIL=503 FAKE_FAIL_MATCH=/task/
reset_log
"$CLI" comment demo 1a --file "$WORK/note.md" 2> /dev/null
check "ClickUp outage does not fail KARIMO" "0" "$?"
"$CLI" status demo 1a done 2> /dev/null
check "outage queues calls in order" "post_comment,set_status" "$(jq -rs 'map(.argv[0]) | join(",")' "$OUTBOX" | tr -d '\r')"
check "queue keeps comment text" "true" "$(jq -rs '.[0].text | contains("Progress note")' "$OUTBOX" | tr -d '\r')"

reset_log
"$CLI" outbox flush demo 2> /dev/null
check "flush stops while ClickUp is down" "2" "$(wc -l < "$OUTBOX" | tr -d ' ')"
check "each replay counts as an attempt" "3" "$(jq -rs '.[0].attempts' "$OUTBOX" | tr -d '\r')"

export FAKE_FAIL="" FAKE_FAIL_MATCH=""
reset_log
"$CLI" status demo 1a running
check "next call replays the queue first" "1" "$(grep -c 'Progress note ✓' "$FAKE/state/bodies" | tr -d ' ')"
check "outbox is empty after replay" "no" "$([ -f "$OUTBOX" ] && echo yes || echo no)"

export FAKE_FAIL=404 FAKE_FAIL_MATCH=/task/
"$CLI" status demo 1a running 2> /dev/null
check "rejected call is queued once" "1" "$(wc -l < "$OUTBOX" | tr -d ' ')"
"$CLI" outbox flush demo 2> /dev/null
check "rejected call is dropped on replay" "no" "$([ -f "$OUTBOX" ] && echo yes || echo no)"
export FAKE_FAIL="" FAKE_FAIL_MATCH=""

# A Space without the In Review status must still get the PR link
echo '{"status":{"status":"in progress","type":"custom"}}' > "$FAKE/state/task"
export FAKE_REJECT_PUT=1
reset_log
"$CLI" pr demo 2a "https://github.com/acme/web/pull/10" 2> /dev/null
check "PR link is posted when the status is rejected" "1" "$(grep -c 'pull/10' "$FAKE/state/bodies" | tr -d ' ')"
check "only the status is queued" "set_status" "$(jq -rs 'map(.argv[0]) | join(",")' "$OUTBOX" | tr -d '\r')"
unset FAKE_REJECT_PUT
rm "$OUTBOX" "$FAKE/state/task"

# --- Numbered PRD folders --------------------------------------------------------

# /karimo:plan renames the folder, which must not lose the link
mv "$PROJECT/.karimo/prds/demo" "$PROJECT/.karimo/prds/003_demo"
printf '# PRD: Demo feature\n\nBody text.\n' > "$PROJECT/.karimo/prds/003_demo/PRD_demo.md"
LINK="$PROJECT/.karimo/prds/003_demo/clickup.json"
reset_log
"$CLI" status demo 1a done
check "status finds a numbered PRD folder" "1" "$(log_count 'PUT /task/')"
reset_log
"$CLI" prd sync demo
check "prd sync reads PRD_slug.md" "1" "$(grep -c 'Body text' "$FAKE/state/bodies" | tr -d ' ')"
mv "$PROJECT/.karimo/prds/003_demo" "$PROJECT/.karimo/prds/demo"
rm "$PROJECT/.karimo/prds/demo/PRD_demo.md"
LINK="$PROJECT/.karimo/prds/demo/clickup.json"

# --- Opt-out -------------------------------------------------------------------

echo '{"clickup":{"enabled":false}}' > "$PROJECT/.karimo/prds/demo/.execution_config.json"
reset_log
"$CLI" status demo 1a running
check "per-PRD opt-out makes no calls" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"
rm "$PROJECT/.karimo/prds/demo/.execution_config.json"

sed -i 's/enabled: true/enabled: false/' "$PROJECT/.karimo/config.yaml"
reset_log
"$CLI" status demo 1a running
"$CLI" tasks sync demo
check "enabled: false makes no calls" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"
sed -i 's/enabled: false/enabled: true/' "$PROJECT/.karimo/config.yaml"

# --- Check ---------------------------------------------------------------------

echo '{"id":"S1","name":"Demo","statuses":[{"status":"to do"},{"status":"in progress"},{"status":"complete"}]}' > "$FAKE/state/space"
OUT=$("$CLI" check)
check "check fails when statuses are missing" "1" "$?"
check "check names missing statuses" "1" "$(echo "$OUT" | grep -c 'missing in draft, awaiting response, in review, blocked' | tr -d ' ')"

echo '{"id":"S1","name":"Demo","statuses":[{"status":"In Draft"},{"status":"to do"},{"status":"in progress"},{"status":"awaiting response"},{"status":"in review"},{"status":"blocked"},{"status":"complete"}]}' > "$FAKE/state/space"
"$CLI" check > /dev/null
check "check passes with all statuses" "0" "$?"

OUT=$(CLICKUP_API_TOKEN="" KARIMO_CLICKUP_ENV_FILE=/nonexistent "$CLI" check)
check "check reports a missing token" "1" "$(echo "$OUT" | grep -c 'FAIL token' | tr -d ' ')"

# Summary
echo ""
echo "=== Test Summary ==="
echo -e "Passed: ${GREEN}$PASS_COUNT${NC}"
echo -e "Failed: ${RED}$FAIL_COUNT${NC}"

[ "$FAIL_COUNT" -eq 0 ]
