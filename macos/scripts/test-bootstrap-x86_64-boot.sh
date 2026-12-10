#!/usr/bin/env bash
# test-bootstrap-x86_64-boot.sh — boot the Intel bootstrap on an Intel-Mac-shaped
# disk in QEMU and prove that it installs a real tunaOS image and that the
# installed system starts.
#
# No macOS here: the disk has the layout that the Mac app makes (Apple ESP,
# APFS stand-in, TUNAESP, TUNABOX, TUNAROOT, the last three as basic data). OVMF
# starts TUNAESP/EFI/BOOT/BOOTX64.EFI, as the Mac firmware or OpenCore does
# after bless. The VM has the Apple
# SMBIOS vendor, so the agent's Intel hardware check runs for real.
#
# Proves (each one a check below):
#   1. GRUB on TUNAESP finds its own PARTUUID and starts the initramfs;
#   2. the agent sets the ESP and Linux types, verifies the signed amd64 image,
#      and fisherman installs it into TUNAROOT (serial marker INSTALL-OK);
#   3. the installed system starts from TUNAESP and is Linux on TUNAROOT
#      (QGA probe, never liveness alone);
#   4. the Apple ESP, the APFS stand-in and TUNABOX are byte-for-byte the same.
#
# Needs root (losetup, mkfs), KVM, qemu-system-x86_64, OVMF, grub-efi-amd64-bin,
# dosfstools, exfatprogs, gdisk, python3.
#
# Usage: sudo ./scripts/test-bootstrap-x86_64-boot.sh BOOTSTRAP_DIR WORK_DIR
# Env:
#   IMAGE           target image (default ghcr.io/tuna-os/yellowfin:gnome)
#   INSTALL_TIMEOUT seconds for the install (default 3600)
#   BOOT_TIMEOUT    seconds for the installed system's guest agent (default 900)
#   ACCEL           kvm (default) or tcg, for a host with no /dev/kvm (slow)
set -euo pipefail

BOOTSTRAP="${1:?usage: $0 BOOTSTRAP_DIR WORK_DIR}"
WORK="${2:?usage: $0 BOOTSTRAP_DIR WORK_DIR}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
QGA="$REPO/windows/tests/e2e/qga.py"
IMAGE="${IMAGE:-ghcr.io/tuna-os/yellowfin:gnome}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-3600}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-900}"
DISK="$WORK/mac-disk.img"
SERIAL="$WORK/serial.log"
QGA_SOCK="$WORK/qga.sock"
APFS_TYPE="7C3457EF-0000-11AA-AA11-00306543ECAC"
BASIC_DATA="EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
ESP_TYPE="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
LINUX_TYPE="0FC63DAF-8483-4772-8E79-3D69D8477DE4"

[ "$(id -u)" -eq 0 ] || { echo "needs root" >&2; exit 1; }
for f in EFI/BOOT/BOOTX64.EFI bootsahi/vmlinuz bootsahi/initramfs.img; do
	[ -s "$BOOTSTRAP/$f" ] || { echo "missing $BOOTSTRAP/$f" >&2; exit 1; }
done
mkdir -p "$WORK"
LOOP=""
QEMU_PID=""
cleanup() {
	[ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null || true
	[ -n "$LOOP" ] && { umount "$WORK/mnt" 2>/dev/null || true; losetup -d "$LOOP" 2>/dev/null || true; }
	# An EXIT trap's last status becomes the exit code; a passed run must exit 0.
	return 0
}
trap cleanup EXIT

fail=0
check() { # description expected actual
	if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=1; fi
}

# ── 1. The disk ─────────────────────────────────────────────────────────────
echo "==> Building an Intel-Mac-shaped disk"
rm -f "$DISK"
truncate -s 48G "$DISK"
# sfdisk, not sgdisk: sgdisk calls sync(2) for the whole host, which hangs
# on a host with a stuck mount.
sfdisk -q "$DISK" >/dev/null <<EOF
label: gpt
size=200MiB, type=$ESP_TYPE, name="EFI System Partition"
size=2GiB, type=$APFS_TYPE, name="Macintosh HD"
size=600MiB, type=$BASIC_DATA, name="TUNAESP"
size=1GiB, type=$BASIC_DATA, name="TUNABOX"
type=$BASIC_DATA, name="TUNAROOT"
EOF
LOOP=$(losetup --find --show -P "$DISK")
udevadm settle || sleep 2
mkfs.vfat -F 32 -n EFI "${LOOP}p1" >/dev/null
mkfs.vfat -F 32 -n TUNAESP "${LOOP}p3" >/dev/null
mkfs.exfat -L TUNABOX "${LOOP}p4" >/dev/null
mkfs.vfat -F 32 -n TUNAROOT "${LOOP}p5" >/dev/null
# The APFS stand-in: random bytes at its start, so any write shows.
head -c 64M /dev/urandom | dd of="${LOOP}p2" bs=1M conv=fsync status=none
partuuid() { blkid -p -s PART_ENTRY_UUID -o value "$1"; }
ESP_UUID=$(partuuid "${LOOP}p3")
BOX_UUID=$(partuuid "${LOOP}p4")
ROOT_UUID=$(partuuid "${LOOP}p5")
echo "    TUNAESP=$ESP_UUID TUNABOX=$BOX_UUID TUNAROOT=$ROOT_UUID"

mkdir -p "$WORK/mnt"
mount "${LOOP}p1" "$WORK/mnt"
mkdir -p "$WORK/mnt/EFI/APPLE"
echo "apple esp canary" >"$WORK/mnt/EFI/APPLE/canary.txt"
umount "$WORK/mnt"
mount "${LOOP}p4" "$WORK/mnt"
echo "only in the box" >"$WORK/mnt/box-only-marker.txt"
umount "$WORK/mnt"

identity=$(jq -r '.signers[0].cosignIdentity' "$HERE/components/bootsahi-agent/trusted-signers.json")
issuer=$(jq -r '.signers[0].cosignIssuer' "$HERE/components/bootsahi-agent/trusted-signers.json")
mount "${LOOP}p3" "$WORK/mnt"
cp -r "$BOOTSTRAP/." "$WORK/mnt/"
jq -n --arg img "$IMAGE" --arg id "$identity" --arg iss "$issuer" \
	--arg pw "$(openssl passwd -6 escape-hatch-e2e)" '{
	targetImgref: $img, filesystem: "ext4", hostname: "intel-mac-e2e",
	encryption: {type: "none"},
	user: {username: "tuna", fullname: "Tuna E2E", password: $pw, groups: ["wheel"]},
	cosignIdentity: $id, cosignIssuer: $iss}' >"$WORK/mnt/bootsahi/install-config.json"
jq -n --arg e "$ESP_UUID" --arg b "$BOX_UUID" --arg r "$ROOT_UUID" '{partitions: [
	{name: "TUNAESP", role: "esp", uuid: $e},
	{name: "TUNABOX", role: "box", uuid: $b},
	{name: "TUNAROOT", role: "target", uuid: $r}]}' >"$WORK/mnt/bootsahi/stub_info.json"
: >"$WORK/mnt/bootsahi/e2e"
umount "$WORK/mnt"

hash_of() { dd if="$1" bs=1M count="${2:-64}" status=none | sha256sum | cut -d' ' -f1; }
APFS_BEFORE=$(hash_of "${LOOP}p2")
APPLE_ESP_BEFORE=$(hash_of "${LOOP}p1" 200)
BOX_BEFORE=$(hash_of "${LOOP}p4" 1024)
losetup -d "$LOOP"
LOOP=""

# ── 2. Firmware: OVMF starts EFI/BOOT/BOOTX64.EFI from the disk ───────────
# Apple's ESP has no BOOTX64.EFI, so OVMF takes the one on TUNAESP, as the Mac
# firmware or OpenCore does after bless. Before the install that is the
# bootstrap GRUB; after it, the shim that bootupd put there. (A GRUB that
# chainloaded TUNAESP stood in here before: shim started that way hung with
# a blank screen, run 48360769227.)

OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
[ -f "$OVMF_CODE" ] || OVMF_CODE=/usr/share/OVMF/OVMF_CODE.fd
OVMF_VARS_SRC=/usr/share/OVMF/OVMF_VARS_4M.fd
[ -f "$OVMF_VARS_SRC" ] || OVMF_VARS_SRC=/usr/share/OVMF/OVMF_VARS.fd
cp "$OVMF_VARS_SRC" "$WORK/OVMF_VARS.fd"

# ── 3. Boot and install ─────────────────────────────────────────────────────
echo "==> Booting (install budget ${INSTALL_TIMEOUT}s)"
: >"$SERIAL"
rm -f "$QGA_SOCK"
if [ "${ACCEL:-kvm}" = tcg ]; then accel=(-accel "tcg,thread=multi" -cpu max); else accel=(-enable-kvm -cpu host); fi
qemu-system-x86_64 "${accel[@]}" -machine q35 -smp 4 -m 8G \
	-smbios "type=1,manufacturer=Apple Inc.,product=iMacPro1,,1" \
	-drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
	-drive if=pflash,format=raw,file="$WORK/OVMF_VARS.fd" \
	-drive file="$DISK",format=raw,if=none,id=mac,cache=unsafe -device virtio-blk-pci,drive=mac,bootindex=0 \
	-netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
	-chardev socket,id=qga0,path="$QGA_SOCK",server=on,wait=off \
	-device virtio-serial -device virtserialport,chardev=qga0,name=org.qemu.guest_agent.0 \
	-monitor unix:"$WORK/monitor.sock",server=on,wait=off \
	-serial file:"$SERIAL" -display none &
QEMU_PID=$!

wait_serial() { # pattern timeout
	local deadline=$((SECONDS + $2))
	while [ "$SECONDS" -lt "$deadline" ]; do
		grep -q "$1" "$SERIAL" 2>/dev/null && return 0
		grep -q 'bootsahi-intel: \[FAIL\]' "$SERIAL" 2>/dev/null && return 2
		kill -0 "$QEMU_PID" 2>/dev/null || return 3
		sleep 10
	done
	return 1
}

rc=0
wait_serial 'bootsahi: starting the Linux installer' 300 || rc=$?
check "GRUB on TUNAESP started the installer (serial)" 0 "$rc"
rc=0
wait_serial 'bootsahi-intel: agent start' 600 || rc=$?
check "the bootstrap initramfs started the agent (serial)" 0 "$rc"
rc=0
wait_serial 'bootsahi-intel: INSTALL-OK' "$INSTALL_TIMEOUT" || rc=$?
check "the agent installed the image (serial INSTALL-OK)" 0 "$rc"
if [ "$rc" -ne 0 ]; then
	echo "---- serial (last 120 lines) ----"
	tail -n 120 "$SERIAL"
	exit 1
fi

# ── 4. The installed system ─────────────────────────────────────────────────
echo "==> Waiting for the installed system's guest agent (${BOOT_TIMEOUT}s)"
qx() { timeout 120 python3 "$QGA" --socket "$QGA_SOCK" --exec-timeout 60 exec "$@"; }
# The installed system writes nothing to the serial port (its kernel command
# line has no console=ttyS0), so keep pictures of the screen as evidence.
shot() { # name
	python3 -I - "$WORK/monitor.sock" "$WORK/screen-$1.ppm" <<'PY2' || true
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(("screendump " + sys.argv[2] + "\n").encode()); time.sleep(2); s.close()
PY2
}
shots=0
deadline=$((SECONDS + BOOT_TIMEOUT))
up=0
while [ "$SECONDS" -lt "$deadline" ]; do
	# Identity, not liveness: the initramfs also runs a guest agent, so wait
	# for an answer from a system whose root file system is on TUNAROOT. On a
	# composefs (sealed) ostree system / is the composefs mount; the disk is
	# mounted at /sysroot.
	if src=$(qx /usr/bin/findmnt -no SOURCE /sysroot 2>/dev/null || qx /usr/bin/findmnt -no SOURCE / 2>/dev/null) && [ -n "$src" ]; then
		uuid=$(qx /usr/sbin/blkid -s PARTUUID -o value "$(printf '%s' "$src" | sed 's/\[.*//' | tr -d '\n')" 2>/dev/null | tr -d '\n' || true)
		if [ "${uuid,,}" = "${ROOT_UUID,,}" ]; then up=1; break; fi
	fi
	shots=$((shots + 1)); [ $((shots % 8)) -eq 1 ] && shot "boot-$shots"
	sleep 15
done
check "installed system answers over QGA with its root on TUNAROOT" 1 "$up"
if [ "$up" -eq 1 ]; then
	check "kernel is Linux" "Linux" "$(qx /usr/bin/uname -s | tr -d '\n')"
	# The guest agent stays confined (virt_qemu_ga_t), as on a real system, so
	# these checks read files through it instead of running systemctl,
	# getenforce, hostname or bootc.
	# SELinux enforcing. The confined agent cannot read selinuxfs. Its read of
	# /etc/selinux/config is denied on some runs (48483455625) and allowed on
	# others (48494030755). Both results are proof: a denied read of a 0644 file
	# by root is the enforcing policy at work, and an allowed read must show
	# SELINUX=enforcing. The kernel command line must not turn SELinux off.
	se_out=$(qx /usr/bin/cat /etc/selinux/config 2>&1 || true)
	se_mode=no
	if grep -q 'Permission denied' <<<"$se_out"; then
		se_mode=yes
	elif grep -qx 'SELINUX=enforcing' <<<"$se_out"; then
		se_mode=yes
	fi
	check "SELinux is enforcing (config or denied read)" "yes" "$se_mode"
	se_cmdline=$(qx /usr/bin/cat /proc/cmdline 2>/dev/null || true)
	se_off=no
	grep -qwE 'enforcing=0|selinux=0' <<<"$se_cmdline" && se_off=yes
	check "kernel command line keeps SELinux on" "no" "$se_off"
	# The account files that fisherman wrote must carry SELinux labels, or the
	# system bus stops at start (run 48394311749).
	bus=no; qx /usr/bin/test -S /run/dbus/system_bus_socket >/dev/null 2>&1 && bus=yes
	check "the system bus socket exists" "yes" "$bus"
	boot_log=$(sed -n '/INSTALL-OK/,$p' "$SERIAL")
	bus_started=no
	grep -q 'Started dbus-broker.service' <<<"$boot_log" && ! grep -q 'dbus-broker.service: Failed' <<<"$boot_log" && bus_started=yes
	check "dbus-broker started with no failure (serial)" "yes" "$bus_started"
	echo "    os-release: $(qx /usr/bin/cat /etc/os-release | grep -E '^(PRETTY_NAME|ID)=' | tr '\n' ' ')"
	efi_src=$(qx /usr/bin/findmnt -no SOURCE /boot/efi 2>/dev/null | tr -d '\n' || true)
	if [ -n "$efi_src" ]; then
		check "/boot/efi is TUNAESP" "${ESP_UUID,,}" \
			"$(qx /usr/sbin/blkid -s PARTUUID -o value "$efi_src" | tr -d '\n' | tr 'A-F' 'a-f')"
	else
		echo "    note: /boot/efi is not mounted in the installed system"
	fi
	# The booted deployment: ostree= on the kernel command line names
	# /ostree/boot.N/<stateroot>/<bootcsum>/<n>, a link to the deployment that
	# the bootstrap installed and relabelled (its name is on the serial port).
	ostree_arg=$(qx /usr/bin/cat /proc/cmdline | tr ' ' '\n' | sed -n 's/^ostree=//p' | head -1 || true)
	booted=$(qx /usr/bin/readlink -f "/sysroot$ostree_arg" | tr -d '\n' || true)
	installed=$(grep -ao 'bootsahi-intel: relabelled .* of [0-9a-f]*\.[0-9]*' "$SERIAL" | tail -1 | sed 's/.* of //')
	check "the booted deployment is the one the bootstrap installed" "${installed:-none}" "$(basename "${booted:-unknown}")"
	# The deployment's .origin file names the image it tracks for updates.
	origin=$(qx /usr/bin/cat "$(dirname "$booted")/$(basename "$booted").origin" 2>/dev/null || true)
	tracks=no; grep -qF "$IMAGE" <<<"$origin" && tracks=yes
	check "the deployment tracks the target image (.origin)" "yes" "$tracks"
	check "the installed system has the config's hostname" "intel-mac-e2e" "$(qx /usr/bin/cat /proc/sys/kernel/hostname | tr -d '\n')"
fi
kill "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""

# ── 5. What must not change ─────────────────────────────────────────────────
echo "==> Checking the partitions that the install must not touch"
LOOP=$(losetup --find --show -P --read-only "$DISK")
udevadm settle || sleep 2
mkdir -p "$WORK/esp-view"
for n in 3 1; do
	if mount -o ro "${LOOP}p$n" "$WORK/esp-view" 2>/dev/null; then
		echo "---- files on partition $n ----"
		(cd "$WORK/esp-view" && find . -maxdepth 4 | sort | head -40)
		if [ "$n" = 3 ]; then
			cp "$WORK/esp-view/bootsahi/e2e-install.log" "$WORK/install.log" 2>/dev/null || true
			cp "$WORK/esp-view/bootsahi/e2e-lsblk.txt" "$WORK/lsblk.txt" 2>/dev/null || true
		fi
		umount "$WORK/esp-view"
	fi
done
echo "---- install log: boot loader lines ----"
grep -iE 'bootupd|bootupctl|efi|esp|grub|shim' "$WORK/install.log" 2>/dev/null | tail -40 || true
check "the APFS stand-in is byte-for-byte the same" "$APFS_BEFORE" "$(hash_of "${LOOP}p2")"
check "the Apple ESP is byte-for-byte the same" "$APPLE_ESP_BEFORE" "$(hash_of "${LOOP}p1" 200)"
check "TUNABOX is byte-for-byte the same" "$BOX_BEFORE" "$(hash_of "${LOOP}p4" 1024)"
typeof() { sfdisk --part-type "$DISK" "$1" | tr 'a-f' 'A-F'; }
check "TUNAESP has the ESP type" "$ESP_TYPE" "$(typeof 3)"
check "TUNAROOT has the Linux type" "$LINUX_TYPE" "$(typeof 5)"
check "TUNABOX keeps the basic data type" "$BASIC_DATA" "$(typeof 4)"
check "APFS keeps its type" "$APFS_TYPE" "$(typeof 2)"
mount -o ro "${LOOP}p3" "$WORK/esp-view" 2>/dev/null
check "install-config.json is gone from TUNAESP after the install" "no" \
	"$([ -e "$WORK/esp-view/bootsahi/install-config.json" ] && echo yes || echo no)"
check "the installed loader is on TUNAESP" "yes" \
	"$(find "$WORK/esp-view/EFI" -iname 'shimx64.efi' -o -iname 'grubx64.efi' 2>/dev/null | grep -q . && echo yes || echo no)"
umount "$WORK/esp-view" 2>/dev/null
losetup -d "$LOOP"
LOOP=""

echo
if [ "$fail" -ne 0 ]; then
	echo "---- serial (last 80 lines) ----"
	tail -n 80 "$SERIAL"
	echo "INTEL BOOTSTRAP BOOT TEST FAILED"
	exit 1
fi
echo "INTEL BOOTSTRAP BOOT TEST PASSED"
