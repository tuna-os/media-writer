#!/bin/bash
# bootsahi-intel — the x86_64 bootstrap's first and only job (Intel Macs).
#
# GRUB on TUNAESP starts this initramfs with bootsahi.esp=PARTUUID=<TUNAESP>.
# This script mounts TUNAESP at /boot/efi, where bootsahi-agent looks for
# bootsahi/install-config.json and bootsahi/stub_info.json, runs the agent, and
# restarts into the installed system. The agent does every safety check and
# every disk change; this script adds only what an initramfs needs around it.
#
# Each step writes a "bootsahi-intel:" line to the kernel log, so the VM E2E
# can follow the steps on the serial console.
#
# Exit: 0 never returns (the machine restarts), 1 = install failed,
# 2 = nothing to do.
set -uo pipefail

ESP_MNT=/boot/efi
RUN_DIR=/run/bootsahi
export BOOTSAHI_RUN_DIR="$RUN_DIR"

mark() {
    echo "bootsahi-intel: $*" >/dev/kmsg 2>/dev/null || true
    echo "bootsahi-intel: $*"
}

cmdline_value() { # key
    local word
    for word in $(cat /proc/cmdline); do
        case "$word" in "$1"=*) printf '%s\n' "${word#*=}"; return 0 ;; esac
    done
    return 1
}

force_reboot() {
    sync
    umount -R "$ESP_MNT" 2>/dev/null || true
    # reboot -f goes through the systemd manager, which can hang in the
    # initramfs; -ff calls the syscall (wootc deployer, deploy-hook.sh).
    reboot -ff 2>/dev/null || true
    echo 1 >/proc/sys/kernel/sysrq 2>/dev/null || true
    echo b >/proc/sysrq-trigger 2>/dev/null || true
}

# find_ldso and dso_closure follow the wootc deployer
# (windows/payload/deployer/initramfs-lib.sh): copy a binary with each library
# it loads and its loader, so it runs on a system with other libraries.
find_ldso() {
    local c
    for c in /lib64/ld-linux-x86-64.so.2 /usr/lib64/ld-linux-x86-64.so.2; do
        [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    return 1
}

dso_closure() { # binary
    local bin="$1" ldso raw word saw_ldso=0 found=0
    ldso=$(find_ldso || true)
    [ -n "$ldso" ] && raw=$("$ldso" --list "$bin" 2>/dev/null || true)
    [ -z "${raw:-}" ] && raw=$(ldd "$bin" 2>/dev/null || true)
    [ -n "$raw" ] || return 1
    for word in $raw; do
        case "$word" in
            /*)
                [ -f "$word" ] || continue
                printf '%s\n' "$word"
                found=1
                case "$word" in */ld-linux*) saw_ldso=1 ;; esac
                ;;
        esac
    done
    [ "$found" = 1 ] || return 1
    [ "$saw_ldso" = 1 ] || [ -z "$ldso" ] || printf '%s\n' "$ldso"
    return 0
}

# deployment_dirs prints the ostree deployment directory and the stateroot's
# var directory of the installed system on the mounted target, or nothing.
deployment_dirs() { # target-mount
    local dep stateroot
    # Only <stateroot>/deploy/<checksum>.N. A find with -path '*/deploy/*.0' also
    # matched <stateroot>/backing/<checksum>.0 (the "deploy" in ostree/deploy),
    # which sorts first: the relabel and the E2E files went into the wrong
    # folder (seen on the local install image, run 48436863208).
    for dep in "$1"/ostree/deploy/*/deploy/*.[0-9]; do
        [ -d "$dep" ] && break
        dep=""
    done
    [ -n "$dep" ] || return 1
    stateroot=$(dirname "$(dirname "$dep")")
    printf '%s %s\n' "$dep" "$stateroot/var"
}

# stage_e2e_guest_agent gives the installed system a QEMU guest agent, for the
# VM E2E only (<ESP>/bootsahi/e2e exists). The harness probes the installed
# Linux over QGA, as the Windows E2E does. Files go to /etc and /var, which are
# the real ones at run time; the unit never starts when the image has its own
# qemu-ga. This follows stage_qemu_ga_into_target in
# windows/payload/deployer/phase2-overlay.sh.
stage_e2e_guest_agent() { # deploy-dir var-dir
    local dep="$1" var="$2" src pdir lib ldso=""
    src=$(command -v qemu-ga) || { mark "[WARN] no qemu-ga in the bootstrap"; return 1; }
    pdir="$var/usrlocal/lib/bootsahi-qga"
    rm -rf "$pdir"
    install -D -m0755 "$src" "$pdir/qemu-ga"
    while IFS= read -r lib; do
        install -D -m0755 "$lib" "$pdir/${lib##*/}"
        case "$lib" in */ld-linux*) ldso="${lib##*/}" ;; esac
    done < <(dso_closure "$src")
    if [ -z "$ldso" ] || ! "$pdir/$ldso" --library-path "$pdir" "$pdir/qemu-ga" --version >/dev/null 2>&1; then
        mark "[WARN] the staged qemu-ga does not run with its own libraries"
        rm -rf "$pdir"
        return 1
    fi
    install -d -m0755 "$var/usrlocal/bin" "$dep/etc/systemd/system/multi-user.target.wants"
    printf '#!/bin/sh\nexec /var/usrlocal/lib/bootsahi-qga/%s --library-path /var/usrlocal/lib/bootsahi-qga /var/usrlocal/lib/bootsahi-qga/qemu-ga "$@"\n' \
        "$ldso" >"$var/usrlocal/bin/bootsahi-qemu-ga"
    chmod 0755 "$var/usrlocal/bin/bootsahi-qemu-ga"
    cat >"$dep/etc/systemd/system/bootsahi-qemu-ga.service" <<'UNIT'
[Unit]
Description=QEMU guest agent for the Intel VM E2E (staged by the bootstrap)
ConditionPathExists=!/usr/bin/qemu-ga
ConditionPathExists=/var/usrlocal/bin/bootsahi-qemu-ga
After=local-fs.target
StartLimitIntervalSec=0

[Service]
ExecStartPre=/bin/sh -c 'echo "bootsahi: starting the staged qemu-ga" > /dev/kmsg'
ExecStart=/var/usrlocal/bin/bootsahi-qemu-ga --method=virtio-serial --path=/dev/virtio-ports/org.qemu.guest_agent.0
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
    ln -sf ../bootsahi-qemu-ga.service \
        "$dep/etc/systemd/system/multi-user.target.wants/bootsahi-qemu-ga.service"
    mark "staged qemu-ga for the VM E2E"
    return 0
}

# hide_other_esps keeps bootupd away from Apple's own ESP.
#
# bootc runs bootupd with the whole disk, and bootupd mounts the first
# partition of that disk with the ESP type (find_partition_of_esp in bootc's
# blockdev crate, which reads lsblk). On a Mac that is Apple's ESP, partition
# 1, not TUNAESP. The first run in CI (48302702786) put the installed loader
# there and left TUNAESP with none. So, for the length of the install, the
# kernel forgets each other ESP partition of this disk (partx -d). This
# changes the kernel's partition list only. The GPT on the disk stays the
# same, and unhide_other_esps (or the next start) brings the partitions back.
#
# This runs as the agent's pre-fisherman hook (BOOTSAHI_PRE_FISHERMAN_HOOK), not
# before the agent starts: the agent's own type change (sgdisk, then partx -u)
# makes the kernel read the table again and would bring the partitions back
# (run 48311559167). The state lives in a file, because the hook is a separate
# process.
HIDDEN_STATE="$RUN_DIR/hidden-esps"
hide_other_esps() { # tunaesp-device
    local esp="$1" base disk part num type
    base=$(basename "$(readlink -f "$esp")")
    disk=$(basename "$(dirname "$(readlink -f "/sys/class/block/$base")")")
    [ -n "$disk" ] && [ -b "/dev/$disk" ] || return 0
    for part in /sys/class/block/"$disk"/"$disk"*; do
        [ -e "$part/partition" ] || continue
        [ "$(basename "$part")" = "$base" ] && continue
        type=$(blkid -p -s PART_ENTRY_TYPE -o value "/dev/$(basename "$part")" 2>/dev/null)
        [ "${type,,}" = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ] || continue
        num=$(cat "$part/partition")
        if partx -d --nr "$num" "/dev/$disk" 2>/dev/null; then
            echo "$disk $num" >>"$HIDDEN_STATE"
            mark "hid the other ESP /dev/$(basename "$part") from the install (kernel view only)"
        else
            mark "[WARN] could not hide the other ESP /dev/$(basename "$part")"
        fi
    done
    udevadm settle >/dev/null 2>&1 || true
}

unhide_other_esps() {
    local disk num
    [ -f "$HIDDEN_STATE" ] || return 0
    while read -r disk num; do
        partx -a --nr "$num" "/dev/$disk" 2>/dev/null || true
    done <"$HIDDEN_STATE"
    rm -f "$HIDDEN_STATE"
}

# serial_console_for_e2e adds a serial console to the installed system's boot
# entries, VM E2E only. The installed kernel prints to the screen alone, and
# the VM has no screen, so a system that fails to start was silent in CI
# (run 48342080378: 15 minutes of nothing after the reboot).
serial_console_for_e2e() { # target-mount
    local conf n=0
    while IFS= read -r conf; do
        grep -q 'console=ttyS0' "$conf" && continue
        sed -i '/^options /s/$/ console=ttyS0,115200 systemd.journald.forward_to_console=1/' "$conf" && n=$((n + 1))
    done < <(find "$1/boot" -maxdepth 3 -path '*/loader*/entries/*.conf' -type f 2>/dev/null)
    mark "serial console added to $n boot entries (VM E2E)"
}

# relabel_installed_files gives the files that fisherman wrote from this
# initramfs (the account in /etc/passwd, /etc/shadow and /etc/group, the
# hostname, the home folder) the SELinux labels of the installed image. This
# initramfs runs with no SELinux policy, so those files had no label, and the
# installed system (enforcing) refused to read them: dbus-broker stopped with
# "nss_cache_populate_users: Permission denied", and NetworkManager with it
# (run 48394311749). setfiles from the installed image, in a chroot, writes the
# labels even here; restorecon would do nothing with SELinux off (the same
# finding as the wootc deployer, deploy.sh).
relabel_installed_files() { # deploy-dir var-dir
    local dep="$1" var="$2" fc="" path paths=() m type
    # Ask the installed system itself for its policy, inside the chroot, so
    # that a symbolic link in the path resolves against the target, not
    # against this initramfs. Run 48421069285 found no file_contexts from
    # outside the chroot.
    type=$(sed -n 's/^SELINUXTYPE=//p' "$dep/etc/selinux/config" 2>/dev/null | head -1)
    for fc in "/etc/selinux/${type:-targeted}/contexts/files/file_contexts" \
              "/usr/etc/selinux/${type:-targeted}/contexts/files/file_contexts"; do
        chroot "$dep" /usr/bin/test -f "$fc" 2>/dev/null && break
        fc=""
    done
    if [ -z "$fc" ]; then
        # Any policy in the deployment's etc or usr/etc, by a plain search.
        fc=$(cd "$dep" && find etc usr/etc -maxdepth 6 -path '*/contexts/files/file_contexts' 2>/dev/null | head -1)
        [ -n "$fc" ] && fc="/$fc"
    fi
    if [ -z "$fc" ]; then
        mark "[WARN] no SELinux file contexts in the installed image (type ${type:-unknown}); nothing relabelled"
        # Evidence on the serial port: the install log is copied before this step.
        mark "deployment: $dep"
        { ls -la "$dep" "$dep/etc/selinux" "$dep/usr/etc" 2>&1; ls "$dep/etc" 2>&1 | head -40; } | while IFS= read -r line; do mark "ls: $line"; done
        return 0
    fi
    for m in proc sys dev; do mount --bind "/$m" "$dep/$m" 2>/dev/null || true; done
    mount --bind "$var" "$dep/var" 2>/dev/null || true
    for path in /etc /var/home /var/roothome /var/usrlocal; do
        [ -e "$dep$path" ] && paths+=("$path")
    done
    if chroot "$dep" env PATH=/usr/sbin:/usr/bin:/sbin:/bin setfiles -F "$fc" "${paths[@]}" >>"$RUN_DIR/install.log" 2>&1; then
        mark "relabelled ${paths[*]} of $(basename "$dep") with $fc"
    else
        mark "[WARN] setfiles failed; the installed system may refuse its own account files"
    fi
    umount "$dep/var" "$dep/dev" "$dep/sys" "$dep/proc" 2>/dev/null || true
}

# enable_e2e_guest_exec lets the VM E2E run commands over QGA. RHEL-family
# images ship qemu-guest-agent with guest-exec blocked (FILTER_RPC_ARGS in
# /etc/sysconfig/qemu-ga), as the wootc deployer found. VM E2E only.
enable_e2e_guest_exec() { # deploy-dir var-dir
    local dep="$1" var="$2"
    mkdir -p "$dep/etc/sysconfig"
    printf '# Intel VM E2E: allow guest-exec and guest-file RPCs.\nFILTER_RPC_ARGS=""\n' \
        >"$dep/etc/sysconfig/qemu-ga"
    [ -x "$dep/usr/bin/qemu-ga" ] || return 0
    # The image's agent runs confined (virt_qemu_ga_t): guest-exec of
    # systemctl, getenforce, hostname or bootc gave no output (run
    # 48447163341), and a SELinuxContext= drop-in cannot start it at all
    # ("Failed to execute /usr/bin/qemu-ga: Permission denied", run
    # 48465192267). So the E2E runs a copy of the image's own binary from
    # /usr/local/bin: the relabel below gives it bin_t, and systemd starts a
    # bin_t service as unconfined_service_t. SELinux stays enforcing. The
    # image's unit is masked so that only one agent opens the port.
    install -D -m0755 "$dep/usr/bin/qemu-ga" "$var/usrlocal/bin/qemu-ga-e2e"
    mkdir -p "$dep/etc/systemd/system/multi-user.target.wants"
    ln -sf /dev/null "$dep/etc/systemd/system/qemu-guest-agent.service"
    cat >"$dep/etc/systemd/system/bootsahi-e2e-qemu-ga.service" <<'UNIT'
[Unit]
Description=QEMU guest agent for the Intel VM E2E (unconfined copy)
ConditionPathExists=/dev/virtio-ports/org.qemu.guest_agent.0
After=local-fs.target
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/local/bin/qemu-ga-e2e --method=virtio-serial --path=/dev/virtio-ports/org.qemu.guest_agent.0
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
    ln -sf ../bootsahi-e2e-qemu-ga.service \
        "$dep/etc/systemd/system/multi-user.target.wants/bootsahi-e2e-qemu-ga.service"
    mark "guest-exec allowed for the VM E2E (unconfined copy of the image's qemu-ga)"
}

# post_install runs after a good install: it mounts the target and finds the
# installed deployment.
post_install() {
    local stub uuid dev tmnt dirs e2e=0
    [ -f "$ESP_MNT/bootsahi/e2e" ] && e2e=1
    stub="$ESP_MNT/bootsahi/stub_info.json"
    uuid=$(jq -r '.partitions[]? | select(.role == "target") | .uuid' "$stub" 2>/dev/null | head -1)
    dev=$(readlink -f "/dev/disk/by-partuuid/$uuid" 2>/dev/null || true)
    [ -b "$dev" ] || { mark "[WARN] post-install: no target device"; return 1; }
    tmnt="$RUN_DIR/target"
    mkdir -p "$tmnt"
    mount "$dev" "$tmnt" || { mark "[WARN] post-install: cannot mount $dev"; return 1; }
    [ "$e2e" = 1 ] && serial_console_for_e2e "$tmnt"
    if dirs=$(deployment_dirs "$tmnt"); then
        if [ "$e2e" = 1 ]; then
            # shellcheck disable=SC2086
            stage_e2e_guest_agent $dirs || true
            # shellcheck disable=SC2086
            enable_e2e_guest_exec $dirs
        fi
        # shellcheck disable=SC2086
        relabel_installed_files $dirs
    else
        mark "[WARN] post-install: no ostree deployment on $dev"
    fi
    umount "$tmnt" || true
}

main() {
    local esp uuid dev rc
    mark "start $(tr '\n' ' ' </usr/share/bootsahi/bootstrap-release 2>/dev/null)"

    esp=$(cmdline_value bootsahi.esp || true)
    case "$esp" in
        PARTUUID=*) uuid="${esp#PARTUUID=}" ;;
        *) mark "[FAIL] no bootsahi.esp=PARTUUID=... on the kernel command line"; return 1 ;;
    esac
    uuid=${uuid,,}
    dev=""
    for _ in $(seq 1 60); do
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
        dev=$(readlink -f "/dev/disk/by-partuuid/$uuid" 2>/dev/null || true)
        [ -b "$dev" ] && break
        dev=""
        sleep 1
    done
    [ -n "$dev" ] || { mark "[FAIL] TUNAESP (PARTUUID $uuid) did not appear"; return 1; }
    mkdir -p "$ESP_MNT"
    if ! mount -t vfat "$dev" "$ESP_MNT"; then
        mark "[FAIL] cannot mount TUNAESP ($dev)"
        return 1
    fi
    mark "TUNAESP is $dev"

    # A guest agent in the initramfs, for the VM E2E: the harness can read the
    # agent's log while the install runs.
    if [ -f "$ESP_MNT/bootsahi/e2e" ] && [ -e /dev/virtio-ports/org.qemu.guest_agent.0 ]; then
        qemu-ga --daemonize -m virtio-serial -p /dev/virtio-ports/org.qemu.guest_agent.0 2>/dev/null &&
            mark "qemu-ga started in the initramfs"
    fi

    mark "agent start"
    rc=0
    BOOTSAHI_PRE_FISHERMAN_HOOK="/usr/libexec/bootsahi-intel hide-esps" \
        BOOTSAHI_NO_REBOOT=1 /usr/libexec/bootsahi-agent || rc=$?
    unhide_other_esps
    # VM E2E only: keep the install log on TUNAESP for the harness. Never on
    # a real Mac, because the ESP is world-readable.
    if [ -f "$ESP_MNT/bootsahi/e2e" ]; then
        cp "$RUN_DIR/install.log" "$ESP_MNT/bootsahi/e2e-install.log" 2>/dev/null || true
        lsblk -o NAME,PARTTYPE,PARTUUID,FSTYPE,LABEL,MOUNTPOINTS >"$ESP_MNT/bootsahi/e2e-lsblk.txt" 2>&1 || true
        sync
    fi
    case "$rc" in
        0)
            mark "agent done: install complete"
            post_install || true
            mark "INSTALL-OK; restarting into the installed system"
            force_reboot
            ;;
        2)
            mark "agent done: nothing to do (exit 2)"
            return 2
            ;;
        *)
            mark "[FAIL] agent exit $rc"
            tail -n 40 "$RUN_DIR/install.log" 2>/dev/null | while IFS= read -r line; do mark "log: $line"; done
            return 1
            ;;
    esac
}

if [ "${1:-}" = hide-esps ]; then
    mkdir -p "$RUN_DIR"
    hide_other_esps "${2:?usage: hide-esps TUNAESP-DEVICE}"
    exit 0
fi
main "$@"
