# Managed Windows VM lifecycle

The VM uses one Linux system in `<drive>:\wootc\disks\root.disk`.
A restart reuses that image and `vm\firmware-vars.fd`.
It does not redeploy Linux. Native promotion needs more proof (ADR 0004).

The [2026-10-30 decision on #596](https://github.com/tuna-os/wootc/issues/596#issuecomment-6514382140)
chose **Option A: VM-first remains required for RC**. A closed VM
issue does not prove the desktop or same-image native-promotion gate.
The source contracts below do not claim that the latest published tag
contains a complete, usable product with a VM-first workflow.

Standard releases still need to publish the signed runtime package.
The GUI offers explicit setup through `InstallVMRuntime`.
An executable alone is insufficient. The engine checks the complete runtime
against a signature before execution. An absent bundle makes the capability
unavailable. It does not cause a silent fallback to native install.

Setup fetches the signed release manifest before it downloads
`wootc-vm-runtime.zip`. An absent entry gives a clear unavailable error.
The download has a 256 MiB limit. Extraction verifies the archive hash and
each signed file, then publishes the complete directory in one rename.

Setup owns the image lock. It needs a protected parent and 2 GiB free.
Cancellation removes temporary files. A retry removes only reserved temporary
paths; it preserves an existing runtime and every Linux disk.

## Runtime contract

Stage QEMU for Windows 11.1.0 under `wootc\qemu`.
The tested installer supplies these files:

| Path | Purpose |
|---|---|
| `qemu-system-x86_64.exe` | VM process, with all its DLLs and support files |
| `share/edk2-x86_64-code.fd` | Firmware code; 3,653,632 bytes |
| `share/edk2-i386-vars.fd` | Firmware template; 540,672 bytes; copy once per installation |
| `builder-vmlinuz`, `builder-initramfs.img` | Initial preparation helper |
| `SHA256SUMS`, `SHA256SUMS.sig` | Domain-bound manifest, signed by the key embedded in this installer |

The manifest uses canonical relative paths, with no ambiguity about case.
Every runtime file must match the manifest. It rejects a DLL absent from the list. It also rejects links and changed files. Logs and writable firmware data stay outside this tree.
The installer checks permissions and reparse points before it loads the runtime.

QEMU uses an absolute path and a protected directory.
Its environment has an explicit allowlist. It does not inherit user PATH,
GTK/GIO/QEMU module paths, or user configuration locations.

WHPX must be enabled. The launcher selects `-cpu max`.
Before it enables preparation, the engine boots a small probe with WHPX.
The probe must emit a marker from actual guest code through a fresh serial file.
It uses a read-only disk with no operating system or user files.

The check has a 30-second deadline. A timeout is inconclusive on a slow or busy PC;
it does not prove incompatibility.
The cache expires after one minute and keys on the signed manifest and the accelerator.

The measured mode for the Linux window is `whpx,kernel-irqchip=off`.
Preparation and boot export may use `tcg` on a PC without WHPX
(`vmAccelerator`). The probe then runs with `tcg`. The Linux window has no
software fallback.

Each image still needs proof of CPU compatibility, especially with x86-64-v3.
A process does not prove acceleration, guest boot, or a usable desktop.

## Preparation and ownership

| Boundary | Required evidence or behavior |
|---|---|
| Target and scratch | Separate 40 GiB raw files; serials `wootc-root` and `wootc-scratch` |
| Helper memory | 3 GiB guest allocation; at least 6 GiB host RAM; lower-memory profiles need separate proof |
| Host capacity | At least 88 GiB free before file creation: target, scratch, and 8 GiB for Windows |
| Image | Immutable OCI digest; fresh installation and run IDs |
| Existing file | Never truncate or replace; preserve failed preparation for diagnosis |
| Helper completion | Exit zero, one structured receipt, then `STATUS=SUCCESS` |
| Receipt identity | Exact image/run/install IDs and the GPT GUID read from the target |
| Receipt validation | `filesystemVerified=true`, `efiVerified=true`, `accountOutcome=created` and exact username |
| Result transport | Private file-backed virtio channel owned by this QEMU launch; no public socket |

The 88 GiB gate is a conservative trial limit, not a measured physical minimum.
The scratch file is sparse. The helper stops if free space falls below the Windows reserve.
Product defaults still need a measurement of peak physical space on Windows.
A lighter image with a 2 GiB helper also needs proof for older PCs.
These are P0 requirements for the consumer path.

The app allocates all of `root.disk` and extends its Valid Data Length
(`fsutil file setvaliddata`), as the deployer path does. Native boot mounts
the file through Linux `ntfs3`, which then only overwrites clusters that
Windows settled. With a sparse `root.disk`, a block from the native boot
read back as zeros in the next VM boot (run 46915549023).

The host sends account input through private `fw_cfg` data.
The file contains a password hash, never a plaintext password.
It stays under the protected VM directory, outside logs and durable state.
The host removes it after the helper exits. After a crash, cleanup first takes
the image lock. It removes only account input, not the Linux disk.

The GUI reuses the Linux username and password fields. It derives the username
from Windows when possible. `PrepareVM` accepts these choices. Without an account,
`TryInVMFresh` refuses preparation.

Both host and helper accept the same account syntax: 1–32 characters,
`[a-z_][a-z0-9_-]{0,31}`. Host and helper reserve the names `root`, `nobody`, `daemon`, `bin` and `sys`.
They refuse these names before disk preparation. Passwords must be nonempty,
at most 1024 bytes, without NUL or line breaks. These choices create the Linux
account; they do not migrate Windows authentication.

While the helper runs, the app polls the result channel every 2 seconds.
It maps the names of known steps (`storage`, `network`, `pulling`, `installing`,
`personalizing`, `verifying`) to fixed `vm:progress` messages and percentages.
The guest chooses the step, never the text. The app drops unknown or oversized
records. Before this, the GUI showed one 0% message for all 68 minutes of
emulated preparation (run 46844041099).

This evidence proves the installed disk and the helper's account result.
A usable login and desktop still need independent guest evidence.

A mutex in Windows protects the image across engine processes.
An exclusive file handle also detects an unmanaged process that still has the
image open. Install, native boot, and uninstall use the same lock.
Native redeployment refuses a managed image until promotion can preserve it.
Uninstall locks each drive that it will clean. It keeps the disk and VM record
unless the user chooses to delete them.

## Headless commands

`wootc.exe vm` runs the same App methods as the GUI, for managed
deployments and the hosted E2E lane:

| Command | Result |
|---|---|
| `vm install-runtime -archive FILE -sha256 HEX` | Installs a local runtime archive through the verified installer of `InstallVMRuntime`. Only the download is skipped. |
| `vm prepare -image REF -username NAME -password-stdin` | Prepares the system and waits for the worker. The password comes from one line of standard input. |
| `vm promote` | Exports the boot inputs and arms one native start. |
| `vm status` | Prints the recorded state as JSON. |

Each command prints the state. It exits 0 only for `ready`, `stopped` or
`running`. With software emulation, `vm prepare` stops at `ready`. It does
not open the Linux window.

## Stop, restart and recovery

The viewer disables an abrupt quit through GTK.
Use the visible **Shut down Linux** control in the main app, or shut down inside Linux.
The main app can also close itself: it first requests a guest shutdown.
These controls prevent a silent power cut when a user closes the window.

QMP uses private inherited pipes. A job object in Windows owns the QEMU process.
The host creates QEMU suspended, assigns the job, then resumes it.
A crash before assignment can leave an inert process, but no unowned writer.

If the engine exits, Windows stops that process. The engine writes state before
launch. An interruption leaves a record that needs recovery.
It never trusts a reused process ID.

| Action or state | Contract |
|---|---|
| `StopVM` | Request ACPI shutdown; wait up to 90 seconds |
| Clean stop | Actual process exit and QMP `SHUTDOWN`, with `guest=true` and `reason=guest-shutdown` |
| Shutdown timeout | Guest keeps its writer lock; no clean-stop claim |
| `ForceStopVM` | Explicit force; mark the image as `needs_recovery` |
| Engine close | Request shutdown; force after the deadline; record recovery if unclean |
| Restart | Only from `ready` or `stopped`, with the same GPT identity |
| Stale active state | Recovery required; no automatic restart |
| `desktopReady` | Always false until independent guest evidence exists |
| Launch refused before a VM process can run | Preserve the prior verified `ready`/`stopped` phase and disk; record the error so a corrected retry remains possible |
| Failure after a writer could start | Do not infer a clean stop; require observed shutdown or mark recovery |

The bounded wait allows the engine to exit. A forced stop never becomes a
clean stop. Follow-up work includes filesystem recovery, account/login proof,
a desktop probe, and promotion of the same system to native boot.

The shutdown evidence follows the [QEMU QMP reference](https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html#event-SHUTDOWN).
A guest request to power off does not prove that each application saved its documents.

### Native promotion of the same installed system

Current source can try an export that does not arm boot from a VM with verified stopped state.
It uses the signed builder's advertised `export-boot` operation.
This needs a matching helper/runtime, rebuilt and re-signed; an older runtime without that operation
refuses. It attaches the existing target read-only, with no scratch disk,
network or account credentials.

The installed kernel must match its module tree and BLS entry.
A tmpfs overlay provides workspace for the installed `dracut`.
It creates a separate native initramfs with the required attach/storage closure.
It does not borrow a different kernel ABI as a fallback.

The bounded export contains fixed boot files and validated digests, bound to
the current run, installation and GPT disk identity. Artifacts stay under
`vm/native-boot-<run>`; `vm/promotion.json` records `exporting`,
`export-failed` or `boot-inputs-verified`, while VM state remains stopped.
The separate entry for native boot keeps the installed root/ostree options.
An export alone does not change the ESP or BCD.

Arming (`armVMNativeBoot`) follows a verified export. It does these steps:

1. It checks the export again: digests, run, installation, disk and the
   Windows volume.
2. It needs firmware trust for the Microsoft CA that signed the image's
   shim, with the same refusals as an install. A Secured-core PC that
   trusts only Windows gets a plain-language refusal.
3. It turns off Fast Startup and hibernation.
4. It stages the plan from `vm_promotion_esp.go` through the ESP
   ownership guard. The image's shim, GRUB and MokManager go in
   `EFI\<vendor>`. The kernel and native initramfs go in
   `EFI\wootc\promotion`. A `grub.cfg` also has a Windows entry.
5. Some catalog images have `mokEnroll`. Under Secure Boot, arming asks
   MokManager to enroll their certificates (`MokNew`, `MokAuth`), except
   the keys that MokListRT already holds. MokManager asks the person to
   confirm at the next boot. That one screen cannot be automated.
   The `native-promotion-mok` job in `windows-vm-native-promotion.yml`
   tests this path with Bluefin. It queues the app's own request in the
   Secure Boot NVRAM and answers MokManager with QMP key presses. The
   native boot must then run the kernel that the image key signs, with
   lockdown on. `windows-mok-firmware.yml` covers the write from
   Windows. On a hosted Windows runner, `queueMOKEnrollment` writes the
   request to the UEFI variables. The test reads both variables back,
   compares them with the request bytes, and deletes them. Run
   46959737137 passed on UEFI firmware with Secure Boot off.
6. It arms a one-time boot through the install's BCD transaction.

Windows stays the default boot. A refused chain or any later restart
starts Windows. `root.disk` does not change. `vm/promotion.json` then
records `armed`, the EFI path and the number of queued keys. Real runtime
acceptance on Windows hardware is still necessary.

#### Open design: updates and PCs without virtualization

An update in Linux changes the installed kernel and deployment. The
exported kernel and native initramfs on the ESP then do not match the
system. The deployer's `wootc-esp-sync` copies the system's own
initramfs, and that initramfs cannot attach `root.disk`. So a promoted
install needs another refresh. The proposed refresh: before each armed
native boot, Windows runs the read-only export again if the installed
deployment changed. The image and `root.disk` stay unchanged, and no
Linux service writes to the Windows ESP.

Some PCs have hardware virtualization turned off in their firmware.
Others do not use the hypervisor feature of Windows. The preparation
can then run under software emulation, then boot natively. The VM window
stays hardware-only.

The `helper-under-emulation` job measures the time
of that preparation. On a hosted runner with 4 vCPUs, run 46774277181
measured the Bonito install at 2779 seconds and the export at 193 seconds.
With KVM, the same run measured 358 seconds and 43 seconds. The emulated
preparation is slow, but it completes.

`tests/vm-native/run-native-promotion.sh` tests this chain on Linux KVM,
without Windows. The workflow is `windows-vm-native-promotion.yml`.
The helper installs a stock image and exports its boot inputs. The harness
copies `root.disk` into an NTFS volume. Then it boots the disk in a VM,
natively from NTFS with the exported entry, and in a VM again.

The export also carries the image's own signed boot chain: the
Microsoft-signed shim, and the GRUB and MokManager of the distribution.
It also carries up to eight certificates that the image signs its own
modules with. The native boot uses that chain with Secure Boot on. The
firmware loads the shim, the shim loads GRUB, and GRUB loads the kernel
and native initramfs from the ESP. `vm_promotion_esp.go` makes that ESP
plan for Windows arming.

A test unit in the guest records each boot. The harness needs the same
account and nonce in all three records. The native boot must have Secure
Boot on and must leave a clean NTFS volume. This proves the boot chain, not
Windows arming or a Windows-hosted VM.

The guest cannot read the `SecureBoot` variable from its service. So the
harness reads the kernel lockdown mode. Fedora kernels lock down only when
the firmware reports Secure Boot. The VM boot must show `[none]` as the
control, and the native boot must show `[integrity]` or `[confidentiality]`.

Run 46809564425 passed all three boots with Bonito. The native boot went
through the Fedora shim and GRUB with Secure Boot on, and the kernel showed
`[integrity]`. All three records show the account `tuna`. The native and the
second VM boot show the nonce of the first VM boot. The NTFS volume was clean
after the native boot.

## Required runtime acceptance (not supplied by the helper receipt)

Use an isolated Windows 11/WHPX fixture with at least 8 GiB of host RAM.
Keep 88 GiB free on the target volume.
Use a matching signed runtime and a pinned supported image.
Keep the account and disk disposable, not a user's live PC.

1. Record Windows `LastBootUpTime`, `bcdedit /enum all`, BitLocker and Fast
   Startup before preparation. Use the actual app account/`PrepareVM` route.
2. Retain the helper receipt and matching installation/GPT disk identity.
   Log in to the real graphical desktop using the chosen account; capture it.
   In a graphical editor, save a random nonce to
   `~/Documents/wootc-vm-first.txt`, change an application preference, and reopen
   both in the guest. A shell command or receipt is not graphical-login proof.
3. Request `StopVM`. Check for guest QMP `SHUTDOWN` evidence **and** actual
   process exit before you accept `stopped` with no writer.
4. `BootInVM` must reuse the same disk path/GPT identity and firmware variables.
   Reopen the nonce/preference graphically. Confirm Windows boot identity and
   boot configuration did not change: this must not need a host native reboot.
5. Native promotion arms a one-time boot and must leave the bytes of the
   target disk unchanged. Its gate needs a native login into the **same
   installed system**.
   Read the VM nonce/preference, then create a second native nonce.
   Return cleanly to Windows, launch the VM again, and read both markers.
   Do not mark that gate passed from export or a redeployed image.

`desktopReady` deliberately remains false; the draft guest observer is not a
substitute for a desktop observer that independent checks verify, with installation and connections complete.
Keep receipts, guest screenshots, process/shutdown evidence, host boot
observations and exact build/image/runtime identities together.

## Probe source

The embedded boot sector is 512 bytes. Its source is in
`app/vmprobe/serial-boot.S`. Reproduce it with GNU binutils:

```sh
as --32 app/vmprobe/serial-boot.S -o /tmp/probe.o
ld -m elf_i386 -Ttext 0x7c00 --oformat binary -e _start /tmp/probe.o -o /tmp/probe.img
sha256sum /tmp/probe.img app/vmprobe/serial-boot.img
```

Both hashes must be
`f591bb62b9fce510dc7a4a096940ffbfc596d925739416559017cfb2a92e7195`.
This probe proves execution of guest instructions, not Linux or desktop compatibility.
