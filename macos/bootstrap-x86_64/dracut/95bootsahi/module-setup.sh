#!/bin/bash
# dracut module for the x86_64 bootsahi bootstrap (Intel Macs).
# The initramfs never switches root: the agent runs from it, as the wootc
# deployer does (windows/payload/deployer/module-setup.sh).

check() {
    return 0
}

depends() {
    echo "network kernel-modules"
    return 0
}

install() {
    # dracut defines moddir and initdir before it calls this hook.
    # shellcheck disable=SC2154
    inst_simple "$moddir/bootsahi-intel.sh" /usr/libexec/bootsahi-intel
    # shellcheck disable=SC2154
    chmod 0755 "$initdir/usr/libexec/bootsahi-intel"
    inst "$moddir/bootsahi-hook.sh" /usr/lib/dracut/hooks/initqueue/online/99-bootsahi.sh
    # The same hook at settled: a Mac with Wi-Fi only has no "online" moment
    # in the initramfs. A guard file keeps the two from both starting.
    inst "$moddir/bootsahi-hook.sh" /usr/lib/dracut/hooks/initqueue/settled/99-bootsahi.sh

    inst /usr/libexec/bootsahi-agent
    inst_simple /usr/libexec/bootsahi-agent-policy.sh
    inst_simple /usr/libexec/bootsahi-agent-recipe.sh
    inst_simple /usr/libexec/bootsahi-agent-device.sh
    inst_simple /usr/share/bootsahi/platform
    inst_simple /usr/share/bootsahi/install-config.schema.json
    inst_simple /usr/share/bootsahi/trusted-signers.json
    inst_simple /usr/share/bootsahi/bootstrap-release
    inst /usr/bin/fisherman
    inst /usr/bin/cosign

    # This initramfs mounts what it needs itself and has no root= to find.
    # Without this, gpt-auto-generator waits 90 s for a root device and then
    # prints an emergency-mode cascade on the screen (same fix as the wootc
    # deployer).
    rm -f "$initdir/usr/lib/systemd/system-generators/systemd-gpt-auto-generator"

    # The agent and fisherman's host-tool contract (checkRequiredTools in
    # fisherman's cmd/fisherman/main.go and its runner.Run call sites).
    inst_multiple \
        podman skopeo conmon crun jq \
        parted sfdisk sgdisk partprobe partx wipefs \
        mkfs.ext4 resize2fs mkfs.vfat mkfs.fat mkfs.xfs mkfs.btrfs mkswap \
        losetup dmsetup cryptsetup blockdev blkid lsblk \
        fsfreeze fstrim swapon swapoff fuser \
        useradd chpasswd nmcli NetworkManager curl ip \
        mount umount mountpoint reboot sleep cat sed grep cut sync tr \
        shred chroot install mv udevadm truncate dd df awk qemu-ga journalctl \
        tee which basename dirname readlink realpath date chown chmod cp ln ls \
        mkdir head wc tail stat sha256sum mktemp rm find sort uname seq
    inst_multiple -o restorecon ldd systemd-ask-password nft iptables
    # podman refuses to pull with no network helper in its helper directory
    # (seen: "could not find netavark"), even when the run uses --network host.
    inst_multiple /usr/libexec/podman/netavark /usr/libexec/podman/aardvark-dns \
        /usr/libexec/podman/catatonit
    inst_multiple -o /usr/share/containers/policy.json /usr/share/containers/registries.conf \
        /etc/containers/policy.json /etc/containers/registries.conf
    inst_multiple -o /etc/containers/storage.conf /usr/share/containers/storage.conf \
        /usr/share/containers/containers.conf
    # skopeo, podman and cosign read /etc/containers/policy.json. Fedora now
    # ships it under /usr/share only.
    if [ ! -e "$initdir/etc/containers/policy.json" ]; then
        inst_simple /usr/share/containers/policy.json /etc/containers/policy.json
    fi
    # The CA bundle, and the classic path that points at it. The path is a
    # symbolic link on Fedora, and dracut does not copy the link itself.
    inst_simple /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem
    # mkfs.ext4 reads its feature defaults from mke2fs.conf.
    inst_simple /etc/mke2fs.conf
    mkdir -p "$initdir/etc/pki/tls/certs"
    ln -sf ../../ca-trust/extracted/pem/tls-ca-bundle.pem "$initdir/etc/pki/tls/certs/ca-bundle.crt"
}
