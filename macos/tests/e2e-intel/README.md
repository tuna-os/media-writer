# Intel VM E2E (dockur/macos)

This directory holds the E2E of the Intel flow of "move this Mac to Linux"
(issue #141). The design is in "The Intel VM E2E" in
[`MIGRATION.md`](../../docs/MIGRATION.md). Status: unproven.

## The base image

An unattended macOS install takes an hour or more. Thus one job makes a base
image, and each E2E run restores it from GHCR.

- `dockur.env` pins the dockur/macos source commit. The published image
  `dockurr/macos` 3.12 has no unattended install, so the E2E builds the image
  from the source.
- `prime.sh` starts dockur/macos with `MANUAL=N`. It mounts two files in the
  container:
  - `/custom.plist`, from `prime/make-custom-plist.py`: the dockur OpenCore
    configuration with the boot argument `serial=3` and with `SpoofVendor`
    off, so the SMBIOS vendor is `Apple Inc.`;
  - the first-boot script, from `prime/make-firstboot.sh`: the dockur script
    plus the harness. The harness is a LaunchDaemon (`prime/harness.sh`) that
    starts SSH at each boot and writes a serial marker. The first boot also
    adds the harness key and sudo with no password for `admin`.
- When SSH answers and the Darwin probe passes, the guest shuts down, and
  `prime.sh` packs `/storage`.
- The workflow `macos-e2e-intel-base.yml` pushes the pack, the probe record
  and the harness key to `ghcr.io/tuna-os/escape-hatch-macbase` with ORAS.
  The tag is `v<VERSION>-<key>`. The key is a hash of the dockur commit,
  `VERSION`, `MODEL`, `DISK_SIZE` and the files in `prime/`.

### macOS 15 is blocked

At the pinned commit, dockur cannot make an unattended install of macOS 15.
Its patch of the Recovery image (`src/install/recovery/patch.py`) looks for
a block of `rc.cdrom.sh` that the current macOS 15 Recovery image does not
have ("Expected exactly one rc.cdrom.sh bootstrap, found 0", run
48228855738). The same patch works on the macOS 13 Recovery image. Thus the
first cell is `VERSION=13` (decision D19 names 13 as the second cell; the
newest Macs with no T2 stop at macOS 13). The fix belongs in dockur/macos
([dockur/macos#587](https://github.com/dockur/macos/issues/587)).

### Hosts

The hosted runner pool mixes Intel and AMD hosts. On an AMD EPYC host,
OpenCore restarted 265 times and macOS never started (run 48399965430). Thus
`prime.sh` stops at once on a host that is not Intel. On Intel hosts, two
primes of macOS 13 stopped in different places (runs 48303005044 and
48361986900). The prime keeps the install logs of dockur for the next one.

## The control plane

- macOS: SSH on host port 2222 (`lib/mac-ssh.sh`). The Darwin probe needs
  `uname -s` to be `Darwin` and `sw_vers` to answer. An open port is not
  enough.
- Serial: the container output (`docker logs`) holds the serial port. The
  macOS kernel, the harness marker (`TUNAOS-E2E:`), the Intel bootstrap
  (`bootsahi-intel:`) and Linux all write there.
- Linux: QGA, as in the Windows E2E.

The Mac E2E workflows use the concurrency group `e2e-macos`. They never wait
on the Windows nightly, and the Windows nightly never waits on them.
