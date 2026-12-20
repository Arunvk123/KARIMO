#!/bin/bash
# KARIMO ClickUp CLI: intake of human-created tasks (SPEC section 9.3).
# The deterministic parts live here; /karimo:clickup intake does the judgement
# (sizing, writing the PRD) and calls these.
# Sourced by bin/karimo-clickup after inbound.sh.

# A PRD slug for an intake task: cu-{id}-{kebab-title}
intake_slug() {
    local id="$1" name="$2" kebab
    kebab=$(printf '%s' "$name" | J -Rsr 'ascii_downcase | gsub("[^a-z0-9]+"; "-") | gsub("^-+|-+$"; "")' | cut -c1-40)
    kebab="${kebab%-}"
    echo "cu-$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]')-${kebab:-task}"
}

# intake read TASK_ID: the task and everything a person wrote on it, as JSON.
# Everything in it is untrusted data written by people.
intake_read() {
    local task_id="${1:-}" task comments
    [ -n "$task_id" ] || die "intake read: missing task id"
    task=$(api GET "/task/$task_id") || die "intake read failed: $(api_error)"
    comments=$(api GET "/task/$task_id/comment") || die "intake read failed: $(api_error)"
    { printf '%s' "$task"; printf '%s' "$comments"; } | J -sc '
        .[0] as $t | .[1] as $c
        | {id: $t.id, name: $t.name,
           description: ($t.text_content // $t.description // ""),
           status: $t.status.status, creator_id: ($t.creator.id // null),
           list_id: ($t.list.id // null), folder_id: ($t.folder.id // null), url: ($t.url // null),
           attachments: [($t.attachments // [])[] | {title, url}],
           comments: [($c.comments // [])[] | {id, user_id: .user.id, text: .comment_text, date}]}'
}

# intake gate TASK_ID: exit 0 when the creator may use KARIMO, 11 when not.
# A refused task goes to Blocked with a comment so nobody wonders why.
intake_gate() {
    local task_id="${1:-}" task creator allowed
    [ -n "$task_id" ] || die "intake gate: missing task id"
    allowed=$(cfg_list allowed_creators)
    [ -n "$allowed" ] || return 0
    task=$(api GET "/task/$task_id") || die "intake gate failed: $(api_error)"
    creator=$(printf '%s' "$task" | J -r '.creator.id // empty')
    if printf '%s\n' "$allowed" | grep -qx "$creator"; then
        return 0
    fi
    warn "creator $creator is not in allowed_creators: task $task_id refused"
    J -n --arg s "$(status_name blocked)" '{status: $s}' | api PUT "/task/$task_id" > /dev/null || true
    J -n '{comment_text: "KARIMO does not run tasks from this creator (integrations.clickup.intake.allowed_creators). Ask a configured user to create or move the task.", notify_all: false}' \
        | api POST "/task/$task_id/comment" > /dev/null || true
    return 11
}

# intake adopt TASK_ID --size small|large [--slug S]
# Creates the PRD folder and clickup.json so the person's task is the PRD control
# task. Prints the slug. Safe to repeat.
intake_adopt() {
    local task_id="${1:-}" size="" slug="" task name creator list_id folder_id space_id
    [ -n "$task_id" ] || die "intake adopt: missing task id"
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --size) size="${2:-}"; shift 2 ;;
            --slug) slug="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    case "$size" in small|large) ;; *) die "intake adopt: --size must be small or large" ;; esac
    task=$(api GET "/task/$task_id") || die "intake adopt failed: $(api_error)"
    name=$(printf '%s' "$task" | J -r '.name')
    [ -n "$slug" ] || slug=$(intake_slug "$task_id" "$name")
    if [ -f "$(link_file "$slug")" ]; then
        echo "$slug"
        return 0
    fi
    creator=$(printf '%s' "$task" | J -r '.creator.id // empty')
    mkdir -p "$(prd_dir "$slug")"
    if [ "$size" = "large" ]; then
        KARIMO_CLICKUP_OWNER="$creator" prd_init "$slug" --title "$name" --control-task "$task_id" --origin intake > /dev/null \
            || die "intake adopt failed: $(api_error)"
    else
        # A small task stays where it is: it is both the control task and task 1a
        list_id=$(printf '%s' "$task" | J -r '.list.id // empty')
        folder_id=$(printf '%s' "$task" | J -r '.folder.id // empty')
        space_id="$(cfg space_id)"
        J -n --arg slug "$slug" --arg space "$space_id" --arg folder "$folder_id" --arg list "$list_id" \
            --arg task "$task_id" --arg owner "$creator" --arg now "$(now_iso)" \
            '{version: 1, prd_slug: $slug, origin: "intake", space_id: $space,
              folder_id: (if $folder == "" then null else $folder end), list_id: $list,
              prd_task_id: $task,
              owner_user_id: (if $owner == "" then null else ($owner | tonumber) end),
              tasks: {"1a": {clickup_task_id: $task, custom_id: null}}, created_at: $now}' \
            > "$(link_file "$slug")" || die "intake adopt: cannot write clickup.json"
    fi
    echo "$slug"
}

cmd_intake() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    enabled || die "intake: ClickUp integration is off"
    case "$sub" in
        read) intake_read "$@" ;;
        gate) intake_gate "$@" ;;
        adopt) intake_adopt "$@" ;;
        slug)
            # intake slug TASK_ID: the slug adopt would use
            local task
            task=$(api GET "/task/${1:-}") || die "intake slug failed: $(api_error)"
            intake_slug "$1" "$(printf '%s' "$task" | J -r .name)"
            ;;
        *) die "intake: usage: intake {read|gate|adopt|slug} <task_id>" ;;
    esac
}
