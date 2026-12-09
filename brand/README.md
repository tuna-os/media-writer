# Make your own Media Writer

This repository builds Escape Hatch. To ship the same apps under your
own name, fork the repository and change the brand. The product identity is
in one file, and a script applies it.

## 1. Edit `brand/brand.json`

| Field | TunaOS value | What it controls |
|---|---|---|
| `osName` | `TunaOS` | The name of the system in the app text ("Move this computer to TunaOS") |
| `productName` | `Escape Hatch` | The window titles, the installer names and the release names |
| `appId` | `org.tunaos.MediaWriter` | The Flatpak ID, the macOS bundle ID and the cache folder names |
| `urlScheme` | `tunaos-media-writer` | The link scheme (`<scheme>://build?target=…`) and the Linux command |
| `assetPrefix` | `TunaOS-Media-Writer` | The release file names (`<prefix>-macOS.dmg`) |
| `homepage` | `https://tunaos.org` | The About and help links (`<homepage>/docs`) |
| `catalogSite` | `iso.tunaos.org` | The site that serves the USB-installer catalog (`catalog-snapshot.json`) |
| `repository` | `tuna-os/media-writer` | Your GitHub `owner/repo`: the issue links, the release links and the helper's Go module path |
| `policyKey` | `TunaOS\MediaWriter` | The Windows Group Policy key (`HKLM\SOFTWARE\Policies\<policyKey>`) and the name of the ADMX template |

## 2. Apply it

```bash
python3 brand/apply.py          # replaces the committed values with the new ones
python3 brand/apply.py --check  # what CI runs (.github/workflows/brand.yml)
```

The script replaces each old value with the new one in the files that
`SURFACE` in `apply.py` lists. It also renames the files whose names hold the
app ID or the link scheme, for example `linux/<appId>.yml`. It does not change
copyright or licence lines: your fork keeps the original notices. Read the
diff, then commit it.

## 3. Replace what a script cannot

- **Icons.** `brand/icon.svg` is the Linux icon. `brand/icon-192.png` is the
  source of the macOS app icon. The default icon is the Noto Emoji fish (`brand/ICON-NOTICE.txt`).
  The Windows icon is `windows/app/build/appicon.svg`: run `just build-icon`
  in `windows/` after you replace it.
- **Images to install.** `catalog/catalog.json` lists the images that "Move
  this computer" offers. Its `trustedSigners` must name your cosign signers,
  and each `green` or `verified` entry needs evidence (`catalog/README.md`).
  Then run the projections: `python3 windows/app/catalog_sync.py` and
  `python3 macos/scripts/sync-catalog.py`.
- **The USB installer images.** The helper reads its catalog from
  `https://<catalogSite>`. Without such a site, it uses the copy built into
  it (`helper/internal/catalog/embedded`).
- **The Windows app.** The WinUI shell takes its names, colours and logos from
  a wootc brand. Add yours under `windows/app/branding/<id>/` (read
  `windows/app/branding/README.md`) and build that brand.
- **Secrets and hosting.** Signing and notarization secrets (`release.yml`,
  `macos-bootsahi-app-build.yml`, `windows-winui-preview.yml`), and the Asahi
  payload host (`PUBLIC_BASE` in `macos-build-payload.yml`).

## Names that stay

These internal names do not identify the product, so a fork can keep them:
the helper executables (`tunaos-media-helper`, `tunaos-media-engine`,
`tunaos-media-write-medium`), the Python package `tunaos_media_writer`, the
Swift package `Bootsahi` and the wootc project names.
