#!/usr/bin/env python3
"""A fake host for "Move this computer to TunaOS": one script installed
under the names flatpak-spawn, pkexec, bootc, systemctl and (at
<app-path>/libexec/) bootc-rebase, dispatching on the name it runs as.

The app runs the real command lines (flatpak-spawn --host pkexec
<app-path>/libexec/bootc-rebase …); only the programs are fake.

    FAKE_HOST_BOOTC    bootc (default: needs root, prints a booted image),
                       package (bootc installed, nothing booted),
                       missing (no bootc on the host)
    FAKE_HOST_BOOTED   the booted image (default ghcr.io/projectbluefin/bluefin:stable)
    FAKE_HOST_PKEXEC   ok (default) | dismiss
    FAKE_HOST_SOURCE   what bootc-rebase detects without a booted deployment:
                       unknown (default) | package (a Fedora/Ubuntu/Arch host)
    FAKE_HOST_READY    the package host readiness: ready (default) | refused
    FAKE_HOST_SCAN     yes (default) | no | fail
    FAKE_HOST_REBASE   ok (default) | fail
    FAKE_HOST_REBOOT   exit status of systemctl reboot (default 0)
    FAKE_HOST_WAY_BACK what `bootc-rebase status` reports: none (default),
                       named (a package host switched: Ubuntu 24.04 LTS),
                       unnamed (a rollback entry, no source name)
    FAKE_HOST_UNDO     ok (default) | fail
    FAKE_HOST_COMMIT   ok (default) | fail
    FAKE_HOST_DELAY    seconds between output lines (default 0)
    FAKE_HOST_LOG      every invocation's argv is appended here as JSON
"""

import json
import os
import sys
import time

NAMES = ("flatpak-spawn", "pkexec", "bootc", "systemctl")
REBASE = "bootc-rebase"
DEFAULT_BOOTED = "ghcr.io/projectbluefin/bluefin:stable"


def install(root: str) -> str:
    """Create the fake host under root: bin/ (put it first on PATH) and an
    app/ tree. Returns the path of a .flatpak-info naming app/ as app-path."""
    script = os.path.abspath(__file__)
    bin_dir = os.path.join(root, "bin")
    libexec = os.path.join(root, "app", "libexec")
    os.makedirs(bin_dir, exist_ok=True)
    os.makedirs(libexec, exist_ok=True)
    for name in NAMES:
        os.symlink(script, os.path.join(bin_dir, name))
    os.symlink(script, os.path.join(libexec, REBASE))
    info = os.path.join(root, "flatpak-info")
    with open(info, "w", encoding="utf-8") as fh:
        fh.write(f"[Application]\nname=org.tunaos.MediaWriter\n\n[Instance]\napp-path={root}/app\n")
    return info


def _say(stream, line: str) -> None:
    print(line, file=stream, flush=True)
    delay = float(os.environ.get("FAKE_HOST_DELAY", "0"))
    if delay:
        time.sleep(delay)


def _root() -> bool:
    return os.environ.get("FAKE_HOST_ROOT") == "1"


def flatpak_spawn(args):
    if args[:1] != ["--host"]:
        _say(sys.stderr, "fake flatpak-spawn: only --host is supported")
        return 1
    os.execvp(args[1], args[1:])


def pkexec(args):
    if os.environ.get("FAKE_HOST_PKEXEC") == "dismiss":
        _say(sys.stderr, "Error executing command as another user: Request dismissed")
        return 126
    os.environ["FAKE_HOST_ROOT"] = "1"
    try:
        os.execvp(args[0], args)
    except FileNotFoundError:
        _say(sys.stderr, f"Cannot run program {args[0]}: No such file or directory")
        return 127


def bootc(args):
    mode = os.environ.get("FAKE_HOST_BOOTC", "bootc")
    if mode == "missing":
        raise FileNotFoundError  # as if there were no bootc
    if args != ["status", "--json"]:
        return 2
    if mode == "package":
        print(json.dumps({"apiVersion": "org.containers.bootc/v1", "kind": "BootcHost",
                          "status": {"booted": None, "staged": None, "rollback": None}}))
        return 0
    if not _root():
        _say(sys.stderr, "ERROR Status: Initializing storage: This command must be executed as the root user")
        return 1
    image = os.environ.get("FAKE_HOST_BOOTED", DEFAULT_BOOTED)
    print(json.dumps({
        "apiVersion": "org.containers.bootc/v1", "kind": "BootcHost",
        "status": {"booted": {"image": {"image": {"image": image, "transport": "registry"},
                                        "imageDigest": "sha256:" + "0" * 64}}},
    }))
    return 0


def bootc_rebase(args):
    _say(sys.stderr, "Warning: could not open log file /var/log/bootc-rebase.log: Permission denied (os error 13)"
         if not _root() else "[boot-txn] none")
    if args == ["status"]:
        return _status()
    if args == ["undo", "--reboot"]:
        if not _root():
            _say(sys.stderr, "Error: This command must be run as root (e.g., using sudo).")
            return 1
        if os.environ.get("FAKE_HOST_UNDO") == "fail":
            _say(sys.stderr, "Error: package rollback entry is missing below /boot")
            return 1
        _say(sys.stdout, "Package-host rollback entry is now the default; the bootc deployment was not removed.")
        return 0
    if args == ["commit", "--apply", "--yes"]:
        if not _root():
            _say(sys.stderr, "Error: This command must be run as root (e.g., using sudo).")
            return 1
        if os.environ.get("FAKE_HOST_COMMIT") == "fail":
            _say(sys.stderr, "Error: commit refused: /sysroot is not mounted")
            return 1
        _say(sys.stdout, "Commit complete: 4 old-system path(s) deleted, 3.1 GiB reclaimed.")
        return 0
    if args[:1] == ["scan"] and len(args) == 2:
        mode = os.environ.get("FAKE_HOST_SCAN", "yes")
        if mode == "fail":
            _say(sys.stderr, "Error: failed to fetch manifest: 404 Not Found")
            return 1
        _say(sys.stdout, f"Scanning target image {args[1]}...")
        _say(sys.stdout, "=== Target image capabilities ===")
        _say(sys.stdout, f"Image:                 {args[1]}")
        if mode == "no":
            _say(sys.stdout, "Compatible:            NO")
            _say(sys.stdout, "  - no usr/lib/ostree/prepare-root.conf found — not an ostree/bootc image")
        else:
            _say(sys.stdout, "Compatible:            YES")
        _say(sys.stdout, "")
        _say(sys.stdout, "=== Hardware ===")
        return 0
    package = os.environ.get("FAKE_HOST_SOURCE", "unknown") == "package"
    if args[:2] == ["rebase", "--target-image"] and len(args) >= 3 and args[3:] == ["--plan-json"]:
        if not package:
            _say(sys.stderr, "Error: Not booted into a bootc deployment, and no rpm, dpkg or pacman database was found.")
            return 1
        _say(sys.stdout, "Source: package-managed host (rpm database), not a bootc deployment")
        _say(sys.stdout, json.dumps({"from": "package", "to": "ostree", "strategy": "PackageInstall",
                                     "implemented": True, "phases": [], "bootloader": "Grub"}, indent=2))
        return 0
    if package and args[:2] == ["rebase", "--target-image"] and len(args) >= 3:
        return _package_rebase(args[2], args[3:])
    if args[:2] == ["rebase", "--target-image"] and len(args) >= 3:
        if args[3:] == ["--plan"]:
            _say(sys.stdout, "Route: ostree -> composefs via CoreMigration (implemented)")
            _say(sys.stdout, "Phases: preflight -> import -> deploy -> bootloader")
            _say(sys.stdout, "Bootloader policy: SystemdBoot")
            return 0
        if args[3:]:
            return 2
        if not _root():
            _say(sys.stderr, "Error: This command must be run as root (e.g., using sudo).")
            return 1
        _say(sys.stdout, "Route: ostree -> composefs via CoreMigration (implemented)")
        _say(sys.stdout, f"Pulling {args[2]}")
        _say(sys.stderr, "phase 1/4: import")
        if os.environ.get("FAKE_HOST_REBASE") == "fail":
            _say(sys.stdout, "phase 2/4: deploy")
            _say(sys.stderr, "Error: deploy failed")
            _say(sys.stderr, "")
            _say(sys.stderr, "Caused by:")
            _say(sys.stderr, "    No space left on device (os error 28)")
            return 1
        _say(sys.stdout, "[deploy] bootc install to-existing-root")
        _say(sys.stdout, "[phase5] Rebuilding composefs initrd with systemd-boot support...")
        _say(sys.stdout, "Migration staged. Reboot to finish.")
        return 0
    return 2


def _status():
    mode = os.environ.get("FAKE_HOST_WAY_BACK", "none")
    _say(sys.stdout, "Migration status")
    if mode == "none":
        _say(sys.stdout, "  Route: no migration has been staged here")
        return 0
    _say(sys.stdout, "  Route: package -> ostree via PackageInstall")
    if mode == "named":
        _say(sys.stdout, "  Migrated from: Ubuntu 24.04 LTS")
    _say(sys.stdout, "  Rollback entry: Previous system (Ubuntu 24.04 LTS)")
    _say(sys.stdout, "  Commit: available — run `bootc-rebase commit` when ready")
    return 0


def _package_rebase(image, rest):
    """The package -> ostree route: --plan, the --dry-run readiness report,
    and the real run with its `=== Step N/8 · … ===` banners."""
    if rest == ["--plan"]:
        _say(sys.stdout, "Source: package-managed host (rpm database), not a bootc deployment")
        _say(sys.stdout, "Route: package -> ostree via PackageInstall (implemented)")
        return 0
    if rest == ["--dry-run", "--accept-cross-base"]:
        _say(sys.stdout, "=== Package host readiness ===")
        _say(sys.stdout, "  [ok] Boot mode: UEFI")
        if os.environ.get("FAKE_HOST_READY", "ready") == "refused":
            _say(sys.stdout, "  [REFUSED] Root filesystem: LVM root is not supported")
            _say(sys.stdout, "Package host decision: refused (see the REFUSED lines above)")
            _say(sys.stdout, "Dry run: nothing was changed.")
            return 0
        _say(sys.stdout, "  [WARNING] SELinux: disabled")
        _say(sys.stdout, "Package host decision: ready, with warnings")
        return 0
    if rest != ["--accept-cross-base"]:
        return 2
    if not _root():
        _say(sys.stderr, "Error: This command must be run as root (e.g., using sudo).")
        return 1
    _say(sys.stdout, "Route: package -> ostree via PackageInstall (implemented)")
    for n, title in enumerate(("Scan target image", f"Pull: {image}", "Boot snapshot: /boot",
                               "Deploy: bootc install to-existing-root (ostree)"), start=1):
        _say(sys.stdout, f"=== Step {n}/8 · {title} ===")
    if os.environ.get("FAKE_HOST_REBASE") == "fail":
        _say(sys.stderr, "Error: No space left on device (os error 28)")
        return 1
    _say(sys.stdout, "=== Step 8/8 · Bootloader: selecting the target entry ===")
    _say(sys.stdout, "Previous system entry staged.")
    return 0


def systemctl(args):
    return int(os.environ.get("FAKE_HOST_REBOOT", "0")) if args == ["reboot"] else 2


def main() -> int:
    name = os.path.basename(sys.argv[0])
    log = os.environ.get("FAKE_HOST_LOG")
    if log:
        with open(log, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"argv": [name, *sys.argv[1:]], "root": _root()}) + "\n")
    handler = {"flatpak-spawn": flatpak_spawn, "pkexec": pkexec, "bootc": bootc,
               "systemctl": systemctl, REBASE: bootc_rebase}[name]
    try:
        return handler(sys.argv[1:])
    except FileNotFoundError:
        _say(sys.stderr, f"{name}: command not found")
        return 127


if __name__ == "__main__":
    sys.exit(main())
