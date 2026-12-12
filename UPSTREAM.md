# Sync fixes with the Bluefin fork

`projectbluefin/media-writer` forked from `tuna-os/media-writer` on 2026-12-04 at
commit `ba8d0be4`. Both repositories share fixes across the divergence.

## Scope differences

- `projectbluefin/media-writer` installs Bluefin Dakota on Windows and Linux. It
  does not support macOS, Anaconda, or other distributions.
- `tuna-os/media-writer` (Escape Hatch) covers Windows, Linux, and macOS, plus
  Anaconda and all TunaOS variants.

These fork changes stay local to Bluefin and do not come here:

- Brand, catalog, and Dakota-only changes.
- Renovate root configuration and automated dependency updates.
- Bluefin CI-alert, compliance, governor, and agent-governance files.

## Watch mechanism

The scheduled workflow [`.github/workflows/fork-sync.yml`](.github/workflows/fork-sync.yml)
runs [`scripts/fork-sync.mjs`](scripts/fork-sync.mjs) (`watch`). For each new
merged pull request in `projectbluefin/media-writer`, it:

1. Skips changes that match the deduplication rules or stay local to Bluefin.
2. Classifies the change (`fix`, `feature`, `ci`, or `docs`) and estimates port
   difficulty (`easy`, `moderate`, or `hard`).
3. Opens one issue in `tuna-os/media-writer` with the marker
   `<!-- fork-sync-ref: projectbluefin/media-writer#<number> -->`.

## Deduplication

The watch never files a pull request when it:

- Already has an open or closed issue with its `fork-sync-ref` marker.
- Appears in local commit messages (`Upstream-PR: projectbluefin/media-writer#<number>`).
- Matches a local commit by git patch ID (`git cherry`).
- Appears as `landed`, `ported`, or `declined` in
  [`scripts/fork-sync-baseline.json`](scripts/fork-sync-baseline.json).

If an equivalent change already landed here under another title, close the watch
issue with a link to that commit or pull request. The closed issue keeps its
`fork-sync-ref` marker, so the watch never files it again.

## Port a change

Run `node scripts/fork-sync.mjs triage <issue>` to check scope and existing
citations before you start work.

1. Use `git cherry-pick -x <sha>` when the patch applies cleanly. This preserves
   the original author attribution.
2. When you port a change by hand, keep the original subject, preserve author
   attribution, and add `Upstream-PR: projectbluefin/media-writer#<number>` to
   the commit body.
3. Leave Bluefin-local files (brand, catalog, Dakota-only settings) out of the port.
4. Close the watch issue once the port lands, and link the commit or pull request.
