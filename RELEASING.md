# Releases of the apps

This file is about the release of the apps: the macOS DMG, the Windows MSI
and the Linux Flatpak. The tag is `media-writer-vX.Y.Z`.
`.github/workflows/release.yml` builds the three apps and makes the GitHub
Release. The other trees have their own release files, for example
`bootc-migrate/RELEASING.md` and `windows/docs/RELEASING.md`.

## Approval

On 2026-12-05 the owner gave a permanent approval for releases of the apps:
"release please don't wait on me automate the releases". Thus a release
through `release.yml` needs no OK for each request. The approval does not
change the rules for the other publish workflows in `AGENTS.md`.

## Automatic releases

`.github/workflows/auto-release.yml` makes a release from `main` when the
conditions below are true. No person must start it.

### When the workflow runs

- When a CI workflow of `main` completes with success. These workflows are
  `media-writer-linux`, `media-writer-helper`, `CI`, `bootc-migrate CI`,
  `check`, `Selftest` and `bootsahi-app-build`.
- Each day at 06:17 UTC. This run is a fallback.
- When a person starts it. The `dry_run` input is on by default.

### The conditions for a release

1. The commit is the head of `main`.
2. The commit has a change for the users since the last `media-writer-v*`
   tag. A change for the users is a change in one of these directories:
   `linux/`, `windows/`, `macos/`, `helper/`, `catalog/`, `bootc-migrate/`,
   `iso-builder/` and `brand/`. Markdown files, `docs/` directories,
   `.github/` directories and `.ste-budget` files do not count.
3. The change has no skip marker. A pull request with the label
   `release:skip` does not count. A commit with the trailer `Release: skip`
   does not count. A later change without a marker starts the release, and
   that release also contains the changes with a marker.
4. Each workflow run that the push to `main` started on the commit is
   complete. Each run has the result success, skipped or neutral. No
   commit status shows a failure or waits.
5. The last tag has its GitHub Release.

When a run is not complete, the workflow does nothing. The next CI workflow
or the daily run tries again. When a run failed, the workflow makes no
release.

### The version

- The next minor version, when one of the changes is a `feat`. The title of
  the pull request or the subject of a commit starts with `feat:`,
  `feat(scope):` or `feat!:`.
- Else the next patch version.

`.github/scripts/auto-release-plan.sh` makes this decision. Run it on your
computer to see the decision for a commit:

```sh
GH_REPO=tuna-os/media-writer SHA="$(git rev-parse origin/main)" .github/scripts/auto-release-plan.sh
```

### The release steps

1. The workflow makes the tag through the API.
2. The workflow starts `release.yml` on the tag with `workflow_dispatch`.
   A tag that the workflow pushes with `GITHUB_TOKEN` starts no workflow.
   GitHub lets a workflow start a dispatch with `GITHUB_TOKEN`.
3. `release.yml` builds the tagged commit. It writes the release notes from
   the pull requests that people merged since the last tag.

A release takes some hours. The workflow does not wait for it. While
`release.yml` runs, a new run of the workflow waits. When `release.yml`
fails, the tag has no release. Then each new run stops with an error. Look
at the failed run and run it again:

```sh
gh run rerun <run-id> --failed -R tuna-os/media-writer
```

Do not delete a tag to start again without a reason.

### Stop the automatic releases

Set the repository variable `MEDIA_WRITER_AUTO_RELEASE` to `off`. A dry run
continues to work.

### Make a test run

```sh
gh workflow run auto-release.yml -R tuna-os/media-writer -f dry_run=true
```

The summary of the run shows the decision, the gate and the release notes.
A dry run makes no tag and no release.

## The name of the app

The title of the release is the first heading of `README.md` at the tag.
The project changes its name from TunaOS Media Writer to Escape Hatch. When
the first heading is the new name, the notes also give the old name. The tag
prefix and the names of the files stay the same. The website uses these file
names.

## The MSIX and the Microsoft Store

The MSIX package for the Microsoft Store is a spike. It is not in a release
yet. When the MSIX build is in `main`, add it to `release.yml` as a file of
the release, next to the MSI. Do not attach the development certificate of
the spike. That certificate must never ship.

The automatic release stops when the MSIX is built and attached. The
upload to the Store (Partner Center) is a manual step for the owner. It
needs the account and the credentials of the owner. No workflow has them.
