# Intel bootstrap (x86_64)

This directory builds the install engine for Intel Macs (decision D4 in
[`MIGRATION.md`](../docs/MIGRATION.md)). It is a Linux kernel, an initramfs
and a GRUB. The app on the Mac copies these files onto TUNAESP. At the next start, GRUB
starts the initramfs, and the initramfs runs `bootsahi-agent`. The agent
installs the OS into TUNAROOT with fisherman, as on Apple silicon.

Status: unproven. The CI boot test installs a signed tunaOS image on an
Intel-Mac-shaped disk in QEMU. No run on a real Mac or in the macOS VM proves it yet.

## What the app does

1. It makes three partitions in the free space with `diskutil`:
   - `TUNAESP`: FAT32, 600 MB or more;
   - `TUNABOX`: exFAT, the moving box;
   - `TUNAROOT`: FAT32 or exFAT, all the remaining space. This is a
     placeholder. The agent formats it.
2. It copies the build output onto TUNAESP:

   ```text
   EFI/BOOT/BOOTX64.EFI        GRUB, with its grub.cfg inside
   bootsahi/vmlinuz
   bootsahi/initramfs.img
   bootsahi/bootstrap-release
   ```

3. It writes `bootsahi/install-config.json` (the schema is in
   [`install-config.schema.json`](../components/bootsahi-agent/install-config.schema.json))
   and `bootsahi/stub_info.json` onto TUNAESP:

   ```json
   {"partitions": [
     {"name": "TUNAESP", "role": "esp", "uuid": "<PARTUUID>"},
     {"name": "TUNABOX", "role": "box", "uuid": "<PARTUUID>"},
     {"name": "TUNAROOT", "role": "target", "uuid": "<PARTUUID>"}
   ]}
   ```

   The PARTUUID is the GPT partition GUID. `diskutil info -plist` shows it
   as `DiskUUID`.
4. It makes TUNAESP the startup disk (decision D5), and restarts.

The volume labels are part of the contract. The agent sets the ESP type on
`TUNAESP` and the Linux type on `TUNAROOT` (decision D6). It does not change a
partition with another label.

## What the bootstrap does

1. GRUB finds its own partition and its PARTUUID. If
   `bootsahi/install-config.json` is on it, GRUB starts the kernel with
   `bootsahi.esp=PARTUUID=<TUNAESP>`. If not, GRUB starts the loader of the
   installed system.
2. The initramfs mounts TUNAESP at `/boot/efi` and runs `bootsahi-agent` with
   the platform `intel-mac`. The agent checks the SMBIOS vendor, sets the
   partition types, verifies the amd64 image signature and runs fisherman.
   Fisherman puts the image store on TUNAROOT, not in RAM.
3. After a good install, the agent deletes `install-config.json`, and the
   computer restarts into the installed system. bootupd puts the loader of
   the installed system on TUNAESP.

Each step writes a `bootsahi-intel:` line to the kernel log. The VM E2E reads
these lines on the serial port.

For the VM E2E only, the file `bootsahi/e2e` on TUNAESP makes the bootstrap
add a QEMU guest agent to the installed system.

## Build and test

```sh
./scripts/build-bootstrap-x86_64.sh OUT_DIR
sudo ./scripts/test-bootstrap-x86_64-boot.sh OUT_DIR WORK_DIR
```

The workflow `macos-bootstrap-x86_64.yml` runs both on a hosted ubuntu runner
with KVM.
