#!/usr/bin/env python3
"""Make the OpenCore config.plist of the Intel VM E2E from dockur's own.

dockur/macos takes /custom.plist in place of its assets/config.plist. The E2E
changes two values and nothing else:

* NVRAM boot-args gets ``serial=3``, so the macOS kernel log goes to the serial
  port that the harness records (decision D18 on #141). OpenCore deletes and
  writes boot-args at each start, so the value holds without SIP changes.
* PlatformInfo Generic SpoofVendor is false, so the SMBIOS vendor is
  "Apple Inc." and not "Acidanthera". A real Mac reports Apple, and the x86_64
  bootstrap checks this vendor before it installs.

Usage: make-custom-plist.py DOCKUR_CONFIG_PLIST OUT_PLIST
"""

import plistlib
import sys

APPLE_NVRAM = "7C436110-AB2A-4BBB-A880-FE41995C9F82"


def main(src: str, dst: str) -> int:
    with open(src, "rb") as handle:
        config = plistlib.load(handle)

    nvram = config["NVRAM"]["Add"][APPLE_NVRAM]
    args = nvram["boot-args"].split()
    if "serial=3" not in args:
        args.append("serial=3")
    nvram["boot-args"] = " ".join(args)
    if "boot-args" not in config["NVRAM"]["Delete"].get(APPLE_NVRAM, []):
        print("OpenCore does not rewrite boot-args at each start", file=sys.stderr)
        return 1

    generic = config["PlatformInfo"]["Generic"]
    if "SpoofVendor" not in generic:
        print("no PlatformInfo Generic SpoofVendor in the dockur config", file=sys.stderr)
        return 1
    generic["SpoofVendor"] = False

    with open(dst, "wb") as handle:
        plistlib.dump(config, handle)
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(main(sys.argv[1], sys.argv[2]))
