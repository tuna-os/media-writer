#!/usr/bin/env bash
# build-bootstrap-x86_64.sh — build the Intel Mac bootstrap (D4 on #141) and
# extract the files that the macOS app copies onto TUNAESP.
#
# Usage:
#   ./scripts/build-bootstrap-x86_64.sh OUT_DIR [tag]
# Output in OUT_DIR, the TUNAESP tree:
#   EFI/BOOT/BOOTX64.EFI  bootsahi/vmlinuz  bootsahi/initramfs.img
#   bootsahi/bootstrap-release
# Env:
#   FISHERMAN_REPO/REV   which fisherman to build (pinned by default)
#   SKIP_FISHERMAN_BUILD =1 to reuse an already-staged binary
set -euo pipefail

OUT="${1:?usage: $0 OUT_DIR [tag]}"
TAG="${2:-localhost/bootsahi-bootstrap-x86_64:dev}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
CTX="$HERE/bootstrap-x86_64"

FISHERMAN_REPO="${FISHERMAN_REPO:-https://github.com/tuna-os/fisherman}"
FISHERMAN_REV="${FISHERMAN_REV:-$("$HERE/scripts/fisherman-rev.sh")}"
SOURCE_REV=$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown)

echo "==> fisherman: $FISHERMAN_REPO @ ${FISHERMAN_REV:0:12}"
echo "==> output:    $OUT ($TAG)"

install -m 0755 "$HERE/components/bootsahi-agent/bootsahi-agent.sh" "$CTX/bootsahi-agent"
for f in bootsahi-agent-recipe.sh bootsahi-agent-policy.sh bootsahi-agent-device.sh \
	install-config.schema.json trusted-signers.json; do
	install -m 0644 "$HERE/components/bootsahi-agent/$f" "$CTX/$f"
done

if [ "${SKIP_FISHERMAN_BUILD:-0}" = "1" ] && [ -f "$CTX/fisherman" ]; then
	echo "==> Reusing the staged fisherman"
else
	command -v go >/dev/null || { echo "ERROR: go is needed to build fisherman" >&2; exit 1; }
	SRC=$(mktemp -d)
	trap 'rm -rf "$SRC"' EXIT
	git clone --quiet "$FISHERMAN_REPO" "$SRC/fisherman"
	git -C "$SRC/fisherman" checkout --quiet "$FISHERMAN_REV"
	(cd "$SRC/fisherman/fisherman" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
		-o "$CTX/fisherman" ./cmd/fisherman)
	chmod 0755 "$CTX/fisherman"
fi
"$HERE/scripts/fisherman-rev.sh" --check "$CTX/fisherman"

podman build --platform linux/amd64 \
	--build-arg "FISHERMAN_REVISION=$FISHERMAN_REV" \
	--build-arg "BOOTSTRAP_REVISION=$SOURCE_REV" \
	-t "$TAG" "$CTX"

rm -rf "$OUT"
mkdir -p "$OUT"
cid=$(podman create "$TAG" /bin/true)
podman cp "$cid:/out/." "$OUT/"
podman rm -f "$cid" >/dev/null
for f in EFI/BOOT/BOOTX64.EFI bootsahi/vmlinuz bootsahi/initramfs.img bootsahi/bootstrap-release; do
	[ -s "$OUT/$f" ] || { echo "ERROR: $f missing from $OUT" >&2; exit 1; }
done
(cd "$OUT" && find . -type f -print0 | sort -z | xargs -0 sha256sum) >"$OUT.sums"
mv "$OUT.sums" "$OUT/bootsahi/SHA256SUMS"
du -sh "$OUT"/bootsahi/* "$OUT"/EFI/BOOT/BOOTX64.EFI
echo "==> Built the Intel bootstrap in $OUT"
