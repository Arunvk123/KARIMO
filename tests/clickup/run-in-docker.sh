#!/bin/bash
# Run the Linux-only ClickUp tests (worker, flock) in a throwaway container.
# Usage: tests/clickup/run-in-docker.sh [test-script ...]
# Default: the worker test plus the ClickUp CLI unit test.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE="${KARIMO_TEST_IMAGE:-ubuntu:24.04}"
TESTS=("$@")
[ ${#TESTS[@]} -gt 0 ] || TESTS=(tests/clickup/test-worker.sh tests/unit/test-clickup-cli.sh)

# Git Bash on Windows needs a Windows path and no path conversion for the mount
MOUNT="$(cd "$ROOT" && pwd -W 2>/dev/null || pwd)"
MSYS_NO_PATHCONV=1 docker run --rm -v "$MOUNT:/src:ro" "$IMAGE" bash -c '
    set -e
    apt-get update -qq > /dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq curl git util-linux > /dev/null
    cp -r /src /work
    cd /work
    # a Windows checkout may have CRLF line endings
    find . -path ./.git -prune -o -type f \( -name "*.sh" -o -name karimo-clickup \) -exec sed -i "s/\r$//" {} +
    status=0
    for t in "$@"; do
        echo "### $t"
        bash "$t" || status=1
    done
    exit $status
' _ "${TESTS[@]}"
