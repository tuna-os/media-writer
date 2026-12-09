# The MSIX package

The MSIX is the package for the Microsoft Store. The Store listing uses
the name "Escape Hatch". Partner Center gave this identity to the
package:

- Package name: `EscapeHatch.EscapeHatch`
- Publisher: `CN=00398F6B-4DAD-4526-90A6-2903E9F842C0`

The package is a spike. On 2026-12-05, no person had installed it on a
test machine, and the Store had not accepted it. On the same day, a
hosted runner installed, started and removed it in run
[47474207180](https://github.com/tuna-os/media-writer/actions/runs/47474207180). The [test checklist](#test-checklist) gives the status of each
step. The MSI and the setup program stay the packages that persons
install today.

## What the package holds

The package holds the same files as the MSI bundle: the app, the engine,
the media helper and the image engine. The layout is the same. One file
is new: `Package.appxmanifest`. It names the package, and it asks
Windows for two rights:

- `runFullTrust`: the app and the engine are normal Windows programs.
- `allowElevation`: the engine and the helper must run as administrator.
  The engine makes disk partitions, writes the EFI system partition and
  changes the boot configuration. The helper writes to a USB device.

The manifest also declares the `tunaos-media-writer` link scheme. The
MSI writes this scheme to the registry. The MSIX cannot write to that
part of the registry, so the manifest declares it, and Windows registers
it for this package only.

The package holds no Group Policy templates. The MSI puts the templates
in `PolicyDefinitions` for administrators to copy. A Store package
installs for one user and cannot put files in that place.

## How the package differs from the MSI

| Point | MSI | MSIX |
|---|---|---|
| Install scope | The whole machine | One user |
| Install place | `C:\Program Files\wootc Native\<brand>\bundle` | A folder that Windows owns, with the package version in its name |
| Removal | The uninstall entry in Settings | Remove the package in Settings |
| Updates | Install the new MSI over the old one | The Store replaces the whole package |
| Signature | None today | The Store signs the package after it accepts it |

## Build the package

The workflow `MSIX spike (Store package)` builds the bundle for the
`tunaos` brand and packs it. The package and a development certificate
are in the run artifacts. On a Windows machine with the bundle built,
run:

```powershell
./shell/packaging/msix/build-msix.ps1 -BrandId tunaos `
  -PackageDirectory out/msix-bundle -OutputDirectory out/msix `
  -Version 0.0.0 -FileName EscapeHatch.msix
```

The script stamps the version into a copy of the manifest. The manifest
in the tree keeps version `0.0.0.0`. With no certificate given, the
script makes a certificate for that run only and signs with it.

Trust the `.cer` file on the test machine before you install the
package. That certificate is for tests only. It must never ship. The
Store signs the package that it gives to users, so the submitted
package needs no certificate from this repository.

## Test checklist

The package must pass all eight steps before the Store submission. Use
a clean Windows 11 VM, and make a snapshot first: the app changes disk
partitions.

The install job of the workflow does the steps that a hosted runner can
do. The script is `shell/packaging/msix/test-msix-install.ps1`. It writes
one `PASS`, `FAIL` or `NOT RUN` line for each check, and each line names
its step. A step that the runner cannot do prints `NOT RUN: manual
checklist item N`.

Each status below is "proven", "unproven" or "not run". A status is
"proven" only when a run id shows it.

1. **Trust and install.** Import `EscapeHatch-dev.cer` into Local
   Machine, Trusted People. Install the package with
   `Add-AppxPackage .\EscapeHatch.msix`. The package must show in
   Settings, Apps, with the name Escape Hatch and the publisher
   `CN=00398F6B-4DAD-4526-90A6-2903E9F842C0`.
   - Trust, install and the identity on a hosted runner: proven, run
     [47474207180](https://github.com/tuna-os/media-writer/actions/runs/47474207180). The family name is
     `EscapeHatch.EscapeHatch_fjygz19jrdjsa`.
   - The entry in Settings, Apps: not run.
2. **Start.** Start the app from the Start menu. The app window must
   open, and no engine process must start. The app must find
   `native-package.json` and `Branding\brand.json` in the package folder.
   - Start, window and no engine process on a hosted runner: proven,
     run [47474207180](https://github.com/tuna-os/media-writer/actions/runs/47474207180). The runner starts the app
     through its application id, not the Start menu.
   - The app reads its bundle files: not run.
3. **Link.** Open `tunaos-media-writer://build?target=<a test target>`
   from a browser. The app must open with the link as its argument. The
   MSI gives the same result through its registry entry.
   - The link on a hosted runner (no browser): proven, run
     [47474207180](https://github.com/tuna-os/media-writer/actions/runs/47474207180). Windows gives the app the
     link as `tunaos-media-writer://build/?target=...`, with a slash
     after `build`. The app accepts that form.
   - The link from a browser: not run.
4. **Engine as administrator.** Start a move. The UAC prompt for
   `wootc-engine.exe` must show. The engine must run as administrator
   from the package folder under `WindowsApps`. This step tests
   `allowElevation`.
   - Not run. A hosted runner has no person to accept UAC, and the
     engine changes disks.
5. **ESP and BCD.** Let the move write the boot files. The engine must
   write its state to `C:\wootc`. It must write the ESP entries and add
   the one-time BCD entry. The build without a package does the same.
   Restart. The
   computer must start the deployer one time, and then Windows again.
   - Not run. This step needs a disposable disk and restarts.
6. **USB write.** In the USB installer mode, select a disposable USB
   device. The helper must ask for administrator rights, download the
   image and write the device. The device must start a test computer.
   - Not run. This step needs a USB device.
7. **Removal.** Remove the package in Settings. The package folder and
   the link scheme must go. `C:\wootc` stays: the uninstall flow of the
   app removes it, as for the MSI. Run that flow before you remove the
   package, and make sure that `C:\wootc` is gone.
   - Removal, the package folder and the link scheme on a hosted
     runner: proven, run [47474207180](https://github.com/tuna-os/media-writer/actions/runs/47474207180). The runner
     removes the package with `Remove-AppxPackage`, not in Settings.
   - The uninstall flow of the app: not run.
8. **Update.** Build the package with a higher version. Install it over
   the package from step 1. Look at the recovery tasks that the engine
   registered in step 5, and record their path. This step must fail
   today. See [Updates and the recovery
   tasks](#open-problems) under "Open problems".
   - Not run. This step needs the recovery tasks from step 5.

## The package in a release

Each release of the apps contains `EscapeHatch.msix`. `release.yml` calls
the workflow with `store_package`. The script then makes the package with
`-Unsigned`. It makes no certificate. The Store signs the package after it
accepts it.

The workflow stops when the package is in the release. The submission to
the Store is a manual step. It needs the Partner Center account of the
owner. `RELEASING.md` gives the steps.

## Open problems

- **Updates and the recovery tasks.** An update replaces the package
  folder. The recovery tasks do not point into that folder. When the
  engine arms a move, it copies itself to `C:\wootc\install` first. It
  registers the tasks against that copy. The copy stays in place across
  an update. Recovery runs only when the hash of the copy matches the
  recorded hash. While a move is in progress, the engine checks the
  tasks at each recovery start. A recovery start is a boot or a logon.
  The engine registers a task that is missing. It replaces a task that
  points at the wrong file. It does not replace a task that differs in
  any other field. Such a task is not its own. The engine reports it
  and leaves it in place. The check runs at the next boot or logon
  after a change, not at update time. A task that points at a missing
  file cannot start the engine. Its repair waits for the next start of
  the other task, or for a retry from the app.
- **State outside the package.** The app writes Linux state to
  `C:\wootc`. A full-trust program can write there from a package, but
  removal of the package does not remove that state. The app removes it
  in its own uninstall flow, as it does for the MSI.
- **Store approval.** `allowElevation` needs approval from Microsoft.
  The package cannot start the engine as administrator without it. This
  is a decision by Microsoft, not a build step. No person can prove it
  before a submission.
