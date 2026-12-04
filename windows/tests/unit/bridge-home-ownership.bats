#!/usr/bin/env bats
# Issue #73: wootc-mount-user-dirs runs as root. On a home with no ~/.config
# (an image whose /etc/skel has none), its Windows-drive bookmark did
# `mkdir -p ~/.config/gtk-3.0` and chowned only gtk-3.0, so ~/.config stayed
# root-owned. Every per-user import after it then failed: apps, Office, fonts,
# SSH, picture, browsers and apply-look. Each directory the unit creates in a
# home must be given to the home's owner.
#
# The test runs unprivileged, so a chown stub records what the unit hands
# over. The Windows profile name (Docker) differs from the Linux account, as
# in the E2E run that found the bug.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    STUBDIR="$T/bin"; mkdir -p "$STUBDIR"
    printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
    if ! "$STUBDIR/.probe" 2>/dev/null; then
        STUBDIR="$HOME/.cache/wootc-bats-home-owner.$$"; mkdir -p "$STUBDIR"
        printf '#!/bin/sh\ntrue\n' >"$STUBDIR/.probe"; chmod +x "$STUBDIR/.probe"
        "$STUBDIR/.probe" 2>/dev/null || { echo "FATAL: no executable stub dir" >&2; return 1; }
    fi
    ME=$(id -un)
    export CHOWNED="$T/chowned" ME
    export WOOTC_HOST="$T/private/wootc-host" WOOTC_HOME_ROOT="$T/home"
    export WOOTC_PROFILE_MAP="$T/profile-map.tsv"
    HOMEDIR="$WOOTC_HOME_ROOT/$ME"; export HOMEDIR
    mkdir -p "$WOOTC_HOST/Users/Docker/Documents" "$HOMEDIR"
    printf 'Docker\t%s\n' "$ME" >"$WOOTC_PROFILE_MAP"
    printf '#!/bin/bash\n' >"$STUBDIR/mount"
    printf '#!/bin/bash\n' >"$STUBDIR/umount"
    printf '#!/bin/bash\n[[ "${*: -1}" == */wootc-host ]]\n' >"$STUBDIR/mountpoint"
    printf '#!/bin/bash\n[[ "$1 $2" == "passwd $ME" ]] && echo "$ME:x:$(id -u):$(id -g)::$HOMEDIR:/bin/bash"\n' >"$STUBDIR/getent"
    # Record every path the unit hands to the home's owner.
    cat >"$STUBDIR/chown" <<'EOF'
#!/bin/bash
for a in "$@"; do
    case "$a" in --) ;; -*) ;; *) [[ "$a" == "$HOMEDIR"/* ]] && printf '%s\n' "$a" >>"$CHOWNED" ;; esac
done
exit 0
EOF
    chmod +x "$STUBDIR"/*
    export PATH="$STUBDIR:$PATH"
}

teardown() {
    chmod -R u+rwx "$T" 2>/dev/null || true
    [[ "$STUBDIR" == "$HOME"/.cache/* ]] && rm -rf "$STUBDIR"
    return 0
}

@test "every directory the bridge creates in a home without ~/.config goes to the home's owner" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    [ ! -e "$HOMEDIR/.config" ]
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    # The bookmark parents exist, so the bookmark code ran.
    [ -d "$HOMEDIR/.config" ]
    [ -d "$HOMEDIR/.local/share" ]
    local d rel missing=""
    while IFS= read -r d; do
        rel="${d#"$HOMEDIR"/}"
        # The known folders are bind-mount points: the Windows folder covers them.
        case "$rel" in Documents|Pictures|Downloads|Music|Videos|Desktop) continue ;; esac
        grep -qxF "$d" "$CHOWNED" 2>/dev/null || missing+=" $rel"
    done < <(find "$HOMEDIR" -mindepth 1 -type d)
    [ -z "$missing" ] || { echo "left with the creator's owner:$missing"; return 1; }
}

@test "a directory that already exists in the home is not handed over again" {
    [ "$(id -u)" -ge 1000 ] || skip "needs a uid >= 1000 account"
    mkdir -p "$HOMEDIR/.config"
    run bash "$ROOT/payload/migration/wootc-mount-user-dirs"
    [ "$status" -eq 0 ]
    ! grep -qxF "$HOMEDIR/.config" "$CHOWNED"
    grep -qxF "$HOMEDIR/.config/gtk-3.0" "$CHOWNED"
}
