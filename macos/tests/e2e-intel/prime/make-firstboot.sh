#!/usr/bin/env bash
# make-firstboot.sh — build the first-boot script of the primed macOS base.
#
# dockur/macos runs its own first-boot LaunchDaemon (com.dockur.macos.firstboot)
# once, as root, to make the admin account. The E2E mounts this script in place
# of dockur's /run/install/firstboot/launch.sh. It is dockur's script with one
# block added after the account exists:
#   - the harness LaunchDaemon (harness.sh), which starts SSH at each boot and
#     writes a serial marker (decision D18 on #141);
#   - the harness public key, in a root-owned file that sshd reads, so no home
#     folder must exist yet;
#   - sudo with no password for admin, for the steps that need root (bless,
#     diskutil) over SSH.
#
# Usage: make-firstboot.sh DOCKUR_FIRSTBOOT HARNESS_SH PUBKEY_FILE > out.sh
set -euo pipefail

orig="${1:?usage: $0 DOCKUR_FIRSTBOOT HARNESS_SH PUBKEY_FILE}"
harness="${2:?}"
pubkey_file="${3:?}"
pubkey=$(tr -d '\n' <"$pubkey_file")
[[ "$pubkey" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+( .*)?$ ]] || { echo "not an ed25519 public key: $pubkey_file" >&2; exit 1; }
# The insertion point: dockur removes its own LaunchDaemon after the account
# package is in. A dockur change that moves this line must fail here, not
# give a base image with no harness.
anchor='if ! /bin/rm -f "$DAEMON"; then'
grep -qxF "$anchor" "$orig" || { echo "anchor line not found in $orig" >&2; exit 1; }

block=$(cat <<BLOCK
# ── Escape Hatch Intel VM E2E harness (macos/tests/e2e-intel/prime) ──
log "tunaos-e2e: installing the harness"
HARNESS_DIR="/Library/Application Support/tunaos-e2e"
/bin/mkdir -p "\$HARNESS_DIR"
/bin/cat > "\$HARNESS_DIR/harness.sh" <<'TUNAOS_HARNESS_EOF'
$(cat "$harness")
TUNAOS_HARNESS_EOF
/bin/chmod 0755 "\$HARNESS_DIR/harness.sh"
/bin/cat > /Library/LaunchDaemons/org.tunaos.e2e.harness.plist <<'TUNAOS_PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.tunaos.e2e.harness</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Library/Application Support/tunaos-e2e/harness.sh</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
TUNAOS_PLIST_EOF
/usr/sbin/chown root:wheel /Library/LaunchDaemons/org.tunaos.e2e.harness.plist
/bin/chmod 0644 /Library/LaunchDaemons/org.tunaos.e2e.harness.plist
/bin/mkdir -p /etc/ssh/sshd_config.d /etc/ssh/tunaos-e2e-keys
/bin/chmod 0755 /etc/ssh/tunaos-e2e-keys
printf '%s\n' '$pubkey' > /etc/ssh/tunaos-e2e-keys/admin
/bin/chmod 0644 /etc/ssh/tunaos-e2e-keys/admin
printf 'AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/tunaos-e2e-keys/%%u\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/100-tunaos-e2e.conf
if ! /usr/bin/grep -q '^Include /etc/ssh/sshd_config.d' /etc/ssh/sshd_config; then
  { /bin/cat /etc/ssh/sshd_config.d/100-tunaos-e2e.conf; /bin/cat /etc/ssh/sshd_config; } > /etc/ssh/sshd_config.tunaos
  /bin/mv /etc/ssh/sshd_config.tunaos /etc/ssh/sshd_config
fi
printf 'admin ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/tunaos-e2e
/bin/chmod 0440 /etc/sudoers.d/tunaos-e2e
/bin/launchctl bootstrap system /Library/LaunchDaemons/org.tunaos.e2e.harness.plist >> "\$LOG" 2>&1 || :
log "tunaos-e2e: harness installed"
BLOCK
)

while IFS= read -r line; do
	if [ "$line" = "$anchor" ]; then
		printf '%s\n\n' "$block"
	fi
	printf '%s\n' "$line"
done <"$orig"
