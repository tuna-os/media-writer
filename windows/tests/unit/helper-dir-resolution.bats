#!/usr/bin/env bats
# Run 47467283463 (yellowfin:gnome): the deployer installs every helper in
# /var/usrlocal/bin, but that image ships a real /usr/local directory, not the
# usual /usr/local -> ../var/usrlocal link. Every lookup by bare name failed.
# These tests build a fake root with a real, empty usr/local/bin on PATH and
# the helpers only in var/usrlocal/bin (WOOTC_HELPER_DIR), and require each
# caller to find them there.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    MIG="$REPO_ROOT/payload/migration"
    T="$BATS_TEST_TMPDIR"
    FAKE="$T/root"; mkdir -p "$FAKE"
    printf '#!/bin/sh\ntrue\n' >"$FAKE/.probe"; chmod +x "$FAKE/.probe"
    if ! "$FAKE/.probe" 2>/dev/null; then
        FAKE="$HOME/.cache/wootc-bats-helper-dir.$$"; mkdir -p "$FAKE"
        printf '#!/bin/sh\ntrue\n' >"$FAKE/.probe"; chmod +x "$FAKE/.probe"
        "$FAKE/.probe" 2>/dev/null || { echo "FATAL: no executable fake root" >&2; return 1; }
    fi
    mkdir -p "$FAKE/usr/local/bin" "$FAKE/var/usrlocal/bin"
    export WOOTC_HELPER_DIR="$FAKE/var/usrlocal/bin"
    # The real chooser helper, reachable only through the helper directory.
    ln -s "$MIG/wootc-selection" "$WOOTC_HELPER_DIR/wootc-selection"
    export PATH="$FAKE/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    export WOOTC_SELECTION="$T/migration-selection.json"
}

teardown() {
    chmod -R u+rwx "$T" 2>/dev/null || true
    [[ "$FAKE" == "$HOME"/.cache/* ]] && rm -rf "$FAKE"
    return 0
}

select_off() {  # select_off <category>
    python3 -c 'import json,sys; json.dump({"version":1,"selection":{"Docker":{sys.argv[2]:{"on":False,"items":{}}}}}, open(sys.argv[1],"w"))' \
        "$WOOTC_SELECTION" "$1"
}

@test "fake root: /usr/local is a real directory and holds no helper" {
    [ -d "$FAKE/usr/local" ] && [ ! -L "$FAKE/usr/local" ]
    [ -z "$(PATH="$FAKE/usr/local/bin:/usr/bin:/bin" command -v wootc-selection)" ]
}

@test "apply-look honours an opt-out from a chooser found only in the helper directory" {
    slurp="$T/slurp"; mkdir -p "$slurp"
    printf '{"darkMode":"true"}\n' >"$slurp/slurp.json"
    select_off look
    HOME="$T/home" WOOTC_DRYRUN=1 WOOTC_SLURP_DIR="$slurp" WOOTC_LOOK_MARKER="$T/marker" \
        XDG_CURRENT_DESKTOP=GNOME run bash "$MIG/wootc-apply-look"
    [ "$status" -eq 0 ]
    [[ "$output" == *"look: skipped"* ]]
    [[ "$output" != *"prefer-dark"* ]]
}

@test "apply-look skips when the chooser is not installed but the user recorded choices" {
    rm -f "$WOOTC_HELPER_DIR/wootc-selection"
    slurp="$T/slurp"; mkdir -p "$slurp"
    printf '{"darkMode":"true"}\n' >"$slurp/slurp.json"
    select_off office   # any recorded choice: we cannot read it without the helper
    HOME="$T/home" WOOTC_DRYRUN=1 WOOTC_SLURP_DIR="$slurp" WOOTC_LOOK_MARKER="$T/marker" \
        XDG_CURRENT_DESKTOP=GNOME run bash "$MIG/wootc-apply-look"
    [ "$status" -eq 0 ]
    [[ "$output" == *"wootc-selection is not installed"* ]]
    [[ "$output" != *"prefer-dark"* ]]
}

@test "apply-look migrates when the chooser is not installed and no choice was recorded" {
    rm -f "$WOOTC_HELPER_DIR/wootc-selection"
    slurp="$T/slurp"; mkdir -p "$slurp"
    printf '{"darkMode":"true"}\n' >"$slurp/slurp.json"
    HOME="$T/home" WOOTC_DRYRUN=1 WOOTC_SLURP_DIR="$slurp" WOOTC_LOOK_MARKER="$T/marker" \
        XDG_CURRENT_DESKTOP=GNOME run bash "$MIG/wootc-apply-look"
    [ "$status" -eq 0 ]
    [[ "$output" == *"prefer-dark"* ]]
}

@test "wifi-bridge honours an opt-out from a chooser found only in the helper directory" {
    awk -F: '$3>=1000 && $3<65534 {f=1} END {exit !f}' /etc/passwd || skip "no uid>=1000 account to own a selection"
    src="$T/wifi"; mkdir -p "$src"
    printf '<WLANProfile><name>Home</name></WLANProfile>\n' >"$src/Home.xml"
    select_off wifi
    WOOTC_WIFI_DST="$T/nm" WOOTC_WIFI_STATE="$T/state" run bash "$MIG/wootc-wifi-bridge" "$src"
    [ "$status" -eq 0 ]
    [[ "$output" == *"wifi: skipped"* ]]
    [ ! -e "$src/Home.xml" ]   # an opt-out still destroys the cleartext export
}

@test "welcome opens the dashboard from the helper directory" {
    printf '#!/bin/sh\necho DASHBOARD-OPENED\n' >"$WOOTC_HELPER_DIR/wootc-manifest-gui"
    chmod +x "$WOOTC_HELPER_DIR/wootc-manifest-gui"
    HOME="$T/home" run bash "$MIG/wootc-welcome"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DASHBOARD-OPENED"* ]]
}

@test "every installed desktop entry starts its program by absolute path" {
    local f exec bad=""
    for f in "$MIG"/*.desktop; do
        exec=$(sed -n 's/^Exec=//p' "$f" | head -1)
        [[ "$exec" == /var/usrlocal/bin/* ]] || bad+=" ${f##*/}:$exec"
    done
    [ -z "$bad" ] || { echo "bare Exec=:$bad"; false; }
}

@test "every shell script that looks up a wootc helper by name adds the helper directory" {
    local f bad=""
    for f in "$MIG"/wootc-*; do
        [[ -f "$f" && "$f" != *.* ]] || continue
        head -1 "$f" | grep -q 'bash\|/sh' || continue
        if grep -Eq 'command -v wootc-|^[[:space:]]*(exec[[:space:]]+)?wootc-[a-z-]+[[:space:]"]' "$f" \
            && ! grep -q 'WOOTC_HELPER_DIR' "$f"; then
            bad+=" ${f##*/}"
        fi
    done
    [ -z "$bad" ] || { echo "no helper directory on PATH:$bad"; false; }
}
