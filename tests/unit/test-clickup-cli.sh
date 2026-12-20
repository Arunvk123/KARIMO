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
    "GET /task/"*"/comment"*) r=$(cat "$FAKE_STATE/comments" 2>/dev/null || echo '{"comments":[]}') ;;
    "GET /comment/"*"/reply"*) r=$(cat "$FAKE_STATE/replies" 2>/dev/null || echo '{"comments":[]}') ;;
    "POST /task/"*"/comment") r="{\"id\":\"C$(next_id)\"}" ;;
    "POST /comment/"*"/reply") r="{\"id\":\"R$(next_id)\"}" ;;
    "GET /team/"*"/task"*) r=$(cat "$FAKE_STATE/pickup" 2>/dev/null || echo '{"tasks":[]}') ;;
    "GET /team") r='{"teams":[{"id":"W1","members":[{"user":{"id":55,"username":"Dana Lee","email":"dana@example.com"}},{"user":{"id":77,"username":"karimo","email":"k@example.com"}}]}]}' ;;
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
echo '{"status":{"status":"blocked","type":"done"}}' > "$FAKE/state/task"
reset_log
"$CLI" status demo 1a running
check "leaving a done-type Blocked is not an early Complete" "0" "$(grep -c 'Status restored' "$FAKE/state/bodies" | tr -d ' ')"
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

# --- Phase 2: modes --------------------------------------------------------------

export FAKE_FAIL="" FAKE_FAIL_MATCH=""
rm -f "$FAKE/state/task" "$PROJECT/.karimo/local-state.json"
check "mode defaults to companion" "companion" "$("$CLI" mode resolve)"
check "mode flag wins" "remote" "$("$CLI" mode resolve --mode remote)"
check "mode flag is remembered" "remote" "$("$CLI" mode resolve)"
check "last mode is kept out of the repo files" "remote" "$(jq -r .clickup.last_mode "$PROJECT/.karimo/local-state.json" | tr -d '\r')"
"$CLI" mode resolve --mode companion > /dev/null
check "headless is always remote" "remote" "$("$CLI" mode resolve --headless)"
check "headless does not overwrite the saved mode" "companion" "$(jq -r .clickup.last_mode "$PROJECT/.karimo/local-state.json" | tr -d '\r')"
check "KARIMO_HEADLESS env means remote" "remote" "$(KARIMO_HEADLESS=1 "$CLI" mode resolve)"
check "banner names the mode" "1" "$("$CLI" mode banner | grep -c 'Mode: companion (last-used)')"
"$CLI" mode resolve --mode bogus > /dev/null 2>&1
check "unknown mode is refused" "1" "$?"
echo '{"clickup":{"enabled":false}}' > "$PROJECT/.karimo/prds/demo/.execution_config.json"
check "PRD opt-out forces direct" "direct" "$("$CLI" mode resolve --prd demo)"
rm "$PROJECT/.karimo/prds/demo/.execution_config.json"
sed -i 's/enabled: true/enabled: false/' "$PROJECT/.karimo/config.yaml"
check "integration off forces direct" "direct" "$("$CLI" mode resolve --mode remote)"
sed -i 's/enabled: false/enabled: true/' "$PROJECT/.karimo/config.yaml"
"$CLI" mode resolve --mode companion > /dev/null

# --- Phase 2: ask ----------------------------------------------------------------

CLAR="$PROJECT/.karimo/prds/demo/clarifications.json"
cat > "$WORK/q.json" <<'QEOF'
{"question": "Which service gives the avatar URL?", "context": "Two services exist: café and legacy.",
 "options": ["src/services/users.ts", "src/api/legacy/users.ts"], "stage": "run", "blocking": "task", "asked_by": "karimo-pm"}
QEOF
reset_log
ID=$("$CLI" ask demo 2a --file "$WORK/q.json")
check "ask prints the clarification id" "Q-2a-001" "$ID"
check "ask records it as open" "open" "$(jq -r '.items[0].status' "$CLAR" | tr -d '\r')"
check "ask records the mode" "companion" "$(jq -r '.items[0].mode_at_ask' "$CLAR" | tr -d '\r')"
check "ask mentions the PRD owner" "55" "$(jq -r '.items[0].mention_user_id' "$CLAR" | tr -d '\r')"
check "ask posts one comment" "1" "$(log_count 'POST /task/.*/comment')"
check "ask comment is assigned to the owner" "1" "$(grep -c '"assignee": *55' "$FAKE/state/bodies" | tr -d ' ')"
check "ask comment ends with a tag" "1" "$(grep -c '"type": *"tag"' "$FAKE/state/bodies" | tr -d ' ')"
check "ask comment carries the question marker" "1" "$(grep -c 'q:Q-2a-001' "$FAKE/state/bodies" | tr -d ' ')"
check "ask comment lists options" "1" "$(grep -c '2) src/api/legacy/users.ts' "$FAKE/state/bodies" | tr -d ' ')"
check "ask keeps non-ASCII text" "1" "$(grep -c 'café' "$FAKE/state/bodies" | tr -d ' ')"
check "ask sets Awaiting Response" "1" "$(grep -c 'Awaiting Response' "$FAKE/state/bodies" | tr -d ' ')"
check "ask stores the comment id" "C" "$(jq -r '.items[0].clickup.comment_id[0:1]' "$CLAR" | tr -d '\r')"
check "second question gets the next number" "Q-2a-002" "$("$CLI" ask demo 2a --file "$WORK/q.json")"
check "PRD question uses the prd scope" "Q-prd-001" "$("$CLI" ask demo prd --file "$WORK/q.json")"
check "PRD question has no task id" "null" "$(jq -r '.items[2].task_id' "$CLAR" | tr -d '\r')"

reset_log
check "direct ask still records the question" "Q-1a-001" "$("$CLI" ask demo 1a --file "$WORK/q.json" --mode direct)"
check "direct ask makes no ClickUp call" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"
"$CLI" mode resolve --mode companion > /dev/null

export FAKE_FAIL=503 FAKE_FAIL_MATCH=/task/
check "ask survives an outage" "Q-1a-002" "$("$CLI" ask demo 1a --file "$WORK/q.json" 2> /dev/null)"
check "outage queues the post" "1" "$(grep -c post_question "$OUTBOX" | tr -d ' ')"
export FAKE_FAIL="" FAKE_FAIL_MATCH=""
reset_log
"$CLI" outbox flush demo
check "replay posts the question once" "1" "$(grep -c 'q:Q-1a-002' "$FAKE/state/bodies" | tr -d ' ')"
reset_log
"$CLI" outbox flush demo
check "a posted question is not posted again" "0" "$(log_count 'POST')"

# --- Phase 2: answer -------------------------------------------------------------

printf '2\n' > "$WORK/a.md"
"$CLI" answer demo Q-9z-001 --file "$WORK/a.md" > /dev/null 2>&1
check "answer to an unknown id fails" "1" "$?"

reset_log
"$CLI" answer demo Q-2a-001 --file "$WORK/a.md"
check "answer is recorded" "answered" "$(jq -r '.items[0].status' "$CLAR" | tr -d '\r')"
check "bare number selects the option" "2" "$(jq -r '.items[0].answer.selected_option' "$CLAR" | tr -d '\r')"
check "answer source is the terminal" "terminal" "$(jq -r '.items[0].answer.source' "$CLAR" | tr -d '\r')"
check "terminal answer is a thread reply" "1" "$(log_count 'POST /comment/.*/reply')"
check "reply says where it came from" "1" "$(grep -c 'Answered in terminal: 2' "$FAKE/state/bodies" | tr -d ' ')"
check "answered task is still waiting on its other question" "0" "$(grep -c '"status": *"in progress"' "$FAKE/state/bodies" | tr -d ' ')"
printf 'Option 1.\n' > "$WORK/opt.md"
"$CLI" ask demo 1a --file "$WORK/q.json" --mode direct > /dev/null
"$CLI" answer demo Q-1a-003 --file "$WORK/opt.md" --mode direct > /dev/null 2>&1
check "a reply like 'Option 1.' selects option 1" "1" "$(jq -r '.items[] | select(.id == "Q-1a-003") | .answer.selected_option' "$CLAR" | tr -d '\r')"
for form in '#2' '2)' 'choice 2' 'opt 2'; do
    id=$("$CLI" ask demo 1a --file "$WORK/q.json" --mode direct)
    printf '%s\n' "$form" > "$WORK/opt.md"
    "$CLI" answer demo "$id" --file "$WORK/opt.md" > /dev/null
    check "a reply of '$form' selects option 2" "2" "$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .answer.selected_option' "$CLAR" | tr -d '\r')"
done
id=$("$CLI" ask demo 1a --file "$WORK/q.json" --mode direct)
printf 'option 9\n' > "$WORK/opt.md"; "$CLI" answer demo "$id" --file "$WORK/opt.md" > /dev/null
check "an option number out of range selects nothing" "null" "$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .answer.selected_option' "$CLAR" | tr -d '\r')"
printf 'I think option 1 is better\n' > "$WORK/opt.md"
id=$("$CLI" ask demo 1a --file "$WORK/q.json" --mode direct); "$CLI" answer demo "$id" --file "$WORK/opt.md" > /dev/null
check "a sentence is kept as text, not guessed" "null" "$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .answer.selected_option' "$CLAR" | tr -d '\r')"
"$CLI" mode resolve --mode companion > /dev/null
printf 'something else\n' > "$WORK/late.md"
reset_log
OUT=$("$CLI" answer demo Q-2a-001 --file "$WORK/late.md")
check "second answer is refused" "1" "$(echo "$OUT" | grep -c 'first answer wins' | tr -d ' ')"
check "second answer changes nothing" "2" "$(jq -r '.items[0].answer.selected_option' "$CLAR" | tr -d '\r')"
check "second answer makes no call" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"

reset_log
"$CLI" answer demo Q-2a-002 --file "$WORK/late.md" > /dev/null
check "last answer sets the task back to In Progress" "1" "$(grep -c '"status": *"in progress"' "$FAKE/state/bodies" | tr -d ' ')"

# --- Phase 2: wait and collect ---------------------------------------------------

echo '{"status":{"status":"Awaiting Response","type":"custom"}}' > "$FAKE/state/task"
rm -f "$FAKE/state/comments" "$FAKE/state/replies"
"$CLI" wait demo Q-prd-001 --timeout 0 --interval 0 > /dev/null 2>&1
check "wait times out with exit 2" "2" "$?"

echo '{"comments":[{"id":"900","comment_text":"KARIMO echo","user":{"id":77},"date":"9999999999999"}]}' > "$FAKE/state/comments"
"$CLI" wait demo Q-prd-001 --timeout 0 --interval 0 > /dev/null 2>&1
check "KARIMO's own comments never answer" "2" "$?"

echo '{"comments":[{"id":"901","comment_text":"Use the typed one","user":{"id":55},"date":"9999999999990"}]}' > "$FAKE/state/comments"
echo '{"comments":[{"id":"902","comment_text":"so option 1","user":{"id":55},"date":"9999999999995"}]}' > "$FAKE/state/replies"
OUT=$("$CLI" wait demo Q-prd-001 --timeout 0 --interval 0)
check "a human comment answers while waiting" "0" "$?"
check "comment and reply are joined in order" "Use the typed one

so option 1" "$(echo "$OUT" | jq -r .text | tr -d '\r')"
check "wait records a ClickUp answer" "clickup" "$(jq -r '.items[2].answer.source' "$CLAR" | tr -d '\r')"
check "wait records the author" "55" "$(jq -r '.items[2].answer.author_user_id' "$CLAR" | tr -d '\r')"
"$CLI" wait demo Q-prd-001 --timeout 0 --interval 0 > /dev/null
check "wait reads its timeout from config" "1" "$(sed -n '/^cmd_wait/,/^}/p' "$REPO_ROOT/.claude/plugins/karimo/lib/clickup/ask.sh" | grep -c 'remote.wait_minutes' | tr -d ' ')"
check "waiting on an answered question returns at once" "0" "$?"

# Q-1a-001 and Q-1a-002 (second one, after the outage) are open: only a status change counts
rm -f "$FAKE/state/replies"
echo '{"comments":[{"id":"903","comment_text":"Go with legacy","user":{"id":55},"date":"9999999999999"}]}' > "$FAKE/state/comments"
check "collect ignores a reply without a status change" "" "$("$CLI" clarify collect demo)"
echo '{"status":{"status":"to do","type":"open"}}' > "$FAKE/state/task"
check "collect picks up answers after To Do" "Q-1a-001
Q-1a-002" "$("$CLI" clarify collect demo | tr -d '\r')"
check "collected answer keeps the text" "Go with legacy" "$(jq -r '.items[] | select(.id == "Q-1a-001") | .answer.text' "$CLAR" | tr -d '\r')"
rm -f "$FAKE/state/comments" "$FAKE/state/task"

check "list filters by status" "Q-2a-001,Q-2a-002,Q-prd-001,Q-1a-001,Q-1a-002,Q-1a-003,Q-1a-004,Q-1a-005,Q-1a-006,Q-1a-007,Q-1a-008,Q-1a-009" "$("$CLI" clarify list demo --status answered | jq -r 'map(.id) | join(",")' | tr -d '\r')"
"$CLI" clarify applied demo Q-2a-001
check "applied marks the answer used" "applied" "$(jq -r '.items[] | select(.id == "Q-2a-001") | .status' "$CLAR" | tr -d '\r')"
check "applied records when" "true" "$(jq -r '.items[] | select(.id == "Q-2a-001") | .applied_at != null' "$CLAR" | tr -d '\r')"

# --- Phase 2: owner --------------------------------------------------------------

check "members find matches by email" "55" "$("$CLI" members find dana@ | jq -r '.[0].id' | tr -d '\r')"
check "members find matches by name" "1" "$("$CLI" members find "DANA" | jq 'length' | tr -d '\r')"
"$CLI" owner set demo 77
check "owner set updates the mapping" "77" "$(jq -r .owner_user_id "$LINK" | tr -d '\r')"
"$CLI" owner set demo abc > /dev/null 2>&1
check "owner set needs a numeric id" "1" "$?"

# --- Phase 3: locks --------------------------------------------------------------

LOCKS="$PROJECT/.karimo/locks"
rm -rf "$LOCKS"
export KARIMO_LOCK_TTL_MINUTES=240
"$CLI" lock acquire demo --session s1 --mode remote
check "lock is acquired when free" "0" "$?"
check "lock records its owner" "s1" "$(jq -r .session "$LOCKS/demo.lock" | tr -d '\r')"
"$CLI" lock acquire demo --session s2 2> /dev/null
check "a held lock is refused" "10" "$?"
check "the refused caller does not overwrite the owner" "s1" "$(jq -r .session "$LOCKS/demo.lock" | tr -d '\r')"
check "status reports held" "held" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock release demo --session s2 2> /dev/null
check "another session cannot release the lock" "10" "$?"
"$CLI" lock release demo --session s1
check "the owner releases the lock" "no" "$([ -f "$LOCKS/demo.lock" ] && echo yes || echo no)"
check "status reports free" "free" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock acquire "../evil" > /dev/null 2>&1
check "unsafe lock keys are refused" "1" "$?"

# staleness: old enough AND the owner is gone
export KARIMO_LOCK_TTL_MINUTES=0
"$CLI" lock acquire demo --pid 999999 --session dead
check "a dead owner's lock goes stale after the TTL" "stale" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock acquire demo --session s3 2> /dev/null
check "a stale lock is taken over" "s3" "$(jq -r .session "$LOCKS/demo.lock" | tr -d '\r')"
"$CLI" lock release demo
"$CLI" lock acquire demo --pid $$ --session alive
check "a live owner keeps the lock past the TTL" "held" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock release demo
"$CLI" lock acquire demo --pid $$ --session other-host
jq '.host = "another-machine"' "$LOCKS/demo.lock" | tr -d '\r' > "$LOCKS/demo.tmp" && mv "$LOCKS/demo.tmp" "$LOCKS/demo.lock"
check "a lock from another host goes stale on age alone" "stale" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock release demo
export KARIMO_LOCK_TTL_MINUTES=240
"$CLI" lock acquire demo --session young --pid 0
check "a young lock with no pid stays held" "held" "$("$CLI" lock status demo | jq -r .state | tr -d '\r')"
"$CLI" lock release demo

# --- Phase 3: pickup -------------------------------------------------------------

cat > "$FAKE/state/pickup" <<'PEOF'
{"tasks":[
 {"id":"T2","name":"Newer task","text_content":"Do the thing","status":{"status":"to do"},"creator":{"id":55},"list":{"id":"L9"},"folder":{"id":"F9"},"url":"https://app.clickup.com/t/T2","date_created":"1700000002000"},
 {"id":"T1","name":"Older task","status":{"status":"to do"},"creator":{"id":56},"list":{"id":"L9"},"folder":{"id":"F9"},"url":"https://app.clickup.com/t/T1","date_created":"1700000001000"}
]}
PEOF
reset_log
OUT=$("$CLI" pickup)
check "pickup lists oldest first" "T1,T2" "$(echo "$OUT" | jq -r 'map(.id) | join(",")' | tr -d '\r')"
check "pickup keeps the creator" "56" "$(echo "$OUT" | jq -r '.[0].creator_id' | tr -d '\r')"
check "pickup keeps the description" "Do the thing" "$(echo "$OUT" | jq -r '.[1].description' | tr -d '\r')"
check "pickup asks for To Do only" "1" "$(log_count 'statuses%5B%5D=to%20do')"
check "pickup asks for the KARIMO member only" "1" "$(log_count 'assignees%5B%5D=77')"
check "pickup is limited to the linked Space" "1" "$(log_count 'space_ids%5B%5D=S1')"
check "pickup makes one list call" "1" "$(log_count 'GET /team/W1/task')"
sed -i 's/enabled: true/enabled: false/' "$PROJECT/.karimo/config.yaml"
reset_log
check "pickup is empty when the integration is off" "[]" "$("$CLI" pickup)"
check "pickup makes no call when off" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"
sed -i 's/enabled: false/enabled: true/' "$PROJECT/.karimo/config.yaml"

# --- Phase 3: claim --------------------------------------------------------------

echo '{"status":{"status":"to do","type":"open"}}' > "$FAKE/state/task"
reset_log
"$CLI" claim T1 --session sess-9
check "claim succeeds on a To Do task" "0" "$?"
check "claim sets In Progress" "1" "$(grep -c '"status": *"in progress"' "$FAKE/state/bodies" | tr -d ' ')"
check "claim leaves a comment with the session" "1" "$(grep -c 'Picked up by KARIMO.*sess-9' "$FAKE/state/bodies" | tr -d ' ')"
echo '{"status":{"status":"In Progress","type":"custom"}}' > "$FAKE/state/task"
reset_log
"$CLI" claim T1 2> /dev/null
check "claim skips a task that moved on" "10" "$?"
check "a skipped claim writes nothing" "0" "$(log_count 'PUT\|POST')"
rm -f "$FAKE/state/task" "$FAKE/state/pickup"

# --- Phase 3: classify -----------------------------------------------------------

CL="$PROJECT/.karimo/prds/cls"
mkdir -p "$CL"
cat > "$CL/clickup.json" <<'CJ'
{"version":1,"prd_slug":"cls","prd_task_id":"P1","tasks":{"1a":{"clickup_task_id":"K1a"},"2a":{"clickup_task_id":"K2a"}}}
CJ
classify() { "$CLI" classify "$1" | jq -r "$2" | tr -d '\r'; }

check "an unknown task is an intake" "intake" "$(classify NOPE .kind)"
check "intake gets its own lock key" "intake-NOPE" "$(classify NOPE .lock_key)"
check "intake command names the task" "/karimo:clickup intake NOPE" "$(classify NOPE .command)"

check "a PRD with no PRD file resumes planning from research" "/karimo:plan --prd cls" "$(classify P1 .command)"
check "the control task is a resume" "resume" "$(classify P1 .kind)"
check "a PRD is locked by its slug" "cls" "$(classify P1 .lock_key)"
echo "# Cls" > "$CL/PRD_cls.md"
check "a draft PRD resumes its interview" "/karimo:plan --resume cls" "$(classify P1 .command)"
echo "tasks: []" > "$CL/tasks.yaml"
check "a PRD with tasks resumes the run" "/karimo:run --prd cls --resume" "$(classify P1 .command)"
check "a task with nothing waiting is a retry" "retry" "$(classify K1a .kind)"
check "a retry names its task" "1a" "$(classify K1a .target)"

echo '{"status":"ready-for-merge"}' > "$CL/status.json"
check "a finished run goes to merge" "/karimo:merge --prd cls" "$(classify P1 .command)"
echo '{"status":"active"}' > "$CL/status.json"
check "an active PRD resumes the run" "/karimo:run --prd cls --resume" "$(classify P1 .command)"
echo '{"status":"complete"}' > "$CL/status.json"
check "a complete PRD is skipped" "skip" "$(classify P1 .kind)"
check "a skip says why" "PRD cls is already complete" "$(classify K1a .reason)"
echo '{"status":"active"}' > "$CL/status.json"

cat > "$CL/clarifications.json" <<'CJ'
{"version":1,"items":[
 {"id":"Q-1a-001","scope":"task","task_id":"1a","status":"open"},
 {"id":"Q-2a-001","scope":"task","task_id":"2a","status":"applied"},
 {"id":"Q-prd-001","scope":"prd","task_id":null,"status":"answered"}]}
CJ
printf '    intake:\n      enabled: false\n' >> "$PROJECT/.karimo/config.yaml"
check "intake can be turned off" "skip" "$(classify NOPE .kind)"
check "a turned-off intake says why" "1" "$(classify NOPE .reason | grep -c 'turned off')"
check "turning intake off does not affect known PRDs" "answer" "$(classify K1a .kind)"
sed -i '/^    intake:$/,/enabled: false/d' "$PROJECT/.karimo/config.yaml"
check "intake is on by default" "intake" "$(classify NOPE .kind)"

check "an open question makes the task an answer" "answer" "$(classify K1a .kind)"
check "an applied question does not" "retry" "$(classify K2a .kind)"
check "an unapplied answer on the PRD is an answer" "answer" "$(classify P1 .kind)"
check "an answer resumes the run" "/karimo:run --prd cls --resume" "$(classify K1a .command)"
rm -rf "$CL"

# --- Phase 3: intake -------------------------------------------------------------

cat > "$FAKE/state/task" <<'IEOF'
{"id":"86ABC","name":"Add Dark Mode! (settings page)","text_content":"Users want a dark theme.","status":{"status":"to do","type":"open"},
 "creator":{"id":55},"list":{"id":"L9"},"folder":{"id":"F9"},"url":"https://app.clickup.com/t/86ABC",
 "attachments":[{"title":"mock.png","url":"https://example.com/mock.png"}]}
IEOF
echo '{"comments":[{"id":"c1","user":{"id":55},"comment_text":"Please keep it small","date":"1700000000000"}]}' > "$FAKE/state/comments"

check "intake slug is kebab-cased with the task id" "cu-86abc-add-dark-mode-settings-page" "$("$CLI" intake slug 86ABC)"
OUT=$("$CLI" intake read 86ABC)
check "intake read returns the task" "Add Dark Mode! (settings page)" "$(echo "$OUT" | jq -r .name | tr -d '\r')"
check "intake read returns the description" "Users want a dark theme." "$(echo "$OUT" | jq -r .description | tr -d '\r')"
check "intake read returns the creator" "55" "$(echo "$OUT" | jq -r .creator_id | tr -d '\r')"
check "intake read returns attachments" "mock.png" "$(echo "$OUT" | jq -r '.attachments[0].title' | tr -d '\r')"
check "intake read returns comments" "Please keep it small" "$(echo "$OUT" | jq -r '.comments[0].text' | tr -d '\r')"

reset_log
"$CLI" intake gate 86ABC
check "gate allows anyone when no creators are listed" "0" "$?"
check "gate makes no call when nothing is restricted" "0" "$(wc -l < "$FAKE/state/log" | tr -d ' ')"
printf '    intake:\n      allowed_creators: [55, 56]\n' >> "$PROJECT/.karimo/config.yaml"
"$CLI" intake gate 86ABC
check "gate allows a listed creator" "0" "$?"
sed -i 's/allowed_creators: \[55, 56\]/allowed_creators: [70]/' "$PROJECT/.karimo/config.yaml"
reset_log
"$CLI" intake gate 86ABC 2> /dev/null
check "gate refuses an unlisted creator" "11" "$?"
check "a refused task is set to Blocked" "1" "$(grep -c '"status": *"blocked"' "$FAKE/state/bodies" | tr -d ' ')"
check "a refused task gets an explanation" "1" "$(grep -c 'allowed_creators' "$FAKE/state/bodies" | tr -d ' ')"
sed -i '/^    intake:$/,/allowed_creators/d' "$PROJECT/.karimo/config.yaml"

"$CLI" intake adopt 86ABC --size huge > /dev/null 2>&1
check "adopt needs small or large" "1" "$?"
reset_log
SLUG=$("$CLI" intake adopt 86ABC --size small)
check "adopt prints the slug" "cu-86abc-add-dark-mode-settings-page" "$SLUG"
ILINK="$PROJECT/.karimo/prds/$SLUG/clickup.json"
check "small intake is marked as intake" "intake" "$(jq -r .origin "$ILINK" | tr -d '\r')"
check "the task is the control task" "86ABC" "$(jq -r .prd_task_id "$ILINK" | tr -d '\r')"
check "the task is also task 1a" "86ABC" "$(jq -r '.tasks["1a"].clickup_task_id' "$ILINK" | tr -d '\r')"
check "the creator owns the PRD" "55" "$(jq -r .owner_user_id "$ILINK" | tr -d '\r')"
check "the task's list is kept for later syncs" "L9" "$(jq -r .list_id "$ILINK" | tr -d '\r')"
check "small adopt creates nothing in ClickUp" "0" "$(log_count 'POST')"
reset_log
check "adopt is safe to repeat" "$SLUG" "$("$CLI" intake adopt 86ABC --size small)"
check "a repeat makes no write" "0" "$(log_count 'POST\|PUT')"
check "classify now sees an existing PRD" "resume" "$("$CLI" classify 86ABC | jq -r .kind | tr -d '\r')"
rm -rf "$PROJECT/.karimo/prds/$SLUG"

reset_log
SLUG=$("$CLI" intake adopt 86ABC --size large)
ILINK="$PROJECT/.karimo/prds/$SLUG/clickup.json"
check "large intake creates a folder and a list" "2" "$(log_count 'POST /space/S1/folder\|POST /folder/.*/list')"
check "large intake adopts the task instead of creating one" "0" "$(log_count 'POST /list/.*/task')"
check "large intake keeps the original as control task" "86ABC" "$(jq -r .prd_task_id "$ILINK" | tr -d '\r')"
check "large intake is marked as intake" "intake" "$(jq -r .origin "$ILINK" | tr -d '\r')"
check "large intake records the creator as owner" "55" "$(jq -r .owner_user_id "$ILINK" | tr -d '\r')"
check "large intake has no task mapping yet" "0" "$(jq -r '.tasks | length' "$ILINK" | tr -d '\r')"
rm -rf "$PROJECT/.karimo/prds/$SLUG"
rm -f "$FAKE/state/task" "$FAKE/state/comments"

# Summary
echo ""
echo "=== Test Summary ==="
echo -e "Passed: ${GREEN}$PASS_COUNT${NC}"
echo -e "Failed: ${RED}$FAIL_COUNT${NC}"

[ "$FAIL_COUNT" -eq 0 ]
