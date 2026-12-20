#!/bin/bash
# KARIMO polling worker (SPEC section 10): one poll cycle.
# Finds ClickUp tasks assigned to KARIMO, claims them, and runs each in a
# headless Claude Code session. Run it from the systemd timer.
#
#   karimo-worker.sh [cycle]   run one cycle (default)
#   karimo-worker.sh check     check dependencies, credentials and each repo's link
#
# Configuration: /etc/karimo-worker/worker.yaml (override with KARIMO_WORKER_CONFIG).
# Secrets come from the environment, never from the config file.

set -uo pipefail

WORKER_SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
export WORKER_SELF
HERE="$(cd "$(dirname "$WORKER_SELF")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/lib/dispatch.sh"

case "${1:-cycle}" in
    cycle|--once) worker_cycle ;;
    check) worker_check ;;
    session)
        # Internal: the detached session started by a cycle
        shift
        session_run "$@"
        ;;
    help|--help|-h)
        sed -n '2,11p' "$WORKER_SELF" | sed 's/^# \{0,1\}//'
        ;;
    *)
        echo "karimo-worker: unknown command '$1' (cycle, check)" >&2
        exit 1
        ;;
esac
