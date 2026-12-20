#!/bin/bash
# KARIMO ClickUp CLI: project paths, configuration and helpers.
# Sourced by bin/karimo-clickup. Requires curl and jq; yq is not used.

# jq with Windows CRLF output removed; callers rely on pipefail for its exit code
J() {
    jq "$@" | tr -d '\r'
}

warn() {
    echo "karimo-clickup: $*" >&2
}

die() {
    warn "$*"
    exit 1
}

project_root() {
    if [ -n "${KARIMO_PROJECT_DIR:-}" ]; then
        echo "$KARIMO_PROJECT_DIR"
    else
        git rev-parse --show-toplevel 2>/dev/null || pwd
    fi
}

ROOT="$(project_root)"
CONFIG_FILE="$ROOT/.karimo/config.yaml"

# Read a scalar under integrations.clickup, e.g. cfg statuses.todo "to do"
cfg() {
    local key="$1" default="${2:-}" value=""
    if [ -f "$CONFIG_FILE" ]; then
        value=$(tr -d '\r' < "$CONFIG_FILE" | awk -v want="integrations.clickup.$key" '
            /^[[:space:]]*(#|$)/ { next }
            {
                match($0, /^ */); indent = RLENGTH
                line = substr($0, indent + 1)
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

# Read a list under integrations.clickup, inline [a, b] or "- a" lines; one item per line
cfg_list() {
    local key="${1##*.}"
    [ -f "$CONFIG_FILE" ] || return 0
    tr -d '\r' < "$CONFIG_FILE" | awk -v key="$key" '
        function clean(v) { gsub(/^[ \t"\047]+|[ \t"\047]+$/, "", v); return v }
        inlist {
            if ($0 ~ /^[ \t]*- /) { line = $0; sub(/^[ \t]*- /, "", line); sub(/[ \t]+#.*$/, "", line); if (clean(line) != "") print clean(line); next }
            if ($0 ~ /^[ \t]*(#|$)/) next
            exit
        }
        $0 ~ "^[ \t]*" key ":" {
            v = $0; sub(/^[^:]*:[ \t]*/, "", v); sub(/[ \t]+#.*$/, "", v)
            if (v ~ /^\[/) {
                gsub(/[\[\]]/, "", v); n = split(v, parts, ",")
                for (i = 1; i <= n; i++) if (clean(parts[i]) != "") print clean(parts[i])
                exit
            }
            if (v == "") inlist = 1
        }'
}

enabled() {
    [ "$(cfg enabled false)" = "true" ]
}

# /karimo:plan renames {slug} to {NNN}_{slug}, so accept either
prd_dir() {
    local match
    if [ ! -d "$ROOT/.karimo/prds/$1" ]; then
        for match in "$ROOT"/.karimo/prds/[0-9]*_"$1"; do
            [ -d "$match" ] && { echo "$match"; return; }
        done
    fi
    echo "$ROOT/.karimo/prds/$1"
}

# PRD_{slug}.md, however the folder is numbered
prd_file() {
    local file
    for file in "$(prd_dir "$1")"/PRD_*.md; do
        [ -f "$file" ] && { echo "$file"; return; }
    done
}

link_file() {
    echo "$(prd_dir "$1")/clickup.json"
}

outbox_file() {
    echo "$(prd_dir "$1")/clickup-outbox.jsonl"
}

# A PRD can opt out through .execution_config.json
prd_enabled() {
    local file
    file="$(prd_dir "$1")/.execution_config.json"
    [ -f "$file" ] || return 0
    [ "$(J -r 'if .clickup.enabled == false then "off" else "on" end' "$file" 2>/dev/null)" != "off" ]
}

# Map a KARIMO task or PRD state to a key under integrations.clickup.statuses
state_key() {
    case "$1" in
        pending|queued|ready) echo todo ;;
        running|active) echo in_progress ;;
        pr-open|in-review|needs-revision|awaiting-human|ready-for-merge|merging) echo in_review ;;
        needs-human-review|paused-at-gate|paused-wave-gate|paused-awaiting-response) echo awaiting_response ;;
        blocked|failed|crashed) echo blocked ;;
        merged|done|complete) echo complete ;;
        *) return 1 ;;
    esac
}

status_name() {
    local key="$1" default
    default=$(echo "$key" | tr '_' ' ')
    [ "$key" = "todo" ] && default="to do"
    [ "$key" = "draft" ] && default="in draft"
    cfg "statuses.$key" "$default"
}

# Parse tasks.yaml into one JSON object per task. Handles the format written by
# the reviewer agent: scalars, | blocks, inline lists and "- item" lists.
tasks_jsonl() {
    tr -d '\r' < "$1" | awk '
        # Character loop: gsub replacement strings treat backslashes differently
        # in gawk, mawk and BSD awk
        function esc(s,   out, i, c) {
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\\") out = out "\\\\"
                else if (c == "\"") out = out "\\\""
                else if (c == "\t") out = out "\\t"
                else if (c == "\n") out = out "\\n"
                else out = out c
            }
            return out
        }
        function unquote(s) {
            sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s)
            if (s ~ /^".*"$/) {
                s = substr(s, 2, length(s) - 2)
                gsub(/\\"/, "\"", s)
            } else if (s ~ /^\047.*\047$/) {
                s = substr(s, 2, length(s) - 2)
            }
            return s
        }
        function add_item(s) {
            items[field] = items[field] (items[field] == "" ? "" : ",") "\"" esc(unquote(s)) "\""
        }
        function flush(   k, out, sep) {
            if (!open_item) return
            out = "{"; sep = ""
            for (k in scalars) { out = out sep "\"" k "\":\"" esc(scalars[k]) "\""; sep = "," }
            for (k in blocks) { out = out sep "\"" k "\":\"" esc(blocks[k]) "\""; sep = "," }
            for (k in lists) { out = out sep "\"" k "\":[" items[k] "]"; sep = "," }
            print out "}"
            delete scalars; delete blocks; delete lists; delete items
            open_item = 0
        }
        function take(line, indent,   colon, k, v, n, parts, i) {
            colon = index(line, ":")
            if (colon == 0) return
            k = substr(line, 1, colon - 1)
            v = substr(line, colon + 1)
            sub(/^[ \t]+/, "", v)
            field = k; mode = ""; field_indent = indent; block_indent = ""
            if (v ~ /^[|>][-+]?[ \t]*$/) { mode = "block"; blocks[k] = "" }
            else if (v == "") { mode = "list"; lists[k] = 1; items[k] = "" }
            else if (v ~ /^\[/) {
                lists[k] = 1; items[k] = ""
                sub(/^\[/, "", v); sub(/\][ \t]*$/, "", v)
                n = split(v, parts, ",")
                for (i = 1; i <= n; i++) if (unquote(parts[i]) != "") add_item(parts[i])
            }
            else scalars[k] = unquote(v)
        }
        /^tasks:/ { in_tasks = 1; next }
        !in_tasks { next }
        {
            if ($0 ~ /^[ \t]*$/) {
                if (mode == "block") blocks[field] = blocks[field] "\n"
                next
            }
            match($0, /^ */); indent = RLENGTH
            line = substr($0, indent + 1)
            if (indent == 0 && line !~ /^- /) { flush(); in_tasks = 0; next }
            if (mode == "block" && indent > field_indent) {
                if (block_indent == "") block_indent = indent
                blocks[field] = blocks[field] substr($0, block_indent + 1) "\n"
                next
            }
            if (mode == "list" && indent >= field_indent && line ~ /^- /) {
                add_item(substr(line, 3))
                next
            }
            if (line ~ /^- [A-Za-z_]+:/ && (item_indent == "" || indent == item_indent)) {
                flush()
                open_item = 1
                item_indent = indent
                take(substr(line, 3), indent + 2)
                next
            }
            take(line, indent)
        }
        END { flush() }
    '
}
