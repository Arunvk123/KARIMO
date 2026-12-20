#!/bin/bash
# KARIMO ClickUp CLI: inbound work (SPEC sections 9 and 7.5).
# Locks keep two sessions off one PRD, pickup finds tasks people handed to
# KARIMO, and claim takes one before any work starts.
# Sourced by bin/karimo-clickup after ask.sh.

LOCK_DIR="$ROOT/.karimo/locks"

lock_path() {
    echo "$LOCK_DIR/$1.lock"
}

# A lock key is a PRD slug or intake-{task_id}: keep it to a safe file name
valid_lock_key() {
    case "$1" in
        ""|*[!A-Za-z0-9._-]*) return 1 ;;
        *) return 0 ;;
    esac
}

lock_ttl_seconds() {
    echo $(( ${KARIMO_LOCK_TTL_MINUTES:-240} * 60 ))
}

# Prints held, stale or free. A lock is stale once it is older than the TTL and
# its owner is gone: a dead pid on this host, or any pid on another host (which
# cannot be checked). A lock with pid 0 has no known owner, so only age counts.
lock_state() {
    local file host pid started now age
    file="$(lock_path "$1")"
    [ -f "$file" ] || { echo free; return 0; }
    host=$(J -r '.host // ""' "$file" 2>/dev/null)
    pid=$(J -r '.pid // 0' "$file" 2>/dev/null)
    started=$(J -r '(.started_at // "1970-01-01T00:00:00Z") | fromdateiso8601' "$file" 2>/dev/null)
    now=$(date +%s)
    age=$(( now - ${started:-0} ))
    [ "$age" -ge "$(lock_ttl_seconds)" ] || { echo held; return 0; }
    if [ "$host" = "$(hostname)" ] && [ "${pid:-0}" -gt 0 ] && kill -0 "$pid" 2>/dev/null; then
        echo held
    else
        echo stale
    fi
}

# lock acquire KEY [--pid N] [--session ID] [--mode M]
# exit 0 acquired, 10 held by someone else
lock_acquire() {
    local key="${1:-}" pid=0 session="" mode="" file state
    valid_lock_key "$key" || die "lock: bad key '$key'"
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --pid) pid="${2:-0}"; shift 2 ;;
            --session) session="${2:-}"; shift 2 ;;
            --mode) mode="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    case "$pid" in *[!0-9]*) die "lock: --pid must be a number" ;; esac
    mkdir -p "$LOCK_DIR"
    file="$(lock_path "$key")"
    state=$(lock_state "$key")
    if [ "$state" = "stale" ]; then
        warn "lock $key was stale, taking it over"
        rm -f "$file"
    fi
    # noclobber makes the create atomic: only one caller can win
    if ! ( set -o noclobber
        J -n --arg host "$(hostname)" --argjson pid "$pid" --arg session "$session" --arg mode "$mode" \
            --arg now "$(now_iso)" \
            '{host: $host, pid: $pid, session: $session, mode: $mode, started_at: $now}' > "$file" ) 2>/dev/null; then
        warn "lock $key is held: $(J -c . "$file" 2>/dev/null)"
        return 10
    fi
    return 0
}

# lock release KEY [--session ID]: only the owner session releases a locked key
lock_release() {
    local key="${1:-}" session="" file owner
    valid_lock_key "$key" || die "lock: bad key '$key'"
    shift
    [ "${1:-}" = "--session" ] && session="${2:-}"
    file="$(lock_path "$key")"
    [ -f "$file" ] || return 0
    if [ -n "$session" ]; then
        owner=$(J -r '.session // ""' "$file" 2>/dev/null)
        [ -z "$owner" ] || [ "$owner" = "$session" ] || { warn "lock $key belongs to another session"; return 10; }
    fi
    rm -f "$file"
}

cmd_lock() {
    local sub="${1:-}" key state
    [ $# -gt 0 ] && shift
    case "$sub" in
        acquire) lock_acquire "$@" ;;
        release) lock_release "$@" ;;
        status)
            key="${1:-}"
            valid_lock_key "$key" || die "lock: bad key '$key'"
            state=$(lock_state "$key")
            if [ "$state" = "free" ]; then
                echo '{"state":"free"}'
                return 1
            fi
            J -c --arg s "$state" '. + {state: $s}' "$(lock_path "$key")"
            [ "$state" = "held" ]
            ;;
        *) die "lock: usage: lock {acquire|release|status} <key>" ;;
    esac
}

# ---- Pickup ---------------------------------------------------------------------

urlencode() {
    printf '%s' "$1" | J -sRr @uri
}

# pickup [--space ID]: tasks that are To Do and assigned to the KARIMO member,
# oldest first, as a JSON array. Never lists tasks in other statuses.
cmd_pickup() {
    local space="" team karimo status page=0 out count all="[]"
    while [ $# -gt 0 ]; do
        case "$1" in
            --space) space="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    enabled || { echo '[]'; return 0; }
    [ -n "$space" ] || space="$(cfg space_id)"
    karimo="$(cfg karimo_user_id)"
    [ -n "$space" ] && [ -n "$karimo" ] || die "pickup: space_id and karimo_user_id must be set"
    team=$(workspace_id) || die "cannot read workspace: $(api_error)"
    status=$(urlencode "$(status_name todo | tr '[:upper:]' '[:lower:]')")
    while :; do
        out=$(api GET "/team/$team/task?space_ids%5B%5D=$space&assignees%5B%5D=$karimo&statuses%5B%5D=$status&include_closed=false&subtasks=true&page=$page") \
            || die "pickup failed: $(api_error)"
        all=$({ printf '%s' "$all"; printf '%s' "$out"; } | J -sc '
            .[0] + [.[1].tasks[] | {
                id, name, description: (.text_content // .description // ""),
                status: .status.status, creator_id: (.creator.id // null),
                list_id: (.list.id // null), folder_id: (.folder.id // null),
                url: (.url // null), date_created: (.date_created | tonumber)}]')
        count=$(printf '%s' "$out" | J -r '.tasks | length')
        [ "$count" -ge 100 ] || break
        page=$((page + 1))
    done
    printf '%s' "$all" | J -c 'sort_by(.date_created)'
}

# claim TASK_ID [--session ID]: exit 0 claimed, 10 not claimable (no longer To Do)
cmd_claim() {
    local task_id="${1:-}" session="" out live todo
    [ -n "$task_id" ] || die "claim: usage: claim <task_id> [--session ID]"
    shift
    [ "${1:-}" = "--session" ] && session="${2:-}"
    enabled || die "claim: ClickUp integration is off"
    out=$(api GET "/task/$task_id") || die "claim failed: $(api_error)"
    live=$(printf '%s' "$out" | J -r '.status.status | ascii_downcase')
    todo=$(status_name todo | tr '[:upper:]' '[:lower:]')
    if [ "$live" != "$todo" ]; then
        warn "task $task_id is '$live', not '$todo': not claimed"
        return 10
    fi
    J -n --arg s "$(status_name in_progress)" '{status: $s}' | api PUT "/task/$task_id" > /dev/null \
        || die "claim failed: $(api_error)"
    J -n --arg host "$(hostname)" --arg session "$session" \
        '{comment_text: ("🤖 Picked up by KARIMO · host " + $host + (if $session == "" then "" else " · session " + $session end)), notify_all: false}' \
        | api POST "/task/$task_id/comment" > /dev/null \
        || warn "claimed $task_id but the claim comment failed: $(api_error)"
    return 0
}

# ---- Classify -------------------------------------------------------------------

# Which stage a PRD is in, from the files it has
prd_stage() {
    local dir status
    dir="$(prd_dir "$1")"
    if [ -f "$dir/status.json" ]; then
        status=$(J -r '.status // ""' "$dir/status.json" 2>/dev/null)
        case "$status" in
            ready-for-merge|merging) echo merge ;;
            complete|merged) echo done ;;
            *) echo run ;;
        esac
    elif [ -f "$dir/tasks.yaml" ]; then
        echo run
    else
        echo plan
    fi
}

# classify TASK_ID: decide what a picked-up task means (SPEC section 9.2).
# Prints JSON {kind, slug, target, stage, command, lock_key, reason}.
#   answer  an existing PRD has an open or unapplied question on this task
#   retry   a task of an existing PRD came back to To Do (for example from Blocked)
#   resume  the PRD control task: continue the PRD at its current stage
#   intake  an unknown, human-created task
#   skip    nothing to do (the PRD is already complete)
cmd_classify() {
    local task_id="${1:-}" file slug target="" stage kind command key reason="" waiting
    [ -n "$task_id" ] || die "classify: usage: classify <clickup_task_id>"
    for file in "$ROOT"/.karimo/prds/*/clickup.json; do
        [ -f "$file" ] || continue
        target=$(J -r --arg id "$task_id" '
            if .prd_task_id == $id then "prd"
            else ((.tasks // {}) | to_entries | map(select(.value.clickup_task_id == $id)) | .[0].key // empty) end' "$file" 2>/dev/null)
        if [ -n "$target" ]; then
            slug=$(J -r '.prd_slug' "$file")
            break
        fi
    done

    if [ -z "$target" ]; then
        if [ "$(cfg intake.enabled true)" != "true" ]; then
            J -nc '{kind: "skip", slug: null, target: null, stage: "intake", command: "", lock_key: "",
                reason: "intake from ClickUp is turned off (integrations.clickup.intake.enabled)"}'
            return 0
        fi
        J -nc --arg id "$task_id" '{kind: "intake", slug: null, target: null, stage: "intake",
            command: ("/karimo:clickup intake " + $id), lock_key: ("intake-" + $id), reason: ""}'
        return 0
    fi

    stage=$(prd_stage "$slug")
    waiting=0
    if [ -f "$(clar_file "$slug")" ]; then
        waiting=$(J -r --arg t "$target" \
            '[.items[] | select((.task_id // "prd") == $t and (.status == "open" or .status == "answered"))] | length' \
            "$(clar_file "$slug")")
    fi
    if [ "$stage" = "done" ]; then
        kind=skip; reason="PRD $slug is already complete"; command=""
    else
        if [ "$waiting" -gt 0 ]; then kind=answer
        elif [ "$target" = "prd" ]; then kind=resume
        else kind=retry; fi
        case "$stage" in
            plan)
                if [ -n "$(prd_file "$slug")" ]; then command="/karimo:plan --resume $slug"
                else command="/karimo:plan --prd $slug"; fi
                ;;
            merge) command="/karimo:merge --prd $slug" ;;
            *) command="/karimo:run --prd $slug --resume" ;;
        esac
    fi
    J -nc --arg kind "$kind" --arg slug "$slug" --arg target "$target" --arg stage "$stage" \
        --arg command "$command" --arg reason "$reason" \
        '{kind: $kind, slug: $slug, target: $target, stage: $stage, command: $command, lock_key: $slug, reason: $reason}'
}

# block TASK_ID --file MESSAGE.md: set any task to Blocked and say why.
# Works for tasks that are not in a PRD yet (intake) and for failed sessions.
cmd_block() {
    local task_id="${1:-}" file="" cur
    [ -n "$task_id" ] || die "block: usage: block <task_id> --file <message.md>"
    shift
    [ "${1:-}" = "--file" ] && file="${2:-}"
    [ -f "$file" ] || die "block: message file not found: $file"
    enabled || return 0
    J -n --arg s "$(status_name blocked)" '{status: $s}' | api PUT "/task/$task_id" > /dev/null \
        || die "block failed: $(api_error)"
    tr -d '\r' < "$file" | J -Rs '{comment_text: ., notify_all: false}' | api POST "/task/$task_id/comment" > /dev/null \
        || warn "blocked $task_id but the comment failed: $(api_error)"
}
