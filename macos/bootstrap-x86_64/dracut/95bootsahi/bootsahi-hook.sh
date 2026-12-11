#!/bin/bash
# dracut initqueue hook: start the Intel bootstrap once.
# It fires from initqueue/online and from initqueue/settled; the guard makes
# the first one the only one.

guard=/run/bootsahi-started
[ -e "$guard" ] && return 0
: >"$guard"

# This hook is sourced by dracut-initqueue, which can run under set -e: a
# failing command must not stop the hook before the status line.
status=0
/usr/libexec/bootsahi-intel || status=$?
echo "bootsahi-intel: [FAIL] the bootstrap stopped with status $status" >/dev/kmsg 2>/dev/null || true

# bootsahi-intel reboots on success. Here the install failed. Keep the log on
# the screen and do not restart: a restart loop would hide the reason.
echo "bootsahi-intel: the install did not finish. The log is in /run/bootsahi/install.log."
exec /bin/bash
