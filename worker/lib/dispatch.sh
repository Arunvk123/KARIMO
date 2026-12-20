#!/bin/bash
# KARIMO worker: shared dispatch core (SPEC section 10).
# Finds work in ClickUp for each linked repository and runs it in a headless
# Claude Code session. Sourced by karimo-worker.sh; the later Actions and webhook
# triggers reuse it.
#
# Requires bash, jq, curl, git and flock.

WORKER_CONFIG="${KARIMO_WORKER_CONFIG:-/etc/karimo-worker/worker.yaml}"
WORKER_STATE="${KARIMO_WORKER_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/karimo-worker}"

# ---- Logging ----------------------------------------------------------------------

# Tokens never reach a log: ClickUp (pk_), Anthropic (sk-) and GitHub tokens
mask() {
    sed -E 's/pk_[A-Za-z0-9_]{6,}/pk_***/g; s/sk-[A-Za-z0-9_-]{8,}/sk-***/g; s/(ghp|gho|ghs|github_pat)_[A-Za-z0-9_]{6,}/\1_***/g'
}

wlog() {
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | mask >&2
}

# ---- Config -----------------------------------------------------------------------

# wcfg worker.claude.binary [default]: read a scalar from worker.yaml
wcfg() {
    local want="$1" default="${2:-}" value=""
    if [ -f "$WORKER_CONFIG" ]; then
        value=$(tr -d '\r' < "$WORKER_CONFIG" | awk -v want="$want" '
            /^[[:space:]]*(#|$)/ { next }
            {
                match($0, /^ */); indent = RLENGTH
                line = substr($0, indent + 1)
                if (line ~ /^- /) next
                colon = index(line, ":")
                if (colon == 0) next
                name = substr(line, 1, colon - 1)
                rest = substr(line, colon + 1)
                while (depth > 0 && indents[depth] >= indent) depth--
                depth++; indents[depth] = indent; names[depth] = name
                path = names[1]
                for (i = 2; i <= depth; i++) path = path "." names[i]
                if (path != want) next
                sub(/^[ \t]+/, "", rest)
                if (rest ~ /^"/) { sub(/^"/, "", rest); sub(/".*$/, "", rest) }
                else { sub(/[ \t]+#.*$/, "", rest); sub(/[ \t]+$/, "", rest) }
                print rest
                exit
            }')
    fi
    echo "${value:-$default}"
}

# One tab-separated line per repo: name path default_branch space_id enabled
worker_repos() {
    tr -d '\r' < "$WORKER_CONFIG" | awk '
        function val(s) { sub(/^[^:]*:[ \t]*/, "", s); sub(/[ \t]+#.*$/, "", s); gsub(/^"|"$/, "", s); return s }
        function flush() {
            if (name != "") printf "%s\t%s\t%s\t%s\t%s\n", name, path, (branch == "" ? "main" : branch), space, (enabled == "" ? "true" : enabled)
            name = path = branch = space = enabled = ""
        }
        /^repos:/ { inrepos = 1; next }
        inrepos && /^[^ \t#-]/ { flush(); inrepos = 0 }
        !inrepos { next }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (line == "" || line ~ /^#/) next
            if (line ~ /^- /) { flush(); line = substr(line, 3) }
            if (line ~ /^name:/) name = val(line)
            else if (line ~ /^path:/) path = val(line)
            else if (line ~ /^default_branch:/) branch = val(line)
            else if (line ~ /^space_id:/) space = val(line)
            else if (line ~ /^enabled:/) enabled = val(line)
        }
        END { flush() }'
}

# ---- ClickUp CLI --------------------------------------------------------------------

# kc REPO_PATH args...: run the repository's karimo-clickup the way a headless session would
kc() {
    local repo="$1" bin
    shift
    bin="$repo/.claude/plugins/karimo/bin/karimo-clickup"
    [ -f "$bin" ] || bin="$(command -v karimo-clickup || true)"
    [ -n "$bin" ] || { wlog "karimo-clickup not found for $repo"; return 127; }
    KARIMO_PROJECT_DIR="$repo" KARIMO_HEADLESS=1 \
        KARIMO_LOCK_TTL_MINUTES="$(wcfg worker.lock_ttl_minutes 240)" bash "$bin" "$@"
}

# ---- Sessions -----------------------------------------------------------------------

live_sessions() {
    local file pid n=0
    mkdir -p "$WORKER_STATE/sessions"
    for file in "$WORKER_STATE"/sessions/*.pid; do
        [ -f "$file" ] || continue
        pid=$(cat "$file" 2>/dev/null)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            n=$((n + 1))
        else
            rm -f "$file"
        fi
    done
    echo "$n"
}

# fail_task REPO TASK_ID MESSAGE: Blocked with the reason, so a person sees it
fail_task() {
    local repo="$1" task_id="$2" message="$3" file
    file=$(mktemp)
    printf '%s\n' "$message" > "$file"
    kc "$repo" block "$task_id" --file "$file" || wlog "could not block task $task_id"
    rm -f "$file"
}

# session_run NAME REPO_PATH BRANCH JOBFILE
# The long-lived part: lock, claim, update the repo, run claude, report.
session_run() {
    local name="$1" repo="$2" branch="$3" job="$4"
    local task_id key kind command sid log_dir log rc claude settings fmt pidfile
    task_id=$(jq -r '.task.id' "$job"); key=$(jq -r '.class.lock_key' "$job")
    kind=$(jq -r '.class.kind' "$job"); command=$(jq -r '.class.command' "$job")
    sid="$(hostname)-$$-$(date +%s)"

    if ! kc "$repo" lock acquire "$key" --pid $$ --session "$sid" --mode remote 2> /dev/null; then
        wlog "$name: $key is busy, leaving task $task_id for a later cycle"
        rm -f "$job"
        return 0
    fi
    mkdir -p "$WORKER_STATE/sessions"
    pidfile="$WORKER_STATE/sessions/$name-$key.pid"
    echo $$ > "$pidfile"
    # shellcheck disable=SC2064
    trap "rm -f '$pidfile' '$job'; kc '$repo' lock release '$key' --session '$sid' > /dev/null 2>&1" EXIT

    kc "$repo" claim "$task_id" --session "$sid"
    rc=$?
    if [ "$rc" -eq 10 ]; then
        wlog "$name: task $task_id is no longer To Do, skipping"
        return 0
    elif [ "$rc" -ne 0 ]; then
        wlog "$name: could not claim $task_id (exit $rc)"
        return 1
    fi

    if [ -n "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        fail_task "$repo" "$task_id" "KARIMO could not start: the working tree of $name on $(hostname) has uncommitted changes. Clean it, then move this task back to To Do."
        return 1
    fi
    if ! { git -C "$repo" fetch -q origin && git -C "$repo" checkout -q "$branch" && git -C "$repo" pull -q --ff-only origin "$branch"; } 2> "$WORKER_STATE/git.err"; then
        fail_task "$repo" "$task_id" "KARIMO could not update $name to origin/$branch on $(hostname): $(mask < "$WORKER_STATE/git.err" | head -c 300). Fix the repository, then move this task back to To Do."
        return 1
    fi

    [ "$kind" = "intake" ] && command="/karimo:clickup intake $task_id --claimed"
    claude="$(wcfg worker.claude.binary claude)"
    settings="$(wcfg worker.claude.settings /etc/karimo-worker/worker-settings.json)"
    fmt="$(wcfg worker.claude.output_format stream-json)"
    log_dir="$(wcfg worker.log_dir "$WORKER_STATE/logs")/$name"
    mkdir -p "$log_dir"
    log="$log_dir/$(date -u +%Y%m%dT%H%M%S)-$task_id.jsonl"

    wlog "$name: running '$command' for task $task_id (session $sid)"
    local args=(-p "$command" --output-format "$fmt")
    [ "$fmt" = "stream-json" ] && args+=(--verbose)
    [ -f "$settings" ] && args+=(--settings "$settings")
    ( cd "$repo" && KARIMO_HEADLESS=1 "$claude" "${args[@]}" ) 2>&1 | mask > "$log"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        wlog "$name: session for $task_id failed (exit $rc), log $log"
        fail_task "$repo" "$task_id" "KARIMO's session failed (exit $rc) while running \`$command\`. Log on $(hostname): $log. Fix the cause, then move this task back to To Do to retry."
        return 1
    fi
    wlog "$name: session for $task_id finished, log $log"
}

launch_session() {
    local name="$1" repo="$2" branch="$3" job="$4"
    if [ -n "${KARIMO_WORKER_FOREGROUND:-}" ]; then
        session_run "$name" "$repo" "$branch" "$job"
        return 0
    fi
    # fd 9 is the repo flock: the session must not keep it
    if command -v setsid > /dev/null 2>&1; then
        setsid nohup "$WORKER_SELF" session "$name" "$repo" "$branch" "$job" > /dev/null 2>&1 9>&- &
    else
        nohup "$WORKER_SELF" session "$name" "$repo" "$branch" "$job" > /dev/null 2>&1 9>&- &
    fi
}

# ---- One repo, one cycle ------------------------------------------------------------

dispatch_repo() {
    local name="$1" repo="$2" branch="$3" space="$4" max live tasks task id class kind key job launched=" " message
    max="$(wcfg worker.max_concurrent_sessions 2)"
    [ -d "$repo/.git" ] || { wlog "$name: $repo is not a git repository"; return 0; }

    mkdir -p "$WORKER_STATE"
    exec 9> "$WORKER_STATE/repo-$name.flock"
    flock -n 9 || { wlog "$name: another cycle is still running"; return 0; }

    kc "$repo" outbox flush > /dev/null 2>&1 || true
    tasks=$(kc "$repo" pickup --space "$space") || { wlog "$name: pickup failed"; return 0; }
    live=$(live_sessions)

    while IFS= read -r task; do
        [ -n "$task" ] || continue
        id=$(printf '%s' "$task" | jq -r .id)
        class=$(kc "$repo" classify "$id") || { wlog "$name: cannot classify $id"; continue; }
        kind=$(printf '%s' "$class" | jq -r .kind)
        key=$(printf '%s' "$class" | jq -r .lock_key)

        if [ "$kind" = "skip" ]; then
            message=$(printf '%s' "$class" | jq -r .reason)
            fail_task "$repo" "$id" "KARIMO has nothing to do here: $message. Create a new task for new work."
            continue
        fi
        case "$launched" in *" $key "*) continue ;; esac
        if kc "$repo" lock status "$key" > /dev/null 2>&1; then
            wlog "$name: $key is in use, task $id waits"
            continue
        fi
        if [ "$live" -ge "$max" ]; then
            wlog "$name: $live sessions running (limit $max), $id waits"
            break
        fi
        mkdir -p "$WORKER_STATE/jobs"
        job="$WORKER_STATE/jobs/$name-$id.json"
        jq -n --argjson task "$task" --argjson class "$class" '{task: $task, class: $class}' > "$job"
        launch_session "$name" "$repo" "$branch" "$job"
        launched="$launched$key "
        live=$((live + 1))
    done < <(printf '%s' "$tasks" | jq -c '.[]')
    exec 9>&-
}

worker_cycle() {
    local retention log_dir name path branch space enabled
    [ -f "$WORKER_CONFIG" ] || { wlog "no worker config at $WORKER_CONFIG"; return 1; }
    while IFS=$'\t' read -r name path branch space enabled; do
        [ -n "$name" ] || continue
        [ "$enabled" = "true" ] || continue
        dispatch_repo "$name" "$path" "$branch" "$space"
    done < <(worker_repos)
    retention="$(wcfg worker.log_retention_days 30)"
    log_dir="$(wcfg worker.log_dir "$WORKER_STATE/logs")"
    [ -d "$log_dir" ] && find "$log_dir" -name '*.jsonl' -mtime "+$retention" -delete 2> /dev/null
    return 0
}

# worker_check: setup problems, before the timer hides them
worker_check() {
    local failed=0 tool name path branch space enabled var bin
    for tool in bash jq curl git flock; do
        command -v "$tool" > /dev/null 2>&1 && echo "OK   $tool" || { echo "FAIL $tool is not installed"; failed=1; }
    done
    if [ -f "$WORKER_CONFIG" ]; then echo "OK   config: $WORKER_CONFIG"; else echo "FAIL config: $WORKER_CONFIG not found"; return 1; fi
    bin="$(wcfg worker.claude.binary claude)"
    command -v "$bin" > /dev/null 2>&1 && echo "OK   claude: $bin" || { echo "FAIL claude: '$bin' not found"; failed=1; }
    [ -f "$(wcfg worker.claude.settings /etc/karimo-worker/worker-settings.json)" ] && echo "OK   settings file" || echo "WARN settings file not found: sessions will run without the allowlist"
    [ -n "${CLICKUP_API_TOKEN:-}" ] && echo "OK   CLICKUP_API_TOKEN is set" || { echo "FAIL CLICKUP_API_TOKEN is not set"; failed=1; }
    if [ -n "${ANTHROPIC_API_KEY:-}" ] || [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then echo "OK   Claude credentials are set"; else echo "FAIL ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN is not set"; failed=1; fi
    [ -n "${GH_TOKEN:-}" ] && echo "OK   GH_TOKEN is set" || echo "WARN GH_TOKEN is not set (gh must be logged in some other way)"
    while IFS=$'\t' read -r name path branch space enabled; do
        [ -n "$name" ] || continue
        if [ ! -d "$path/.git" ]; then echo "FAIL repo $name: $path is not a git repository"; failed=1; continue; fi
        if [ ! -f "$path/.claude/plugins/karimo/bin/karimo-clickup" ]; then echo "FAIL repo $name: KARIMO is not installed in $path"; failed=1; continue; fi
        var=$(KARIMO_PROJECT_DIR="$path" bash "$path/.claude/plugins/karimo/bin/karimo-clickup" check 2>&1) \
            && echo "OK   repo $name: ClickUp link is healthy" \
            || { echo "FAIL repo $name: $(printf '%s' "$var" | grep -m1 FAIL)"; failed=1; }
    done < <(worker_repos)
    return "$failed"
}
