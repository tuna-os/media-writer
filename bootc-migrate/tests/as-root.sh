#!/usr/bin/env bash
# Run a command as root with the caller's exported environment.
#
# The E2E harness needs root (loop devices, podman --privileged, OVMF VARS)
# and the runner's environment (BASE_IMAGE, E2E_*, CARGO_HOME, PATH).
# `sudo -E` keeps that environment with Ubuntu 24.04's sudo, but Ubuntu
# 26.04's sudo-rs ignores -E ("preserving the entire environment is not
# supported"), and cargo then finds no toolchain (run 48757396487). This
# writes the exported variables to a file that root sources first, so it
# works with both.
set -euo pipefail
envfile=$(mktemp)
export -p >"$envfile"
exec sudo bash -c 'set -a; . "$1"; set +a; rm -f "$1"; shift; exec "$@"' as-root "$envfile" "$@"
