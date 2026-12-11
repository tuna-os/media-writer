#!/usr/bin/env bash
# dockur.sh — build and run dockur/macos for the Intel VM E2E. Source it.
#
# The container has the shape of the Windows E2E's dockur/windows container
# (windows/tests/e2e/compose.yml): /dev/kvm, /dev/net/tun, NET_ADMIN, the VM
# disk in /storage, and the serial console on the container's stdout
# (dockur's SERIAL default, mon:stdio), which `docker logs` records.
#
# Env:
#   E2E_DIR         macos/tests/e2e-intel
#   MAC_VERSION     dockur VERSION (15, 13, ...)
#   MAC_MODEL       dockur MODEL (default iMacPro1,1, dockur's own default)
#   MAC_DISK_SIZE   dockur DISK_SIZE (default 128G: the 38 GB macOS floor, macOS itself,
#                   TUNAESP, TUNABOX and a 30 GB Linux root must all fit)
#   MAC_RAM_SIZE    dockur RAM_SIZE (default 10G)
#   MAC_STORAGE     host folder for /storage
#   MAC_CONTAINER   container name (default escape-hatch-macos)

: "${MAC_MODEL:=iMacPro1,1}"
: "${MAC_DISK_SIZE:=128G}"
: "${MAC_RAM_SIZE:=10G}"
: "${MAC_CONTAINER:=escape-hatch-macos}"
: "${MAC_SSH_PORT:=2222}"

dockur_pin() { # prints "<repo> <commit>"
	# shellcheck disable=SC1091
	(. "${E2E_DIR:?}/dockur.env" && printf '%s %s\n' "$DOCKUR_REPO" "$DOCKUR_COMMIT")
}

# dockur_build SRC_DIR TAG: clone the pinned source and build its image.
dockur_build() {
	local src="$1" tag="$2" repo commit
	read -r repo commit < <(dockur_pin)
	rm -rf "$src"
	git clone --quiet "$repo" "$src"
	git -C "$src" checkout --quiet "$commit"
	# The Dockerfile uses COPY --exclude from a scratch stage. The BuildKit in
	# the runner's Docker fails on it ("failed to calculate checksum ...
	# /etc/alternatives/awk.1.gz: not found"), so build with a current BuildKit
	# in a buildx container builder.
	docker buildx inspect escape-hatch >/dev/null 2>&1 ||
		docker buildx create --name escape-hatch --driver docker-container >/dev/null
	docker buildx build --builder escape-hatch --load --progress plain -t "$tag" "$src" \
		>"${src}.build.log" 2>&1 || { tail -n 40 "${src}.build.log" >&2; return 1; }
	echo "built $tag from $repo@$commit"
}

# base_key prints the cache key of the primed base image: a hash of the dockur
# commit, VERSION, MODEL, DISK_SIZE and every file that priming uses.
base_key() {
	{
		dockur_pin
		printf 'VERSION=%s\nMODEL=%s\nDISK_SIZE=%s\n' "${MAC_VERSION:?}" "$MAC_MODEL" "$MAC_DISK_SIZE"
		(cd "${E2E_DIR:?}" && find prime -type f -print0 | sort -z | xargs -0 sha256sum)
	} | sha256sum | cut -c1-16
}

# dockur_up IMAGE CUSTOM_PLIST [FIRSTBOOT_SH]: start the VM in the background.
dockur_up() {
	local image="$1" plist="$2" firstboot="${3:-}" extra=()
	if [ -n "$firstboot" ]; then
		extra+=(-v "$firstboot:/run/install/firstboot/launch.sh:ro")
	fi
	# dockur/macos#589 workaround: a Recovery launch script that works without cmp.
	if [ -n "${MAC_RECOVERY_LAUNCH:-}" ]; then
		extra+=(-v "$MAC_RECOVERY_LAUNCH:/run/install/recovery/launch.sh:ro")
	fi
	mkdir -p "${MAC_STORAGE:?}"
	docker rm -f "$MAC_CONTAINER" >/dev/null 2>&1 || true
	docker run -d --name "$MAC_CONTAINER" \
		--device /dev/kvm --device /dev/net/tun --cap-add NET_ADMIN \
		--stop-timeout 300 \
		-p "127.0.0.1:${MAC_SSH_PORT}:22" -p 127.0.0.1:8006:8006 \
		-e VERSION="${MAC_VERSION:?}" -e MODEL="$MAC_MODEL" \
		-e DISK_SIZE="$MAC_DISK_SIZE" -e RAM_SIZE="$MAC_RAM_SIZE" -e CPU_CORES=4 \
		-e MANUAL=N -e MONITOR="telnet:127.0.0.1:7100,server,nowait" \
		-e ARGUMENTS="${MAC_QEMU_ARGUMENTS:-}" \
		-v "$MAC_STORAGE:/storage" \
		-v "$plist:/custom.plist:ro" \
		"${extra[@]}" \
		"$image" >/dev/null
}

# dockur_screenshot OUT.png: the guest screen, through the QEMU monitor.
dockur_screenshot() {
	docker exec "$MAC_CONTAINER" bash -c \
		'exec 3<>/dev/tcp/127.0.0.1/7100 && printf "screendump /storage/screen.ppm\n" >&3 && sleep 3' \
		>/dev/null 2>&1 || return 1
	[ -s "$MAC_STORAGE/screen.ppm" ] || return 1
	python3 -I - "$MAC_STORAGE/screen.ppm" "$1" <<'PY' 2>/dev/null || cp "$MAC_STORAGE/screen.ppm" "${1%.png}.ppm"
import sys, zlib, struct
src, dst = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
parts = data.split(b"\n", 3)
w, h = map(int, parts[1].split())
pixels = parts[3]
rows = b"".join(b"\x00" + pixels[y * w * 3:(y + 1) * w * 3] for y in range(h))
def chunk(t, d):
    c = struct.pack(">I", len(d)) + t + d
    return c + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b"")
open(dst, "wb").write(png)
PY
}
