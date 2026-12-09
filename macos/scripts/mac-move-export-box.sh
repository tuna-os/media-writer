#!/bin/bash
# mac-move-export-box.sh — the export step of "move this Mac to Linux"
# (docs/MIGRATION.md), after mac-move-rehearsal.sh made TUNABOX on a disk
# image. It fills a fixture home folder, exports it into the mounted box
# with the app's own exporter (tunaos-mac-move export), checks the box, and
# then copies the raw exFAT partition to OUTDIR/box.img.gz for the Linux
# import job.
#
# Usage: mac-move-export-box.sh BIN OUTDIR
#   OUTDIR is the rehearsal OUTDIR: it holds box-info.json.

set -euo pipefail

BIN=${1:?usage: mac-move-export-box.sh BIN OUTDIR}
OUT=${2:?usage: mac-move-export-box.sh BIN OUTDIR}
HERE=$(cd "$(dirname "$0")" && pwd)

fail() { echo "::error::$*" >&2; exit 1; }

info="$OUT/box-info.json"
[[ -f "$info" ]] || fail "no $info: run mac-move-rehearsal.sh first"
box_part=$(jq -r .box "$info")
box_mount=$(jq -r .boxMount "$info")
[[ -d "$box_mount" ]] || fail "TUNABOX is not mounted at $box_mount"

echo "== fixture home"
home="$OUT/home"
rm -rf "$home"
python3 "$HERE/mac-move-fixture-home.py" "$home" "$OUT/request.json"

echo "== sizes of the selected categories"
"$BIN" measure "$OUT/request.json" | tee "$OUT/measure.json"

echo "== export into TUNABOX ($box_mount)"
start=$(date +%s)
"$BIN" export "$OUT/request.json" --box "$box_mount" --profile-json "$OUT/profile.json" | tee "$OUT/export.json"
echo "export took $(( $(date +%s) - start )) s"
cp "$box_mount/tunaos-move.json" "$OUT/tunaos-move.json"

echo "== check the box"
jq -e '.source == "macos" and .profile == "mover" and .mode == "copy-in"' "$OUT/tunaos-move.json" >/dev/null \
    || fail "the manifest is wrong"
for path in "Users/mover/Documents/taxes.txt" "Users/mover/Videos/clip.mov" \
        "Users/mover/AppData/Roaming/Mozilla/Firefox/profiles.ini" \
        "Users/mover/AppData/Local/Google/Chrome/User Data/Default/Bookmarks" \
        "Users/mover/AppData/Local/Microsoft/Windows/Fonts/FixtureSans.ttf" \
        "wootc/install/slurp/slurp.json" "wootc/install/slurp/wallpaper.jpg" \
        "wootc/install/wifi/TunaMove Test.xml" "macos/apps.json"; do
    [[ -f "$box_mount/$path" ]] || fail "missing in the box: $path"
done
# Plain byte copies: macOS must not have written AppleDouble files.
appledouble=$(find "$box_mount/Users" "$box_mount/wootc" "$box_mount/macos" -name '._*' | head -n 5)
[[ -z "$appledouble" ]] || fail "AppleDouble files in the box: $appledouble"
# Each file in the manifest has its size and hash in the box.
python3 - "$box_mount" <<'PY'
import hashlib, json, os, sys
box = sys.argv[1]
manifest = json.load(open(os.path.join(box, "tunaos-move.json")))
for entry in manifest["files"]:
    data = open(os.path.join(box, entry["path"]), "rb").read()
    assert len(data) == entry["size"], entry["path"]
    assert hashlib.sha256(data).hexdigest() == entry["sha256"], entry["path"]
print(f"manifest: {len(manifest['files'])} files match; skipped: {len(manifest['skipped'])}")
PY

echo "== copy the raw box partition for Linux"
sync
diskutil unmount "$box_part" >/dev/null
sudo dd if="/dev/r$box_part" of="$OUT/box.img" bs=1m status=none
sudo chown "$(id -u)" "$OUT/box.img"
ls -l "$OUT/box.img"
gzip -1 -f "$OUT/box.img"
ls -l "$OUT/box.img.gz"
echo "export: OK"
