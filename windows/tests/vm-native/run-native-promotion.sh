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
#   3. host      root.disk is copied into an NTFS volume at
#                /wootc/disks/root.disk, as on a Windows C: drive.
#   4. native    QEMU boots the exported kernel and native initramfs with the
#                entry that vm_promotion.go writes. The initramfs must attach
#                root.disk from NTFS and boot the same installed system.
#
# Usage: run-native-promotion.sh [image] (default ghcr.io/tuna-os/bonito:gnome)
# Needs: /dev/kvm, podman, skopeo, qemu-system-x86_64, ntfs-3g, sgdisk, sudo.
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
mkdir -p "$WORK" "$EVIDENCE"

log() { printf '[native-promotion] %s\n' "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }
pass() { log "PASS: $*"; }

[ -c /dev/kvm ] || fail "no /dev/kvm"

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

log "1/4 install: helper VM installs the image into root.disk"
start=$(date +%s)
timeout "$INSTALL_TIMEOUT" qemu-system-x86_64 -accel kvm -display none -m 3072 -smp 2 -machine q35 -cpu max \
    -kernel "$BUILDER/builder-vmlinuz" -initrd "$BUILDER/builder-initramfs.img" \
    -append "console=ttyS0 quiet wootc.image=$IMAGE wootc.run_id=$RUN_ID wootc.install_id=$INSTALL_ID wootc.account_mode=create" \
    -fw_cfg "name=opt/wootc/install,file=$ACCOUNT" \
    -drive "file=$ROOT_DISK,format=raw,if=virtio,serial=wootc-root" \
    -drive "file=$SCRATCH,format=raw,if=virtio,serial=wootc-scratch" \
    -nic user -device virtio-serial \
    -chardev "file,id=ipc,path=$EVIDENCE/install-ipc.log" -device virtserialport,chardev=ipc,name=wootc.ipc \
    -serial "file:$EVIDENCE/install-serial.log" || fail "install helper exited non-zero (see install-serial.log)"
rm -f "$ACCOUNT" "$SCRATCH"
log "install took $(( $(date +%s) - start ))s"
result=$(grep -a '"type":"result"' "$EVIDENCE/install-ipc.log" | tail -1 || true)
grep -aqx 'STATUS=SUCCESS' "$EVIDENCE/install-ipc.log" || fail "install helper did not report STATUS=SUCCESS"
[ "$(jq -r .runId <<<"$result")" = "$RUN_ID" ] || fail "install result is for another run"
[ "$(jq -r .accountOutcome <<<"$result")" = created ] || fail "install did not create the account"
DISK_ID=$(jq -r .diskId <<<"$result")
pass "install: diskId $DISK_ID, account $LINUX_USER created"

# ── 2. export ────────────────────────────────────────────────────────────
log "2/4 export: helper VM builds the native initramfs from the installed image"
EXPORT_TAR="$WORK/boot-inputs.tar"
rm -f "$EXPORT_TAR"
timeout "$EXPORT_TIMEOUT" qemu-system-x86_64 -accel kvm -display none -m 3072 -smp 2 -machine q35 -cpu max \
    -kernel "$BUILDER/builder-vmlinuz" -initrd "$BUILDER/builder-initramfs.img" \
    -append "console=ttyS0 quiet wootc.image=$IMAGE wootc.run_id=$RUN_ID wootc.install_id=$INSTALL_ID wootc.operation=export-boot wootc.disk_id=$DISK_ID" \
    -drive "file=$ROOT_DISK,format=raw,if=virtio,serial=wootc-root,readonly=on" \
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
pass "export: $(jq -c '{kernelVersion,rootUuid}' "$BUNDLE/manifest.json")"

# ── 3. host NTFS volume ──────────────────────────────────────────────────
log "3/4 host: copy root.disk into an NTFS volume at /wootc/disks/root.disk"
HOST_IMG="$WORK/host-ntfs.img"
rm -f "$HOST_IMG"
truncate -s 60G "$HOST_IMG"
sgdisk -q -n 1:2048:0 -t 1:0700 -c 1:Windows "$HOST_IMG"
loopdev=$(sudo losetup -f --show -P "$HOST_IMG")
cleanup_loop() { sudo umount "$WORK/ntfs" 2>/dev/null || true; sudo losetup -d "$loopdev" 2>/dev/null || true; }
trap cleanup_loop EXIT
sudo mkntfs -q -f -L Windows "${loopdev}p1"
mkdir -p "$WORK/ntfs"
sudo ntfs-3g -o big_writes "${loopdev}p1" "$WORK/ntfs"
sudo mkdir -p "$WORK/ntfs/wootc/disks"
sudo cp --sparse=always "$ROOT_DISK" "$WORK/ntfs/wootc/disks/root.disk"
sync
HOST_UUID=$(sudo blkid -o value -s UUID "${loopdev}p1")
cleanup_loop; trap - EXIT
rm -f "$ROOT_DISK"
pass "host: NTFS UUID $HOST_UUID"

# ── 4. native boot ───────────────────────────────────────────────────────
# The same entry that vm_promotion.go writes: the installed options, plus the
# Windows volume and the root.disk path.
options=$(awk '$1 == "options" { $1 = ""; sub(/^ /, ""); print }' "$BUNDLE/entry.conf")
[ -n "$options" ] || fail "installed entry has no options line"
cmdline="$options wootc.host_uuid=${HOST_UUID^^} loop=/wootc/disks/root.disk console=tty0 console=ttyS0,115200"
printf '%s\n' "$cmdline" > "$EVIDENCE/native-cmdline.txt"
log "4/4 native: boot the exported kernel + native initramfs from the NTFS disk"
SERIAL="$EVIDENCE/native-serial.log"
QMP="$WORK/qmp.sock"
FRAMES="$EVIDENCE/frames"
mkdir -p "$FRAMES"
rm -f "$SERIAL" "$QMP"
# The host disk is on AHCI, the controller of a typical PC, not VirtIO.
qemu-system-x86_64 -accel kvm -m 4096 -smp 2 -machine q35 -cpu host \
    -kernel "$BUNDLE/kernel" -initrd "$BUNDLE/native-initramfs" -append "$cmdline" \
    -drive "file=$HOST_IMG,format=raw,if=none,id=host" -device ide-hd,drive=host,bus=ide.0 \
    -vga virtio -display none -nic none \
    -qmp "unix:$QMP,server,nowait" -serial "file:$SERIAL" &
qpid=$!
qmp() { printf '{"execute":"qmp_capabilities"}\n%s\n' "$1" | timeout 5 socat - "UNIX-CONNECT:$QMP" >/dev/null 2>&1 || true; }
deadline=$(( $(date +%s) + NATIVE_TIMEOUT ))
n=0 attached=false rooted=false graphical=false
while kill -0 "$qpid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 5
    n=$((n + 1))
    qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$FRAMES/$(printf %05d "$n").ppm\"}}"
    grep -aq 'wootc: attached raw root.disk' "$SERIAL" 2>/dev/null && attached=true
    grep -aqE 'Reached target .*(Switch Root|initrd-switch-root)|Switching root' "$SERIAL" 2>/dev/null && rooted=true
    if grep -aqE 'Reached target .*[Gg]raphical|Started .*(gdm|GNOME Display Manager)' "$SERIAL" 2>/dev/null; then
        graphical=true
        sleep 45   # let the greeter or gnome-setup draw for the screenshots
        qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$EVIDENCE/native-desktop.ppm\"}}"
        break
    fi
done
qmp '{"execute":"quit"}'
wait "$qpid" 2>/dev/null || true
grep -aE 'wootc:|Reached target|emergency|Failed' "$SERIAL" | tail -60 > "$EVIDENCE/native-summary.txt" || true
$attached || fail "native: the initramfs did not attach root.disk from NTFS (see native-serial.log)"
pass "native: root.disk attached from NTFS"
$rooted || fail "native: no switch to the installed root"
pass "native: switched to the installed root"
$graphical || fail "native: no graphical target or display manager"
pass "native: graphical target reached on the same installed system"
