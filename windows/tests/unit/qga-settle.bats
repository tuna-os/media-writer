#!/usr/bin/env bats
# qga_wait_settled waits out a just-booted guest whose agent keeps stalling
# (runs 48744462617, 48860901034, 48862698637), and never fails the run.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    # shellcheck source=/dev/null
    source "$REPO_ROOT/tests/e2e/lib/qga-transport.sh"
    info() { printf 'INFO %s\n' "$*"; }
    warn() { printf 'WARN %s\n' "$*"; }
    export WOOTC_E2E_SETTLE_PAUSE_S=0
    CALLS="$BATS_TEST_TMPDIR/calls"
    : > "$CALLS"
}

@test "settles after the required run of prompt answers" {
    qga_powershell() { echo x >> "$CALLS"; printf 'Windows_NT\r\n'; }
    run qga_wait_settled 60
    [ "$status" -eq 0 ]
    [[ "$output" == *"Guest agent settled: 6 prompt answers"* ]]
    [ "$(wc -l < "$CALLS")" -eq 6 ]
}

@test "a missed answer restarts the run of prompt answers" {
    qga_powershell() {
        echo x >> "$CALLS"
        [ "$(wc -l < "$CALLS")" -ne 3 ] || return 124
        printf 'Windows_NT\n'
    }
    run qga_wait_settled 60
    [ "$status" -eq 0 ]
    [[ "$output" == *"(1 slow or missed)"* ]]
    [ "$(wc -l < "$CALLS")" -eq 9 ]
}

@test "a guest that never settles warns and returns success" {
    qga_powershell() { return 42; }
    run qga_wait_settled 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN Guest agent still slow after 1s"* ]]
}

@test "the runner settles the guest before its first layer check" {
    E2E="$REPO_ROOT/tests/e2e/run-e2e.sh"
    settle=$(grep -n '^qga_wait_settled$' "$E2E" | cut -d: -f1)
    layer=$(grep -n '^wootc_layer_qga ||' "$E2E" | cut -d: -f1)
    reset=$(grep -n '^reset_oem_attempt$' "$E2E" | cut -d: -f1)
    [ -n "$settle" ] && [ "$settle" -lt "$layer" ] && [ "$layer" -lt "$reset" ]
}
