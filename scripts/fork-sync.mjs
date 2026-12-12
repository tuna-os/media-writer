#!/usr/bin/env node
// Fork-sync watcher and triage helper for projectbluefin/media-writer.
//
// Usage:
//   node scripts/fork-sync.mjs watch [options]
//   node scripts/fork-sync.mjs list [--range <rev>] [--source <owner/repo>] [--format text|json]
//   node scripts/fork-sync.mjs check <ref> [--range <rev>] [--baseline <path>]
//   node scripts/fork-sync.mjs scope <ref> [--input <file>] [--format text|json]
//   node scripts/fork-sync.mjs triage <issue> [--repo <owner/repo>] [--range <rev>] [--baseline <path>]
//
// Exit codes:
//   watch   0 = completed
//   list    0 = completed
//   check   0 = already landed/cited/declined, 1 = not landed/cited
//   scope   0 = in scope for tuna-os, 1 = Bluefin-local (out of scope), 3 = unknown
//   triage  0 = port work remains, 1 = no port work remains
//   any     2 = command error

import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
export const DEFAULT_SOURCE = "projectbluefin/media-writer";
export const DEFAULT_REPO = "tuna-os/media-writer";
export const DEFAULT_BASELINE_PATH = join(SCRIPT_DIR, "fork-sync-baseline.json");
export const EXIT_ERROR = 2;
const EXIT_UNKNOWN_SCOPE = 3;

const REF_INPUT =
  /^(?:https?:\/\/)?(?:www\.)?(?:github\.com\/)?([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)(?:#|\/pull\/)(\d+)$/;
const REF_PATTERN =
  /\b([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)(?:#|\/pull\/)(\d+)\b/g;
const SHORTHAND_REF_PATTERN = /\bprojectbluefin#(\d+)\b/gi;
const CHERRY_PICK_PATTERN = /\(cherry picked from commit ([0-9a-f]{7,40})\)/gi;

const BOT_AUTHORS = new Set([
  "mergeraptor",
  "app/mergeraptor",
  "mergeraptor[bot]",
  "renovate",
  "app/renovate",
  "renovate[bot]",
  "dependabot",
  "app/dependabot",
  "dependabot[bot]",
]);

const BLUEFIN_LOCAL_EXACT_PATHS = new Set([
  "renovate.json",
  ".acmm.yml",
  ".editorconfig",
  "codecov.yml",
  "risk-config.json",
  "agent-tasks.md",
  "SECURITY-AI.md",
  "docs/upstream-ports.md",
  "docs/ai-ops-runbook.md",
  "docs/multi-agent.md",
  "docs/quality.md",
  "docs/review-rubric.md",
  "docs/risk-tiers.md",
  "docs/strategy.md",
  ".github/labeler.yml",
  ".github/workflows/ci-alert.yml",
  ".github/workflows/nightly-compliance.yml",
  ".github/workflows/ai-audit.yml",
  ".github/workflows/test.yml",
]);

const BLUEFIN_LOCAL_PREFIXES = [
  "brand/",
  "catalog/",
  ".agent/",
  ".claude/",
  "policies/",
  "docs/knowledge/",
  "docs/metrics/",
  "docs/reflections/",
  "scripts/upstream-ports",
  "scripts/pr-metrics",
  "scripts/generate-issues",
  ".github/prompts/",
  ".github/ISSUE_TEMPLATE/",
];

const BLUEFIN_LOCAL_TITLE_PATTERNS = [
  /^\[governor\]/i,
  /\bbluefin dakota images instead of tunaos\b/i,
  /\bbluefin brand catalog\b/i,
  /\bbluefin media writer\b/i,
  /\bbluefin\.exe\b/i,
  /^iso-builder:\s*refresh the catalog snapshot\b/i,
  /\bturn on renovate\b/i,
  /^chore\(deps\):/i,
];

const LOCKFILE_BASENAMES = new Set([
  "Cargo.lock",
  "go.sum",
  "package-lock.json",
  "pnpm-lock.yaml",
  "yarn.lock",
]);

const CLASS_LABEL_MAP = {
  fix: "bug",
  feature: "enhancement",
  ci: "ci",
  docs: "documentation",
};

const USAGE = `Usage: node scripts/fork-sync.mjs <command> [options]

Commands:
  watch                    List new merged PRs from the fork and open port issues.
  list                     List fork PRs cited in local git commit history.
  check <ref>              Check whether a fork PR is cited or recorded in baseline.
  scope <ref>              Judge whether a fork PR is in scope for tuna-os.
  triage <issue>           Inspect a watch issue for scope and existing landings.

Options:
  --source <owner/repo>    Fork repository to watch (default: ${DEFAULT_SOURCE}).
  --repo <owner/repo>      Target repository for issues (default: ${DEFAULT_REPO}).
  --since <iso>            Only consider PRs merged at/after this timestamp.
  --limit <n>              Max merged PRs to fetch from source (default: 100).
  --max-issues <n>         Max new issues to file per watch run (default: 10).
  --range <rev>            Git revision range for citation scan (default: HEAD).
  --source-ref <rev>       Optional fetched git ref of the fork for patch-ID matching.
  --baseline <path>        Path to baseline JSON ledger.
  --input <path>           Read PR JSON metadata from file (scope command).
  --pr-input <path>        Read merged PRs array JSON from file (watch command).
  --issues-input <path>    Read existing issues array JSON from file (watch command).
  --dry-run                Report planned actions without creating GitHub issues.
  --format <text|json>     Output format (default: text).
  -h, --help               Show this help.
`;

/**
 * Normalize owner/repo#number to lowercase canonical form.
 * @param {string} repository
 * @param {string|number} number
 * @returns {string}
 */
export function canonicalRef(repository, number) {
  return `${String(repository).toLowerCase()}#${Number(number)}`;
}

/**
 * Parse a PR reference from owner/repo#N, owner/repo/pull/N, or GitHub URL.
 * @param {string} input
 * @returns {string}
 */
export function normalizeRef(input) {
  const text = String(input ?? "").trim();
  const match = REF_INPUT.exec(text);
  if (!match) {
    throw new Error(`not a pull request reference: ${text}`);
  }
  return canonicalRef(match[1], match[2]);
}

/**
 * Split canonical ref into owner, repo, and PR number.
 * @param {string} ref
 * @returns {{owner: string, repo: string, number: number}}
 */
export function splitRef(ref) {
  const match = /^([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)#(\d+)$/.exec(ref);
  if (!match) {
    throw new Error(`not a pull request reference: ${ref}`);
  }
  return { owner: match[1], repo: match[2], number: Number(match[3]) };
}

/**
 * Extract all canonical PR references mentioned in text, preserving order.
 * @param {string} text
 * @param {string} [sourceRepo]
 * @returns {string[]}
 */
export function extractRefs(text, sourceRepo = DEFAULT_SOURCE) {
  const raw = String(text ?? "");
  const seen = new Set();
  const found = [];

  for (const match of raw.matchAll(REF_PATTERN)) {
    const ref = canonicalRef(match[1], match[2]);
    if (!seen.has(ref)) {
      seen.add(ref);
      found.push(ref);
    }
  }
  for (const match of raw.matchAll(SHORTHAND_REF_PATTERN)) {
    const ref = canonicalRef(sourceRepo, match[1]);
    if (!seen.has(ref)) {
      seen.add(ref);
      found.push(ref);
    }
  }
  return found;
}

/**
 * Extract the source fork reference from a watch issue body.
 * @param {string} body
 * @param {string} [sourceRepo]
 * @returns {string|null}
 */
export function parseForkRef(body, sourceRepo = DEFAULT_SOURCE) {
  const text = String(body ?? "");
  const marker = text.match(
    /<!--\s*(?:fork-sync-ref|upstream-ref):\s*([^\s>]+?)\s*-->/,
  );
  if (marker) {
    try {
      return normalizeRef(marker[1]);
    } catch {
      // Fall back to inline references.
    }
  }
  const refs = extractRefs(text, sourceRepo);
  const prefix = `${String(sourceRepo).toLowerCase()}#`;
  return refs.find((r) => r.startsWith(prefix)) ?? refs[0] ?? null;
}

/**
 * Parse `git log --format=%H%x1f%ad%x1f%s%x1f%b%x1e` records.
 * @param {string} raw
 * @returns {{sha: string, date: string, subject: string, body: string}[]}
 */
export function parseLog(raw) {
  const commits = [];
  for (const record of String(raw ?? "").split("\x1e")) {
    const cleaned = record.replace(/^\n+/, "");
    if (!cleaned.trim()) continue;
    const [sha = "", date = "", subject = "", body = ""] = cleaned.split("\x1f");
    commits.push({ sha: sha.trim(), date: date.trim(), subject, body });
  }
  return commits;
}

/**
 * Index commits by cited PR refs and cherry-picked source SHAs.
 * @param {{sha: string, date: string, subject: string, body: string}[]} commits
 * @param {string} [sourceRepo]
 * @returns {{byRef: Map<string, {sha: string, date: string, subject: string}[]>, cherryShas: Set<string>}}
 */
export function indexCommits(commits, sourceRepo = DEFAULT_SOURCE) {
  const byRef = new Map();
  const cherryShas = new Set();

  for (const commit of commits) {
    const fullText = `${commit.subject}\n${commit.body}`;
    for (const ref of extractRefs(fullText, sourceRepo)) {
      const list = byRef.get(ref) ?? [];
      if (!list.some((item) => item.sha === commit.sha)) {
        list.push({ sha: commit.sha, date: commit.date, subject: commit.subject });
      }
      byRef.set(ref, list);
    }
    for (const match of fullText.matchAll(CHERRY_PICK_PATTERN)) {
      cherryShas.add(match[1].slice(0, 8).toLowerCase());
    }
  }
  return { byRef, cherryShas };
}

/**
 * Load baseline JSON ledger from disk if present.
 * @param {string} [path]
 * @returns {{since: string, landed: Record<string, any>, declined: Record<string, any>}}
 */
export function loadBaseline(path = DEFAULT_BASELINE_PATH) {
  if (!path || !existsSync(path)) {
    return { since: "2026-12-04T00:00:00Z", landed: {}, declined: {} };
  }
  const data = JSON.parse(readFileSync(path, "utf8"));
  return {
    since: data.since || "2026-12-04T00:00:00Z",
    landed: data.landed || {},
    declined: data.declined || {},
  };
}

function isLockfile(path) {
  const base = path.split("/").pop() || "";
  return LOCKFILE_BASENAMES.has(base) || path.endsWith(".lock");
}

function isBluefinLocalFile(path) {
  const clean = String(path ?? "").replace(/^\.?\//, "");
  if (BLUEFIN_LOCAL_EXACT_PATHS.has(clean)) return true;
  if (clean === "renovate.json" || clean.endsWith("/renovate.json")) return true;
  return BLUEFIN_LOCAL_PREFIXES.some((prefix) => clean.startsWith(prefix));
}

/**
 * Normalize file entries from gh JSON (`[{path}]` or `string[]`).
 * @param {any[]} files
 * @returns {string[]}
 */
export function normalizeFiles(files) {
  return (files || [])
    .map((entry) => (typeof entry === "string" ? entry : entry?.path))
    .filter(Boolean);
}

/**
 * Judge whether a fork PR is in scope for tuna-os/media-writer.
 * @param {{title?: string, author?: {login?: string}|string, files?: any[]}} pr
 * @returns {{inScope: boolean, reason: string, inScopeFiles: string[], localFiles: string[]}}
 */
export function classifyScope(pr) {
  const title = String(pr?.title ?? "").trim();
  const author =
    typeof pr?.author === "string" ? pr.author : String(pr?.author?.login ?? "");
  const lowerAuthor = author.toLowerCase();
  const paths = normalizeFiles(pr?.files);

  if (BOT_AUTHORS.has(lowerAuthor)) {
    return {
      inScope: false,
      reason: `automated dependency bot (${author})`,
      inScopeFiles: [],
      localFiles: paths,
    };
  }
  if (
    lowerAuthor === "app/github-actions" &&
    /catalog snapshot/i.test(title)
  ) {
    return {
      inScope: false,
      reason: "automated catalog snapshot refresh",
      inScopeFiles: [],
      localFiles: paths,
    };
  }
  for (const pattern of BLUEFIN_LOCAL_TITLE_PATTERNS) {
    if (pattern.test(title)) {
      return {
        inScope: false,
        reason: "Bluefin-local brand/catalog/Renovate change",
        inScopeFiles: [],
        localFiles: paths,
      };
    }
  }
  if (paths.length === 0) {
    return {
      inScope: true,
      reason: "no file list available; needs manual check",
      inScopeFiles: [],
      localFiles: [],
    };
  }

  const localFiles = [];
  const inScopeFiles = [];
  const lockFiles = [];

  for (const path of paths) {
    if (isBluefinLocalFile(path)) {
      localFiles.push(path);
    } else if (isLockfile(path)) {
      lockFiles.push(path);
    } else {
      inScopeFiles.push(path);
    }
  }

  if (inScopeFiles.length === 0 && localFiles.length > 0) {
    return {
      inScope: false,
      reason: "all changed files are Bluefin-local",
      inScopeFiles: [],
      localFiles: [...localFiles, ...lockFiles],
    };
  }

  return {
    inScope: true,
    reason:
      localFiles.length > 0
        ? "mixed change; leave Bluefin-local files out of the port"
        : "touches shared or upstream-applicable paths",
    inScopeFiles,
    localFiles,
  };
}

/**
 * Classify a fork PR into fix, feature, ci, or docs.
 * @param {{title?: string, files?: any[]}} pr
 * @returns {"fix"|"feature"|"ci"|"docs"}
 */
export function classifyPr(pr) {
  const title = String(pr?.title ?? "").trim();
  const match = /^([a-z]+)(?:\(([^)]*)\))?:\s+/i.exec(title);
  if (match) {
    const kind = match[1].toLowerCase();
    const scope = (match[2] || "").toLowerCase();
    if (kind === "fix" || kind === "bugfix" || kind === "sec" || kind === "security") {
      return "fix";
    }
    if (kind === "feat" || kind === "feature" || kind === "perf" || kind === "refactor") {
      return "feature";
    }
    if (kind === "docs" || kind === "doc") {
      return "docs";
    }
    if (kind === "ci" || kind === "test" || kind === "tests" || kind === "build") {
      return "ci";
    }
    if (kind === "chore" && (scope === "ci" || scope === "deps")) {
      return "ci";
    }
  }

  const paths = normalizeFiles(pr?.files);
  if (paths.length > 0 && paths.every((p) => /\.(md|mdx)$/i.test(p))) {
    return "docs";
  }
  if (
    paths.length > 0 &&
    paths.every((p) => p.startsWith(".github/") || p.includes("/tests/"))
  ) {
    return "ci";
  }
  return "fix";
}

/**
 * Estimate port difficulty from changed file count and line churn.
 * @param {{files?: any[], changedFiles?: number, additions?: number, deletions?: number}} pr
 * @returns {{level: "easy"|"moderate"|"hard", files: number, additions: number, deletions: number, label: string}}
 */
export function estimateDifficulty(pr) {
  const paths = normalizeFiles(pr?.files);
  const fileCount =
    typeof pr?.changedFiles === "number" ? pr.changedFiles : paths.length;
  const additions = Number(pr?.additions ?? 0);
  const deletions = Number(pr?.deletions ?? 0);
  const churn = additions + deletions;

  let level = "hard";
  if (fileCount <= 3 && churn <= 80) {
    level = "easy";
  } else if (fileCount <= 10 && churn <= 400) {
    level = "moderate";
  }

  return {
    level,
    files: fileCount,
    additions,
    deletions,
    label: `${level} (${fileCount} files, +${additions}/-${deletions} lines)`,
  };
}

/**
 * Summarize a PR body cleanly without HTML comments or excessive length.
 * @param {string} body
 * @returns {string}
 */
export function summarizeBody(body) {
  const cleaned = String(body ?? "")
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  if (!cleaned) return "_No PR description provided._";
  if (cleaned.length <= 1400) return cleaned;
  return `${cleaned.slice(0, 1400).trimEnd()}\n\n_(truncated)_`;
}

/**
 * Build title, body, and label for a fork-sync watch issue mirroring Bluefin governor format.
 * @param {any} pr
 * @param {string} [sourceRepo]
 * @returns {{title: string, body: string, label: string, classification: string, difficulty: ReturnType<typeof estimateDifficulty>}}
 */
export function formatWatchIssue(pr, sourceRepo = DEFAULT_SOURCE) {
  const classification = classifyPr(pr);
  const difficulty = estimateDifficulty(pr);
  const scope = classifyScope(pr);
  const paths = normalizeFiles(pr.files);
  const author =
    typeof pr.author === "string" ? pr.author : pr.author?.login || "unknown";
  const mergeSha = pr.mergeCommit?.oid ? pr.mergeCommit.oid.slice(0, 8) : "<sha>";
  const fileList = paths
    .slice(0, 25)
    .map((p) => `- \`${p}\``)
    .join("\n");
  const extraFiles =
    paths.length > 25 ? `\n- _...and ${paths.length - 25} more files_` : "";
  const scopeNote =
    scope.localFiles.length > 0
      ? `\n> **Note:** Leave Bluefin-local files out of the port: ${scope.localFiles.map((f) => `\`${f}\``).join(", ")}.\n`
      : "";

  const title = `[fork-sync] bluefin: ${String(pr.title || "").trim()}`;
  const body = `The fork watch found a \`${sourceRepo}\` pull request that may need porting to this repository.

**Fork:** ${sourceRepo}#${pr.number} (${pr.url || `https://github.com/${sourceRepo}/pull/${pr.number}`})
**Author:** @${author}
**Class:** ${classification}
**Port difficulty:** ${difficulty.label}

### Summary

${summarizeBody(pr.body)}
${scopeNote}
### Affected files (${paths.length})

${fileList || "_No file list recorded_"}${extraFiles}

Port the change with \`git cherry-pick -x ${mergeSha}\` (keep the original subject and add \`Upstream-PR: ${sourceRepo}#${pr.number}\`), or close this issue with a link to the equivalent commit if it already landed here.

<!-- fork-sync-ref: ${sourceRepo}#${pr.number} -->
`;

  return {
    title,
    body,
    label: CLASS_LABEL_MAP[classification] || "bug",
    classification,
    difficulty,
  };
}

/**
 * Evaluate merged PRs against baseline, existing issues, git history, and scope.
 * @param {object} params
 * @returns {{candidates: any[], skipped: any[]}}
 */
export function planWatch({
  prs,
  existingIssues = [],
  commits = [],
  baseline = { since: "2026-12-04T00:00:00Z", landed: {}, declined: {} },
  sourceRepo = DEFAULT_SOURCE,
  since = baseline.since,
  patchIds = new Set(),
}) {
  const { byRef, cherryShas } = indexCommits(commits, sourceRepo);
  const existingIssueRefs = new Map();
  for (const issue of existingIssues) {
    const ref = parseForkRef(issue.body, sourceRepo);
    if (ref) existingIssueRefs.set(ref, issue);
  }

  const sinceMs = Date.parse(since || "1970-01-01T00:00:00Z");
  const sorted = [...prs].sort((a, b) => Number(a.number) - Number(b.number));
  const candidates = [];
  const skipped = [];

  for (const pr of sorted) {
    const key = String(pr.number);
    const ref = canonicalRef(sourceRepo, pr.number);
    if (pr.mergedAt && Date.parse(pr.mergedAt) < sinceMs) {
      skipped.push({ number: pr.number, title: pr.title, reason: "before-since" });
      continue;
    }
    if (baseline.landed?.[key]) {
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `baseline-landed (${baseline.landed[key].commit || baseline.landed[key].target})`,
      });
      continue;
    }
    if (baseline.declined?.[key]) {
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `baseline-declined (${baseline.declined[key].reason})`,
      });
      continue;
    }
    if (existingIssueRefs.has(ref)) {
      const existing = existingIssueRefs.get(ref);
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `already-filed (#${existing.number} ${existing.state})`,
      });
      continue;
    }
    if (byRef.has(ref)) {
      const cite = byRef.get(ref)[0];
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `already-cited (${cite.sha.slice(0, 8)})`,
      });
      continue;
    }
    const oid = (pr.mergeCommit?.oid || "").toLowerCase();
    if (oid && (cherryShas.has(oid.slice(0, 8)) || patchIds.has(oid))) {
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `patch-matched (${oid.slice(0, 8)})`,
      });
      continue;
    }

    const scope = classifyScope(pr);
    if (!scope.inScope) {
      skipped.push({
        number: pr.number,
        title: pr.title,
        reason: `out-of-scope (${scope.reason})`,
      });
      continue;
    }

    const formatted = formatWatchIssue(pr, sourceRepo);
    candidates.push({ pr, scope, ...formatted });
  }

  return { candidates, skipped };
}

function runCommand(cmd, args) {
  return execFileSync(cmd, args, { encoding: "utf8", maxBuffer: 20 * 1024 * 1024 });
}

function readGitCommits(range = "HEAD") {
  try {
    const raw = runCommand("git", [
      "log",
      range,
      "--format=%H%x1f%ad%x1f%s%x1f%b%x1e",
      "--date=short",
    ]);
    return parseLog(raw);
  } catch {
    return [];
  }
}

/**
 * Find fork commit SHAs whose patch-ID matches a commit already on HEAD.
 * @param {string|undefined} sourceRef
 * @param {string} [limitBase]
 * @returns {Set<string>}
 */
export function computeMatchedPatchIds(sourceRef, limitBase = "ba8d0be4") {
  const matched = new Set();
  if (!sourceRef) return matched;
  try {
    const out = runCommand("git", ["cherry", "HEAD", sourceRef, limitBase]);
    for (const line of out.split(/\r?\n/)) {
      const m = /^-\s+([0-9a-f]{7,40})$/i.exec(line.trim());
      if (m) matched.add(m[1].toLowerCase());
    }
  } catch {
    // Source ref unavailable or shallow history; skip patch-ID check.
  }
  return matched;
}

function parseCliArgs(argv) {
  const args = [...argv];
  if (args.length === 0 || args.includes("-h") || args.includes("--help")) {
    return { help: true };
  }
  const command = args.shift();
  const opts = {
    source: DEFAULT_SOURCE,
    repo: DEFAULT_REPO,
    range: "HEAD",
    baseline: DEFAULT_BASELINE_PATH,
    limit: 100,
    maxIssues: 10,
    format: "text",
    dryRun: false,
    positionals: [],
  };

  while (args.length > 0) {
    const tok = args.shift();
    if (tok === "--dry-run") {
      opts.dryRun = true;
    } else if (tok === "--source") {
      opts.source = args.shift();
    } else if (tok === "--repo") {
      opts.repo = args.shift();
    } else if (tok === "--since") {
      opts.since = args.shift();
    } else if (tok === "--limit") {
      opts.limit = Number(args.shift());
    } else if (tok === "--max-issues") {
      opts.maxIssues = Number(args.shift());
    } else if (tok === "--range") {
      opts.range = args.shift();
    } else if (tok === "--source-ref") {
      opts.sourceRef = args.shift();
    } else if (tok === "--baseline") {
      opts.baseline = args.shift();
    } else if (tok === "--input") {
      opts.input = args.shift();
    } else if (tok === "--pr-input") {
      opts.prInput = args.shift();
    } else if (tok === "--issues-input") {
      opts.issuesInput = args.shift();
    } else if (tok === "--format") {
      opts.format = args.shift();
    } else if (tok.startsWith("-")) {
      throw new Error(`unknown option: ${tok}`);
    } else {
      opts.positionals.push(tok);
    }
  }
  return { command, opts };
}

function cmdList(opts) {
  const commits = readGitCommits(opts.range);
  const { byRef } = indexCommits(commits, opts.source);
  const rows = [];
  for (const [ref, entries] of byRef) {
    if (!ref.startsWith(`${opts.source.toLowerCase()}#`)) continue;
    for (const entry of entries) {
      rows.push({ ref, ...entry });
    }
  }
  rows.sort((a, b) => a.ref.localeCompare(b.ref));
  if (opts.format === "json") {
    console.log(JSON.stringify(rows, null, 2));
    return 0;
  }
  if (rows.length === 0) {
    console.log(`No commits cite ${opts.source}.`);
    return 0;
  }
  for (const row of rows) {
    console.log(`${row.ref}  ${row.sha.slice(0, 8)}  ${row.date}  ${row.subject}`);
  }
  return 0;
}

function cmdCheck(opts) {
  const rawRef = opts.positionals[0];
  if (!rawRef) throw new Error("check requires <ref>");
  const ref = normalizeRef(rawRef);
  const { number } = splitRef(ref);
  const baseline = loadBaseline(opts.baseline);
  const key = String(number);
  if (baseline.landed[key]) {
    const entry = baseline.landed[key];
    console.log(`${ref}: landed as ${entry.target} (${entry.commit}) - ${entry.note}`);
    return 0;
  }
  if (baseline.declined[key]) {
    console.log(`${ref}: declined (${baseline.declined[key].reason})`);
    return 0;
  }
  const commits = readGitCommits(opts.range);
  const { byRef } = indexCommits(commits, opts.source);
  const hits = byRef.get(ref);
  if (hits && hits.length > 0) {
    for (const hit of hits) {
      console.log(`${ref}: cited by ${hit.sha.slice(0, 8)} (${hit.subject})`);
    }
    return 0;
  }
  console.log(`${ref}: not landed or cited`);
  return 1;
}

function fetchPrMetadata(ref, opts) {
  if (opts.input) {
    return JSON.parse(readFileSync(opts.input, "utf8"));
  }
  const { owner, repo, number } = splitRef(ref);
  const out = runCommand("gh", [
    "pr",
    "view",
    String(number),
    "--repo",
    `${owner}/${repo}`,
    "--json",
    "number,title,body,url,mergedAt,mergeCommit,author,files,additions,deletions",
  ]);
  return JSON.parse(out);
}

function cmdScope(opts) {
  const rawRef = opts.positionals[0];
  if (!rawRef) throw new Error("scope requires <ref>");
  const ref = normalizeRef(rawRef);
  const pr = fetchPrMetadata(ref, opts);
  const scope = classifyScope(pr);
  const payload = {
    ref,
    classification: classifyPr(pr),
    difficulty: estimateDifficulty(pr),
    ...scope,
  };
  if (opts.format === "json") {
    console.log(JSON.stringify(payload, null, 2));
  } else {
    console.log(
      `${ref}: ${scope.inScope ? "in scope" : "out of scope"} (${scope.reason})`,
    );
  }
  if (scope.inScope && scope.inScopeFiles.length === 0 && scope.localFiles.length === 0) {
    return EXIT_UNKNOWN_SCOPE;
  }
  return scope.inScope ? 0 : 1;
}

function cmdTriage(opts) {
  const issueNum = opts.positionals[0];
  if (!issueNum) throw new Error("triage requires <issue>");
  const issueJson = runCommand("gh", [
    "issue",
    "view",
    String(issueNum),
    "--repo",
    opts.repo,
    "--json",
    "number,title,state,body,url",
  ]);
  const issue = JSON.parse(issueJson);
  const ref = parseForkRef(issue.body, opts.source);
  if (!ref) {
    throw new Error(`issue #${issueNum} has no fork reference`);
  }
  const { number } = splitRef(ref);
  const baseline = loadBaseline(opts.baseline);
  const key = String(number);
  if (baseline.landed[key]) {
    console.log(`${ref}: already landed (${baseline.landed[key].commit})`);
    return 1;
  }
  if (baseline.declined[key]) {
    console.log(`${ref}: declined (${baseline.declined[key].reason})`);
    return 1;
  }
  const commits = readGitCommits(opts.range);
  const { byRef } = indexCommits(commits, opts.source);
  if (byRef.has(ref)) {
    const hit = byRef.get(ref)[0];
    console.log(`${ref}: already cited by ${hit.sha.slice(0, 8)} (${hit.subject})`);
    return 1;
  }
  const pr = fetchPrMetadata(ref, opts);
  const scope = classifyScope(pr);
  if (!scope.inScope) {
    console.log(`${ref}: out of scope (${scope.reason})`);
    return 1;
  }
  console.log(`${ref}: port work remains (${classifyPr(pr)}, ${estimateDifficulty(pr).label})`);
  return 0;
}

function cmdWatch(opts) {
  const baseline = loadBaseline(opts.baseline);
  const prs = opts.prInput
    ? JSON.parse(readFileSync(opts.prInput, "utf8"))
    : JSON.parse(
        runCommand("gh", [
          "pr",
          "list",
          "--repo",
          opts.source,
          "--state",
          "merged",
          "--limit",
          String(opts.limit),
          "--json",
          "number,title,body,url,mergedAt,mergeCommit,author,files,additions,deletions",
        ]),
      );

  const existingIssues = opts.issuesInput
    ? JSON.parse(readFileSync(opts.issuesInput, "utf8"))
    : JSON.parse(
        runCommand("gh", [
          "issue",
          "list",
          "--repo",
          opts.repo,
          "--state",
          "all",
          "--search",
          "fork-sync-ref in:body",
          "--limit",
          "500",
          "--json",
          "number,title,state,body,url",
        ]),
      );

  const commits = readGitCommits(opts.range);
  const patchIds = computeMatchedPatchIds(opts.sourceRef);
  const { candidates, skipped } = planWatch({
    prs,
    existingIssues,
    commits,
    baseline,
    sourceRepo: opts.source,
    since: opts.since || baseline.since,
    patchIds,
  });

  const toFile = candidates.slice(0, Math.max(0, opts.maxIssues));
  const created = [];

  for (const item of toFile) {
    if (opts.dryRun) {
      created.push({
        sourcePr: item.pr.number,
        title: item.title,
        class: item.classification,
        difficulty: item.difficulty.label,
        label: item.label,
        dryRun: true,
      });
      continue;
    }
    const url = runCommand("gh", [
      "issue",
      "create",
      "--repo",
      opts.repo,
      "--title",
      item.title,
      "--body",
      item.body,
      "--label",
      item.label,
    ]).trim();
    created.push({
      sourcePr: item.pr.number,
      title: item.title,
      class: item.classification,
      difficulty: item.difficulty.label,
      url,
    });
  }

  const summary = {
    source: opts.source,
    repo: opts.repo,
    dryRun: opts.dryRun,
    totalScanned: prs.length,
    candidatesFound: candidates.length,
    filedCount: created.length,
    skippedCount: skipped.length,
    created,
    skipped,
  };

  if (opts.format === "json") {
    console.log(JSON.stringify(summary, null, 2));
  } else {
    console.log(
      `Scanned ${summary.totalScanned} merged PRs from ${opts.source}: ${summary.candidatesFound} candidate(s), ${summary.filedCount} ${opts.dryRun ? "would file" : "filed"}, ${summary.skippedCount} skipped.`,
    );
    for (const item of created) {
      console.log(
        `  + #${item.sourcePr} [${item.class}, ${item.difficulty}] ${item.title}${item.url ? ` -> ${item.url}` : ""}`,
      );
    }
  }
  return 0;
}

export function main(argv = process.argv.slice(2)) {
  try {
    const parsed = parseCliArgs(argv);
    if (parsed.help) {
      console.log(USAGE);
      return 0;
    }
    const { command, opts } = parsed;
    if (command === "watch") return cmdWatch(opts);
    if (command === "list") return cmdList(opts);
    if (command === "check") return cmdCheck(opts);
    if (command === "scope") return cmdScope(opts);
    if (command === "triage") return cmdTriage(opts);
    throw new Error(`unknown command: ${command}`);
  } catch (err) {
    console.error(`fork-sync: ${err.message}`);
    return EXIT_ERROR;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exit(main());
}
