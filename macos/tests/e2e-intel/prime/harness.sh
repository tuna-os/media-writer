#!/bin/bash
# The E2E harness LaunchDaemon in the primed macOS base image (decision D18 on
# #141). It runs as root at each start of macOS:
#   1. it starts the SSH server, the control plane of the Intel VM E2E;
#   2. it writes one marker line to the console, which the kernel copies to the
#      serial port (boot argument serial=3), as a second, read-only channel.
# The harness key and the sshd settings are written once by the first-boot
# step (make-firstboot.sh). This script only starts things and reports.
# macOS ships bash 3.2: keep this script to that.

PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export PATH
LOG="/var/log/tunaos-e2e-harness.log"

mark() {
  printf 'TUNAOS-E2E: %s\n' "$1" > /dev/console 2>/dev/null || :
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" >> "$LOG" 2>/dev/null || :
}

mark "harness start"
launchctl enable system/com.openssh.sshd >> "$LOG" 2>&1 || :
if ! launchctl print system/com.openssh.sshd >/dev/null 2>&1; then
  launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist >> "$LOG" 2>&1 || :
fi
launchctl kickstart system/com.openssh.sshd >> "$LOG" 2>&1 || :

# Wait for the network, then report once. sw_vers proves Darwin is up, not
# only a kernel: the harness probe over SSH asks the same questions.
count=0
while [ "$count" -lt 120 ]; do
  ip=$(ipconfig getifaddr en0 2>/dev/null)
  [ -n "$ip" ] && break
  count=$((count + 1))
  sleep 2
done
sshd=no
launchctl print system/com.openssh.sshd >/dev/null 2>&1 && sshd=yes
mark "darwin up version=$(sw_vers -productVersion 2>/dev/null) build=$(sw_vers -buildVersion 2>/dev/null) ip=${ip:-none} sshd=$sshd"
exit 0
