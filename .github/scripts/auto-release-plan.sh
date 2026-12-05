#!/usr/bin/env bash
# Decide whether main at $SHA gets an automatic release, and which version.
# Used by .github/workflows/auto-release.yml; RELEASING.md describes the rules.
#
# Needs: a full clone with tags, gh, jq; env GH_TOKEN and GH_REPO (owner/repo).
# Input env:  SHA (the main commit to release)
# Output:     key=value lines on stdout (also appended to $GITHUB_OUTPUT when set):
#             release=true|false, reason=..., last_tag, version, tag, bump
# A human-readable table goes to stderr (and to $GITHUB_STEP_SUMMARY when set).
#
# Rules:
# - The base is the newest media-writer-vX.Y.Z tag that is an ancestor of SHA.
# - A first-parent commit (one merged PR, or one direct commit) counts when it
#   changes a user-facing path and carries no skip marker.
# - User-facing paths: linux/ windows/ macos/ helper/ catalog/ bootc-migrate/
#   iso-builder/ brand/, minus Markdown/MDX, docs/ trees, .github/ trees and
#   .ste-budget files.
# - Skip markers: the PR has the label release:skip, or a commit message in it
#   has the trailer "Release: skip" (case and the space are free).
# - Version: next minor when a counted commit is a feat (PR title or a commit
#   subject "feat:" / "feat(scope):" / "feat!:"), otherwise next patch.
set -euo pipefail

: "${SHA:?SHA is required}" "${GH_REPO:?GH_REPO is required}"
out() { printf '%s=%s\n' "$1" "$2"; [ -n "${GITHUB_OUTPUT:-}" ] && printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; return 0; }
log() { printf '%s\n' "$*" >&2; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

USER_FACING_RE='^(linux|windows|macos|helper|catalog|bootc-migrate|iso-builder|brand)/'
NOT_USER_FACING_RE='(\.mdx?$|(^|/)docs/|(^|/)\.github/|(^|/)\.ste-budget$)'
FEAT_RE='^feat(\([^)]*\))?!?:'
SKIP_TRAILER_RE='^release: ?skip[[:space:]]*$'

last_tag=""
while read -r t; do
  if git merge-base --is-ancestor "$t" "$SHA" 2>/dev/null; then last_tag="$t"; break; fi
done < <(git tag -l 'media-writer-v*' --sort=-v:refname | grep -E '^media-writer-v[0-9]+\.[0-9]+\.[0-9]+$')
if [ -z "$last_tag" ]; then
  out release false; out reason "no media-writer-vX.Y.Z tag is an ancestor of $SHA"; exit 0
fi
out last_tag "$last_tag"

counted=0 feat=0
log "| Commit | PR | User-facing files | Skip | feat | Counts |"
log "|---|---|---|---|---|---|"
while read -r c; do
  [ -n "$c" ] || continue
  parent="$(git rev-parse "$c^1")"
  files="$(git diff --name-only "$parent" "$c")"
  uf="$(printf '%s\n' "$files" | grep -E "$USER_FACING_RE" | grep -Ev "$NOT_USER_FACING_RE" || true)"
  nuf=0; [ -n "$uf" ] && nuf="$(printf '%s\n' "$uf" | wc -l)"

  subject="$(git log -1 --format=%s "$c")"
  pr=""
  if [[ "$subject" =~ ^Merge\ pull\ request\ \#([0-9]+) ]]; then pr="${BASH_REMATCH[1]}"
  elif [[ "$subject" =~ \(\#([0-9]+)\)$ ]]; then pr="${BASH_REMATCH[1]}"
  else pr="$(gh api "repos/$GH_REPO/commits/$c/pulls" --jq '[.[]|select(.merged_at!=null)][0].number // empty' 2>/dev/null || true)"
  fi

  labels="" title=""
  if [ -n "$pr" ]; then
    prjson="$(gh api "repos/$GH_REPO/pulls/$pr" 2>/dev/null || echo '{}')"
    labels="$(jq -r '[.labels[]?.name]|join(",")' <<<"$prjson")"
    title="$(jq -r '.title // ""' <<<"$prjson")"
  fi

  # Every commit the first-parent commit brought in (one for a squash or a
  # direct commit, the whole PR branch for a merge commit).
  msgs="$(git log --format=%B "$parent..$c")"
  subjects="$(git log --format=%s "$parent..$c")"

  skip=no
  if [[ ",$labels," == *",release:skip,"* ]] || grep -qiE "$SKIP_TRAILER_RE" <<<"$msgs"; then skip=yes; fi
  isfeat=no
  if grep -qE "$FEAT_RE" <<<"$title" || grep -qE "$FEAT_RE" <<<"$subjects"; then isfeat=yes; fi

  counts=no
  if [ "$nuf" -gt 0 ] && [ "$skip" = no ]; then
    counts=yes; counted=$((counted + 1))
    [ "$isfeat" = yes ] && feat=1
  fi
  log "| \`${c:0:8}\` | ${pr:+#$pr} | $nuf | $skip | $isfeat | $counts |"
done < <(git rev-list --first-parent --reverse "$last_tag..$SHA")
log ""

if [ "$counted" -eq 0 ]; then
  out release false; out reason "no user-facing change without a skip marker since $last_tag"; exit 0
fi

v="${last_tag#media-writer-v}"
IFS=. read -r major minor patch <<<"$v"
if [ "$feat" -eq 1 ]; then bump="minor"; version="$major.$((minor + 1)).0"
else bump="patch"; version="$major.$minor.$((patch + 1))"; fi
out release true
out reason "$counted user-facing change(s) since $last_tag"
out bump "$bump"
out version "$version"
out tag "media-writer-v$version"
