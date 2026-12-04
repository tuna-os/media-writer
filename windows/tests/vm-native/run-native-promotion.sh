#!/usr/bin/env bash
# run-native-promotion.sh: test the VM-first path to native boot on Linux KVM.
#
# The Windows app does these steps on a real PC. This harness does them with
# the same helper artifacts and the same QEMU arguments, without Windows:
#
#   1. install   The helper VM installs a stock bootc image into root.disk.
#   2. export    The helper VM attaches root.disk read-only and exports the
#                image kernel, plus a native initramfs that the image's own
#                dracut builds with 99wootc-boot.
#   3. ledger    A test-only unit in the deployment /etc records each boot
#                (mode, boot ID, display manager, account, nonce), then
#                powers off.
#   4. host      root.disk is copied into an NTFS volume at
#                /wootc/disks/root.disk, as on a Windows C: drive.
#   5. boots     VM boot, then native boot of the exported kernel and native
#                initramfs with the entry that vm_promotion.go writes, then
#                VM boot again. The ledger must show all three boots of the
#                same system (ADR 0004, slice 5). After the native boot, the
#                NTFS volume must be clean (agent-lessons section 27).
#
# Usage: run-native-promotion.sh [image] (default ghcr.io/tuna-os/bonito:gnome)
#
# MOK_PASSWORD=<catalog mokEnroll> adds the Machine Owner Key path, for an
# image whose kernel is signed by its own key (Universal Blue): the app's
# mokRequest builds MokNew and MokAuth from the exported certificates, the
# harness queues them in the Secure Boot NVRAM as the app does on Windows,
# and drives MokManager's one confirmation screen with QMP send-key. The
# native boot must then run that kernel with Secure Boot lockdown on.
# The helper disks carry their serial on the device, as vmHelperDisk does:
# current QEMU refuses serial= on -drive.
# Needs: /dev/kvm, podman, skopeo, qemu-system-x86_64, OVMF with Secure Boot
# and Microsoft keys, ntfs-3g, sgdisk, dosfstools, mtools, sudo.
# Evidence goes to $WORK/evidence.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WIN="$(cd "$HERE/../.." && pwd)"
IMAGE_TAG="${1:-ghcr.io/tuna-os/bonito:gnome}"
WORK="${WORK:-$PWD/vm-native-work}"
EVIDENCE="$WORK/evidence"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-5400}"
EXPORT_TIMEOUT="${EXPORT_TIMEOUT:-1200}"
NATIVE_TIMEOUT="${NATIVE_TIMEOUT:-900}"
LINUX_USER="${LINUX_USER:-tuna}"
LINUX_PASSWORD="${LINUX_PASSWORD:-tuna}"
# HELPER_ACCEL=tcg runs the helper (install, export) under software
# emulation, as a PC without usable hardware virtualization would. STOP_AFTER=
# export ends the run there; it measures whether preparation is feasible.
HELPER_ACCEL="${HELPER_ACCEL:-kvm}"
STOP_AFTER="${STOP_AFTER:-}"
MOK_PASSWORD="${MOK_PASSWORD:-}"
MOK_DRIVE=""
mkdir -p "$WORK" "$EVIDENCE"

log() { printf '[native-promotion] %s\n' "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }
pass() { log "PASS: $*"; }
case "$HELPER_ACCEL" in
    kvm) HELPER_ACCEL_ARGS="-accel kvm" ;;
    tcg) HELPER_ACCEL_ARGS="-accel tcg,thread=multi" ;;
    *) fail "HELPER_ACCEL must be kvm or tcg" ;;
esac

[ "$HELPER_ACCEL" = tcg ] || [ -c /dev/kvm ] || fail "no /dev/kvm"
# The driver types the password as QEMU key codes.
[[ "$MOK_PASSWORD" =~ ^[a-z0-9]{0,16}$ ]] || fail "MOK_PASSWORD must be up to 16 lowercase letters or digits"

# The helper accepts only a digest-pinned image.
digest=$(skopeo inspect --format '{{.Digest}}' "docker://$IMAGE_TAG")
IMAGE="${IMAGE_TAG%:*}@$digest"
RUN_ID="run$(date -u +%Y%m%d%H%M%S)"
INSTALL_ID="install$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
log "image $IMAGE"
printf '%s\n' "$IMAGE" > "$EVIDENCE/image.txt"

# ── builder artifacts ────────────────────────────────────────────────────
BUILDER="$WORK/builder"
if [ ! -s "$BUILDER/builder-initramfs.img" ]; then
    log "building the helper VM artifacts"
    bash "$WIN/payload/builder/build-builder.sh" "$BUILDER"
fi
sha256sum "$BUILDER"/builder-* > "$EVIDENCE/builder.sha256"

# ── 1. install ───────────────────────────────────────────────────────────
ROOT_DISK="$WORK/root.disk"
SCRATCH="$WORK/scratch.disk"
rm -f "$ROOT_DISK" "$SCRATCH"
truncate -s 40G "$ROOT_DISK"
truncate -s 24G "$SCRATCH"
ACCOUNT="$WORK/account.json"
( umask 077
  jq -nc --arg run "$RUN_ID" --arg install "$INSTALL_ID" --arg user "$LINUX_USER" \
      --arg hash "$(openssl passwd -6 "$LINUX_PASSWORD")" \
      '{schemaVersion:1,runId:$run,installId:$install,username:$user,passwordHash:$hash}' > "$ACCOUNT" )

log "1/6 install: helper VM installs the image into root.disk"
start=$(date +%s)
# shellcheck disable=SC2086  # HELPER_ACCEL_ARGS is a list of arguments
timeout "$INSTALL_TIMEOUT" qemu-system-x86_64 $HELPER_ACCEL_ARGS -display none -m 3072 -smp 2 -machine q35 -cpu max \
    -kernel "$BUILDER/builder-vmlinuz" -initrd "$BUILDER/builder-initramfs.img" \
    -append "console=ttyS0 quiet wootc.image=$IMAGE wootc.run_id=$RUN_ID wootc.install_id=$INSTALL_ID wootc.account_mode=create" \
    -fw_cfg "name=opt/wootc/install,file=$ACCOUNT" \
    -drive "file=$ROOT_DISK,format=raw,if=none,id=root" -device virtio-blk-pci,drive=root,serial=wootc-root \
    -drive "file=$SCRATCH,format=raw,if=none,id=scratch" -device virtio-blk-pci,drive=scratch,serial=wootc-scratch \
    -nic user -device virtio-serial \
    -chardev "file,id=ipc,path=$EVIDENCE/install-ipc.log" -device virtserialport,chardev=ipc,name=wootc.ipc \
    -serial "file:$EVIDENCE/install-serial.log" || fail "install helper exited non-zero (see install-serial.log)"
rm -f "$ACCOUNT" "$SCRATCH"
log "install took $(( $(date +%s) - start ))s ($HELPER_ACCEL)"
printf 'install_seconds=%s accel=%s\n' "$(( $(date +%s) - start ))" "$HELPER_ACCEL" >> "$EVIDENCE/timings.txt"
result=$(grep -a '"type":"result"' "$EVIDENCE/install-ipc.log" | tail -1 || true)
grep -aqx 'STATUS=SUCCESS' "$EVIDENCE/install-ipc.log" || fail "install helper did not report STATUS=SUCCESS"
[ "$(jq -r .runId <<<"$result")" = "$RUN_ID" ] || fail "install result is for another run"
[ "$(jq -r .accountOutcome <<<"$result")" = created ] || fail "install did not create the account"
DISK_ID=$(jq -r .diskId <<<"$result")
pass "install: diskId $DISK_ID, account $LINUX_USER created"

# ── 2. export ────────────────────────────────────────────────────────────
log "2/6 export: helper VM builds the native initramfs from the installed image"
EXPORT_TAR="$WORK/boot-inputs.tar"
rm -f "$EXPORT_TAR"
start=$(date +%s)
# shellcheck disable=SC2086  # HELPER_ACCEL_ARGS is a list of arguments
timeout "$EXPORT_TIMEOUT" qemu-system-x86_64 $HELPER_ACCEL_ARGS -display none -m 3072 -smp 2 -machine q35 -cpu max \
    -kernel "$BUILDER/builder-vmlinuz" -initrd "$BUILDER/builder-initramfs.img" \
    -append "console=ttyS0 quiet wootc.image=$IMAGE wootc.run_id=$RUN_ID wootc.install_id=$INSTALL_ID wootc.operation=export-boot wootc.disk_id=$DISK_ID" \
    -drive "file=$ROOT_DISK,format=raw,if=none,id=root,readonly=on" -device virtio-blk-pci,drive=root,serial=wootc-root \
    -nic none -device virtio-serial \
    -chardev "file,id=ipc,path=$EVIDENCE/export-ipc.log" -device virtserialport,chardev=ipc,name=wootc.ipc \
    -chardev "file,id=export,path=$EXPORT_TAR" -device virtserialport,chardev=export,name=wootc.export \
    -serial "file:$EVIDENCE/export-serial.log" || fail "export helper exited non-zero (see export-serial.log)"
grep -aqx 'STATUS=SUCCESS' "$EVIDENCE/export-ipc.log" || fail "export helper did not report STATUS=SUCCESS"
BUNDLE="$WORK/bundle"
rm -rf "$BUNDLE"; mkdir -p "$BUNDLE"
tar -C "$BUNDLE" -xf "$EXPORT_TAR"
cp "$BUNDLE/manifest.json" "$BUNDLE/entry.conf" "$EVIDENCE/"
( cd "$BUNDLE" && for f in kernel initramfs entry.conf native-initramfs; do
    want=$(jq -r --arg f "$f" '.files[$f]' manifest.json)
    [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$want" ] || fail "export digest mismatch for $f"
  done )
[ "$(jq -r .diskId "$BUNDLE/manifest.json")" = "$DISK_ID" ] || fail "export names another disk"
printf 'export_seconds=%s accel=%s\n' "$(( $(date +%s) - start ))" "$HELPER_ACCEL" >> "$EVIDENCE/timings.txt"
pass "export: $(jq -c '{kernelVersion,rootUuid,efiVendor}' "$BUNDLE/manifest.json") in $(( $(date +%s) - start ))s ($HELPER_ACCEL)"
if [ "$STOP_AFTER" = export ]; then
    pass "stopping after export as asked; timings: $(tr '\n' ' ' < "$EVIDENCE/timings.txt")"
    exit 0
fi

# ── 3. boot ledger (harness instrumentation, not part of the product) ────
# A positive observation of each boot, written by the guest itself. The unit
# records the boot mode, boot ID, display manager state and the account, then
# powers off. A clean poweroff is part of the evidence: the native boot must
# release the Windows volume (agent-lessons §27).
log "3/6 ledger: add a test unit that records each boot and powers off"
OVMF=""
for candidate in /usr/share/ovmf/OVMF.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/qemu/OVMF.fd; do
    [ -f "$candidate" ] && { OVMF=$candidate; break; }
done
[ -n "$OVMF" ] || fail "no OVMF firmware on this host"
SB_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
SB_VARS=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
[ -f "$SB_CODE" ] && [ -f "$SB_VARS" ] || fail "infra: no Secure Boot OVMF with Microsoft keys ($SB_CODE, $SB_VARS)"

ROOT_MNT="$WORK/rootmnt"
mkdir -p "$ROOT_MNT"
# mount_installed <disk file> <ro|rw>: mount the installed root partition.
mount_installed() {
    local roflag=()
    [ "$2" = ro ] && roflag=(-r)
    rootloop=$(sudo losetup -f --show -P "${roflag[@]}" "$1")
    sudo udevadm settle || true
    local part
    for part in "${rootloop}"p*; do
        if [ "$(sudo blkid -o value -s UUID "$part")" = "$ROOT_UUID" ]; then
            case "$(sudo blkid -o value -s TYPE "$part")" in
                xfs) opts=$([ "$2" = ro ] && echo ro,norecovery || echo rw) ;;
                ext4) opts=$([ "$2" = ro ] && echo ro,noload || echo rw) ;;
                *) opts=$2 ;;
            esac
            sudo mount -o "$opts" "$part" "$ROOT_MNT" && return 0
        fi
    done
    sudo losetup -d "$rootloop"
    fail "installed root $ROOT_UUID not found in $1"
}
umount_installed() { sudo umount "$ROOT_MNT"; sudo losetup -d "$rootloop"; }

ROOT_UUID=$(jq -r .rootUuid "$BUNDLE/manifest.json")
mount_installed "$ROOT_DISK" rw
deploy_dir=$(sudo sh -c "ls -d '$ROOT_MNT'/ostree/deploy/*/deploy/*.0" | head -1)
[ -d "$deploy_dir/etc" ] || { umount_installed; fail "no ostree deployment /etc in root.disk"; }
STATEROOT_VAR="${deploy_dir%/deploy/*}/var"
STATEROOT_VAR="${STATEROOT_VAR#"$ROOT_MNT"}"
unit=wootc-e2e-boot-ledger.service
# The unit also prints what it saw on the console: Bluefin's native boot
# found an empty nonce and no VM ledger line (run 46910556401).
# SecureBoot is read through a pipe: od -j seeks by file size, and efivarfs
# can report 0, which left sb= empty (run 46794394893). lockdown= is the
# kernel's own view: Fedora kernels lock down when Secure Boot is on.
sudo tee "$deploy_dir/etc/systemd/system/$unit" >/dev/null <<UNIT
[Unit]
Description=wootc E2E boot ledger (test only)
After=graphical.target display-manager.service
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'sleep 40; mode=vm; grep -q wootc.host_uuid= /proc/cmdline && mode=native; mkdir -p /var/lib/wootc-e2e; { echo "wootc-e2e: \$mode before"; findmnt /var; ls -la --full-time /var/lib/wootc-e2e; od -c /var/lib/wootc-e2e/nonce; } > /dev/console 2>&1; sb=\$(cat /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d0-9d58-00a0c90ffe8a 2>/dev/null | tail -c1 | od -An -tu1 | tr -d " "); [ -n "\$sb" ] || sb=none; lk=\$(tr -s " " , < /sys/kernel/security/lockdown 2>/dev/null); [ -n "\$lk" ] || lk=none; printf "%%s boot=%%s sb=%%s lockdown=%%s dm=%%s user=%%s nonce=%%s\\\\n" "\$mode" "\$(cat /proc/sys/kernel/random/boot_id)" "\$sb" "\$lk" "\$(systemctl is-active display-manager.service)" "\$(getent passwd $LINUX_USER | cut -d: -f1)" "\$(cat /var/lib/wootc-e2e/nonce 2>/dev/null || echo none)" >> /var/lib/wootc-e2e/ledger; [ -s /var/lib/wootc-e2e/nonce ] || od -An -N8 -tx1 /dev/urandom | tr -d " " > /var/lib/wootc-e2e/nonce; sync; { echo "wootc-e2e: \$mode after"; ls -la --full-time /var/lib/wootc-e2e; cat /var/lib/wootc-e2e/ledger; } > /dev/console 2>&1; systemctl --no-block poweroff'
[Install]
WantedBy=graphical.target
UNIT
sudo mkdir -p "$deploy_dir/etc/systemd/system/graphical.target.wants"
sudo ln -sf "../$unit" "$deploy_dir/etc/systemd/system/graphical.target.wants/$unit"
sudo setfattr -n security.selinux -v system_u:object_r:systemd_unit_file_t:s0 \
    "$deploy_dir/etc/systemd/system/$unit" 2>/dev/null || log "could not label the test unit (no SELinux xattr support)"
umount_installed
pass "ledger unit installed in the deployment /etc"

# ── 4. host NTFS volume ──────────────────────────────────────────────────
log "4/6 host: copy root.disk into an NTFS volume at /wootc/disks/root.disk"
HOST_IMG="$WORK/host-ntfs.img"
NTFS_MNT="$WORK/ntfs"
rm -f "$HOST_IMG"
truncate -s 60G "$HOST_IMG"
# A PC disk: the EFI system partition, then Windows.
# No -q: sgdisk 1.0.10 has no such option and then exits 0 without writing a
# table (run 46788647159). Check that the GPT really holds both partitions.
sgdisk -n 1:2048:+512M -t 1:ef00 -c 1:EFI -n 2:0:0 -t 2:0700 -c 2:Windows "$HOST_IMG" >/dev/null
[ "$(sgdisk -p "$HOST_IMG" | awk '$1 ~ /^[0-9]+$/' | wc -l)" = 2 ] || fail "host: GPT was not written to $HOST_IMG"
mkdir -p "$NTFS_MNT"
# One writer at a time: the host mounts NTFS only while no guest runs.
# losetup -P can return before the kernel creates the partition nodes;
# wait for both, then ask partx.
ntfs_attach() {
    hostloop=$(sudo losetup -f --show -P "$HOST_IMG")
    local n=0
    while [ ! -b "${hostloop}p1" ] || [ ! -b "${hostloop}p2" ]; do
        sudo udevadm settle || true
        [ "$n" -eq 5 ] && { sudo partx -a "$hostloop" 2>/dev/null || true; }
        [ "$n" -ge 20 ] && fail "host: partition nodes for $hostloop never appeared"
        n=$((n + 1)); sleep 0.5
    done
}
ntfs_detach() { sudo umount "$NTFS_MNT" 2>/dev/null || true; sudo losetup -d "$hostloop" 2>/dev/null || true; }
ntfs_attach
sudo mkntfs -q -f -L Windows "${hostloop}p2"
sudo ntfs-3g -o big_writes "${hostloop}p2" "$NTFS_MNT"
sudo mkdir -p "$NTFS_MNT/wootc/disks"
# Fully allocated: with a sparse root.disk, a block that ntfs3 (native boot)
# allocated read back as zeros through ntfs-3g (vm2 XFS inode corruption,
# run 46915549023), and the reverse lost a VM write (run 46910556401).
sudo cp --sparse=never "$ROOT_DISK" "$NTFS_MNT/wootc/disks/root.disk"
sync
HOST_UUID=$(sudo blkid -o value -s UUID "${hostloop}p2")
sudo mkfs.vfat -F 32 -n EFI "${hostloop}p1" >/dev/null
ntfs_detach
rm -f "$ROOT_DISK"
HOSTED_DISK="$NTFS_MNT/wootc/disks/root.disk"
pass "host: NTFS UUID $HOST_UUID"

# read_ledger: print the guest's ledger, read offline from the NTFS-hosted disk.
read_ledger() {
    ntfs_attach
    sudo ntfs-3g -o ro "${hostloop}p2" "$NTFS_MNT"
    mount_installed "$HOSTED_DISK" ro
    sudo cat "$ROOT_MNT$STATEROOT_VAR/lib/wootc-e2e/ledger" 2>/dev/null || true
    umount_installed
    ntfs_detach
}

# boot_guest <label> <qemu args...>: boot until the guest powers itself off.
BOOT_TIMEOUT="${BOOT_TIMEOUT:-$NATIVE_TIMEOUT}"
# qmp_key <socket> <frames> <label> <qcode>...: press each key, one frame after.
qmp_key() {
    local sock=$1 frames=$2 label=$3 key; shift 3
    for key in "$@"; do
        printf '{"execute":"qmp_capabilities"}\n{"execute":"send-key","arguments":{"keys":[{"type":"qcode","data":"%s"}]}}\n' "$key" |
            timeout 5 socat - "UNIX-CONNECT:$sock" >/dev/null 2>&1 || true
        sleep 1
    done
    sleep 2
    printf '{"execute":"qmp_capabilities"}\n{"execute":"screendump","arguments":{"filename":"%s/mok-%s.ppm"}}\n' "$frames" "$label" |
        timeout 5 socat - "UNIX-CONNECT:$sock" >/dev/null 2>&1 || true
}

# mok_drive <qmp> <serial> <frames>: answer MokManager as a person would.
# Each step waits for its own screen text on the serial console, so a key
# never lands on a later screen (agent-lessons: the Windows MokManager driver).
mok_drive() {
    local sock=$1 serial=$2 frames=$3 chars
    mok_wait() {
        for _ in $(seq 1 15); do grep -aq "$1" "$serial" && return 0; sleep 1; done
        log "MOK: no '$1' on the console"
        return 1
    }
    qmp_key "$sock" "$frames" 1-menu ret
    mok_wait 'Enroll MOK' || return 1
    qmp_key "$sock" "$frames" 2-enroll down ret
    mok_wait 'View key' || return 1
    qmp_key "$sock" "$frames" 3-continue down ret
    mok_wait 'Enroll the key' || return 1
    qmp_key "$sock" "$frames" 4-yes down ret
    mok_wait 'Password' || return 1
    chars=$(printf '%s' "$MOK_PASSWORD" | sed 's/./& /g')
    # shellcheck disable=SC2086
    qmp_key "$sock" "$frames" 5-password $chars ret
    mok_wait 'Reboot' || return 1
    qmp_key "$sock" "$frames" 6-reboot ret
}

boot_guest() {
    local label=$1; shift
    local serial="$EVIDENCE/$label-serial.log" qmp="$WORK/$label-qmp.sock" frames="$EVIDENCE/frames-$label"
    mkdir -p "$frames"; rm -f "$serial" "$qmp"
    # shellcheck disable=SC2086  # FIRMWARE is a list of QEMU arguments
    qemu-system-x86_64 -accel kvm -m 4096 -smp 2 -cpu host $FIRMWARE \
        -vga virtio -display none -nic none -qmp "unix:$qmp,server,nowait" -serial "file:$serial" "$@" &
    local qpid=$! n=0 deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
    while kill -0 "$qpid" 2>/dev/null; do
        if [ "$MOK_DRIVE" = pending ] && grep -aq 'perform MOK management' "$serial" 2>/dev/null; then
            mok_drive "$qmp" "$serial" "$frames" && MOK_DRIVE="done" || MOK_DRIVE=failed
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '{"execute":"qmp_capabilities"}\n{"execute":"screendump","arguments":{"filename":"%s/timeout.ppm"}}\n{"execute":"quit"}\n' "$frames" |
                timeout 5 socat - "UNIX-CONNECT:$qmp" >/dev/null 2>&1 || kill "$qpid"
            wait "$qpid" 2>/dev/null || true
            fail "$label: the guest did not power itself off within ${BOOT_TIMEOUT}s (see $label-serial.log)"
        fi
        # Shim's MOK countdown lasts 10 s, so poll every 2 s; a frame every 10 s.
        sleep 2
        n=$((n + 1))
        [ $((n % 5)) = 0 ] || continue
        printf '{"execute":"qmp_capabilities"}\n{"execute":"screendump","arguments":{"filename":"%s/%05d.ppm"}}\n' "$frames" "$((n / 5))" |
            timeout 5 socat - "UNIX-CONNECT:$qmp" >/dev/null 2>&1 || true
    done
    wait "$qpid" 2>/dev/null || true
}

# expect_ledger <lines> <last mode>: the ledger grew by one positive record.
expect_ledger() {
    ledger=$(read_ledger)
    printf '%s\n' "$ledger" > "$EVIDENCE/ledger-after-$2-$1.txt"
    [ "$(printf '%s\n' "$ledger" | grep -c .)" = "$1" ] || fail "ledger has $(printf '%s\n' "$ledger" | grep -c .) entries, expected $1: $ledger"
    last=$(printf '%s\n' "$ledger" | tail -1)
    case "$last" in "$2 "*) ;; *) fail "last boot was not $2: $last" ;; esac
    case "$last" in *" dm=active "*) ;; *) fail "$2 boot had no active display manager: $last" ;; esac
    case "$last" in *" user=$LINUX_USER "*) ;; *) fail "$2 boot lost the account $LINUX_USER: $last" ;; esac
}

VM_FIRMWARE="-machine q35 -bios $OVMF"
vm_boot() {
    FIRMWARE=$VM_FIRMWARE
    ntfs_attach
    # QEMU runs as this user; ntfs-3g ignores chmod, so map ownership.
    sudo ntfs-3g -o "big_writes,uid=$(id -u),gid=$(id -g)" "${hostloop}p2" "$NTFS_MNT"
    boot_guest "$1" -drive "file=$HOSTED_DISK,format=raw,if=virtio"
    ntfs_detach
}

# ── 5. VM boot, native boot, VM boot ─────────────────────────────────────
log "5/6 vm1: boot the installed disk in a VM, as Phase 1 does"
vm_boot vm1
expect_ledger 1 vm
ntfs_attach
sudo ntfs-3g -o ro "${hostloop}p2" "$NTFS_MNT"
mount_installed "$HOSTED_DISK" ro
nonce=$(sudo cat "$ROOT_MNT$STATEROOT_VAR/lib/wootc-e2e/nonce" 2>/dev/null || true)
umount_installed
ntfs_detach
[ -n "$nonce" ] || fail "vm1 wrote no nonce"
# The control for the Secure Boot check below: without Secure Boot, the
# kernel does not lock down.
case "$(read_ledger | tail -1)" in *" lockdown=[none],"*) ;; *) fail "vm1: lockdown is on without Secure Boot, so it cannot prove Secure Boot: $(read_ledger | tail -1)" ;; esac
pass "vm1: VM boot recorded, nonce $nonce"

# Stage the ESP the way arming does (vm_promotion_esp.go): the image's shim,
# GRUB and MokManager in EFI/<vendor>, the kernel and native initramfs in
# EFI/wootc/promotion, and a grub.cfg of the shape vmPromotionGrubMenu
# writes. Arming points a one-shot BCD entry at EFI/<vendor>/shimx64.efi;
# with no Windows here, the firmware's removable-media path stands in for
# it: EFI/BOOT/BOOTX64.EFI is the same shim, which loads the GRUB beside it,
# and that GRUB reads its grub.cfg from its built-in EFI/<vendor> prefix.
vendor=$(jq -r '.efiVendor // empty' "$BUNDLE/manifest.json")
[ -n "$vendor" ] || fail "export: the image's signed boot chain was not exported (no efiVendor)"
options=$(awk '$1 == "options" { $1 = ""; sub(/^ /, ""); print }' "$BUNDLE/entry.conf")
[ -n "$options" ] || fail "installed entry has no options line"
# The serial console is test-only, as WOOTC_E2E_DRIVE adds it on Windows.
options="$options wootc.host_uuid=${HOST_UUID^^} loop=/wootc/disks/root.disk console=tty0 console=ttyS0,115200"
printf '%s\n' "$options" > "$EVIDENCE/native-cmdline.txt"
cat > "$WORK/grub.cfg" <<GRUB
# wootc native promotion
set default=0
set timeout=5

menuentry "Linux" {
    linux /EFI/wootc/promotion/kernel $options
    initrd /EFI/wootc/promotion/native-initramfs
}
GRUB
cp "$WORK/grub.cfg" "$EVIDENCE/grub.cfg"
ESP_IMG="$WORK/esp.img"
ntfs_attach
sudo dd if="${hostloop}p1" of="$ESP_IMG" bs=4M status=none
ntfs_detach
sudo chown "$(id -u):$(id -g)" "$ESP_IMG"
mmd -i "$ESP_IMG" ::/EFI ::/EFI/BOOT "::/EFI/$vendor" ::/EFI/wootc ::/EFI/wootc/promotion
mcopy -i "$ESP_IMG" "$BUNDLE/shimx64.efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$ESP_IMG" "$BUNDLE/grubx64.efi" ::/EFI/BOOT/grubx64.efi
for member in shimx64.efi grubx64.efi mmx64.efi; do
    [ -f "$BUNDLE/$member" ] && mcopy -i "$ESP_IMG" "$BUNDLE/$member" "::/EFI/$vendor/$member"
done
[ -f "$BUNDLE/mmx64.efi" ] && mcopy -i "$ESP_IMG" "$BUNDLE/mmx64.efi" ::/EFI/BOOT/mmx64.efi
mcopy -i "$ESP_IMG" "$WORK/grub.cfg" "::/EFI/$vendor/grub.cfg"
mcopy -i "$ESP_IMG" "$BUNDLE/kernel" ::/EFI/wootc/promotion/kernel
mcopy -i "$ESP_IMG" "$BUNDLE/native-initramfs" ::/EFI/wootc/promotion/native-initramfs
ntfs_attach
sudo dd if="$ESP_IMG" of="${hostloop}p1" bs=4M conv=fsync status=none
ntfs_detach
rm -f "$ESP_IMG"
cp "$SB_VARS" "$WORK/sb-vars.fd"
if [ -n "$MOK_PASSWORD" ]; then
    certs=$(find "$BUNDLE" -maxdepth 1 -name 'mok-*.der' | sort | paste -sd:)
    [ -n "$certs" ] || fail "MOK: the export carries no image signing certificate"
    [ -f "$BUNDLE/mmx64.efi" ] || fail "MOK: the export carries no MokManager"
    command -v virt-fw-vars >/dev/null || fail "infra: no virt-fw-vars"
    mkdir -p "$WORK/mok"
    ( cd "$WIN/app" && WOOTC_MOK_REQUEST_OUT="$WORK/mok" WOOTC_MOK_CERTS="$certs" WOOTC_MOK_PASSWORD="$MOK_PASSWORD" \
        go test -count=1 -run '^TestMOKRequestFixture$' . ) >"$EVIDENCE/mok-request.log" 2>&1 ||
        fail "MOK: the app could not build the enrollment request"
    hex() { od -An -v -tx1 "$1" | tr -d ' \n'; }
    # The attributes the app writes: non-volatile, boot and runtime access.
    jq -n --arg new "$(hex "$WORK/mok/MokNew")" --arg auth "$(hex "$WORK/mok/MokAuth")" \
        '{version: 2, variables: [
            {name: "MokNew", guid: "605dab50-e046-4300-abb6-3dd810dd8b23", attr: 7, data: $new},
            {name: "MokAuth", guid: "605dab50-e046-4300-abb6-3dd810dd8b23", attr: 7, data: $auth}]}' > "$WORK/mok/vars.json"
    virt-fw-vars -i "$WORK/sb-vars.fd" -o "$WORK/sb-vars-mok.fd" --set-json "$WORK/mok/vars.json" >"$EVIDENCE/mok-vars.log" 2>&1 ||
        fail "MOK: could not queue the request in the Secure Boot NVRAM"
    mv "$WORK/sb-vars-mok.fd" "$WORK/sb-vars.fd"
    # virt-fw-vars --output-json writes attr as a string but --set-json needs
    # a number (run 46906227107). Read the queued request back.
    virt-fw-vars -i "$WORK/sb-vars.fd" --print > "$EVIDENCE/sb-vars.txt" 2>&1 || true
    for name in MokNew MokAuth; do
        grep -q "^$name " "$EVIDENCE/sb-vars.txt" || fail "MOK: $name is not in the Secure Boot NVRAM after queuing"
    done
    for cert in ${certs//:/ }; do openssl x509 -inform der -in "$cert" -noout -subject; done > "$EVIDENCE/mok-certs.txt" 2>&1 || true
    sbverify --list "$BUNDLE/kernel" > "$EVIDENCE/kernel-signers.txt" 2>&1 || true
    MOK_DRIVE=pending
    log "MOK: queued $(grep -c . "$EVIDENCE/mok-certs.txt") certificate(s); MokManager must ask once"
fi
log "5/6 native: Secure Boot on; firmware → image shim → image GRUB → native initramfs → root.disk on NTFS"
FIRMWARE="-machine q35,smm=on -global driver=cfi.pflash01,property=secure,value=on -drive if=pflash,format=raw,unit=0,readonly=on,file=$SB_CODE -drive if=pflash,format=raw,unit=1,file=$WORK/sb-vars.fd"
# The host disk is on AHCI, the controller of a typical PC, not VirtIO.
boot_guest native -drive "file=$HOST_IMG,format=raw,if=none,id=host" -device ide-hd,drive=host,bus=ide.0
if [ -n "$MOK_PASSWORD" ]; then
    [ "$MOK_DRIVE" = "done" ] || fail "MOK: MokManager was not driven to enrollment (state: ${MOK_DRIVE:-never shown})"
    pass "MOK: MokManager asked once and enrolled the image key"
fi
grep -aq 'wootc: attached raw root.disk' "$EVIDENCE/native-serial.log" || fail "native: the initramfs never attached root.disk from NTFS"
expect_ledger 2 native
# The kernel's own view: Fedora kernels lock down only when the firmware
# reports Secure Boot. The unit could not read efivarfs (sb=none in run
# 46803144353), so sb= is evidence only.
case "$(read_ledger | tail -1)" in *",[integrity],"*|*",[confidentiality]"*) ;; *) fail "native boot did not run with Secure Boot on: $(read_ledger | tail -1)" ;; esac
case "$(read_ledger | tail -1)" in *" nonce=$nonce") ;; *) fail "native boot did not see the VM's nonce" ;; esac
pass "native: booted the same installed system from NTFS and read the VM nonce"

# Windows needs the volume back closed. Kernel ntfs3 refuses a dirty volume
# even read-only, which makes it the discriminator here.
sudo modprobe ntfs3 || fail "infra: this host has no ntfs3 to check the dirty flag"
ntfs_attach
if sudo mount -t ntfs3 -o ro "${hostloop}p2" "$NTFS_MNT" 2>"$EVIDENCE/ntfs3-mount.err"; then
    ntfs_detach
    pass "native: the Windows volume was handed back clean"
else
    ntfs_detach
    fail "native: the Windows volume is dirty after shutdown ($(cat "$EVIDENCE/ntfs3-mount.err"))"
fi

log "6/6 vm2: boot the same disk in a VM again"
vm_boot vm2
expect_ledger 3 vm
pass "vm2: the VM path still boots after native promotion; ledger: $(read_ledger | cut -d' ' -f1 | tr '\n' ' ')"
