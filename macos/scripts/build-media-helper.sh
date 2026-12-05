#!/usr/bin/env bash
# Builds the three helper binaries Escape Hatch bundles in
# Contents/MacOS, each a universal (arm64 + x86_64) Mach-O:
#
#   tunaos-media-helper        the protocol CLI the app spawns (../helper,
#                              helper/PROTOCOL.md)
#   tunaos-media-engine        tacklebox cmd/purebuild at helper/go.mod's pin;
#                              the helper runs it for `build` (ISO files)
#   tunaos-media-write-medium  tacklebox's CLI at the same pin; the helper runs
#                              its `write-medium` for `medium` (installer cells)
#
#   scripts/build-media-helper.sh [OUT_DIR]   (default macos-app/Bootsahi/build/helper)
#
# Environment:
#   TACKLEBOX_SRC  a tacklebox checkout to build write-medium from. Default: a
#                  clone at the commit helper/go.mod pins. The pinned module in
#                  the Go module cache cannot build cmd/tacklebox: its go.mod
#                  replaces in-toto-golang with ./third_party/in-toto-golang, a
#                  nested module that module zips leave out.
#
# Behaviour ported from tuna-os/iso-builder desktop/macos/scripts/build-helper.sh
# (Apache-2.0), plus the write-medium engine. Needs Go and lipo (Xcode).
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$here/macos-app/Bootsahi/build/helper}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
helper_src="$(cd "$here/../helper" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

tacklebox="${TACKLEBOX_SRC:-}"
if [[ -z "$tacklebox" ]]; then
  version="$(cd "$helper_src" && go list -m -f '{{.Version}}' github.com/tuna-os/tacklebox)"
  rev="$version"
  # A pseudo-version (v0.1.2-0.20261126161532-29414d553222) ends in the
  # commit's 12-digit abbreviated hash; anything else is a tag.
  if [[ "$version" =~ [.-][0-9]{14}-([0-9a-f]{12})$ ]]; then
    rev="${BASH_REMATCH[1]}"
  fi
  tacklebox="$scratch/tacklebox"
  git clone --quiet --filter=blob:none --no-checkout https://github.com/tuna-os/tacklebox.git "$tacklebox"
  git -C "$tacklebox" checkout --quiet "$rev"
  echo "tacklebox $version = $(git -C "$tacklebox" rev-parse HEAD)"
fi
tacklebox="$(cd "$tacklebox" && pwd)"

for arch in arm64 amd64; do
  mkdir -p "$scratch/$arch"
  (
    cd "$helper_src"
    CGO_ENABLED=0 GOOS=darwin GOARCH=$arch go build -trimpath \
      -o "$scratch/$arch/tunaos-media-helper" ./cmd/tunaos-media-helper
    # build-engine cross-compiles inside tacklebox's own module itself, so it
    # runs for the host (no GOOS/GOARCH in its environment).
    go run ./cmd/build-engine -goos darwin -goarch "$arch" \
      -o "$scratch/$arch/tunaos-media-engine"
    go run ./cmd/build-engine -goos darwin -goarch "$arch" \
      -pkg ./cmd/tacklebox -mod "$tacklebox" -shim=false \
      -o "$scratch/$arch/tunaos-media-write-medium"
  )
done

for bin in tunaos-media-helper tunaos-media-engine tunaos-media-write-medium; do
  lipo -create -output "$out/$bin" "$scratch/arm64/$bin" "$scratch/amd64/$bin"
  lipo -info "$out/$bin"
done
