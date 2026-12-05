#!/usr/bin/env bats
# Run 47467283463 (yellowfin:gnome): the deployer installs the bridge helpers
# in /var/usrlocal/bin. That image ships a real /usr/local directory, not the
# usual /usr/local -> ../var/usrlocal link, so the helpers were not on the
# service PATH. wootc-mount-user-dirs found them with `command -v`, so the app,
# Office, developer, identity, browser and Steam bridges were all skipped, with
# no log line. The unit must find its helpers in their install directory even
# when PATH does not name it.
#
# The Windows profile (Docker) differs from the Linux account, and the home is
# fresh: no skel directories.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    STUBDIR="$T/bin"; mkdir -p "$STUBDIR"
    printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
    if ! "$STUBDIR/.probe" 2>/dev/null; then
        STUBDIR="$HOME/.cache/wootc-bats-helper-path.$$"; mkdir -p "$STUBDIR"
        printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
        "$STUBDIR/.probe" 2>/dev/null || { echo "FATAL: no executable stub dir" >&2; return 1; }
    fi
    # The helper directory is NOT on PATH, like /var/usrlocal/bin on yellowfin.
    HELPERDIR="$STUBDIR/helpers"; mkdir -p "$HELPERDIR"
    ME=$(id -un)
    export CALLS="$T/calls" ME
    export WOOTC_HOST="$T/private/wootc-host" WOOTC_HOME_ROOT="$T/home"
    export WOOTC_PROFILE_MAP="$T/no-profile-map.tsv"
    export WOOTC_HELPER_DIR="$HELPERDIR"
    HOMEDIR="$WOOTC_HOME_ROOT/$ME"; export HOMEDIR
    mkdir -p "$WOOTC_HOST/Users/Docker/Documents" "$HOMEDIR"
    printf '#!/bin/bash\n' >"$STUBDIR/mount"
    printf '#!/bin/bash\n' >"$STUBDIR/umount"
    printf '#!/bin/bash\n' >"$STUBDIR/chown"
    printf '#!/bin/bash\n[[ "${*: -1}" == */wootc-host ]]\n' >"$STUBDIR/mountpoint"
    # One real Linux account: `getent passwd` lists it, `getent passwd $ME` finds it.
    printf '#!/bin/bash\nline="$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\n[[ "$1" == passwd ]] || exit 2\n[[ -z "${2:-}" || "$2" == "$ME" ]] && echo "$line"\n' >"$STUBDIR/getent"
    local helper
    for helper in wootc-detect-apps wootc-office-bridge wootc-developer-bridge \
        wootc-import-browser wootc-steam-bridge; do
        printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "$CALLS"\n' "$helper" >"$HELPERDIR/$helper"
    done
    printf '#!/bin/bash\nprintf "wootc-identity %%s\\n" "$*" >> "$CALLS"\n' >"$HELPERDIR/wootc-identity"
    chmod +x "$STUBDIR"/* "$HELPERDIR"/*
    export PATH="$STUBDIR:$PATH"
}

teardown() {
    chmod -R u+rwx "$T" 2>/dev/null || true
    [[ "$STUBDIR" == "$HOME"/.cache/* ]] && rm -rf "$STUBDIR"
    return 0
}

@test "per-user bridges run when their install directory is not on PATH" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    [ -z "$(command -v wootc-detect-apps)" ]
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    [ -f "$CALLS" ]
    grep -qxF "wootc-detect-apps Docker $ME" "$CALLS"
    grep -qxF "wootc-office-bridge Docker $ME" "$CALLS"
    grep -qxF "wootc-developer-bridge Docker $ME" "$CALLS"
    grep -qxF "wootc-identity apply Docker $ME" "$CALLS"
    grep -qxF "wootc-import-browser Docker $ME" "$CALLS"
    grep -qxF "wootc-steam-bridge " "$CALLS"
}

@test "a missing app bridge is reported, not skipped in silence" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    rm -f "$HELPERDIR/wootc-detect-apps" "$HELPERDIR/wootc-steam-bridge"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    [[ "$output" == *"wootc-detect-apps is not installed"* ]]
    [[ "$output" == *"wootc-steam-bridge is not installed"* ]]
}

@test "a helper already on PATH keeps precedence over the install directory" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    printf '#!/bin/bash\nprintf "path-detect %%s\\n" "$*" >> "$CALLS"\n' >"$STUBDIR/wootc-detect-apps"
    chmod +x "$STUBDIR/wootc-detect-apps"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    grep -qxF "path-detect Docker $ME" "$CALLS"
    run grep -c "^wootc-detect-apps " "$CALLS"
    [ "$output" = 0 ]
}

select_off() {  # select_off <category>
    python3 -c 'import json,sys; json.dump({"version":1,"selection":{"Docker":{sys.argv[2]:{"on":False,"items":{}}}}}, open(sys.argv[1],"w"))' \
        "$WOOTC_SELECTION" "$1"
}

@test "an opt-out is honoured when the chooser is found only in the install directory" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    ln -s "$ROOT/payload/migration/wootc-selection" "$HELPERDIR/wootc-selection"
    export WOOTC_SELECTION="$T/migration-selection.json"
    select_off office
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    [[ "$output" == *"office: skipped for $ME"* ]]
    run grep -c "^wootc-office-bridge " "$CALLS"
    [ "$output" = 0 ]
    grep -qxF "wootc-detect-apps Docker $ME" "$CALLS"
}

@test "with no chooser installed, recorded choices skip the gated bridges instead of ignoring them" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    export WOOTC_SELECTION="$T/migration-selection.json"
    select_off office
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    [[ "$output" == *"wootc-selection is not installed"* ]]
    run grep -cE "^(wootc-office-bridge|wootc-developer-bridge|wootc-import-browser|wootc-steam-bridge|wootc-identity) " "$CALLS"
    [ "$output" = 0 ]
}
