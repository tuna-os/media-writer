# `tunaos-media-helper` protocol (version 1)

The Escape Hatch GUIs (macOS SwiftUI, Windows WinUI 3, Linux GTK4) never
build or write anything themselves. They spawn `tunaos-media-helper`, a Go CLI
in [`helper/`](./) that wraps the tacklebox engine (the same engine the
browser WASM build and `purebuild` use), and read its events.

## Transport

Every subcommand writes **JSON Lines** events (one JSON object per line, UTF-8)
to stdout, or to the file given by `--events PATH` (append; needed when the
helper runs elevated through an OS prompt that does not forward stdout — macOS
`osascript ... with administrator privileges`, Windows `ShellExecute runas`).
Human logs go to stderr.

Exit codes: `0` = success, `1` = failure (an `error` event precedes it),
`2` = usage error, `130` = cancelled (SIGINT/SIGTERM, or Windows
CTRL_BREAK; also: the GUI may create the file `--cancel-file PATH` and the
helper polls it every second).

`--events PATH` and `--cancel-file PATH` are accepted by every subcommand.

## Common events

```
{"event":"progress","phase":"download|unpack|overlay|erofs|esp|iso|write|verify","current":123,"total":456,"unit":"bytes|layers|steps","message":"Unpacking layer 3/12"}
{"event":"log","level":"info|warn","message":"..."}
{"event":"error","kind":"network|storage|permission|device-changed|verify-mismatch|image-mismatch|engine|cancelled|usage","message":"human readable, one sentence"}
```

`total` is `0` when unknown. GUIs must ignore unknown fields and unknown
`event` values.

Error kinds with extra fields:

- `storage` from the free-space check adds the numbers and the folder:
  `{"event":"error","kind":"storage","message":"This needs about 20 GB free in /home/u/.cache/…; there is 14 GB. Free up some space and try again.","requiredBytes":N,"availableBytes":M,"path":"/abs/dir"}`.
  `path` is the folder that is short of space. The GB numbers in the message
  are decimal (1 GB = 10⁹ bytes): `requiredBytes` rounded up,
  `availableBytes` rounded down.
- `image-mismatch` (no extra fields): the published live overlay does not fit
  any copy of the image that the registry still has. `build` finds this
  before it downloads the image.

## Subcommands

1. `version` →
   `{"event":"version","helper":"<semver>","engine":"<tacklebox module version>","protocol":1}`

2. `catalog [--base-url https://iso.tunaos.org]` → fetches
   `catalog-snapshot.json`, `builder-config.json` and `guided-catalog.json`
   from the base URL (falls back to a copy embedded at build time if offline,
   and says so with a `log` warn), and emits

   ```
   {"event":"catalog","snapshotDigest":"sha256:...","defaultTarget":"bonito:gnome:linux/amd64",
    "desktops":[{"id":"gnome","label":"GNOME","description":"..."}],
    "bases":[{"id":"bonito","label":"Fedora 44"}],
    "targets":[{"id":"bonito:gnome:linux/amd64","base":"bonito","desktop":"gnome","platform":"linux/amd64",
                "edition":"standard","hardware":"generic","image":"ghcr.io/tuna-os/bonito:gnome",
                "compressedSize":1625549436,"browserQualified":false}]}
   ```

   Only selectable, available targets; ordering of desktops/bases follows
   builder-config facet order. GUIs show standard/generic targets for the host
   architecture by default.

   A base `label` names the distribution ("Fedora 44"), never the code name.
   An app shows the pair as "TunaOS GNOME · based on Fedora 44"
   (`catalog/README.md`, "Display names"). The `id` is the code name in lower
   case; apps do not show it as a name.

3. `build (--target ID | --request build-request.json) --out PATH [--workdir DIR] [--flatpaks default|none|id,id] [--base-url URL] [--clean]`
   → builds the ISO with the tacklebox engine exactly as the browser does for
   that catalog target (BuildRequest v1 constructed the same way as
   `buildRequestFromForm` in `app/public/app.js`: pinned resolvedInputs,
   per-desktop `default_flatpaks` from builder-config, outputFilename, label).
   Emits progress events, then
   `{"event":"done","path":"/abs/out.iso","bytes":N,"sha256":"..."}`.

   Before it downloads anything, `build` does these checks:

   - **Live overlay.** When the request pins `platformManifestDigest` but
     not `liveOverlayDigest`, the helper reads the published overlay
     (`ghcr.io/tuna-os/live-overlay:<variant>-<flavor>`) for the target
     platform and its base annotation. It pins the overlay it read. When the
     overlay was built on another base, the helper builds that base instead:
     `platformManifestDigest` = `liveOverlayBaseDigest` = the overlay's
     base, `configDigest` = that base's config, `indexDigest` and
     `qualificationId` are cleared. It says so in an `info` log. When the
     registry no longer has that base, the build stops with
     `image-mismatch`. When no overlay is published, the request does not
     change.
   - **Free space** (`storage` error, see above). The model is
     `helper/internal/engine/space.go` `Requirement`: the ISO is about
     8 × the catalog's `compressedSize`. The work folder needs the ISO size
     plus 1 GiB, and the ISO folder needs the ISO size plus 256 MiB. When
     both are on the same disk, the sum applies: 16 × `compressedSize` plus
     1.25 GiB. Downloads kept from an earlier try are already on the disk,
     so the helper subtracts them. The website shows the same number.

   Work happens in `<workdir>/build-<key>`, one folder per target (image,
   platform and pinned digest). `--workdir` defaults to an OS cache folder.
   Every downloaded layer is kept there, checked against its digest, also
   after a failed or cancelled build. The next `build` of the same target
   starts from those files and continues a partly downloaded layer. The
   helper says so in an `info` log at the start, and names the folder and
   size it kept in an `info` log at the end of a failed build. The folder
   is deleted after a successful build, when a build of another target
   starts, and by `--clean` (which deletes kept files before it builds).

   Progress phases come in this order, each once: `download` (bytes of the
   image layers; `total` is the sum of the layer sizes), `unpack` (layers;
   the engine applies the last layers after the download ends), `overlay`
   (live overlay layers, then `steps` with `total` 0 while the live system is
   set up), `erofs` (bytes of the live root), `esp` (`steps`), `iso` (bytes
   of the ISO file, then of its checksum pass).

4. `medium --cell REF --out PATH [--resume] [--layout-name NAME]` → stages a
   prepared installer cell with the `tacklebox write-medium` engine. It never
   builds an ISO. `REF` is a registry ref or an OCI layout directory. Emits
   progress events, then
   `{"event":"done","path":"/abs/staged.img","bytes":N,"sha256":"...","manifest":"sha256:...","verified":true}`.
   The engine checks every chunk, the whole stream, and the read-back.
   `verified` covers the staged file; `write` checks the stick again. Pass
   the staged file to `write --iso` as the image. `--resume` keeps the target
   and skips chunks that already match. Before a byte is written, the engine
   checks the image's keyless Sigstore signature and its qualification
   receipt. The helper sets who must have signed it from the cell's
   repository (`helper/internal/engine/signers.go`) and passes the Sigstore
   trusted root it embeds. A cell from any other repository, or one whose
   signature or receipt does not check, fails with `verify-mismatch` and
   writes nothing.

5. `drives [--exclude PATH]` →
   `{"event":"drives","drives":[{"id":"stable id (disk serial/by-id path or Windows disk number+serial)","path":"/dev/sdb | /dev/disk4 | \\\\.\\PhysicalDrive2","name":"SanDisk Ultra","sizeBytes":N,"bus":"usb|sd|other","removable":true,"mounted":["/media/..."],"systemDisk":false}]}`.
   Never lists the system/boot disk or the disk that holds `--exclude PATH`
   (the ISO's own disk).

6. `write --iso PATH --device ID [--fd N] [--no-verify]` → re-resolves ID
   right before writing and refuses (`device-changed`) if path/size/serial no
   longer match; unmounts/locks/dismounts the disk's volumes (macOS
   `diskutil unmountDisk`, Windows FSCTL_LOCK_VOLUME + FSCTL_DISMOUNT_VOLUME
   on every volume of the disk, Linux: the GUI unmounts via udisks2), writes
   the raw ISO (macOS `/dev/rdiskN`, Windows `\\.\PhysicalDriveN`, 4 MiB
   aligned writes), fsyncs, reads back and compares SHA-256 (`verify` phase)
   unless `--no-verify`, ejects when done. `--fd N` = write to an
   already-open, inherited writable file descriptor instead of opening the
   path (Linux Flatpak: the GUI gets the fd from udisks2
   `Block.OpenDevice("w")` with polkit and passes it). Emits
   `{"event":"done","device":"...","bytes":N,"verified":true}`.

## Opening the app on a target

The website opens Escape Hatch on the image the visitor picked. That is a
GUI contract, not a helper subcommand; all three apps implement it the same
way.

```
tunaos-media-writer://build?target=yellowfin%3Agnome%3Alinux%2Famd64
<app> --target yellowfin:gnome:linux/amd64
```

- `target` is a catalog target id (the `id` of a `catalog` event target, the
  value `build --target` takes), URL-encoded in the link. An unencoded id is
  accepted too, and so are a slash before `?` (`build/?target=`) and any
  case in the scheme and action.
- Opening one selects that target exactly as if the user had picked it on
  step 1 and pressed Continue: the app shows step 2 (choose a USB stick or
  "Save ISO file only") and waits. It never starts a build or a write; the
  user still picks the drive and confirms the erase. Back returns to step 1
  with that desktop and base selected when step 1 offers them. Any catalog
  target is accepted, including other editions and platforms than step 1
  shows; the app builds exactly the linked id, or fetches the linked cell
  (see below).
- The link may name a cell: `...&cell=REF&digest=sha256:...`. `cell` names
  the prepared installer image to fetch instead of an ISO build. `digest`
  its manifest; the app refuses a staged file whose manifest differs. A
  `build-request.json` with a `cell` field behaves the same; requests
  without one keep the old builder.
- A link that arrives before the catalog has loaded is opened once it has.
- Refused, with a visible message and nothing selected: anything that is not
  `tunaos-media-writer://build` with exactly one `target`; an id not shaped
  `base:desktop:os/arch[/variant]` (lower-case `a-z 0-9 . _ -`); an id the
  catalog does not offer; any link while a build or write is running.
- Cell links add three refusals: more than one `cell` or `digest`; a
  `digest` without `cell`; a `digest` that is not `sha256:` plus 64 hex digits.

| | Scheme registration | A link while the app runs |
|---|---|---|
| Linux | `MimeType=x-scheme-handler/tunaos-media-writer;` and `Exec=tunaos-media-writer %u` in the desktop file (Flatpak exports it) | `GApplication` is unique: the second launch forwards its command line to the running window and exits |
| macOS | `CFBundleURLTypes` in `Info.plist`; SwiftUI `onOpenURL` | Launch Services delivers it to the running app's one window |
| Windows | The MSI (and the setup) writes `HKLM\Software\Classes\tunaos-media-writer` (`URL Protocol`, `shell\open\command` = `"…\bundle\Wootc.Shell.exe" "%1"`); removal deletes the key while it still names that shell | A new instance (the app has no single-instance mode) |

## Release assets

`release.yml` publishes, under stable names the website links as
`https://github.com/tuna-os/media-writer/releases/latest/download/<name>`:
`TunaOS-Media-Writer-macOS.dmg`, `TunaOS-Media-Writer-Windows-x64.msi`,
`TunaOS-Media-Writer-Linux-x86_64.flatpak`,
`TunaOS-Media-Writer-Linux-aarch64.flatpak` (when built), `SHA256SUMS` (over
the app assets) and `signing.json`. The release also holds `EscapeHatch.msix`,
the unsigned package for the Microsoft Store submission. It is not a website
download, and `signing.json` does not list it:

```
{"schemaVersion":1,"macos":"developer-id-notarized|adhoc","windows-x64":"authenticode|unsigned",
 "linux-x86_64":"unsigned","linux-aarch64":"unsigned"}
```

`linux-aarch64` is present only when that bundle is. The website shows
"first launch: right-click → Open" (macOS) / "More info → Run anyway"
(Windows) only for `adhoc` / `unsigned`.
The site tells users to check the download against the published SHA-256 checksum first.

The values record what the platform jobs actually did, never secret presence:
`macos-bootsahi-app-build.yml` uploads an artifact named `signing-macos` holding
`signing-macos.json` = `{"macos":"developer-id-notarized"}` only after
signing, notarization and stapling succeeded, else `{"macos":"adhoc"}`;
`windows-winui-preview.yml` (called with a brand) uploads `signing-windows-x64` holding
`signing-windows-x64.json` = `{"windows-x64":"authenticode"}` only after the
MSI's Authenticode signature verified, else `{"windows-x64":"unsigned"}`.
The release fails if either is missing or holds another value. Flatpak
bundles are not signed by any job.
