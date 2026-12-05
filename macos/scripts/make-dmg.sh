#!/usr/bin/env bash
# Packs the app into a compressed drag-to-Applications disk image.
#
#   SIGN_IDENTITY=- scripts/make-dmg.sh [APP] [DMG]
#
# Defaults: macos-app/Bootsahi/build/Escape Hatch.app and
# macos-app/Bootsahi/build/TunaOS-Media-Writer-macOS.dmg. Ported from
# tuna-os/iso-builder desktop/macos/scripts/make-dmg.sh (Apache-2.0).
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
build="$here/macos-app/Bootsahi/build"
app="${1:-$build/Escape Hatch.app}"
dmg="${2:-$build/TunaOS-Media-Writer-macOS.dmg}"
identity="${SIGN_IDENTITY:--}"

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
cp -R "$app" "$staging/"
ln -s /Applications "$staging/Applications"

rm -f "$dmg"
# hdiutil occasionally fails with "Resource busy" on CI runners; retry.
for attempt in 1 2 3; do
  if hdiutil create -volname "Escape Hatch" -srcfolder "$staging" -ov -format UDZO "$dmg"; then
    break
  fi
  [[ $attempt == 3 ]] && exit 1
  sleep 5
done

if [[ "$identity" != "-" ]]; then
  codesign --force --timestamp --sign "$identity" "$dmg"
fi
hdiutil verify "$dmg"
echo "built $dmg"
