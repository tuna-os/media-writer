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
newest Macs with no T2 stop at macOS 13). The fix belongs in dockur/macos.

## The control plane

- macOS: SSH on host port 2222 (`lib/mac-ssh.sh`). The Darwin probe needs
  `uname -s` to be `Darwin` and `sw_vers` to answer. An open port is not
  enough.
- Serial: the container output (`docker logs`) holds the serial port. The
  macOS kernel, the harness marker (`TUNAOS-E2E:`), the Intel bootstrap
  (`bootsahi-intel:`) and Linux all write there.
- Linux: QGA, as in the Windows E2E.

## The E2E run

The workflow `macos-e2e-intel.yml` builds the app binary for x86_64 on a
`macos-15` runner and the Intel bootstrap on an ubuntu runner. Then
`run-e2e.sh` restores the base image and runs these stages:

1. `restore`, `darwin`, `serial-marker`: macOS starts, and the Darwin probe
   passes.
2. `shrink`, `partitions`: the app (`tunaos-mac-move shrink`) shrinks the
   APFS container of macOS and makes TUNAESP, TUNABOX and TUNAROOT in one
   call. Its `stub_info.json` goes onto TUNAESP after a check against
   diskutil.
3. `markers`, `export`: one marker only in TUNABOX, one only in macOS. The
   app exporter writes the fixture home into TUNABOX.
4. `bootstrap-copy`: the bootstrap and its configuration go onto TUNAESP.
5. `startup-disk`: the app (`Bootsahi --make-startup-disk`) makes TUNAESP the
   startup disk (decision D5).
6. `snapshot`: a copy of `/storage` before the first restart, for a retry.
7. `bootstrap-boot`, `install`: the VM starts from TUNAESP, and the bootstrap
   installs the image.
8. `linux`, `no-apfs`, `box-marker`, `macos-marker`, `box-manifest`: Linux
   runs from TUNAROOT, and the kernel has no `apfs` module. Linux reads the
   box marker. It does not see the macOS marker. Linux reads each file of the
   box manifest with the same SHA-256. `migration-check` is SKIP until the
   bootstrap puts the importers into the installed system.
9. `way-back`: SKIP until we build the way back.

A SKIP is never a pass. The run stops at the first FAIL.

The Mac E2E workflows use the concurrency group `e2e-macos`. They never wait
on the Windows nightly, and the Windows nightly never waits on them.
