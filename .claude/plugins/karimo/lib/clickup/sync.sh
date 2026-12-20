#!/bin/bash
# KARIMO ClickUp CLI: commands. Text reaches jq through stdin, never arguments
# (see api.sh). Each sync operation is safe to run again.

REQUIRED_STATUS_KEYS="draft todo in_progress awaiting_response in_review blocked complete"

# ---- Outbox ------------------------------------------------------------------

outbox_add() {
    local slug="$1" error="$2" text="$3"
    shift 3
    mkdir -p "$(prd_dir "$slug")"
    {
        printf '%s\0' "$@" | J -Rs 'split("\u0000") | .[:-1]'
        printf '%s' "$text" | J -Rs .
        printf '%s' "$error" | J -Rs .
    } | J -cs --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{argv: .[0], text: .[1], last_error: .[2], attempts: 1, ts: $ts}' >> "$(outbox_file "$slug")"
}

# Replay queued calls in order. Stops at the first temporary failure so order is
# kept, and drops calls ClickUp rejects because retrying cannot help them.
outbox_flush_slug() {
    local slug="$1" file line left="" code op text
    file="$(outbox_file "$slug")"
    [ -s "$file" ] || return 0
    left=$(mktemp)
    local stop=0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        [ -n "$line" ] || continue
        if [ "$stop" = "1" ]; then
            printf '%s\n' "$line" >> "$left"
            continue
        fi
        mapfile -t op < <(printf '%s' "$line" | J -r '.argv[]')
        text=$(printf '%s' "$line" | J -r '.text')
        OUTBOX_TEXT="$text" KARIMO_CLICKUP_REPLAY=1 replay "${op[@]}"
        code=$?
        case "$code" in
            0) ;;
            "$API_REJECTED") warn "dropped queued call (${op[*]}): $(api_error)" ;;
            *)
                printf '%s\n' "$line" | J -c '.attempts += 1' >> "$left"
                stop=1
                ;;
        esac
    done < "$file"
    if [ -s "$left" ]; then
        mv "$left" "$file"
    else
        rm -f "$left" "$file"
    fi
}

replay() {
    local op="$1"
    shift
    "$op" "$@"
}

cmd_outbox_flush() {
    local dir slug
    enabled || return 0
    if [ $# -gt 0 ]; then
        outbox_flush_slug "$1"
        return 0
    fi
    for dir in "$ROOT"/.karimo/prds/*/; do
        [ -d "$dir" ] || continue
        slug=$(basename "$dir")
        outbox_flush_slug "$slug"
    done
}

# Run a sync operation: skip when off, replay the outbox first, queue on failure.
sync_guarded() {
    local op="$1" slug="${2:-}" code
    shift
    [ -n "$slug" ] || die "$op: missing PRD slug"
    enabled || return 0
    prd_enabled "$slug" || return 0
    outbox_flush_slug "$slug"
    OUTBOX_TEXT=""
    "$op" "$@"
    code=$?
    case "$code" in
        0) return 0 ;;
        "$API_TRANSIENT"|"$API_REJECTED")
            warn "$op failed, queued for retry: $(api_error)"
            outbox_add "$slug" "$(api_error)" "$OUTBOX_TEXT" "$op" "$@"
            return 0
            ;;
        *) return "$code" ;;
    esac
}

# ---- Link file ---------------------------------------------------------------

link_get() {
    local slug="$1" filter="$2" file
    file="$(link_file "$slug")"
    [ -f "$file" ] || return 0
    J -r "$filter // empty" "$file"
}

# link_update SLUG JQ_FILTER [jq args]: rewrites clickup.json atomically
link_update() {
    local slug="$1" filter="$2" file
    shift 2
    file="$(link_file "$slug")"
    J "$@" "$filter" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

clickup_task_id() {
    local slug="$1" target="$2"
    if [ "$target" = "prd" ]; then
        link_get "$slug" .prd_task_id
    else
        link_get "$slug" ".tasks[\"$target\"].clickup_task_id"
    fi
}

prd_title() {
    local slug="$1" title="" file
    file="$(prd_file "$slug")"
    [ -n "$file" ] && title=$(tr -d '\r' < "$file" | sed -n 's/^# *//p' | head -1 | sed 's/^PRD: *//')
    echo "${title:-$slug}"
}

# ---- Setup commands ----------------------------------------------------------

workspace_id() {
    local id
    id="$(cfg workspace_id)"
    if [ -z "$id" ]; then
        id=$(api GET /team | J -r '.teams[0].id // empty') || return $?
    fi
    [ -n "$id" ] && echo "$id"
}

cmd_whoami() {
    local out
    out=$(api GET /user) || die "$(api_error)"
    printf '%s' "$out" | J '{id: .user.id, username: .user.username, email: .user.email}'
}

cmd_space_find() {
    local name="${1:-}" team out
    [ -n "$name" ] || die "space find: missing name"
    team=$(workspace_id) || die "cannot read workspace: $(api_error)"
    out=$(api GET "/team/$team/space?archived=false") || die "$(api_error)"
    { printf '%s' "$name" | J -Rs .; printf '%s' "$out"; } | J -s \
        '.[0] as $n | [.[1].spaces[] | select((.name | ascii_downcase) == ($n | ascii_downcase)) | {id, name, statuses: [.statuses[].status]}]'
}

cmd_space_create() {
    local name="${1:-}" team out
    [ -n "$name" ] || die "space create: missing name"
    team=$(workspace_id) || die "cannot read workspace: $(api_error)"
    out=$(printf '%s' "$name" | J -Rs '{name: ., multiple_assignees: true, features: {tags: {enabled: true}, custom_fields: {enabled: true}, dependency_warning: {enabled: true}}}' \
        | api POST "/team/$team/space") || die "$(api_error)"
    printf '%s' "$out" | J '{id, name, statuses: [.statuses[].status]}'
}

cmd_check() {
    local failed=0 user space_id out key name live missing=""
    if ! load_token; then
        echo "FAIL token: set $(cfg token_env CLICKUP_API_TOKEN) or create ~/.karimo/clickup.env"
        return 1
    fi
    if user=$(api GET /user); then
        printf '%s' "$user" | J -r '"OK   token: authenticated as \(.user.username) (\(.user.id))"'
    else
        echo "FAIL token: $(api_error)"
        return 1
    fi
    local karimo_id me
    karimo_id="$(cfg karimo_user_id)"
    me=$(printf '%s' "$user" | J -r '.user.id')
    if [ -z "$karimo_id" ]; then
        echo "WARN member: karimo_user_id is not set"
    elif [ "$karimo_id" != "$me" ]; then
        echo "WARN member: token belongs to $me, not the KARIMO member $karimo_id"
    else
        echo "OK   member: token belongs to the KARIMO member"
    fi
    space_id="$(cfg space_id)"
    if [ -z "$space_id" ]; then
        echo "FAIL space: space_id is not set"
        return 1
    fi
    if ! out=$(api GET "/space/$space_id"); then
        echo "FAIL space: $(api_error)"
        return 1
    fi
    printf '%s' "$out" | J -r '"OK   space: \(.name) (\(.id))"'
    live=$(printf '%s' "$out" | J -r '.statuses[].status | ascii_downcase')
    for key in $REQUIRED_STATUS_KEYS; do
        name="$(status_name "$key" | tr '[:upper:]' '[:lower:]')"
        echo "$live" | grep -qx "$name" || missing="$missing${missing:+, }$name"
    done
    if [ -n "$missing" ]; then
        echo "FAIL statuses: missing $missing"
        failed=1
    else
        echo "OK   statuses: all 7 present"
    fi
    return "$failed"
}

# ---- PRD ---------------------------------------------------------------------

prd_description() {
    local slug="$1" file
    file="$(prd_file "$slug")"
    if [ -n "$file" ]; then
        tr -d '\r' < "$file" | head -c 20000
    else
        printf 'PRD %s is being prepared by KARIMO.' "$slug"
    fi
    printf '\n\n---\nManaged by KARIMO. PRD %s.\n' "$slug"
}

prd_init() {
    local slug="$1" title="" folder_id list_id task_id owner folders space_id control="" origin="research"
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --title) title="${2:-}"; shift 2 ;;
            --control-task) control="${2:-}"; shift 2 ;;
            --origin) origin="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    [ -f "$(link_file "$slug")" ] && return 0
    [ -n "$title" ] || title="$(prd_title "$slug")"
    space_id="$(cfg space_id)"
    [ -n "$space_id" ] || { api_fail "space_id is not set"; return; }
    local folder_name="$title ($slug)"

    # Reuse a Folder left by an interrupted run
    folders=$(api GET "/space/$space_id/folder?archived=false") || return $?
    folder_id=$({ printf '%s' "$folder_name" | J -Rs .; printf '%s' "$folders"; } \
        | J -rs '.[0] as $n | [.[1].folders[] | select(.name == $n)][0].id // empty')
    if [ -z "$folder_id" ]; then
        local out
        out=$(printf '%s' "$folder_name" | J -Rs '{name: .}' | api POST "/space/$space_id/folder") || return $?
        folder_id=$(printf '%s' "$out" | J -r .id)
    fi

    local lists
    lists=$(api GET "/folder/$folder_id/list?archived=false") || return $?
    list_id=$(printf '%s' "$lists" | J -r '[.lists[] | select(.name == "Tasks")][0].id // empty')
    if [ -z "$list_id" ]; then
        local out
        out=$(J -n '{name: "Tasks"}' | api POST "/folder/$folder_id/list") || return $?
        list_id=$(printf '%s' "$out" | J -r .id)
    fi

    local tasks control_name
    control_name=$(printf '%s' "$title" | J -Rr '"📋 PRD: " + .')
    if [ -n "$control" ]; then
        # Intake: the person's own task is the control task
        task_id="$control"
    else
        tasks=$(api GET "/list/$list_id/task?include_closed=true") || return $?
        task_id=$({ printf '%s' "$control_name" | J -Rs .; printf '%s' "$tasks"; } \
            | J -rs '.[0] as $n | [.[1].tasks[] | select(.name == $n)][0].id // empty')
    fi
    if [ -z "$task_id" ]; then
        local out
        out=$({ printf '%s' "$control_name" | J -Rs .; prd_description "$slug" | J -Rs .; } \
            | J -s --arg slug "$slug" --arg status "$(status_name in_progress)" \
                '{name: .[0], markdown_content: .[1], status: $status, tags: ["karimo", "prd:\($slug)"]}' \
            | api POST "/list/$list_id/task") || return $?
        task_id=$(printf '%s' "$out" | J -r .id)
        owner=$(printf '%s' "$out" | J -r '.creator.id // empty')
    fi

    mkdir -p "$(prd_dir "$slug")"
    J -n --arg slug "$slug" --arg space "$space_id" --arg folder "$folder_id" --arg list "$list_id" \
        --arg task "$task_id" --arg owner "${KARIMO_CLICKUP_OWNER:-$(cfg mentions.fallback_user_id)}" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg origin "$origin" \
        '{version: 1, prd_slug: $slug, origin: $origin, space_id: $space, folder_id: $folder,
          list_id: $list, prd_task_id: $task,
          owner_user_id: (if $owner == "" then null else ($owner | tonumber) end),
          tasks: {}, created_at: $now}' > "$(link_file "$slug")"
    echo "Linked PRD $slug to ClickUp task $task_id"
}

prd_sync() {
    local slug="$1" task_id
    task_id="$(link_get "$slug" .prd_task_id)"
    [ -n "$task_id" ] || { api_fail "PRD $slug has no clickup.json"; return; }
    prd_description "$slug" | J -Rs '{markdown_content: .}' | api PUT "/task/$task_id" > /dev/null
}

# ---- Tasks -------------------------------------------------------------------

# Build the create/update payload from one parsed task (stdin)
task_payload() {
    J -c --arg slug "$1" '
        def bullets($x): if ($x // []) | length == 0 then "" else ($x | map("- " + .) | join("\n")) end;
        {
            name: ("[" + .id + "] " + (.title // "Untitled")),
            markdown_content: ([
                (.description // ""),
                (if (.success_criteria // []) | length > 0 then "**Success criteria**\n" + bullets(.success_criteria) else empty end),
                (if (.files_affected // []) | length > 0 then "**Files affected**\n" + bullets(.files_affected) else empty end),
                ("**Complexity:** " + (.complexity // "?") + (if .wave then " | **Wave:** " + .wave else "" end)
                    + (if (.depends_on // []) | length > 0 then " | **Depends on:** " + (.depends_on | join(", ")) else "" end)),
                ("---\nManaged by KARIMO. PRD " + $slug + ", task " + .id + ". Do not rename the [" + .id + "] prefix.")
            ] | map(select(. != "")) | join("\n\n")),
            tags: (["karimo", "prd:" + $slug] + (if .wave then ["wave:" + .wave] else [] end))
        }'
}

# All tasks in the PRD list, across pages, as {name, id, custom_id} lines
list_tasks() {
    local list_id="$1" page=0 out count
    while :; do
        out=$(api GET "/list/$list_id/task?include_closed=true&subtasks=true&page=$page") || return $?
        printf '%s' "$out" | J -c '.tasks[] | {name, id, custom_id}'
        count=$(printf '%s' "$out" | J -r '.tasks | length')
        [ "$count" -ge 100 ] || return 0
        page=$((page + 1))
    done
}

tasks_sync() {
    local slug="$1" file list_id existing karimo_user created="" task id cu_id payload out
    file="$(prd_dir "$slug")/tasks.yaml"
    [ -f "$file" ] || { api_fail "no tasks.yaml for PRD $slug"; return; }
    list_id="$(link_get "$slug" .list_id)"
    [ -n "$list_id" ] || { api_fail "PRD $slug has no clickup.json"; return; }
    karimo_user="$(cfg karimo_user_id)"
    existing=$(list_tasks "$list_id") || return $?

    local parsed
    parsed=$(tasks_jsonl "$file")
    while IFS= read -r task; do
        [ -n "$task" ] || continue
        id=$(printf '%s' "$task" | J -r .id)
        payload=$(printf '%s' "$task" | task_payload "$slug") || { api_fail "cannot build task $id"; return; }
        cu_id="$(link_get "$slug" ".tasks[\"$id\"].clickup_task_id")"
        if [ -z "$cu_id" ]; then
            # An interrupted run may have created it without recording the mapping
            cu_id=$(printf '%s\n' "$existing" | J -r --arg p "[$id] " 'select(.name | startswith($p)) | .id' | head -1)
        fi
        if [ -n "$cu_id" ]; then
            printf '%s' "$payload" | J 'del(.tags)' | api PUT "/task/$cu_id" > /dev/null || return $?
            link_update "$slug" '.tasks[$id] = ((.tasks[$id] // {}) + {clickup_task_id: $cu})' --arg id "$id" --arg cu "$cu_id"
        else
            out=$(printf '%s' "$payload" \
                | J --arg status "$(status_name todo)" --arg user "$karimo_user" \
                    '. + {status: $status} + (if $user == "" then {} else {assignees: [$user | tonumber]} end)' \
                | api POST "/list/$list_id/task") || return $?
            cu_id=$(printf '%s' "$out" | J -r .id)
            link_update "$slug" '.tasks[$id] = {clickup_task_id: $cu, custom_id: $custom}' \
                --arg id "$id" --arg cu "$cu_id" --argjson custom "$(printf '%s' "$out" | J -c '.custom_id // null')"
            created="$created $id"
        fi
    done <<< "$parsed"

    [ "$(cfg sync.create_dependencies true)" = "true" ] || return 0
    local dep dep_cu
    while IFS= read -r task; do
        [ -n "$task" ] || continue
        id=$(printf '%s' "$task" | J -r .id)
        case " $created " in *" $id "*) ;; *) continue ;; esac
        cu_id="$(clickup_task_id "$slug" "$id")"
        for dep in $(printf '%s' "$task" | J -r '(.depends_on // [])[]'); do
            dep_cu="$(clickup_task_id "$slug" "$dep")"
            [ -n "$dep_cu" ] || continue
            J -n --arg d "$dep_cu" '{depends_on: $d}' | api POST "/task/$cu_id/dependency" > /dev/null || return $?
        done
    done <<< "$parsed"
}

set_status() {
    local slug="$1" target="$2" state="$3" key desired task_id out live type
    key=$(state_key "$state") || { warn "unknown state '$state', not synced"; return 0; }
    desired="$(status_name "$key")"
    task_id="$(clickup_task_id "$slug" "$target")"
    [ -n "$task_id" ] || { warn "no ClickUp task for $slug/$target, not synced"; return 0; }
    out=$(api GET "/task/$task_id") || return $?
    live=$(printf '%s' "$out" | J -r '.status.status | ascii_downcase')
    type=$(printf '%s' "$out" | J -r '.status.type')
    [ "$live" = "$(echo "$desired" | tr '[:upper:]' '[:lower:]')" ] && return 0
    J -n --arg s "$desired" '{status: $s}' | api PUT "/task/$task_id" > /dev/null || return $?
    # Completion comes from the merged PR, so an early manual close is undone (D-18)
    # Blocked can be a done-type status in ClickUp, so it never counts as completion
    local blocked_name complete_name
    blocked_name=$(status_name blocked | tr '[:upper:]' '[:lower:]')
    complete_name=$(status_name complete | tr '[:upper:]' '[:lower:]')
    if [ "$key" != "complete" ] && [ "$live" != "$blocked_name" ] \
        && { [ "$live" = "$complete_name" ] || [ "$type" = "closed" ]; }; then
        J -n --arg s "$desired" '{comment_text: ("Completion is tracked by KARIMO from the merged PR. Status restored to " + $s + "."), notify_all: false}' \
            | api POST "/task/$task_id/comment" > /dev/null || return $?
    fi
}

comment_allowed() {
    local level="$1" setting
    setting="$(cfg sync.progress_comments milestones)"
    case "$level:$setting" in
        always:*) return 0 ;;
        milestone:all|milestone:milestones) return 0 ;;
        progress:all) return 0 ;;
        *) return 1 ;;
    esac
}

post_comment() {
    local slug="$1" target="$2" file="" level="milestone" task_id
    shift 2
    while [ $# -gt 0 ]; do
        case "$1" in
            --file) file="${2:-}"; shift 2 ;;
            --level) level="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    comment_allowed "$level" || return 0
    if [ -z "${KARIMO_CLICKUP_REPLAY:-}" ]; then
        [ -f "$file" ] || die "comment: file not found: $file"
        OUTBOX_TEXT=$(tr -d '\r' < "$file")
    fi
    task_id="$(clickup_task_id "$slug" "$target")"
    [ -n "$task_id" ] || { warn "no ClickUp task for $slug/$target, not synced"; return 0; }
    printf '%s' "$OUTBOX_TEXT" | J -Rs '{comment_text: ., notify_all: false}' | api POST "/task/$task_id/comment" > /dev/null
}

record_pr() {
    local slug="$1" target="$2" url="$3" task_id
    task_id="$(clickup_task_id "$slug" "$target")"
    [ -n "$task_id" ] || { warn "no ClickUp task for $slug/$target, not synced"; return 0; }
    [ "$(link_get "$slug" ".tasks[\"$target\"].pr_url")" = "$url" ] && return 0
    link_update "$slug" '.tasks[$id].pr_url = $url' --arg id "$target" --arg url "$url"
    # The link matters more than the status, so a status failure must not block it
    if ! set_status "$slug" "$target" pr-open; then
        warn "status for $slug/$target queued for retry: $(api_error)"
        outbox_add "$slug" "$(api_error)" "" set_status "$slug" "$target" pr-open
    fi
    comment_allowed milestone || return 0
    J -n --arg url "$url" '{comment_text: ("Pull request opened: " + $url), notify_all: false}' \
        | api POST "/task/$task_id/comment" > /dev/null
}

cmd_pr_ref() {
    local slug="${1:-}" target="${2:-}" custom id
    [ -n "$slug" ] && [ -n "$target" ] || die "pr-ref: usage: pr-ref <slug> <task_id>"
    enabled || return 0
    [ "$(cfg sync.link_prs true)" = "true" ] || return 0
    custom="$(link_get "$slug" ".tasks[\"$target\"].custom_id")"
    id="$(clickup_task_id "$slug" "$target")"
    if [ -n "$custom" ]; then
        echo "[$custom]"
    elif [ -n "$id" ]; then
        echo "[CU-$id]"
    fi
}
