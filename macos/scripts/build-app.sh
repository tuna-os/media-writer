#!/usr/bin/env bash
# Assembles "Escape Hatch.app" (universal arm64 + x86_64) from the
# Bootsahi Swift package and signs it.
#
#   VERSION=1.2.3 BUILD_NUMBER=45 SIGN_IDENTITY=- scripts/build-app.sh
#
# Inputs (environment):
#   HELPER_DIR     universal tunaos-media-helper, tunaos-media-engine and
#                  tunaos-media-write-medium (default
#                  macos-app/Bootsahi/build/helper, see build-media-helper.sh)
#   VERSION        CFBundleShortVersionString (default 0.0.0)
#   BUILD_NUMBER   CFBundleVersion (default 0)
#   SIGN_IDENTITY  "-" = ad-hoc (default); otherwise a "Developer ID
#                  Application: …" identity in the keychain, signed with the
#                  hardened runtime and a secure timestamp for notarization.
#   OUT            output directory (default macos-app/Bootsahi/build)
#
# Behaviour ported from tuna-os/iso-builder desktop/macos/scripts/build-app.sh
# (Apache-2.0). The Swift product stays "Bootsahi"; the bundle is named and
# displayed "Escape Hatch". Needs Xcode (multi-arch swift build).
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
pkg="$here/macos-app/Bootsahi"
out="${OUT:-$pkg/build}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
helper_dir="${HELPER_DIR:-$out/helper}"
version="${VERSION:-0.0.0}"
build_number="${BUILD_NUMBER:-0}"
identity="${SIGN_IDENTITY:--}"
app="$out/Escape Hatch.app"
helpers=(tunaos-media-helper tunaos-media-engine tunaos-media-write-medium)

for bin in "${helpers[@]}"; do
  [[ -x "$helper_dir/$bin" ]] || { echo "missing $helper_dir/$bin (run scripts/build-media-helper.sh)" >&2; exit 1; }
done

cd "$pkg"
swift_flags=(-c release --arch arm64 --arch x86_64 --product Bootsahi)
swift build "${swift_flags[@]}"
bin_dir="$(swift build "${swift_flags[@]}" --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/Bootsahi" "$app/Contents/MacOS/Bootsahi"
# Bundle.main.url(forAuxiliaryExecutable:) finds the helper in
# Contents/MacOS; the helper finds both engines next to itself.
for bin in "${helpers[@]}"; do
  cp "$helper_dir/$bin" "$app/Contents/MacOS/$bin"
done

# The data files the app reads through AppResources (Bundle.main), never
# through SwiftPM's resource bundle: see Models/AppResources.swift.
for resource in catalog.json supported-models.json; do
  cp "Sources/Bootsahi/Resources/$resource" "$app/Contents/Resources/$resource"
done
cp "$here/LICENSE" "$app/Contents/Resources/LICENSE-GPL-3.0"
cp LICENSE-APACHE-2.0 "$app/Contents/Resources/LICENSE-APACHE-2.0"

cp Packaging/Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"

# Icon from the shared product mark (brand/README.md).
iconset="$out/AppIcon.iconset"
rm -rf "$iconset"
mkdir -p "$iconset"
mark="$here/../brand/icon-192.png"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$mark" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$mark" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$iconset"

# Inner executables first, then the bundle (no --deep: it is deprecated and
# hides which binary failed).
if [[ "$identity" == "-" ]]; then
  sign=(codesign --force --sign -)
else
  sign=(codesign --force --options runtime --timestamp --sign "$identity")
fi
for bin in "${helpers[@]}"; do
  "${sign[@]}" "$app/Contents/MacOS/$bin"
done
"${sign[@]}" --identifier org.tunaos.MediaWriter "$app"
codesign --verify --strict --verbose=2 "$app"

for bin in Bootsahi "${helpers[@]}"; do
  lipo -info "$app/Contents/MacOS/$bin"
done
echo "built $app"
