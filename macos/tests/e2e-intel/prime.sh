#!/usr/bin/env bash
# prime.sh — make the macOS base image of the Intel VM E2E, once per cache key.
#
# dockur/macos installs macOS unattended from Apple's recovery image (slow: an
# hour or more). The first boot adds the E2E harness (prime/make-firstboot.sh):
# SSH with the harness key, sudo for admin, a serial marker. When SSH answers
# and the Darwin probe passes, the guest shuts down, and /storage is packed
# for an ORAS push (the workflow does the push).
#
# Usage: prime.sh WORK_DIR OUT_DIR
# Env: MAC_VERSION (required), MAC_MODEL, MAC_DISK_SIZE, MAC_RAM_SIZE,
#      PRIME_TIMEOUT (seconds for SSH to answer, default 16200)
# Out: OUT_DIR/base.tar.zst.part-*  OUT_DIR/harness_ed25519  OUT_DIR/base.json
#      OUT_DIR/serial.log  OUT_DIR/screens/*.png
set -euo pipefail

WORK="${1:?usage: $0 WORK_DIR OUT_DIR}"
OUT="${2:?usage: $0 WORK_DIR OUT_DIR}"
E2E_DIR=$(cd "$(dirname "$0")" && pwd)
export E2E_DIR
: "${MAC_VERSION:?MAC_VERSION is required}"
: "${PRIME_TIMEOUT:=16200}"
# shellcheck source=macos/tests/e2e-intel/lib/dockur.sh
. "$E2E_DIR/lib/dockur.sh"
# shellcheck source=macos/tests/e2e-intel/lib/mac-ssh.sh
. "$E2E_DIR/lib/mac-ssh.sh"
# shellcheck source=macos/tests/e2e-intel/lib/macos-logs.sh
. "$E2E_DIR/lib/macos-logs.sh"

mkdir -p "$WORK" "$OUT/screens"
MAC_STORAGE="$WORK/storage"
export MAC_STORAGE
KEY=$(base_key)
echo "==> base key $KEY (VERSION=$MAC_VERSION MODEL=$MAC_MODEL DISK_SIZE=$MAC_DISK_SIZE)"

# macOS needs an Intel host CPU here. The hosted pool also has AMD EPYC hosts;
# on one (run 48399965430, AMD EPYC 9V74) OpenCore restarted 265 times and
# macOS never started. Stop at once with a clear reason instead of a stall.
cpu=$(grep -m1 '^vendor_id' /proc/cpuinfo | cut -d: -f2 | tr -d ' ')
echo "==> host CPU: $cpu ($(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2))"
if [ "$cpu" != GenuineIntel ]; then
	echo "::error::this runner has a $cpu CPU; the macOS VM needs an Intel host. Run the job again to draw another runner."
	exit 1
fi

echo "==> Building dockur/macos at the pinned commit"
dockur_build "$WORK/dockur-src" localhost/escape-hatch-dockur-macos:e2e

echo "==> Making the harness key, the first-boot script and the OpenCore config"
rm -f "$OUT/harness_ed25519" "$OUT/harness_ed25519.pub"
ssh-keygen -q -t ed25519 -N '' -C escape-hatch-intel-e2e -f "$OUT/harness_ed25519"
MAC_SSH_KEY="$OUT/harness_ed25519"
export MAC_SSH_KEY
"$E2E_DIR/prime/make-firstboot.sh" "$WORK/dockur-src/src/install/firstboot/launch.sh" \
	"$E2E_DIR/prime/harness.sh" "$OUT/harness_ed25519.pub" >"$WORK/firstboot.sh"
bash -n "$WORK/firstboot.sh"
"$E2E_DIR/prime/make-recovery-launch.sh" "$WORK/dockur-src/src/install/recovery/launch.sh" >"$WORK/recovery-launch.sh"
bash -n "$WORK/recovery-launch.sh"
chmod 0755 "$WORK/recovery-launch.sh"
MAC_RECOVERY_LAUNCH="$WORK/recovery-launch.sh"
export MAC_RECOVERY_LAUNCH
chmod 0755 "$WORK/firstboot.sh"
python3 -I "$E2E_DIR/prime/make-custom-plist.py" "$WORK/dockur-src/assets/config.plist" "$WORK/custom.plist"

echo "==> Starting the unattended macOS $MAC_VERSION install"
rm -rf "$MAC_STORAGE"
dockur_up localhost/escape-hatch-dockur-macos:e2e "$WORK/custom.plist" "$WORK/firstboot.sh"
docker logs -f "$MAC_CONTAINER" >"$OUT/serial.log" 2>&1 &
LOGS_PID=$!
trap 'kill "$LOGS_PID" 2>/dev/null || true' EXIT

start=$SECONDS
next_shot=$((SECONDS + 600))
probe=""
# dockur's installer logs (its launch.sh in Recovery, and Apple's install
# log) are on the 9p share in the container, not on the serial port.
save_install_logs() {
	mkdir -p "$OUT/installstate"
	# docker cp cannot read a tmpfs mount such as /run/shm; tar it out instead.
	docker exec "$MAC_CONTAINER" tar -C /run/shm/installstate -cf - . 2>/dev/null |
		tar -C "$OUT/installstate" -xf - 2>/dev/null || true
}
# A stall: the disk did not grow for STALL_MINUTES and SSH never answered.
# Run 48303005044 sat on the Recovery screen for 3.5 hours after the disk
# stopped at 25G; stop early instead.
: "${STALL_MINUTES:=60}"
last_size=0
last_growth=$SECONDS
while [ $((SECONDS - start)) -lt "$PRIME_TIMEOUT" ]; do
	if probe=$(darwin_probe 2>/dev/null); then
		break
	fi
	probe=""
	if ! docker inspect -f '{{.State.Running}}' "$MAC_CONTAINER" 2>/dev/null | grep -qx true; then
		echo "::error::the dockur container stopped before SSH answered"
		tail -n 60 "$OUT/serial.log"
		exit 1
	fi
	if [ "$SECONDS" -ge "$next_shot" ]; then
		elapsed=$(((SECONDS - start) / 60))
		dockur_screenshot "$OUT/screens/install-${elapsed}min.png" || true
		size=$(du -sk "$MAC_STORAGE" 2>/dev/null | cut -f1)
		echo "    ${elapsed} min: no SSH yet; storage $((size / 1024 / 1024))G"
		next_shot=$((SECONDS + 600))
		save_install_logs
		if [ "${size:-0}" -gt $((last_size + 102400)) ]; then
			last_size=$size
			last_growth=$SECONDS
		elif [ $((SECONDS - last_growth)) -ge $((STALL_MINUTES * 60)) ]; then
			dockur_screenshot "$OUT/screens/stall.png" || true
			echo "::error::the install stalled: no disk growth for ${STALL_MINUTES} min and no SSH"
			tail -n 40 "$OUT/installstate/install.log" 2>/dev/null
			docker stop -t 120 "$MAC_CONTAINER" >/dev/null 2>&1 || true
			macos_guest_logs "$OUT" || true
			exit 1
		fi
	fi
	sleep 30
done
if [ -z "$probe" ]; then
	dockur_screenshot "$OUT/screens/timeout.png" || true
	save_install_logs
	docker stop -t 120 "$MAC_CONTAINER" >/dev/null 2>&1 || true
	macos_guest_logs "$OUT" || true
	echo "::error::macOS did not answer over SSH within ${PRIME_TIMEOUT}s"
	exit 1
fi
echo "==> SSH answers after $(((SECONDS - start) / 60)) min"
echo "    darwin probe: $probe"
dockur_screenshot "$OUT/screens/desktop.png" || true

# The serial marker is the second, read-only channel (D18). It is recorded,
# not required: the base image is still good when only SSH works.
serial_marker=no
grep -q 'TUNAOS-E2E: darwin up' "$OUT/serial.log" && serial_marker=yes
echo "    serial marker seen: $serial_marker"

echo "==> Shutting macOS down cleanly"
mac_ssh sudo /sbin/shutdown -h now >/dev/null 2>&1 || true
for _ in $(seq 1 60); do
	docker inspect -f '{{.State.Running}}' "$MAC_CONTAINER" 2>/dev/null | grep -qx true || break
	# dockur keeps the container up after a guest power-off in some modes;
	# QEMU gone is what counts.
	docker exec "$MAC_CONTAINER" pgrep -x qemu-system-x86_64 >/dev/null 2>&1 || break
	sleep 10
done
docker stop -t 300 "$MAC_CONTAINER" >/dev/null 2>&1 || true
kill "$LOGS_PID" 2>/dev/null || true

echo "==> Storage after the install"
find "$MAC_STORAGE" -maxdepth 2 -printf '%10s %p\n' | sort -k2

echo "==> Packing the base image (sparse tar, zstd, 1900 MB parts)"
rm -f "$OUT"/base.tar.zst.part-*
tar --sparse -C "$MAC_STORAGE" --exclude='./*setup.dmg' --exclude='./*/setup.dmg' \
	--exclude='./screen.ppm' -cf - . |
	zstd -T0 -6 -q | split -b 1900m - "$OUT/base.tar.zst.part-"
ls -l "$OUT"/base.tar.zst.part-*

repo_commit=$(dockur_pin | cut -d' ' -f2)
python3 -I - "$OUT/base.json" <<PY
import json, sys
json.dump({
    "key": "$KEY",
    "version": "$MAC_VERSION",
    "model": "$MAC_MODEL",
    "disk_size": "$MAC_DISK_SIZE",
    "dockur_commit": "$repo_commit",
    "serial_marker": "$serial_marker",
    "darwin_probe": json.loads('''$probe'''),
}, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cat "$OUT/base.json"
echo "==> Base image ready: key $KEY"
