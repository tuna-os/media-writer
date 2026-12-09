#!/bin/bash
# mac-move-import.sh — the Linux side of "move this Mac to Linux"
# (docs/MIGRATION.md, "How Linux imports the box"), against a moving box
# that a macOS runner wrote (mac-move-export-box.sh).
#
# It loop-mounts the raw exFAT box image with the kernel exfat driver and
# runs the wootc importers from windows/payload/migration, unchanged, in a
# privileged Fedora container, with the box at /run/wootc/host:
#   wootc-mount-user-dirs   folders (bind), then the browser, identity and
#                           Office (fonts) importers it starts
#   wootc-convert-dir       copy-in of each folder (D2: the default)
#   wootc-wifi-bridge       the WLAN profile XML to a NetworkManager file
#   wootc-apply-look        WOOTC_DRYRUN=1: no desktop in a container
# Then mac-move-import-check.py compares the home folder with the box
# manifest (tunaos-move.json): sizes and SHA-256 of every file.
#
# Usage: sudo mac-move-import.sh BOX_IMG[.gz]|BOX_DIR [IMAGE]

set -euo pipefail

BOX=${1:?usage: mac-move-import.sh BOX_IMG [IMAGE]}
IMAGE=${2:-registry.fedoraproject.org/fedora:43}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
MIGRATION="$REPO/windows/payload/migration"

work=$(mktemp -d)
loop=""
cleanup() {
    [[ -n "$loop" ]] && umount "$work/box" 2>/dev/null || true
    [[ -n "$loop" ]] && losetup -d "$loop" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

if [[ -d "$BOX" ]]; then
    # A box folder (local runs without root): no loop device, no exFAT.
    mnt=$(cd "$BOX" && pwd)
else
    [[ $EUID -eq 0 ]] || { echo "a box image needs root (losetup, mount)" >&2; exit 2; }
    mnt="$work/box"
    mkdir -p "$mnt"
    img="$BOX"
    if [[ "$BOX" == *.gz ]]; then
        img="$work/box.img"
        gzip -dc "$BOX" > "$img"
    fi
    loop=$(losetup --find --show "$img")
    blkid "$loop"
    [[ "$(blkid -o value -s TYPE "$loop")" == exfat ]] || { echo "the box is not exFAT" >&2; exit 1; }
    [[ "$(blkid -o value -s LABEL "$loop")" == TUNABOX ]] || { echo "the box label is not TUNABOX" >&2; exit 1; }
    mount -t exfat -o uid=0,gid=0,fmask=0022,dmask=0022 "$loop" "$mnt"
fi
ls -la "$mnt"

podman run --rm --privileged \
    -v "$mnt:/run/wootc/host" \
    -v "$MIGRATION:/scripts:ro" \
    -v "$REPO/windows/app/data/app-flatpaks.json:/usr/lib/wootc/migration/lib/app-flatpaks.json:ro" \
    -v "$HERE/mac-move-import-check.py:/check.py:ro" \
    "$IMAGE" bash -c '
set -Eeuo pipefail
dnf install -y -q rsync python3 util-linux jq fontconfig findutils >/dev/null
install -m755 /scripts/wootc-* /usr/local/bin/
install -D -m644 /scripts/lib/wootc_import_safety.py /usr/local/lib/wootc/wootc_import_safety.py
mkdir -p /usr/lib/wootc/plugins.d && cp -a /scripts/plugins.d/* /usr/lib/wootc/plugins.d/
mountpoint -q /run/wootc/host || mount --bind /run/wootc/host /run/wootc/host

# The Linux account. Its name matches the box profile, as the installer
# makes it from the Mac short name.
useradd -m -u 1000 -c "Mo Ver" mover
H=/home/mover
# Empty browser targets, as a fresh desktop image has them.
install -d -o mover -g mover "$H/.mozilla" "$H/.mozilla/firefox" "$H/.config" "$H/.config/google-chrome" "$H/.config/google-chrome/Default"

echo "== wootc-mount-user-dirs"
bash /usr/local/bin/wootc-mount-user-dirs 2>&1 | tee /tmp/mount-user-dirs.log || true
for f in Documents Pictures Downloads Music Videos Desktop; do
    mountpoint -q "$H/$f" && echo "bridged: $f" || echo "NOT bridged: $f"
done

echo "== copy-in (D2): wootc-convert-dir for each folder"
for f in Documents Pictures Downloads Music Videos Desktop; do
    bash /usr/local/bin/wootc-convert-dir mover "$f" >/tmp/convert-$f.log 2>&1 || { cat /tmp/convert-$f.log; true; }
done

echo "== wootc-wifi-bridge"
WOOTC_WIFI_DST=/etc/NetworkManager/system-connections bash /usr/local/bin/wootc-wifi-bridge 2>&1 | tee /tmp/wifi.log || true

echo "== wootc-apply-look (dry run)"
WOOTC_DRYRUN=1 WOOTC_SLURP_DIR=/run/wootc/host/wootc/install/slurp WOOTC_LOOK_MARKER=/tmp/look-marker \
    XDG_CURRENT_DESKTOP=GNOME HOME=$H USER=mover bash /usr/local/bin/wootc-apply-look > /tmp/look.txt 2>&1 || true
cat /tmp/look.txt

echo "== identity scan"
WOOTC_HOST=/run/wootc/host python3 /usr/local/bin/wootc-identity scan mover | tee /tmp/identity.json || true

echo "== check against the box manifest"
python3 /check.py /run/wootc/host mover
'
