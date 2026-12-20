#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export TANDEMTYPE_ROOT="$PWD"
export TANDEMTYPE_TEST_DIR
TANDEMTYPE_TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TANDEMTYPE_TEST_DIR"' EXIT
export TANDEMTYPE_PROFILE="${TANDEMTYPE_PROFILE:-debug}"
build=(cargo build --locked)
if [[ $TANDEMTYPE_PROFILE == release ]]; then build+=(--release); fi
if [[ ${1:-} == --pipes ]]; then
    export TANDEMTYPE_TEST_PIPE_DIR="$TANDEMTYPE_TEST_DIR"
    mkfifo "$TANDEMTYPE_TEST_DIR/in" "$TANDEMTYPE_TEST_DIR/out"
    "${build[@]}" --features test-pipes
else
    unset TANDEMTYPE_TEST_PIPE_DIR
    "${build[@]}"
fi
export XDG_RUNTIME_DIR="$TANDEMTYPE_TEST_DIR"
python3 tests/build.py
python3 tests/stdio.py
run_editor() {
    local role="$1"
    mkdir "$TANDEMTYPE_TEST_DIR/$role"
    export XDG_STATE_HOME="$TANDEMTYPE_TEST_DIR/$role"
    export NVIM_LOG_FILE="$XDG_STATE_HOME/nvim.log"
    timeout 30s nvim --clean --headless -i NONE -n -l tests/pair.lua "$role" > "$TANDEMTYPE_TEST_DIR/$role.log" 2>&1
}
run_editor host &
host=$!
run_editor guest &
guest=$!
rc=0
wait "$host" || rc=1
wait "$guest" || rc=1
cat "$TANDEMTYPE_TEST_DIR/host.log" "$TANDEMTYPE_TEST_DIR/guest.log"
if grep -Eq '(^Error |E[0-9]+:)' "$TANDEMTYPE_TEST_DIR/"*.log; then rc=1; fi
if [[ $rc == 0 ]]; then
    export XDG_STATE_HOME="$TANDEMTYPE_TEST_DIR" NVIM_LOG_FILE="$TANDEMTYPE_TEST_DIR/presence.log"
    timeout 30s nvim --clean --headless -i NONE -n -l tests/presence.lua
fi
exit "$rc"
