#!/bin/bash
# KARIMO ClickUp CLI: REST API v2 client.
# The token is passed through a private curl config file so it never appears in
# process arguments, and bodies are always sent from a file because Windows
# mangles non-ASCII text passed as command-line arguments.

API_BASE="${CLICKUP_API_BASE:-https://api.clickup.com/api/v2}"

# api exit codes
API_OK=0
API_TRANSIENT=2   # network, 429 or 5xx: worth retrying later
API_REJECTED=3    # other 4xx: retrying will not help

load_token() {
    local name file
    name="$(cfg token_env CLICKUP_API_TOKEN)"
    CLICKUP_TOKEN="${!name:-}"
    file="${KARIMO_CLICKUP_ENV_FILE:-$HOME/.karimo/clickup.env}"
    if [ -z "$CLICKUP_TOKEN" ] && [ -f "$file" ]; then
        CLICKUP_TOKEN=$(tr -d '\r' < "$file" | sed -n "s/^[[:space:]]*$name=//p" | head -1 | tr -d '"'"'"' ')
    fi
    [ -n "$CLICKUP_TOKEN" ]
}

# Created up front because api usually runs in a subshell, where a variable set
# for the caller would be lost; failures are reported through a file here instead.
API_DIR=$(mktemp -d)
chmod 700 "$API_DIR"
trap 'rm -rf "$API_DIR"' EXIT

api_error() {
    cat "$API_DIR/error" 2>/dev/null
}

api_fail() {
    printf '%s' "$1" > "$API_DIR/error"
    return "${2:-$API_REJECTED}"
}

api_setup() {
    load_token || return 1
    printf 'header = "Authorization: %s"\nheader = "Content-Type: application/json"\n' \
        "$CLICKUP_TOKEN" > "$API_DIR/curl.conf"
}

# api METHOD PATH: request body is read from stdin for POST and PUT.
# Prints the response body. Read failures with api_error.
api() {
    local method="$1" path="$2" code attempt=0 reset now wait
    if ! api_setup; then
        api_fail "no ClickUp token (set $(cfg token_env CLICKUP_API_TOKEN))"
        return
    fi
    local args=(-s -X "$method" -K "$API_DIR/curl.conf" -D "$API_DIR/headers" -o "$API_DIR/response" -w '%{http_code}')
    if [ "$method" = "POST" ] || [ "$method" = "PUT" ]; then
        cat > "$API_DIR/body"
        args+=(--data-binary "@$API_DIR/body")
    fi
    while :; do
        attempt=$((attempt + 1))
        code=$(curl "${args[@]}" "$API_BASE$path" 2>/dev/null) || code=000
        case "$code" in
            2??)
                cat "$API_DIR/response"
                return $API_OK
                ;;
            429)
                reset=$(tr -d '\r' < "$API_DIR/headers" | sed -n 's/^[Xx]-[Rr]ate[Ll]imit-[Rr]eset: *//p' | head -1)
                now=$(date +%s)
                wait=$(( ${reset:-0} - now + 1 ))
                [ "$wait" -gt 0 ] && [ "$wait" -le 60 ] || wait=5
                ;;
            000|5??)
                wait=$((attempt * 2))
                ;;
            *)
                api_fail "HTTP $code on $method $path: $(head -c 200 "$API_DIR/response" 2>/dev/null)"
                return
                ;;
        esac
        if [ "$attempt" -ge "${KARIMO_CLICKUP_MAX_ATTEMPTS:-3}" ]; then
            api_fail "HTTP $code on $method $path after $attempt attempts" "$API_TRANSIENT"
            return
        fi
        sleep "${KARIMO_CLICKUP_RETRY_WAIT:-$wait}"
    done
}
