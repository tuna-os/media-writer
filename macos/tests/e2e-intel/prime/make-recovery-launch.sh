#!/usr/bin/env bash
# make-recovery-launch.sh — dockur's Recovery launch script, with a file
# comparison that works in the macOS 13 Recovery environment.
#
# dockur's src/install/recovery/launch.sh checks the staged first-boot files
# with /usr/bin/cmp. macOS 13 Recovery has no cmp, so the check fails and the
# install is cancelled (run 48434393277; reported as dockur/macos#589). Until
# dockur fixes it, the E2E mounts this copy over /run/install/recovery/launch.sh.
# It replaces each "/usr/bin/cmp -s A B" with same_file A B, which uses cmp
# when it exists, else md5, else the byte count.
#
# Usage: make-recovery-launch.sh DOCKUR_RECOVERY_LAUNCH > out.sh
set -euo pipefail

orig="${1:?usage: $0 DOCKUR_RECOVERY_LAUNCH}"
grep -q '/usr/bin/cmp -s' "$orig" || { echo "no /usr/bin/cmp -s in $orig: dockur changed; drop this workaround" >&2; exit 1; }
anchor='exec >> "$LOCAL_LOG" 2>&1'
grep -qxF "$anchor" "$orig" || { echo "anchor line not found in $orig" >&2; exit 1; }

while IFS= read -r line; do
	printf '%s\n' "${line//\/usr\/bin\/cmp -s/same_file}"
	if [ "$line" = "$anchor" ]; then
		cat <<'FN'

# Intel VM E2E workaround (dockur/macos#589): Recovery has no /usr/bin/cmp.
same_file() {
  if [ -x /usr/bin/cmp ]; then
    /usr/bin/cmp -s "$1" "$2"
    return
  fi
  if [ -x /sbin/md5 ]; then
    [ "$(/sbin/md5 -q "$1")" = "$(/sbin/md5 -q "$2")" ]
    return
  fi
  [ "$(/usr/bin/wc -c < "$1")" = "$(/usr/bin/wc -c < "$2")" ]
}
FN
	fi
done <"$orig"
