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

# Run 47550326867: on a BitLocker install the profile is on the unlocked C:,
# not on the host volume, and every helper looked for it on the host volume
# ("Windows profile not found"). Each helper must be given the volume that
# holds the profile it was handed, and the host volume for the installer's
# records. A profile on a second volume under the host stands in for C: here.
@test "helpers read the profile from the volume that holds it and installer records from the host" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    rm -rf "$WOOTC_HOST/Users/Alice Smith" "$WOOTC_HOST/Users/Bob"
    mkdir -p "$WOOTC_HOST/Users/Public" "$WOOTC_HOST/unlocked/Users/Carol/Documents"
    : >"$WOOTC_PROFILE_MAP"
    printf '#!/bin/bash\nprintf "detect %%s|%%s|%%s|%%s\\n" "$1" "$2" "$WOOTC_HOST" "$WOOTC_INSTALL_ROOT" >> "$CALLS"\n' >"$STUBDIR/wootc-detect-apps"
    printf '#!/bin/bash\nprintf "games %%s|%%s\\n" "$1" "$WOOTC_HOST" >> "$CALLS"\n' >"$STUBDIR/wootc-games-bridge"
    chmod +x "$STUBDIR/wootc-detect-apps" "$STUBDIR/wootc-games-bridge"
    printf '#!/bin/bash\n[[ "$1 $2" == "passwd $ME" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\n[[ "$1" == passwd && -z "$2" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\nexit 0\n' >"$STUBDIR/getent"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    echo "$output"; cat "$CALLS"
    grep -qxF "detect Carol|$ME|$WOOTC_HOST/unlocked|$WOOTC_HOST" "$CALLS"
    grep -qxF "games Carol|$WOOTC_HOST/unlocked" "$CALLS"
}

# Run 47663822280: a BitLocker install reads the real C:\Users, where Windows
# leaves its setup account (defaultuser0). Counted as a second person, it
# turned off the one-profile, one-user fallback and no folder was bridged.
@test "Windows' leftover setup account does not count as a second person" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    rm -rf "$WOOTC_HOST/Users/Alice Smith" "$WOOTC_HOST/Users/Bob"
    mkdir -p "$WOOTC_HOST/Users/Docker/Documents" "$WOOTC_HOST/Users/defaultuser0/Documents" "$WOOTC_HOST/Users/WDAGUtilityAccount"
    : >"$WOOTC_PROFILE_MAP"
    printf '#!/bin/bash\n[[ "$1 $2" == "passwd $ME" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\n[[ "$1" == passwd && -z "$2" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\nexit 0\n' >"$STUBDIR/getent"
    printf '#!/bin/bash\necho "mount $*" >> "$CALLS"\n' >"$STUBDIR/mount"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    echo "$output"; cat "$CALLS"
    grep -qxF "mount --bind $WOOTC_HOST/Users/Docker/Documents $HOMEDIR/Documents" "$CALLS"
    grep -qxF "detect Docker|$ME" "$CALLS"
}

@test "with no match among several profiles the bridge names the profiles it saw" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    : >"$WOOTC_PROFILE_MAP"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    echo "$output"
    [[ "$output" == *"Alice Smith"*"Bob"* ]]
}

# Run 47679673795: GNOME's gdm-greeter and rpm-ostree have UIDs of 1000 or
# more on the installed image. Counted as people, they turned off the
# one-profile, one-user fallback, so nothing was bridged.
@test "service accounts with high UIDs do not count as a second person" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    rm -rf "$WOOTC_HOST/Users/Alice Smith" "$WOOTC_HOST/Users/Bob"
    mkdir -p "$WOOTC_HOST/Users/Docker/Documents"
    : >"$WOOTC_PROFILE_MAP"
    printf '#!/bin/bash\necho "mount $*" >> "$CALLS"\n' >"$STUBDIR/mount"
    printf '#!/bin/bash\n[[ "$1 $2" == "passwd $ME" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\nif [[ "$1" == passwd && -z "$2" ]]; then echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"; echo "gdm-greeter:x:60578:60578::/var/lib/gdm:/usr/sbin/nologin"; echo "rpm-ostree:x:60579:60579::/:/sbin/nologin"; fi\nexit 0\n' >"$STUBDIR/getent"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    echo "$output"; cat "$CALLS"
    grep -qxF "mount --bind $WOOTC_HOST/Users/Docker/Documents $HOMEDIR/Documents" "$CALLS"
}

# Run 47686552434: on a BitLocker install Steam sits on the unlocked C:, and the
# Steam bridge was pointed at the host volume, so it found no library.
@test "the Steam bridge reads the unlocked C: on a BitLocker install" {
    printf '#!/bin/bash\nprintf "steam %%s\\n" "$WOOTC_HOST" >> "$CALLS"\n' >"$STUBDIR/wootc-steam-bridge"
    chmod +x "$STUBDIR/wootc-steam-bridge"
    eval "$(sed -n '/^bridge_steam()/,/^}/p' "$ROOT/payload/migration/wootc-mount-user-dirs")"
    sel_on() { return 0; }
    log() { echo "$*"; }
    warn() { echo "$*" >&2; }
    HOST="$WOOTC_HOST"
    BITLOCKER_PROFILES="$T/bitlk"
    bridge_steam
    BITLOCKER_PROFILES=""
    bridge_steam
    [ "$(cat "$CALLS")" = "$(printf 'steam %s\nsteam %s' "$T/bitlk" "$WOOTC_HOST")" ]
}
