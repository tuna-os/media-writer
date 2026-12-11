#!/usr/bin/env bash
# mac-ssh.sh — the macOS control plane of the Intel VM E2E (decision D18).
# Source it. It needs MAC_SSH_KEY (the harness private key) and, optionally,
# MAC_SSH_PORT (default 2222, the host port that dockur forwards to the guest's
# port 22) and MAC_SSH_USER (default admin).

: "${MAC_SSH_PORT:=2222}"
: "${MAC_SSH_USER:=admin}"

mac_ssh() { # command...
	ssh -i "${MAC_SSH_KEY:?MAC_SSH_KEY must name the harness key}" \
		-p "$MAC_SSH_PORT" \
		-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
		-o LogLevel=ERROR \
		"$MAC_SSH_USER@127.0.0.1" "$@"
}

mac_scp_to() { # local remote
	scp -i "${MAC_SSH_KEY:?}" -P "$MAC_SSH_PORT" \
		-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o ConnectTimeout=10 -o LogLevel=ERROR \
		"$1" "$MAC_SSH_USER@127.0.0.1:$2"
}

# darwin_probe prints one JSON object about the guest, and returns 0 only when
# the guest is Darwin and sw_vers answers. An open port or an SSH login alone
# is never enough: the same host port could reach another system.
darwin_probe() {
	local out
	out=$(mac_ssh /bin/sh -s 2>/dev/null <<'PROBE'
printf 'kernel=%s\n' "$(uname -s)"
printf 'product=%s\n' "$(sw_vers -productVersion 2>/dev/null)"
printf 'build=%s\n' "$(sw_vers -buildVersion 2>/dev/null)"
printf 'arch=%s\n' "$(uname -m)"
printf 'model=%s\n' "$(sysctl -n hw.model 2>/dev/null)"
printf 'vmm=%s\n' "$(sysctl -n kern.hv_vmm_present 2>/dev/null)"
printf 'sip=%s\n' "$(csrutil status 2>/dev/null | tr -d '\n')"
printf 't2=%s\n' "$(system_profiler SPiBridgeDataType 2>/dev/null | grep -c 'Model Name')"
printf 'user=%s\n' "$(id -un)"
printf 'sudo=%s\n' "$(sudo -n true 2>/dev/null && echo yes || echo no)"
PROBE
) || return 1
	printf '%s\n' "$out" | python3 -I -c '
import json, sys
d = dict(line.split("=", 1) for line in sys.stdin.read().splitlines() if "=" in line)
print(json.dumps(d, sort_keys=True))
'
	grep -qx 'kernel=Darwin' <<<"$out" && grep -Eq '^product=[0-9]+\.' <<<"$out"
}
