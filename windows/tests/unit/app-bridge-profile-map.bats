#!/usr/bin/env bats
# Issue #29: the folder bridge resolved the Windows profile through the
# installer's profile map, but the app/Office/browser loop used its own lookup
# that ignored the map. With more than one Windows profile (or a profile name
# unlike the account) it logged "no Windows profile mapped" and ran no bridge,
# so no session-import record was ever written. Both loops must agree.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    STUBDIR="$T/bin"; mkdir -p "$STUBDIR"
    printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
    if ! "$STUBDIR/.probe" 2>/dev/null; then
        STUBDIR="$HOME/.cache/wootc-bats-app-bridge.$$"; mkdir -p "$STUBDIR"
        printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
        "$STUBDIR/.probe" 2>/dev/null || { echo "FATAL: no executable stub dir" >&2; return 1; }
    fi
    ME=$(id -un)
    export CALLS="$T/calls" ME
    export WOOTC_HOST="$T/private/wootc-host" WOOTC_HOME_ROOT="$T/home"
    export WOOTC_PROFILE_MAP="$T/profile-map.tsv"
    HOMEDIR="$WOOTC_HOME_ROOT/$ME"; export HOMEDIR
    mkdir -p "$WOOTC_HOST/Users/Alice Smith/Documents" "$WOOTC_HOST/Users/Bob/Documents" "$HOMEDIR"
    printf 'Alice Smith\t%s\n' "$ME" >"$WOOTC_PROFILE_MAP"
    printf '#!/bin/bash\n' >"$STUBDIR/mount"
    printf '#!/bin/bash\n' >"$STUBDIR/umount"
    printf '#!/bin/bash\n[[ "${*: -1}" == */wootc-host ]]\n' >"$STUBDIR/mountpoint"
    printf '#!/bin/bash\n[[ "$1 $2" == "passwd $ME" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\n' >"$STUBDIR/getent"
    printf '#!/bin/bash\nprintf "detect %%s|%%s\\n" "$1" "$2" >> "$CALLS"\n' >"$STUBDIR/wootc-detect-apps"
    printf '#!/bin/bash\nprintf "office %%s|%%s\\n" "$1" "$2" >> "$CALLS"\n' >"$STUBDIR/wootc-office-bridge"
    chmod +x "$STUBDIR"/*
    export PATH="$STUBDIR:$PATH"
}

teardown() {
    chmod -R u+rwx "$T" 2>/dev/null || true
    [[ "$STUBDIR" == "$HOME"/.cache/* ]] && rm -rf "$STUBDIR"
    return 0
}

@test "app and Office bridges use the profile the installer mapped to the account" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ -f "$CALLS" ]
    grep -qxF "detect Alice Smith|$ME" "$CALLS"
    grep -qxF "office Alice Smith|$ME" "$CALLS"
    ! grep -q "^detect Bob" "$CALLS"
}
