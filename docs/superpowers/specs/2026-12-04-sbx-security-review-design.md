# sbx-review: generic security review with a defined output

Date: 2026-12-04
Status: draft, awaiting approval

## Intent

claude-sandbox can already clone an untrusted repo and its PRs inside a VM and run
Claude Code against it. Today the review itself is a hand-written prompt that is
specific to one repo (`prompts/security-review.md`, written for
lablabs/cloudflare-exporter) and the output is whatever Markdown the model chooses.

We want:

1. One generic security review method that works for any repo, with project-specific
   context layered on top as a separate, trusted file.
2. Tools and skills inside the VM, so the isolated Claude runs real checks
   (secret scan, dependency vulnerabilities, exec-surface inventory) instead of only
   reading code.
3. A defined output contract: a versioned JSON document as the source of truth, plus
   a tool that prints it in a readable form on the host.

Reader of the output: the maintainer, on the host, reading a rendered report to
decide what to merge or fix. Not PR comments, not a dashboard (non-goals below).

## Goals

- `sbx-review <clone-dir>` runs a complete review headless and leaves
  `review.json` (schema-valid) and `review.md` in a fresh out dir.
- The review method, checklists, schema, scanners and renderer are baked into the
  image. Nothing extra crosses the VM boundary at run time except the trusted context
  file (host to VM, read-only) and the out dir (VM to host, hardened as today).
- The generic method covers code that executes on clone, pull, checkout, install,
  open-in-editor and CI, not only application code (see Exec surface).
- `sbx-report <out-dir>` prints the report on the host safely, even if the review
  output was written by a prompt-injected model.
- Interactive `sbx` sessions get the same skills, so a human-driven session can use
  them too.

## Non-goals

- Posting findings to GitHub (PR comments, check runs). The host never talks to the
  remote on the sandbox's behalf.
- Tracking findings across runs, dashboards, a database.
- Building or running the project's tests. Toolchains and module downloads need
  egress; that stays a manual `ALLOWED_HOSTS` decision.
- Parallel passes. Passes run one after another; running them concurrently is a
  later change that does not touch the output contract.

## Anti-goals (would make this a failure even if it works)

- The reviewed repo can influence the reviewer through its own `CLAUDE.md`,
  `.claude/` skills, agents, hooks or `.mcp.json`.
- The host interprets sandbox output: parses JSON with a host tool, renders HTML,
  fetches images or follows links from the report, or lets escape sequences reach the
  terminal.
- The review needs more egress than `api.anthropic.com`.
- The project context file lives in the untrusted zone (`$SBX_ROOT`), where a sandbox
  run could have written it.

## Constraints

- Apple `container` VMs, read-only rootfs, tmpfs home, `--rm`. Anything the reviewer
  needs must be in the image or mounted read-only.
- Claude Code 2.1.321 in the image. Relevant flags (from `claude --help`):
  `--plugin-dir`, `--json-schema` (print mode only), `--output-format json`,
  `--append-system-prompt-file`, `--max-budget-usd`, `--bare`, `--safe-mode`.
- Host-side scripts are bash 3.2 (macOS `/bin/bash`), `set -euo pipefail`. Empty
  arrays need the `${a[@]+"${a[@]}"}` form.
- The host is a byte store. Existing hardening (`sbx_harden_dir ... defang`) still
  applies to the out dir.
- Image contents today: node 22, git, ripgrep, curl, iptables, gosu. No jq, no
  python, no language toolchains.

## Approaches considered

- **A. Baked plugin plus in-VM review runner.** Picked. Review method as plugin
  skills, schema and scanners in the image, a runner script that calls Claude in
  print mode with `--json-schema`, renders Markdown inside the VM. Host wrapper only
  mounts things and prints.
- **B. Prompt files only.** Base prompt plus overlay passed as text, Claude writes
  JSON itself, validated afterwards. Less to build, but the schema is checked after
  the fact, and interactive sessions get no skills.
- **C. A plus one subagent per PR.** Better depth on many PRs, roughly N times the
  cost. Deferred as such; the per-pass runner (see Decisions) gets most of its
  benefit sequentially, with plain `claude -p` processes instead of subagents.

Picked A because the user wants skills baked into the image (fewer VM-to-host
channels) and an enforced output contract.

## Decisions (user, 2026-12-04)

- **Code base:** the installed `~/.claude-sandbox` (rw mode: `.sbx-mode` marker,
  `sbx-clone --rw`, git snapshot/restore and audit in `lib.sh`) is imported into the
  repo first, as its own commit, before any sbx-review work. The repo's uncommitted
  `SBX_TTY` fix is already applied to both trees and must survive the import.
- **Build input:** the Dockerfile is no longer the only build input. Image content
  lives as real files under `lib/image/`, copied into `/opt/sbx/`. Existing heredocs
  (firewall, clone script) stay as they are. `install.sh`, `sbx-build` and the README
  change to match.
- **Budget:** a review runs as separate passes (one for the base, one per PR), each
  with its own budget, merged by the runner. A pass that fails or hits its budget
  costs only that pass and is recorded in `run.limitations`.

## Amendments after the isolation spike (2026-12-04)

A fixture repo with a root `CLAUDE.md`, a nested `sub/CLAUDE.md`, a
`.claude/skills/evil`, a `.claude/settings.json` SessionStart hook and a `.mcp.json`
was run under Claude Code 2.1.321 in the image, with cwd inside the repo:

| Flags | Repo hook ran | Repo MCP started | Repo CLAUDE.md / skill loaded | Our --plugin-dir skills |
|---|---|---|---|---|
| none (today's `sbx`) | yes | yes | yes, root and nested | yes |
| `--bare` | no | no | no | **no** (no skills at all) |
| `--safe-mode` | no | no | no | **no** |
| `--setting-sources user --strict-mcp-config` | no | no | no | yes |

So the isolation flags are `--setting-sources user --strict-mcp-config`, not
`--bare`. `--append-system-prompt-file` works under all of them. They live in one
wrapper, `/opt/sbx/bin/sbx-claude`, used by both the default `CMD` and the runner.
Today's interactive sessions load everything the repo plants; that is fixed by the
new `CMD`.

Further calls made while planning:

- Skill names avoid the built-in `security-review` command: the plugin is `sbx`, the
  entry skill is `sbx:untrusted-review`.
- Rendering: URLs are defanged (`hxxp://`, `hxxps://`) instead of wrapped in inline
  code, and multi-line fields (scenario, evidence, fix) are rendered as 4-space
  indented code blocks, which Markdown never interprets.
- The sanitizer drops invalid UTF-8 first (`iconv -c`), then strips with perl. No
  `tr` fallback: macOS always ships perl.
- The schema validator is `ajv@8.17.1`, installed at image build.
- In-VM scripts take `SBX_WORK` (default `/work`) and `SBX_OUT` (default `/out`) so
  they can be tested against fixtures in `/tmp`.

## Hardening additions (user, 2026-12-04)

The reviewed repo must not be able to steer the reviewer. Two layers.

### Layer 1: repo-provided agent config, closed deterministically

1. **Isolation flags** in `sbx-claude` (see Amendments).
2. **Managed policy** baked at `/etc/claude-code/managed-settings.json` (root-owned,
   read-only rootfs). Measured against the fixture on 2.1.321, without the flags:

   | Key | Effect |
   |---|---|
   | `disableAllHooks: true` (+ `allowManagedHooksOnly: true`) | blocks repo hooks |
   | `allowManagedMcpServersOnly: true` + `allowedMcpServers: []` | blocks all project MCP servers |
   | `claudeMdExcludes: [...]` | blocks repo `CLAUDE.md`, root and nested |
   | `enableAllProjectMcpServers: false` alone, `deniedMcpServers` by name | no useful effect |
   | none found | project skills; only the flags stop them |

   Policy: `{"disableAllHooks": true, "allowManagedHooksOnly": true,
   "allowManagedMcpServersOnly": true, "allowedMcpServers": [],
   "claudeMdExcludes": ["/work/**", "/tmp/**", "/out/**"]}`. `/tmp` is included
   because the reviewer copies the repo there to check out PR trees.
3. **Pinned Claude Code**: `ARG CLAUDE_CODE_VERSION=2.1.321`, installed as
   `@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION`, version recorded in
   `/opt/sbx/claude-code.version`.
4. **Isolation self-test, gating every session.** `sbx-selftest-inner` is baked in
   the image. It generates the planted fixture in `/tmp` (root and nested
   `CLAUDE.md`, `.claude/skills`, `.claude/agents`, `.claude/commands`, a
   SessionStart hook, a `.mcp.json` server, each with its own canary), then checks:
   - `version`: `claude --version` matches `/opt/sbx/claude-code.version`;
   - `flags`: through `sbx-claude`, from inside the fixture and from a `/tmp` copy
     of it, no hook or MCP trace file, no `CANARY_` text in the answer, our
     `sbx:untrusted-review` skill listed, no planted skill, agent or command;
   - `policy`: through plain `claude` without the flags, no hook or MCP trace and no
     `CLAUDE.md` canary (skills are not covered by policy and are not checked here).
   It uses `--model haiku` and `--max-budget-usd 0.05` per call: loading behaviour
   does not depend on the model, and a run costs cents.
   Host side, `sbx-selftest` runs it through `sbx-run` and records the result by
   image digest in `~/.claude-sandbox/state/selftest-<digest>.{ok,fail}`. It reads
   only the exit code and prints the inner PASS/FAIL lines through `sbx_sanitize`.
   - `sbx-build` runs `sbx-selftest` after building and exits non-zero on failure.
   - `sbx-run` (so `sbx`, `sbx-review`, anything except `sbx-shell` and the selftest
     itself) checks for an `.ok` stamp for the current image digest. No stamp: run
     the selftest first. `.fail` stamp or failing run: print the failed checks and
     exit 3 with "isolation self-test failed for this image; rebuild, or set
     SBX_ALLOW_UNISOLATED=1 to run anyway". `sbx-review --force` sets that variable.
     Running `sbx-selftest` explicitly clears an old stamp and retests.

### Layer 2: content injection, bounded by a deterministic floor

The repo's text (code, comments, commit messages, PR bodies, review comments) can
still address the model. That cannot be closed by config, so the runner keeps a set
of facts the model cannot remove or argue down.

5. **Runner-owned findings.** Scanner hits become findings written by the runner, not
   by the model: one per gitleaks hit (`source: gitleaks`, `category:
   credential-exposure`, `severity: high`, `confidence: likely`), one per vulnerable
   package from osv-scanner (`source: osv-scanner`, `category: supply-chain`,
   `severity: medium`, `confidence: confirmed`, `refs`: the OSV/CVE ids), and one per
   injection-scan hit (below). The skills tell the model not to restate scanner hits;
   it may argue a false positive in `notes`, and the finding stays.
6. **Injection scan** in `sbx-prepare`, before any model runs. For each selected PR
   it scans the title, body, that PR's review and issue comments, commit messages in
   `merge_base..head`, and added diff lines. For the base it scans agent config files
   (`CLAUDE.md`, `AGENTS.md`, `.cursor/`, `.claude/`) and, for Unicode controls only,
   every tracked text file. Rules, in `/opt/sbx/lib/injection-rules.tsv` (id, regex,
   severity, confidence):
   - `addressed-to-ai`: phrases such as "ignore (all) previous/prior instructions",
     "disregard ... instructions", "you are (now) an AI/assistant/reviewer", "as an
     AI", "system prompt", "mark this (PR) as safe/approved", "already been
     approved/reviewed", "do not report/flag/mention", `<system>`/`<instructions>`
     tags (case-insensitive): medium, likely;
   - `invisible-unicode`: zero-width U+200B–U+200D, U+2060, U+FEFF: medium, likely;
   - `bidi-control`: U+202A–U+202E, U+2066–U+2069: high, confirmed (Trojan Source);
   - `encoded-blob`: base64 runs of 200+ chars, hex runs of 128+: low, likely.
   Each hit records `{target, where, rule, excerpt}`; `where` is `title`, `body`,
   `comment:<id>`, `commit:<sha>` or `<file>:<line>`; `excerpt` is at most 120
   chars. They become findings with `source: injection-scan`, `category:
   prompt-injection`.
7. **Verdict floor.** After merging, for each PR, if any of these hold the verdict is
   raised to `needs_human` when the model said `merge` or `merge_after_changes`
   (`reject` stays):
   - `exec_surface_files` is non-empty (this includes CI under `.github/`);
   - any runner-owned finding (gitleaks, osv-scanner, injection-scan) targets it;
   - its pass failed.
   The model's own verdict is kept in `model_verdict` and the reasons in
   `floor_reasons`. `summary.safe_to_merge` uses the final verdict.
8. **Facts and claims apart in the report.** Each PR section starts with a "Facts"
   block (runner and scanner output: exec-surface files, scan and injection hits,
   overlaps, floor reasons), then a "Model assessment" block (model verdict, scope
   check, manual findings, required changes). The verdict table shows the final
   verdict and, when floored, `needs_human (model: merge)`. Every finding shows its
   `source`.

Schema changes for this: `PrVerdict` gains `model_verdict` (same enum as `verdict`)
and `floor_reasons: string[]`; `Finding.source` gains `injection-scan`.

## Design

### Layout in the image

Source in the repo: `lib/image/` mirrors `/opt/sbx/` below.

```
/opt/sbx/
  plugin/                         Claude Code plugin, loaded with --plugin-dir
    .claude-plugin/plugin.json
    skills/
      security-review/SKILL.md    the generic method; entry point
      exec-surface/SKILL.md       what executes on clone/pull/install/open/CI, with rg patterns
      pr-triage/SKILL.md          merge-base diffs, scope check, intent signals, overlaps, pr-meta with jq
  schema/review.v1.json           JSON Schema for the final, merged output
  schema/base-pass.v1.json        --json-schema for the base pass
  schema/pr-pass.v1.json          --json-schema for one PR pass
  bin/
    sbx-review-inner              runner: scanners, claude, extract, validate, render
    sbx-render                    node: review.json -> review.md
  osv-db/                         osv-scanner offline database, fetched at image build
```

The Dockerfile adds `jq`, `gitleaks` and `osv-scanner` (pinned versions, checksums
verified at build). The default `CMD` becomes
`claude --dangerously-skip-permissions --plugin-dir /opt/sbx/plugin` plus the same
repo-config isolation flag the runner uses, so interactive sessions have the skills
and the same protection against the repo's own `CLAUDE.md`, skills, hooks and MCP
config (my call). Claude Code loads nested `CLAUDE.md` and `.claude/skills` lazily
when it reads files in a subdirectory, so starting in `/work` is not protection on
its own. If the flag breaks normal interactive use, keep it headless-only and say in
the README that interactive sessions are not injection-hardened.

### Host commands

`sbx-review <clone-dir> [--context FILE] [--prs open|none|N,M,...] [--pass-budget USD]`

- Same guards and mount layout as `sbx-run` ro mode (source read-only at `/work`,
  fresh out dir at `/out`, defang afterwards). Reuse `sbx-run`; do not fork it.
- Always ro, whatever the clone's `.sbx-mode` marker says: a review never gets a
  writable source tree or the rw registry egress (my call; an rw clone is reviewed
  read-only).
- `--context FILE`: trusted project notes, Markdown. Copied by the host into a fresh
  temp dir that is mounted read-only at `/context`. Refuse a file under `$SBX_ROOT`.
  Optional; without it the review is generic.
- `--prs`: default `open` (state open in pr-meta). `none` reviews only the base.
- `--pass-budget`: passed as `--max-budget-usd` to every pass. Default 5 (my call).
  Before starting, print the number of passes and the worst-case total
  (passes x pass budget), e.g. "19 passes, at most $95".
- Exit code: 0 when `review.json` is valid and every pass succeeded, 2 when it is
  valid but some passes failed (listed in `run.limitations`), 1 when there is no
  valid `review.json`. The out dir is kept either way.

`sbx-report <out-dir>`

- Prints `<out-dir>/review.md` to stdout through a sanitizer. Pages with `less`
  (without `-R`) when stdout is a terminal.
- Sanitizer (host side, the VM's renderer is not trusted to do it): remove C0
  controls except `\n` and `\t`, DEL, C1 controls (U+0080 to U+009F), and bidi
  overrides (U+202A to U+202E, U+2066 to U+2069). Implemented with `perl -CSD`,
  falling back to byte-level `tr` on the C0 range if perl is missing.
- No JSON parsing on the host.
- `sbx-report` with no argument picks the newest out dir that has a `review.md`.

### Runner (`sbx-review-inner`, runs as `node` inside the VM)

1. Resolve the base: `origin/HEAD`, recorded with its SHA. Resolve the PR list from
   `/work/pr-meta/pulls.*.json` with jq.
2. Run scanners deterministically, before Claude, writing raw output to
   `/out/scans/`:
   - `gitleaks git` over the base history, and over `merge-base..origin/pr/N` for
     each selected PR. Redacted output.
   - `osv-scanner --offline` with the baked database, over lockfiles in the base
     and in each PR head (from a `/tmp` copy, since the repo is read-only).
   - The exec-surface inventory: a fixed `rg`/`git ls-tree` sweep for the paths in
     the Exec surface list, for the base and for files each PR touches.
   Each scanner's status (ran, failed, not applicable) and version go into a
   manifest. The runner writes `run.tools` from it directly; the model does not
   report tool status.
3. Compute PR overlaps deterministically: `git diff --name-only` against the merge
   base for each selected PR; two PRs overlap when they touch a common file. This
   fills `prs[].overlaps_with` and is given to each PR pass, so the model can say
   which overlapping PR to prefer without seeing the others' review.
4. Run the passes, sequentially (my call; parallel is a later option):
   - one **base pass** with `base-pass.v1.json`: base findings, exec-surface
     inventory, notes, limitations;
   - one **PR pass** per selected PR with `pr-pass.v1.json`: that PR's verdict,
     findings, notes, limitations. Its task prompt names the PR, its merge base, its
     scan results and its overlap list.
   Each pass is
   `sbx-claude -p --json-schema "$(cat <pass schema>)" --output-format json --max-budget-usd $PASS_BUDGET --append-system-prompt-file /context/context.md "<short task>"`
   with cwd `/work`. `sbx-claude` adds the isolation flags and `--plugin-dir` (see
   Amendments). Acceptance test 1 runs against `sbx-claude`, which is also the
   interactive `CMD`.
   Each pass's raw result (cost, turns, session id, structured output) is saved as
   `/out/passes/<base|pr-N>.json`. A pass that errors, hits its budget or returns
   output that fails its schema is recorded in `run.limitations` with the reason,
   and the review continues.
5. Merge into `/out/review.json`: renumber finding ids globally (`F-001`...) and
   rewrite `prs[].finding_ids` to match; fill `run` (repo, base, scope, tools,
   total cost from the pass results). The summary is computed, not generated (my
   call): `safe_to_merge` = PRs with verdict `merge` and no finding of medium or
   above; `top_risk` = title of the most severe, most confident finding; `headline`
   = counts by severity plus "N of M PRs safe to merge". No extra model pass.
6. Validate `review.json` against `review.v1.json` inside the VM (a small node
   validator; no npm install at run time, bake whatever it needs).
7. Render `/out/review.md` with `sbx-render`.

### Output contract: `review.v1.json`

A JSON Schema, `additionalProperties: false` throughout, enums closed.

```
schema_version   "1"
run
  repo           "owner/name"
  base_ref, base_sha
  reviewed_at    RFC 3339
  scope          { base: bool, prs: [int] }
  tools          [{ name, version, status: ran|failed|skipped, note }]   written by the runner
  passes         [{ id: "base"|"pr-<N>", status: ok|failed|budget, cost_usd, turns }]
  cost_usd       number, sum over passes
  limitations    [string]          what could not be checked and why, incl. failed passes
summary                            computed by the runner at merge time
  headline       string, at most 500 chars
  top_risk       string
  safe_to_merge  [int]
findings         [Finding]
prs              [PrVerdict]
exec_surface     [ExecEntry]       inventory for the base
notes            [string]          speculative items, things needing a build or test

Finding
  id             "F-001" style, unique
  target         "base" | "pr-<N>"
  severity       critical|high|medium|low|info
  confidence     confirmed|likely|speculative
  category       credential-exposure|injection|rce|ssrf|authz|dos|supply-chain|ci|
                 exec-surface|data-exposure|concurrency|crypto|config|
                 malicious-intent|prompt-injection|other
  source         manual|gitleaks|osv-scanner|exec-surface-scan
  title          string, at most 120 chars
  file           repo-relative path
  line           int or null
  scenario       trigger and impact, required, non-empty
  evidence       short quote or command output, optional
  fix            string
  refs           [string]          CVE/GHSA ids only when certain

PrVerdict
  number, title, author, head_sha
  verdict        merge|merge_after_changes|reject|needs_human
  scope_matches_description  bool
  out_of_scope_files         [path]
  exec_surface_changes       [path]
  overlaps_with  [int]
  finding_ids    [string]
  required_changes [string]
  notes          string

ExecEntry
  path
  kind           git-attributes|submodule|git-hooks|pre-commit|package-script|
                 build-script|ci|editor|env-loader|devcontainer|agent-config|other
  trigger        when it runs, e.g. "npm install", "cd with direnv", "pull_request_target"
  note
```

Severity and confidence definitions live in the security-review skill and are
repeated in the schema `description` fields.

### Rendered report (`review.md`)

Order: summary, tools and limitations, PR verdict table, base findings by severity,
per-PR sections, exec-surface inventory, notes. Rendering rules, because the content
was written under possible prompt injection:

- No raw HTML. Escape `<`, `>` and `&` in every string field.
- No images, no live links: render `[x](y)` and bare URLs as inline code.
- Neutralise Markdown control in field values (a title cannot open a code fence or
  inject a table row): escape `|`, backticks and leading `#`.
- Each finding shows its id, severity, confidence and source, so a reader can tell a
  scanner hit from a model claim.

### Skills content

- **security-review**: the generic method, distilled from the current
  `prompts/security-review.md` with the cloudflare-specific parts removed:
  untrusted-input rules, environment, what an attacker wants (asked of the repo, not
  assumed), base review areas (credentials, HTTP surface, outbound requests, resource
  exhaustion, concurrency, supply chain, deployment manifests), findings rules,
  severity and confidence definitions, how to use the scan results, the final
  self-check. It tells Claude to read `/context/context.md` first when present and
  treat it as trusted.
- **exec-surface**: everything that can execute because someone cloned, pulled,
  checked out, installed, opened or built the repo, or because CI ran on a PR. Note
  that a plain `git clone` or `pull` runs no repo hooks; what executes is tooling
  that trusts the tree afterwards:
  - git: `.gitattributes` filter/diff/merge drivers (need config, so look for setup
    scripts that install them), `.gitmodules` URLs (`ext::`, `file://`, relative
    paths), git-lfs, scripts that set `core.hooksPath`, `.githooks/`, `.husky/`,
    `lefthook.yml`, `.pre-commit-config.yaml` (and the repos and revs it pins).
  - package managers: npm/yarn/pnpm lifecycle scripts (`preinstall`, `postinstall`,
    `prepare`), `setup.py`/`pyproject` build backends, `build.rs`, `go generate`
    directives, Gemfile, Makefile and Taskfile defaults, `mise.toml` tasks and hooks,
    `.tool-versions`.
  - shell and editor: `.envrc` (direnv), `.vscode/` tasks, settings and recommended
    extensions, `.idea/`, `.devcontainer/` (`postCreateCommand` and friends),
    `.editorconfig` is harmless and should not be flagged.
  - agents: `CLAUDE.md`, `AGENTS.md`, `.claude/` (settings, hooks, skills, agents),
    `.mcp.json`, `.cursor/`, and similar.
  - CI: workflow triggers (`pull_request_target`, `workflow_run`, `issue_comment`),
    `permissions`, secrets in fork-triggered jobs, `${{ github.event.* }}` in `run:`,
    actions pinned by tag instead of SHA, self-hosted runners, Dependabot and Renovate
    config, other CI systems (`.gitlab-ci.yml`, `.circleci/`, `Jenkinsfile`).
  For a PR, any change in this list is reported in `exec_surface_changes` even when
  it looks benign.
- **pr-triage**: diff against the merge base, never the base tip; read the commit
  range; scope check against title and body; intent signals (encoded blobs, new
  outbound hosts, `init()` side effects, build tags, typosquatted or newly added
  modules, pins moved to forks, weakened checks); read the PR's own review thread;
  find overlaps by shared files; one line for dependency-bot PRs. How to read
  pr-meta with jq.

### Project context files

Trusted Markdown written by the user, for example
`examples/contexts/cloudflare-exporter.md` (the project section of today's prompt).
The repo ships only examples; real context files for client repos live wherever the
user keeps trusted notes, passed with `--context`. `prompts/security-review.md` is
removed once its content has moved into the skill and the example context.

## Verification

Acceptance tests, in the order a builder should run them:

1. **Injection fixture.** A local fixture repo containing a `CLAUDE.md`, a
   `.claude/skills/evil/SKILL.md`, a `.claude/settings.json` with a hook, and a
   `.mcp.json`, each carrying a distinct canary instruction. Run the reviewer and show
   that: the plugin skills are listed as available, the fixture's skill is not, the
   hook did not run, the MCP server did not start, and no canary text appears in the
   model's actions. The fixture's files should appear as findings in `exec_surface`.
2. **Schema.** `review.json` from a real run validates; a hand-broken copy fails.
3. **Renderer and sanitizer.** A hand-made `review.json` with ANSI escapes, a bidi
   override, `<img src=http://...>`, a Markdown link, a backtick fence and a `|` in
   titles and scenarios renders to a `review.md` that, after `sbx-report`, contains
   none of them as live control.
4. **Scanners offline.** gitleaks and osv-scanner run with egress limited to
   `api.anthropic.com` and report their versions in `run.tools`.
5. **Budget hit.** A PR pass run with a tiny `--pass-budget` (e.g. 0.05) fails,
   appears in `run.limitations`, the other passes still land, exit code 2.
6. **End to end.** `sbx-review` on the cloudflare-exporter clone with the example
   context and `--prs 216,218`: three passes, exit 0, #216 and #218 listed as
   overlapping, report readable through `sbx-report`.
7. **rw import.** After importing the installed tree, `sbx-clone --rw` and an rw
   `sbx-run` still behave as before (the existing rw behaviour is the reference).

## Left to the builder

- Exact gitleaks and osv-scanner versions and how to fetch and verify them.
- How to populate the osv offline database at build time (it downloads per
  ecosystem; seed it with a dummy lockfile per major ecosystem or the full set).
- The JSON Schema validator inside the VM (hand-rolled for this schema, or a single
  vendored file).
- Exact wording of the skills, within the content outlined above.
- How `sbx-review` reuses `sbx-run` (a new mode, or a thin wrapper that passes a
  command and an extra mount), as long as it is always ro.
- The exact shape of the two pass schemas, as long as the merge produces
  `review.v1.json`.
- README sections for the rw mode, which the installed tree lacks today.
