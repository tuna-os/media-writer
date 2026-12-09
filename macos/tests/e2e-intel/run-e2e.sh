#!/usr/bin/env bash
# run-e2e.sh — the Intel VM E2E of "move this Mac to Linux" (#141).
#
# Restores the primed macOS base (prime.sh), then runs the stages in order.
# Each stage prints one line:  STAGE<TAB>name<TAB>PASS|FAIL|SKIP<TAB>detail
# SKIP names a part that is not merged yet; it is never a pass. The run stops
# at the first FAIL. The last line is the count of each result.
#
# Usage: run-e2e.sh WORK_DIR BASE_DIR BOOTSTRAP_DIR OUT_DIR [APP_DIR]
#   BASE_DIR       the pulled base: base.tar.zst.part-*, harness_ed25519
#   BOOTSTRAP_DIR  the TUNAESP tree from scripts/build-bootstrap-x86_64.sh
#   APP_DIR        x86_64 macOS binaries: Bootsahi (needed for D5), and
#                  tunaos-mac-move when the app's shrink and export exist
# Env: MAC_VERSION (required), IMAGE (default ghcr.io/tuna-os/yellowfin:gnome),
#      INSTALL_TIMEOUT (default 5400), LINUX_TIMEOUT (default 1800)
set -uo pipefail

WORK="${1:?usage: $0 WORK_DIR BASE_DIR BOOTSTRAP_DIR OUT_DIR [APP_DIR]}"
BASE="${2:?}"
BOOTSTRAP="${3:?}"
OUT="${4:?}"
APP="${5:-}"
E2E_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$E2E_DIR/../../.." && pwd)
export E2E_DIR
: "${MAC_VERSION:?MAC_VERSION is required}"
: "${IMAGE:=ghcr.io/tuna-os/yellowfin:gnome}"
: "${INSTALL_TIMEOUT:=5400}"
: "${LINUX_TIMEOUT:=1800}"
# shellcheck source=macos/tests/e2e-intel/lib/dockur.sh
. "$E2E_DIR/lib/dockur.sh"
# shellcheck source=macos/tests/e2e-intel/lib/mac-ssh.sh
. "$E2E_DIR/lib/mac-ssh.sh"

mkdir -p "$WORK" "$OUT/screens"
MAC_STORAGE="$WORK/storage"
MAC_SSH_KEY="$WORK/harness_ed25519"
QGA_SOCK="$MAC_STORAGE/qga.sock"
SERIAL="$OUT/serial.log"
LEDGER="$OUT/stages.tsv"
export MAC_STORAGE MAC_SSH_KEY
# QGA for Linux, on a virtio-serial port (macOS has no driver for it and
# ignores the device). The socket is in /storage, so the host reaches it.
MAC_QEMU_ARGUMENTS="-device virtio-serial-pci,id=vser0 -chardev socket,id=qga0,path=/storage/qga.sock,server=on,wait=off -device virtserialport,bus=vser0.0,chardev=qga0,name=org.qemu.guest_agent.0"
export MAC_QEMU_ARGUMENTS
: >"$LEDGER"
LOGS_PID=""
cleanup() { [ -n "$LOGS_PID" ] && kill "$LOGS_PID" 2>/dev/null; return 0; }
trap cleanup EXIT

stage() { # name PASS|FAIL|SKIP detail
	printf 'STAGE\t%s\t%s\t%s\n' "$1" "$2" "$3" | tee -a "$LEDGER"
	if [ "$2" = FAIL ]; then
		dockur_screenshot "$OUT/screens/fail-$1.png" || true
		summary
		exit 1
	fi
}
summary() {
	echo "RESULTS pass=$(grep -c $'\tPASS\t' "$LEDGER") fail=$(grep -c $'\tFAIL\t' "$LEDGER") skip=$(grep -c $'\tSKIP\t' "$LEDGER")"
}
follow_serial() {
	[ -n "$LOGS_PID" ] && kill "$LOGS_PID" 2>/dev/null
	docker logs -f --since "$(date -u +%FT%TZ)" "$MAC_CONTAINER" >>"$SERIAL" 2>&1 &
	LOGS_PID=$!
}
wait_container_down() { # seconds
	local end=$((SECONDS + $1))
	while [ "$SECONDS" -lt "$end" ]; do
		docker inspect -f '{{.State.Running}}' "$MAC_CONTAINER" 2>/dev/null | grep -qx true || return 0
		sleep 5
	done
	docker stop -t 300 "$MAC_CONTAINER" >/dev/null 2>&1
}
wait_darwin() { # seconds
	local end=$((SECONDS + $1)) p
	while [ "$SECONDS" -lt "$end" ]; do
		if p=$(darwin_probe 2>/dev/null); then printf '%s\n' "$p"; return 0; fi
		sleep 15
	done
	return 1
}
qga() { timeout 120 python3 -I "$REPO/windows/tests/e2e/qga.py" --socket "$QGA_SOCK" --exec-timeout 90 exec "$@"; }

# ── 1. Restore the base and boot macOS ──────────────────────────────────────
echo "==> Restoring the macOS $MAC_VERSION base"
rm -rf "$MAC_STORAGE" && mkdir -p "$MAC_STORAGE"
cat "$BASE"/base.tar.zst.part-* | zstd -dc -T0 | tar --sparse -C "$MAC_STORAGE" -xf - ||
	stage restore FAIL "cannot unpack the base image"
install -m 0600 "$BASE/harness_ed25519" "$MAC_SSH_KEY"
dockur_build "$WORK/dockur-src" localhost/escape-hatch-dockur-macos:e2e >/dev/null ||
	stage restore FAIL "cannot build dockur/macos"
python3 -I "$E2E_DIR/prime/make-custom-plist.py" "$WORK/dockur-src/assets/config.plist" "$WORK/custom.plist"
stage restore PASS "base $(du -sh "$MAC_STORAGE" | cut -f1)"

dockur_up localhost/escape-hatch-dockur-macos:e2e "$WORK/custom.plist"
: >"$SERIAL"
follow_serial
if probe=$(wait_darwin 1800); then
	printf '%s\n' "$probe" >"$OUT/darwin-probe.json"
	stage darwin PASS "$probe"
else
	stage darwin FAIL "no Darwin answer over SSH in 30 min"
fi
if grep -q 'TUNAOS-E2E: darwin up' "$SERIAL"; then
	stage serial-marker PASS "the harness marker is on the serial port"
else
	stage serial-marker SKIP "no harness marker on the serial port (SSH works; the serial channel is unproven)"
fi

# ── 2. Make room: shrink the booted container ───────────────────────────────
container=$(mac_ssh 'diskutil info -plist / | plutil -extract APFSContainerReference raw -o - -')
store=$(mac_ssh "diskutil apfs list -plist | plutil -convert json -o - - " |
	python3 -I -c 'import json,sys; c=sys.argv[1]; d=json.load(sys.stdin)
print(next(x["DesignatedPhysicalStore"] for x in d["Containers"] if x["ContainerReference"]==c))' "$container")
disk=${store%s*}
mac_ssh "diskutil list $disk" >"$OUT/disk-before.txt"
# The app's own shrink (tunaos-mac-move, #144) when the app job built it.
# It plans the room for the export and the Linux root, keeps the 38 GB macOS
# floor, thins snapshots, and makes TUNAESP, TUNABOX and TUNAROOT in one
# resizeContainer call (#160). --stub-info gives the roles and PARTUUIDs that
# go to <TUNAESP>/bootsahi/stub_info.json.
LINUX_BYTES=$((30 * 1024 * 1024 * 1024))
EXPORT_BYTES=$((256 * 1024 * 1024))
if [ -n "$APP" ] && [ -x "$APP/tunaos-mac-move" ]; then
	mac_scp_to "$APP/tunaos-mac-move" /tmp/tunaos-mac-move
	rc=0
	mac_ssh "sudo /tmp/tunaos-mac-move shrink --drive-mode --whole-disk $disk --export-bytes $EXPORT_BYTES --linux-bytes $LINUX_BYTES --stub-info /tmp/app-stub-info.json" \
		>"$OUT/shrink.json" 2>"$OUT/shrink.err" || rc=$?
	if [ "$rc" -ne 0 ]; then
		stage shrink FAIL "the app shrink exited $rc: $(jq -c '.shrink.reason // .plan.refusal // .' "$OUT/shrink.json" 2>/dev/null | head -c 300) $(head -c 200 "$OUT/shrink.err")"
	fi
	mac_ssh "cat /tmp/app-stub-info.json" >"$OUT/app-stub-info.json" ||
		stage shrink FAIL "the app shrink wrote no stub_info.json"
	mac_ssh "diskutil list $disk" >"$OUT/disk-after.txt"
	stage shrink PASS "app shrink (tunaos-mac-move): $(jq -c '{outcome: .shrink.outcome, command: .shrink.command}' "$OUT/shrink.json" 2>/dev/null | head -c 300)"
else
	used=$(mac_ssh "diskutil apfs list -plist | plutil -convert json -o - -" |
		python3 -I -c 'import json,sys; c=sys.argv[1]; d=json.load(sys.stdin)
x=next(x for x in d["Containers"] if x["ContainerReference"]==c)
print(x["CapacityCeiling"]-x["CapacityFree"])' "$container")
	target=$((used + 38 * 1024 * 1024 * 1024))
	mac_ssh "sudo tmutil thinlocalsnapshots / 999999999999 4" >/dev/null 2>&1 || true
	if mac_ssh "sudo diskutil apfs resizeContainer $container ${target}B 'MS-DOS FAT32' TUNAESP 600M ExFAT TUNABOX 4G ExFAT TUNAROOT 0" >"$OUT/resize.txt" 2>&1; then
		mac_ssh "diskutil list $disk" >"$OUT/disk-after.txt"
		stage shrink PASS "harness diskutil (no app binary): container $container on $store to ${target}B + TUNAESP, TUNABOX, TUNAROOT"
	else
		stage shrink FAIL "resizeContainer failed: $(tail -n 3 "$OUT/resize.txt" | tr '\n' ' ')"
	fi
fi

partid() { mac_ssh "diskutil info -plist /Volumes/$1 | plutil -extract DeviceIdentifier raw -o - -"; }
partuuid() { mac_ssh "diskutil info -plist $1 | plutil -extract DiskUUID raw -o - -"; }
ESP_ID=$(partid TUNAESP); BOX_ID=$(partid TUNABOX); ROOT_ID=$(partid TUNAROOT)
ESP_UUID=$(partuuid "$ESP_ID"); BOX_UUID=$(partuuid "$BOX_ID"); ROOT_UUID=$(partuuid "$ROOT_ID")
[ -n "$ESP_UUID" ] && [ -n "$BOX_UUID" ] && [ -n "$ROOT_UUID" ] ||
	stage partitions FAIL "cannot read the PARTUUIDs of TUNAESP, TUNABOX, TUNAROOT"
stage partitions PASS "TUNAESP=$ESP_ID($ESP_UUID) TUNABOX=$BOX_ID($BOX_UUID) TUNAROOT=$ROOT_ID($ROOT_UUID)"

# ── 3. Export (the app's exporter) and the two markers ─────────────────────
BOX_TOKEN="box-only-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
MAC_TOKEN="macos-only-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
mac_ssh "printf '%s\n' $BOX_TOKEN > /Volumes/TUNABOX/tunaos-e2e-box-only.txt && printf '%s\n' $MAC_TOKEN > /Users/Shared/tunaos-e2e-macos-only.txt" ||
	stage markers FAIL "cannot write the markers"
stage markers PASS "box-only marker on TUNABOX, macOS-only marker on APFS"
# The app's exporter (#148) on the fixture home of the hosted-runner export
# job (scripts/mac-move-fixture-home.py). macOS in the VM has no python3, so
# the fixture is made here and copied in; its request names the VM path.
if [ -n "$APP" ] && [ -x "$APP/tunaos-mac-move" ]; then
	rm -rf "$WORK/fixture" && mkdir -p "$WORK/fixture"
	python3 -I "$REPO/macos/scripts/mac-move-fixture-home.py" "$WORK/fixture/mover" "$WORK/fixture/request.json"
	sed -i "s#$WORK/fixture/mover#/Users/Shared/mover#g" "$WORK/fixture/request.json"
	tar -C "$WORK/fixture" -cf "$WORK/fixture.tar" mover request.json
	mac_scp_to "$WORK/fixture.tar" /tmp/fixture.tar
	rc=0
	mac_ssh "tar -xf /tmp/fixture.tar -C /Users/Shared && sudo /tmp/tunaos-mac-move export /Users/Shared/request.json --box /Volumes/TUNABOX" \
		>"$OUT/export.json" 2>"$OUT/export.err" || rc=$?
	if [ "$rc" -ne 0 ]; then
		stage export FAIL "the app exporter exited $rc: $(head -c 300 "$OUT/export.err")"
	fi
	mac_ssh "cat /Volumes/TUNABOX/tunaos-move.json" >"$OUT/tunaos-move.json" ||
		stage export FAIL "no tunaos-move.json in TUNABOX"
	stage export PASS "the app exported the fixture home: $(jq -c '{source, profile, mode, files: (.files | length)}' "$OUT/tunaos-move.json" 2>/dev/null)"
else
	stage export SKIP "no tunaos-mac-move binary in this run"
fi

# ── 4. The bootstrap on TUNAESP ─────────────────────────────────────────────
tar -C "$BOOTSTRAP" -cf "$WORK/tunaesp.tar" .
identity=$(jq -r '.signers[0].cosignIdentity' "$REPO/macos/components/bootsahi-agent/trusted-signers.json")
issuer=$(jq -r '.signers[0].cosignIssuer' "$REPO/macos/components/bootsahi-agent/trusted-signers.json")
jq -n --arg img "$IMAGE" --arg id "$identity" --arg iss "$issuer" \
	--arg pw "$(openssl passwd -6 escape-hatch-e2e)" '{
	targetImgref: $img, filesystem: "ext4", hostname: "intel-mac-e2e",
	encryption: {type: "none"},
	user: {username: "tuna", fullname: "Tuna E2E", password: $pw, groups: ["wheel"]},
	cosignIdentity: $id, cosignIssuer: $iss}' >"$WORK/install-config.json"
if [ -s "$OUT/app-stub-info.json" ]; then
	# The app's own record, checked against diskutil before it is used.
	for pair in "esp:$ESP_UUID" "box:$BOX_UUID" "target:$ROOT_UUID"; do
		got=$(jq -r --arg r "${pair%%:*}" '.partitions[] | select(.role == $r) | .uuid' "$OUT/app-stub-info.json")
		[ "$got" = "${pair#*:}" ] || stage partitions FAIL "the app's stub_info.json says ${pair%%:*}=$got, diskutil says ${pair#*:}"
	done
	cp "$OUT/app-stub-info.json" "$WORK/stub_info.json"
else
	jq -n --arg e "$ESP_UUID" --arg b "$BOX_UUID" --arg r "$ROOT_UUID" '{partitions: [
		{name: "TUNAESP", role: "esp", uuid: $e},
		{name: "TUNABOX", role: "box", uuid: $b},
		{name: "TUNAROOT", role: "target", uuid: $r}]}' >"$WORK/stub_info.json"
fi
mac_scp_to "$WORK/tunaesp.tar" /tmp/tunaesp.tar &&
	mac_scp_to "$WORK/install-config.json" /tmp/install-config.json &&
	mac_scp_to "$WORK/stub_info.json" /tmp/stub_info.json &&
	mac_ssh "sudo tar -xf /tmp/tunaesp.tar -C /Volumes/TUNAESP && sudo cp /tmp/install-config.json /tmp/stub_info.json /Volumes/TUNAESP/bootsahi/ && sudo touch /Volumes/TUNAESP/bootsahi/e2e && ls -R /Volumes/TUNAESP | head -20" >"$OUT/tunaesp.txt" ||
	stage bootstrap-copy FAIL "cannot copy the bootstrap onto TUNAESP"
stage bootstrap-copy PASS "EFI/BOOT/BOOTX64.EFI, bootsahi/ and the configs on TUNAESP"

# ── 5. D5: the app makes TUNAESP the startup disk ──────────────────────────
if [ -n "$APP" ] && [ -x "$APP/Bootsahi" ]; then
	mac_scp_to "$APP/Bootsahi" /tmp/Bootsahi
	rc=0
	mac_ssh "sudo /tmp/Bootsahi --make-startup-disk $ESP_ID /Volumes/TUNAESP" >"$OUT/startup-disk.json" 2>"$OUT/startup-disk.err" || rc=$?
	case "$rc" in
		0) stage startup-disk PASS "verified: $(jq -c '{verifiedBy, getBoot: [.attempts[].bootDevice]}' "$OUT/startup-disk.json" 2>/dev/null)" ;;
		3) stage startup-disk FAIL "macOS did not accept TUNAESP as the startup disk; the app asks for the walkthrough: $(jq -c '[.attempts[] | {method, set: .set.status, err: .set.stderr, boot: .bootDevice}]' "$OUT/startup-disk.json" 2>/dev/null)" ;;
		*) stage startup-disk FAIL "the startup-disk step exited $rc: $(head -c 400 "$OUT/startup-disk.err")" ;;
	esac
else
	stage startup-disk FAIL "no Bootsahi binary for the D5 step"
fi

# ── 6. Snapshot the disk, then restart into the bootstrap ──────────────────
mac_ssh "sudo /sbin/shutdown -h now" >/dev/null 2>&1 || true
wait_container_down 600
rm -rf "$WORK/snapshot"
cp -a --sparse=always "$MAC_STORAGE" "$WORK/snapshot" &&
	stage snapshot PASS "$(du -sh "$WORK/snapshot" | cut -f1) copy of /storage before the first restart" ||
	stage snapshot FAIL "cannot copy /storage"

docker start "$MAC_CONTAINER" >/dev/null
follow_serial
wait_serial() { # pattern seconds
	local end=$((SECONDS + $2))
	while [ "$SECONDS" -lt "$end" ]; do
		grep -q "$1" "$SERIAL" && return 0
		grep -q 'bootsahi-intel: \[FAIL\]' "$SERIAL" && return 2
		sleep 15
	done
	return 1
}
if wait_serial 'bootsahi-intel: agent start' 900; then
	stage bootstrap-boot PASS "the firmware started GRUB on TUNAESP, and the initramfs started the agent"
else
	if darwin_probe >/dev/null 2>&1; then
		stage bootstrap-boot FAIL "macOS started again: the firmware did not follow the startup disk"
	else
		stage bootstrap-boot FAIL "no bootstrap marker on the serial port in 15 min"
	fi
fi
rc=0; wait_serial 'bootsahi-intel: INSTALL-OK' "$INSTALL_TIMEOUT" || rc=$?
if [ "$rc" -eq 0 ]; then
	stage install PASS "$(grep -o 'bootsahi-agent: verified digest [^ ]*' "$SERIAL" | tail -1)"
else
	grep 'bootsahi' "$SERIAL" | tail -n 40 >"$OUT/install-tail.txt"
	stage install FAIL "the agent did not finish (code $rc); see install-tail.txt"
fi

# ── 7. Linux starts; prove what it is and where the files came from ────────
end=$((SECONDS + LINUX_TIMEOUT)); up=0
while [ "$SECONDS" -lt "$end" ]; do
	src=$(qga /usr/bin/findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*//' | tr -d '\n')
	if [ -n "$src" ] && [ "$(qga /usr/sbin/blkid -s PARTUUID -o value "$src" 2>/dev/null | tr -d '\n' | tr 'A-F' 'a-f')" = "$(tr 'A-F' 'a-f' <<<"$ROOT_UUID")" ]; then
		up=1; break
	fi
	sleep 20
done
[ "$up" -eq 1 ] || stage linux FAIL "no QGA answer from a Linux whose / is TUNAROOT"
kernel=$(qga /usr/bin/uname -s | tr -d '\n')
[ "$kernel" = Linux ] || stage linux FAIL "uname -s is '$kernel'"
stage linux PASS "$(qga /usr/bin/cat /etc/os-release | grep '^PRETTY_NAME=' | tr -d '\n'); / on TUNAROOT"

if qga /usr/bin/grep -q '^apfs ' /proc/modules; then
	stage no-apfs FAIL "the apfs module is loaded: an import could come from APFS"
else
	stage no-apfs PASS "no apfs module is loaded"
fi
qga /usr/bin/mkdir -p /run/tunaos-e2e-box >/dev/null
qga /usr/bin/mount -o ro "/dev/disk/by-partuuid/$(tr 'A-F' 'a-f' <<<"$BOX_UUID")" /run/tunaos-e2e-box >/dev/null 2>&1
got=$(qga /usr/bin/cat /run/tunaos-e2e-box/tunaos-e2e-box-only.txt 2>/dev/null | tr -d '\n')
[ "$got" = "$BOX_TOKEN" ] && stage box-marker PASS "Linux reads the box-only marker from TUNABOX" ||
	stage box-marker FAIL "Linux cannot read the box-only marker (got '$got')"
qga /usr/bin/umount /run/tunaos-e2e-box >/dev/null 2>&1
if qga /usr/bin/grep -rqs --exclude-dir=proc --exclude-dir=sys "$MAC_TOKEN" /home /var/home /run 2>/dev/null; then
	stage macos-marker FAIL "the macOS-only marker is visible in Linux"
else
	stage macos-marker PASS "the macOS-only marker is not visible in Linux"
fi
# Every file in the box manifest, read by Linux from TUNABOX: size and SHA-256.
# This proves the box (written by macOS) is what Linux reads. The wootc
# importers run in the installed system only once the bootstrap stages them
# (a later item), so the import into the home is not checked here.
if [ -s "$OUT/tunaos-move.json" ]; then
	qga /usr/bin/mount -o ro "/dev/disk/by-partuuid/$(tr 'A-F' 'a-f' <<<"$BOX_UUID")" /run/tunaos-e2e-box >/dev/null 2>&1
	if out=$(qga /usr/bin/python3 -c '
import hashlib, json, os
box = "/run/tunaos-e2e-box"
m = json.load(open(os.path.join(box, "tunaos-move.json")))
bad = [e["path"] for e in m["files"]
       if hashlib.sha256(open(os.path.join(box, e["path"]), "rb").read()).hexdigest() != e["sha256"]]
print(len(m["files"]), len(bad), bad[:5])' 2>&1); then
		read -r n nbad _ <<<"$out"
		[ "${nbad:-1}" = 0 ] && stage box-manifest PASS "Linux reads all $n manifest files from TUNABOX with matching SHA-256" ||
			stage box-manifest FAIL "manifest mismatch in Linux: $out"
	else
		stage box-manifest FAIL "cannot check the manifest in Linux: $out"
	fi
	qga /usr/bin/umount /run/tunaos-e2e-box >/dev/null 2>&1
else
	stage box-manifest SKIP "no export in this run"
fi
stage migration-check SKIP "the bootstrap does not stage the wootc importers into the installed system yet"

# ── 8. The way back ─────────────────────────────────────────────────────────
stage way-back SKIP "restart into macOS and remove Linux are Phase 4 work (not built yet)"

summary
