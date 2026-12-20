#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export COLLAB_ROOT="$PWD"
export COLLAB_TEST_DIR
COLLAB_TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$COLLAB_TEST_DIR"' EXIT
export COLLAB_PROFILE="${COLLAB_PROFILE:-debug}"
build=(cargo build --locked)
if [[ $COLLAB_PROFILE == release ]]; then build+=(--release); fi
if [[ ${1:-} == --pipes ]]; then
    export COLLAB_TEST_PIPE_DIR="$COLLAB_TEST_DIR"
    mkfifo "$COLLAB_TEST_DIR/in" "$COLLAB_TEST_DIR/out"
    "${build[@]}" --features test-pipes
else
    unset COLLAB_TEST_PIPE_DIR
    "${build[@]}"
fi
python3 tests/stdio.py
run_editor() {
    local role="$1"
    mkdir "$COLLAB_TEST_DIR/$role"
    export XDG_RUNTIME_DIR="$COLLAB_TEST_DIR/$role"
    export XDG_STATE_HOME="$XDG_RUNTIME_DIR"
    export NVIM_LOG_FILE="$XDG_RUNTIME_DIR/nvim.log"
    timeout 30s nvim --clean --headless -i NONE -n -l tests/pair.lua "$role" > "$COLLAB_TEST_DIR/$role.log" 2>&1
}
run_editor host &
host=$!
run_editor guest &
guest=$!
rc=0
wait "$host" || rc=1
wait "$guest" || rc=1
cat "$COLLAB_TEST_DIR/host.log" "$COLLAB_TEST_DIR/guest.log"
if grep -Eq '(^Error |E[0-9]+:)' "$COLLAB_TEST_DIR/"*.log; then rc=1; fi
exit "$rc"
