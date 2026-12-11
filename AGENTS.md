# AGENTS.md: agent guide for tuna-os/media-writer

Escape Hatch is one repository for every way onto TunaOS: an app for each
operating system, the browser ISO builder and the migration engine.
[`README.md`](README.md) lists the directories and the status.

The canonical agent rules for the tuna-os organization are in the
[AGENTS.md of tuna-os/tunaOS](https://github.com/tuna-os/tunaOS/blob/main/AGENTS.md).
Read it first. Each directory (`windows/`, `macos/`, `iso-builder/`,
`bootc-migrate/`) has its own `AGENTS.md`. It holds the rules for that tree and
wins over this file for that tree.

## Keep docs and the website up to date

Some changes need a docs update. Examples are what an app does, a screen, a step,
a supported system and an availability. Update the docs in the same PR. Or open a
linked PR at once and name it in the first PR.

| Fact | Where |
|---|---|
| The directories and the status of the apps | `README.md` |
| Status and plans of one app | `windows/docs/status.md`, `macos/ROADMAP.md` and the other roadmaps in each directory |
| Pictures of every screen | The `screenshots` branch. The `Screenshots` workflow writes it. Do not edit it by hand. |
| Name, app id, icons and links | `brand/brand.json`. Run `python3 brand/apply.py`. |
| Media Writer pages of the install guide, and their pictures | `docs/install-guide/get-media-writer.mdx`, `write-usb-stick.mdx` and `static/img/guide/` in tuna-os/docs |
| The writer in the tunaOS docs | `docs/IMAGE-INSTALLER.md` and `installer-medium/docs/retire-path.md` in tuna-os/tunaOS |

When a screen of an app changes, take the install guide pictures again from the CI
screenshots. Replace the old ones in tuna-os/docs and keep the credits page
true. Never leave a picture that shows an old screen. Open each new picture and
look at it first.

## Rules

- A claim counts only with a run id and with pictures that you opened. Mark each
  unproven item as unproven. Use "proven", "unproven" and "not run".
- A publish needs the owner's explicit OK for each request. This covers
  `windows-release.yml`, `windows-winget-publish.yml` and
  `bootc-migrate-release.yml`. The owner gave a permanent approval for
  `release.yml` on 2026-12-05. `auto-release.yml` starts it from a green
  `main`. [`RELEASING.md`](RELEASING.md) gives the rules.
- An upload to the Microsoft Store needs the owner. Do not make, ask for or
  touch the Partner Center account or its credentials.
- Use hosted GitHub runners first. Use other hardware only with evidence that a
  hosted runner cannot do the job.
- Never bypass a check. Never force-push. Never push to another agent's branch.
  Merge through the merge queue.
- Do not touch secrets, environments, signature keys or package visibility.
- Never post to another organization. Write the draft for the owner.
- Never raise `.ste-budget`. It is 0 here. Run `ste-lint.mjs` on your prose.
- A test must not pin the text of a sentence.
- The fish emoji (Noto Emoji) is the TunaOS app icon.

## Working alongside Hive

This repository is worked by Hive, an automated agent fleet that claims
issues labelled `stage/010-actionable` + `approved-direction`. If you are
an agent that is not Hive, feed and unblock that pipeline rather than
running a parallel one. Canonical guidance:
<https://github.com/tuna-os/.github/blob/main/AGENTS.md#working-alongside-hive>

- Don't implement or open a PR covering a `stage/010-actionable` +
  `approved-direction` issue unless James explicitly directs you to;
  skip anything with a live `hive:claim`, `stage/020-claimed`, or
  `stage/030-pr-in-progress`.
- Shape Hive-ready issues (problem, evidence, scope, acceptance
  checklist) instead of writing parallel PRs, and never add
  `approved-direction` to your own filings — that is a human signal.
- An open PR covering an issue locks Hive out of it
  (`stage/040-covered-by-pr`), even if red or abandoned: land promptly
  or close it and release the issue. Resolve review threads promptly.
- Be CI-light: never re-run a full suite to check greenness (cancelled
  ≠ failed), don't push no-op branch updates, batch related changes.
- Label honestly (`epic` is never-claim; `stage/045-needs-decision`
  parks for a maintainer ruling) and don't strip Hive's `stage/*`,
  `agent/*`, or `hive/*` labels.
- Security-sensitive work (auth, crypto, canonicalisation,
  account-recovery, sec-check findings) stays human-gated: shape the
  issue, flag the risk, and stop.
