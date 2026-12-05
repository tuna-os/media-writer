#!/usr/bin/env bats

@test "BitLocker fixture ejects the installer ISO before TPM enrollment" {
    run python3 "$BATS_TEST_DIRNAME/test_bitlocker_eject.py"
    [ "$status" -eq 0 ]
}
