#!/bin/bash
# KARIMO ClickUp CLI: interaction modes and clarifications (SPEC section 6).
# Sourced by bin/karimo-clickup after sync.sh.
#
# A clarification is a question a human must answer. It is always recorded in
# .karimo/prds/{slug}/clarifications.json. Unless the mode is direct it is also
# posted to ClickUp, and the first answer (terminal or ClickUp) wins.

LOCAL_STATE="$ROOT/.karimo/local-state.json"

valid_mode() {
    case "$1" in companion|remote|direct) return 0 ;; *) return 1 ;; esac
}

# ---- Mode ----------------------------------------------------------------------

# mode_resolve [--mode M] [--headless] [--prd SLUG]
# Prints "<mode> <reason>". An explicit --mode is saved as the last used mode.
mode_resolve() {
    local flag="" headless="${KARIMO_HEADLESS:-}" slug="" last
    while [ $# -gt 0 ]; do
        case "$1" in
            --mode) flag="${2:-}"; shift 2 ;;
            --headless) headless=1; shift ;;
            --prd) slug="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    if ! enabled; then echo "direct clickup-off"; return 0; fi
    if [ -n "$slug" ] && ! prd_enabled "$slug"; then echo "direct prd-opt-out"; return 0; fi
    if [ -n "$flag" ]; then
        valid_mode "$flag" || die "mode: unknown mode '$flag' (companion, remote or direct)"
        mode_save "$flag"
        echo "$flag flag"
        return 0
    fi
    if [ -n "$headless" ]; then echo "remote headless"; return 0; fi
    last=$([ -f "$LOCAL_STATE" ] && J -r '.clickup.last_mode // empty' "$LOCAL_STATE" 2>/dev/null)
    if [ -n "$last" ] && valid_mode "$last" && [ "$(cfg mode.remember_last true)" = "true" ]; then
        echo "$last last-used"
        return 0
    fi
    last="$(cfg mode.default companion)"
    valid_mode "$last" || last=companion
    echo "$last default"
}

mode_save() {
    mkdir -p "$ROOT/.karimo"
    [ -f "$LOCAL_STATE" ] || echo '{}' > "$LOCAL_STATE"
    J --arg m "$1" '.clickup.last_mode = $m' "$LOCAL_STATE" > "$LOCAL_STATE.tmp" && mv "$LOCAL_STATE.tmp" "$LOCAL_STATE"
}

cmd_mode() {
    local sub="${1:-resolve}" resolved mode reason
    case "$sub" in resolve|banner) shift ;; *) sub=resolve ;; esac
    resolved=$(mode_resolve "$@") || return $?
    mode="${resolved%% *}"
    reason="${resolved#* }"
    if [ "$sub" = "resolve" ]; then
        echo "$mode"
        return 0
    fi
    case "$reason" in
        clickup-off) echo "ClickUp: off · Mode: direct" ;;
        prd-opt-out) echo "ClickUp: off for this PRD · Mode: direct" ;;
        flag) echo "ClickUp: linked to \"$(cfg space_name)\" · Mode: $mode · change with --mode" ;;
        headless) echo "ClickUp: linked to \"$(cfg space_name)\" · Mode: $mode (headless)" ;;
        *) echo "ClickUp: linked to \"$(cfg space_name)\" · Mode: $mode ($reason) · change with --mode" ;;
    esac
}

# ---- Clarifications file ---------------------------------------------------------

clar_file() {
    echo "$(prd_dir "$1")/clarifications.json"
}

clar_init() {
    local file
    file="$(clar_file "$1")"
    [ -f "$file" ] && return 0
    mkdir -p "$(prd_dir "$1")"
    echo '{"version":1,"items":[]}' > "$file"
}

clar_get() {
    local slug="$1" id="$2" filter="$3" file
    file="$(clar_file "$slug")"
    [ -f "$file" ] || return 0
    J -r --arg id "$id" ".items[] | select(.id == \$id) | $filter // empty" "$file"
}

# clar_update SLUG ID FILTER [jq args]: FILTER runs on the matching item
clar_update() {
    local slug="$1" id="$2" filter="$3" file
    shift 3
    file="$(clar_file "$slug")"
    J --arg id "$id" "$@" ".items |= map(if .id == \$id then ($filter) else . end)" "$file" > "$file.tmp" \
        && mv "$file.tmp" "$file"
}

now_iso() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

# ---- Ask -----------------------------------------------------------------------

# ask SLUG TARGET --file QUESTION.json [--mode M]
# QUESTION.json: {question, context?, options?, blocking?, stage?, asked_by?}
# Records the clarification, posts it to ClickUp unless direct, prints the id.
cmd_ask() {
    local slug="${1:-}" target="${2:-}" file="" mode_flag=() resolved mode scope task_json seq id owner cu_task tmp
    [ -n "$slug" ] && [ -n "$target" ] || die "ask: usage: ask <slug> <task_id|prd> --file <question.json> [--mode M]"
    shift 2
    while [ $# -gt 0 ]; do
        case "$1" in
            --file) file="${2:-}"; shift 2 ;;
            --mode) mode_flag=(--mode "${2:-}"); shift 2 ;;
            *) shift ;;
        esac
    done
    [ -f "$file" ] || die "ask: question file not found: $file"
    [ -n "$(J -r '.question // empty' "$file" 2>/dev/null)" ] || die "ask: the question file needs a \"question\""
    [ -d "$(prd_dir "$slug")" ] || die "ask: no PRD folder for $slug"

    resolved=$(mode_resolve --prd "$slug" ${mode_flag[@]+"${mode_flag[@]}"}) || return $?
    mode="${resolved%% *}"
    scope=task; task_json="\"$target\""
    if [ "$target" = "prd" ]; then scope=prd; task_json=null; fi

    clar_init "$slug"
    seq=$(J -r --arg t "$target" '[.items[] | select((.task_id // "prd") == $t)] | length + 1' "$(clar_file "$slug")")
    id=$(printf 'Q-%s-%03d' "$target" "$seq")
    owner="$(link_get "$slug" .owner_user_id)"
    [ -n "$owner" ] || owner="$(cfg mentions.fallback_user_id)"
    cu_task="$(clickup_task_id "$slug" "$target")"

    tmp=$(mktemp -p "$API_DIR")
    J -c --arg id "$id" --arg scope "$scope" --argjson task "$task_json" --arg now "$(now_iso)" \
        --arg mode "$mode" --arg owner "$owner" --arg cu "$cu_task" '
        {id: $id, scope: $scope, task_id: $task,
         stage: (.stage // "run"), blocking: (.blocking // "task"),
         question: .question, context: (.context // ""), options: (.options // []),
         asked_by: (.asked_by // "karimo"), asked_at: $now, mode_at_ask: $mode,
         mention_user_id: (if $owner == "" then null else ($owner | tonumber) end),
         clickup: (if $cu == "" then null else {task_id: $cu} end),
         status: "open", answer: null, applied_at: null}' "$file" > "$tmp" \
        || die "ask: cannot read the question file"
    J --slurpfile item "$tmp" '.items += $item' "$(clar_file "$slug")" > "$tmp.out" \
        && mv "$tmp.out" "$(clar_file "$slug")"

    [ "$mode" = "direct" ] || sync_guarded post_question "$slug" "$id" || return $?
    echo "$id"
}

question_text() {
    local slug="$1" id="$2"
    J -r --arg id "$id" --arg todo "$(status_name todo)" '
        def title: split(" ") | map((.[:1] | ascii_upcase) + .[1:]) | join(" ");
        .items[] | select(.id == $id) |
        "❓ KARIMO needs your input — \(.id)\n\n"
        + (if .context != "" then "Context: \(.context)\n\n" else "" end)
        + "Question: \(.question)"
        + (if (.options | length) > 0
           then "\n" + (.options | to_entries | map("  \(.key + 1)) \(.value)") | join("\n")) else "" end)
        + "\n\n➡️ Reply in this thread, then move this task to **\($todo | title)**.\n— KARIMO · q:\(.id)"' \
        "$(clar_file "$slug")"
}

# Post the question (assigned comment with a mention) and set Awaiting Response.
# Safe to replay: an existing comment id is never posted twice.
post_question() {
    local slug="$1" id="$2" target cu_task uid out comment_id text
    target="$(clar_get "$slug" "$id" '.task_id // "prd"')"
    cu_task="$(clickup_task_id "$slug" "$target")"
    [ -n "$cu_task" ] || { warn "no ClickUp task for $slug/$target, question $id not posted"; return 0; }
    clar_update "$slug" "$id" '.clickup = ((.clickup // {}) + {task_id: $cu})' --arg cu "$cu_task"
    if [ -z "$(clar_get "$slug" "$id" .clickup.comment_id)" ]; then
        uid="$(clar_get "$slug" "$id" .mention_user_id)"
        text=$(question_text "$slug" "$id")
        if [ -n "$uid" ]; then
            out=$(printf '%s' "$text" | J -Rs --argjson u "$uid" \
                '{comment: [{text: (. + "\n")}, {type: "tag", user: {id: $u}}], assignee: $u, notify_all: false}' \
                | api POST "/task/$cu_task/comment") || return $?
        else
            out=$(printf '%s' "$text" | J -Rs '{comment_text: ., notify_all: false}' \
                | api POST "/task/$cu_task/comment") || return $?
        fi
        comment_id=$(printf '%s' "$out" | J -r '.id // empty')
        [ -z "$comment_id" ] || clar_update "$slug" "$id" '.clickup.comment_id = $c' --arg c "$comment_id"
    fi
    set_status "$slug" "$target" needs-human-review
}

# ---- Answers -------------------------------------------------------------------

# fetch_answer SLUG ID strict|loose: prints answer JSON when a human answered.
# strict needs the task moved out of Awaiting Response; loose also accepts a
# new comment or thread reply (used while a session is waiting).
fetch_answer() {
    local slug="$1" id="$2" how="$3" cu_task comment_id asked karimo live awaiting out top replies='{"comments":[]}'
    cu_task="$(clar_get "$slug" "$id" .clickup.task_id)"
    [ -n "$cu_task" ] || return 1
    comment_id="$(clar_get "$slug" "$id" .clickup.comment_id)"
    asked=$(clar_get "$slug" "$id" '.asked_at | fromdateiso8601 * 1000')
    karimo="$(cfg karimo_user_id)"
    out=$(api GET "/task/$cu_task") || return $?
    live=$(printf '%s' "$out" | J -r '.status.status | ascii_downcase')
    awaiting=$(status_name awaiting_response | tr '[:upper:]' '[:lower:]')
    top=$(api GET "/task/$cu_task/comment") || return $?
    if [ -n "$comment_id" ]; then
        replies=$(api GET "/comment/$comment_id/reply") || return $?
    fi
    { printf '%s' "$top"; printf '%s' "$replies"; } | J -sc \
        --arg live "$live" --arg awaiting "$awaiting" --arg how "$how" --arg karimo "$karimo" \
        --arg qid "$comment_id" --argjson asked "$asked" \
        --argjson options "$(clar_get "$slug" "$id" '.options' | J -c . 2>/dev/null || echo '[]')" '
        def pick($options): ([ascii_downcase | capture("^\\s*(option|opt\\.?|choice|#)?\\s*(?<n>[0-9]+)\\s*[).:]?\\s*$").n] | .[0])
            | if . == null then null else tonumber end
            | if . != null and . >= 1 and . <= ($options | length) then . else null end;
        ([.[0].comments[]?, .[1].comments[]?]
            | map(select((.user.id | tostring) != $karimo and (.id | tostring) != $qid and (.date | tonumber) > $asked))
            | unique_by(.id) | sort_by(.date | tonumber)) as $c
        | ($live != $awaiting) as $moved
        | (($c | map(.comment_text) | map(select(. != null)) | join("\n\n") | gsub("^\\s+|\\s+$"; ""))) as $text
        | select($moved or ($how == "loose" and ($c | length) > 0))
        | {text: (if $text == "" then "(no text, task moved to \($live))" else $text end),
           selected_option: ($text | pick($options)),
           source: "clickup",
           author_user_id: ($c | last | .user.id // null),
           answered_at: (if ($c | length) > 0 then (($c | last | .date | tonumber) / 1000 | floor | todate) else (now | floor | todate) end),
           comment_ids: ($c | map(.id | tostring))}'
}

# record_answer SLUG ID: answer JSON on stdin. First answer wins.
record_answer() {
    local slug="$1" id="$2" tmp
    [ "$(clar_get "$slug" "$id" .status)" = "open" ] || return 1
    tmp=$(mktemp -p "$API_DIR")
    cat > "$tmp"
    clar_update "$slug" "$id" '.answer = $a[0] | .status = "answered"' --slurpfile a "$tmp"
}

# After an answer: reply in the thread (terminal answers) and resume the task.
post_answer() {
    local slug="$1" id="$2" source target cu_task comment_id out text others
    [ "$(clar_get "$slug" "$id" .mode_at_ask)" != "direct" ] || return 0
    source="$(clar_get "$slug" "$id" .answer.source)"
    target="$(clar_get "$slug" "$id" '.task_id // "prd"')"
    cu_task="$(clar_get "$slug" "$id" .clickup.task_id)"
    [ -n "$cu_task" ] || return 0
    if [ "$source" = "terminal" ] && [ -z "$(clar_get "$slug" "$id" .clickup.reply_id)" ]; then
        text=$(clar_get "$slug" "$id" '"Answered in terminal: " + .answer.text')
        comment_id="$(clar_get "$slug" "$id" .clickup.comment_id)"
        if [ -n "$comment_id" ]; then
            out=$(printf '%s' "$text" | J -Rs '{comment_text: ., notify_all: false}' \
                | api POST "/comment/$comment_id/reply") || return $?
        else
            out=$(printf '%s' "$text" | J -Rs '{comment_text: ., notify_all: false}' \
                | api POST "/task/$cu_task/comment") || return $?
        fi
        clar_update "$slug" "$id" '.clickup.reply_id = $r' --arg r "$(printf '%s' "$out" | J -r '.id // "posted"')"
    fi
    # Another open question on the same task keeps it waiting
    others=$(J -r --arg id "$id" --arg t "$target" \
        '[.items[] | select(.status == "open" and .id != $id and (.task_id // "prd") == $t)] | length' "$(clar_file "$slug")")
    [ "$others" = "0" ] || return 0
    set_status "$slug" "$target" running
}

# answer SLUG ID --file ANSWER.md [--source terminal|clickup]
cmd_answer() {
    local slug="${1:-}" id="${2:-}" file="" source=terminal tmp
    [ -n "$slug" ] && [ -n "$id" ] || die "answer: usage: answer <slug> <id> --file <answer.md> [--source terminal|clickup]"
    shift 2
    while [ $# -gt 0 ]; do
        case "$1" in
            --file) file="${2:-}"; shift 2 ;;
            --source) source="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    [ -f "$file" ] || die "answer: file not found: $file"
    [ -n "$(clar_get "$slug" "$id" .id)" ] || die "answer: no clarification $id for $slug"
    tmp=$(mktemp -p "$API_DIR")
    J -Rs --arg src "$source" --arg now "$(now_iso)" \
        --argjson options "$(clar_get "$slug" "$id" .options | J -c . 2>/dev/null || echo '[]')" '
        def pick($options): ([ascii_downcase | capture("^\\s*(option|opt\\.?|choice|#)?\\s*(?<n>[0-9]+)\\s*[).:]?\\s*$").n] | .[0])
            | if . == null then null else tonumber end
            | if . != null and . >= 1 and . <= ($options | length) then . else null end;
        gsub("^\\s+|\\s+$"; "") as $t
        | {text: $t,
           selected_option: ($t | pick($options)),
           source: $src, author_user_id: null, answered_at: $now, comment_ids: []}' "$file" > "$tmp"
    if ! record_answer "$slug" "$id" < "$tmp"; then
        echo "already $(clar_get "$slug" "$id" .status): the first answer wins"
        return 0
    fi
    enabled && sync_guarded post_answer "$slug" "$id"
    return 0
}

# wait SLUG ID [--timeout S] [--interval S]
# Exit 0 and answer JSON when answered, 2 on timeout, 1 on error.
cmd_wait() {
    local slug="${1:-}" id="${2:-}" timeout interval status answer start
    timeout=$(( $(cfg remote.wait_minutes 10) * 60 ))
    interval="$(cfg remote.poll_interval_seconds 30)"
    [ -n "$slug" ] && [ -n "$id" ] || die "wait: usage: wait <slug> <id> [--timeout S] [--interval S]"
    shift 2
    while [ $# -gt 0 ]; do
        case "$1" in
            --timeout) timeout="${2:-$timeout}"; shift 2 ;;
            --interval) interval="${2:-$interval}"; shift 2 ;;
            *) shift ;;
        esac
    done
    [ -n "$(clar_get "$slug" "$id" .id)" ] || die "wait: no clarification $id for $slug"
    start=$(date +%s)
    while :; do
        status="$(clar_get "$slug" "$id" .status)"
        case "$status" in
            answered|applied) clar_get "$slug" "$id" '.answer | tojson'; return 0 ;;
            cancelled) warn "wait: $id was cancelled"; return 1 ;;
        esac
        if enabled && answer=$(fetch_answer "$slug" "$id" loose) && [ -n "$answer" ]; then
            if printf '%s' "$answer" | record_answer "$slug" "$id"; then
                sync_guarded post_answer "$slug" "$id"
                printf '%s\n' "$answer"
                return 0
            fi
        fi
        [ $(( $(date +%s) - start )) -lt "$timeout" ] || return 2
        sleep "$interval"
    done
}

# ---- Clarify: list, collect, applied ----------------------------------------------

cmd_clarify() {
    local sub="${1:-}" slug="${2:-}" id answer count=0
    [ $# -gt 0 ] && shift
    [ -n "$slug" ] || die "clarify: usage: clarify {list|collect|applied} <slug> ..."
    shift
    case "$sub" in
        list)
            local want=""
            [ "${1:-}" = "--status" ] && want="${2:-}"
            [ -f "$(clar_file "$slug")" ] || { echo '[]'; return 0; }
            J -c --arg s "$want" '[.items[] | select($s == "" or .status == $s)]' "$(clar_file "$slug")"
            ;;
        collect)
            # Pick up answers given in ClickUp while no session was running
            enabled || return 0
            [ -f "$(clar_file "$slug")" ] || return 0
            for id in $(J -r '.items[] | select(.status == "open") | .id' "$(clar_file "$slug")"); do
                if answer=$(fetch_answer "$slug" "$id" strict) && [ -n "$answer" ]; then
                    if printf '%s' "$answer" | record_answer "$slug" "$id"; then
                        sync_guarded post_answer "$slug" "$id"
                        echo "$id"
                        count=$((count + 1))
                    fi
                fi
            done
            ;;
        applied)
            id="${1:-}"
            [ -n "$id" ] || die "clarify applied: missing id"
            [ "$(clar_get "$slug" "$id" .status)" = "answered" ] || return 0
            clar_update "$slug" "$id" '.status = "applied" | .applied_at = $now' --arg now "$(now_iso)"
            ;;
        *) die "clarify: unknown subcommand '$sub'" ;;
    esac
}

# ---- Owner ---------------------------------------------------------------------

# members find QUERY: workspace members whose name or email contains QUERY
cmd_members_find() {
    local query="${1:-}" team out
    [ -n "$query" ] || die "members find: missing name or email"
    team=$(workspace_id) || die "cannot read workspace: $(api_error)"
    out=$(api GET /team) || die "$(api_error)"
    { printf '%s' "$query" | J -Rs .; printf '%s' "$out"; } | J -sc --arg team "$team" '
        .[0] as $q
        | [.[1].teams[] | select((.id | tostring) == $team) | .members[].user
           | select(((.username // "") + " " + (.email // "")) | ascii_downcase | contains($q | ascii_downcase))
           | {id, username, email}]'
}

# owner set SLUG USER_ID: who is mentioned on this PRD's questions
cmd_owner_set() {
    local slug="${1:-}" uid="${2:-}"
    [ -n "$slug" ] && [ -n "$uid" ] || die "owner set: usage: owner set <slug> <user_id>"
    case "$uid" in *[!0-9]*) die "owner set: user id must be a number" ;; esac
    [ -f "$(link_file "$slug")" ] || die "owner set: PRD $slug has no clickup.json"
    link_update "$slug" '.owner_user_id = ($u | tonumber)' --arg u "$uid"
}
