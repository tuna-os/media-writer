# Shared Migrate catalog

One catalog for the "Move this computer to TunaOS" mode of every TunaOS Media
Writer app: one logical image per entry, offered per platform.

| Platform key | App | Consumes it through |
|---|---|---|
| `windows-x86_64` | `../windows/` (wootc) | `windows/app/catalog_sync.py` → `windows/app/data/images.json` |
| `macos-arm64` | `../macos/` (Bootsahi) | `macos/scripts/sync-catalog.py` → app `catalog.json` + `docs/harness-results.json` |
| `linux` | `../linux/` (bootc-migrate) | embedded as `linux/tunaos_media_writer/data/catalog.json` |

Each consumer's generator has a `--check` mode, so a catalog edit that is not
regenerated fails that app's CI. The "Write a USB installer" targets do not
live here: the helper's `catalog` subcommand reads them from iso.tunaos.org.

## Contents

- `schema/catalog.schema.json` — catalog shape.
- `catalog.json` — the catalog. Seeded from wootc's `app/data/images.json`,
  Bootsahi's `catalog.json` + `docs/harness-results.json`, and the published
  images of bootc-migrate `catalog/sources.json` at `8c9b551` (the `linux` blocks).
- `scripts/validate-catalog.py` — schema plus the rules a schema cannot express.

```bash
pip install -r requirements.txt
just check        # validate + tests
```

## The offer gate

An image is offered only when its platform block carries evidence:

- **Windows:** `status: green` requires `evidence.ref`. `experimental` is the fail-safe default.
- **macOS:** `verified: true` requires `evidence.ref`, `passRate` and `date`, and `passRate`
  must be a clean `N/N` with N > 0. `cosign` must name a signer in `trustedSigners`, because
  the bootstrap agent refuses any other at first boot, after the disk is repartitioned.
- Refs must carry an explicit tag or digest, never `:latest`.

Never set `green` or `verified` from tag enumeration or a green build. Link the run.

## Order

The apps show entries in catalog order. Put the most proven entries first:
entries that are `green` on Windows, then entries that are `verified` on macOS,
then all other entries (experimental). Keep the order inside each group.
`validate-catalog.py` fails when an entry comes after a less proven one.

## Notes

- Linux blocks need no gate field: `bootc-rebase scan` checks the host
  against the image before anything changes.
- Windows blocks were seeded from wootc `app/data/catalog-policy.json` at
  tuna-os/wootc@7e93328: its `evidence.run` IDs became wootc run URLs. wootc
  kept `bluefin`, `aurora` and `bazzite` green with no recorded run; their
  evidence here is the run wootc `docs/status.md` links for each (GUI-driven
  runs from 2026-08-22, 2026-08-23 and 2026-10-15).
- Entry-level fields (`name`, `base`, `family`, `backend`) come from wootc.
  Bootsahi's wording is kept as `macos-arm64.description`. `grouper-gnome`'s
  `backend: composefs` is the amd64 image's; the Asahi build has not been
  probed.
