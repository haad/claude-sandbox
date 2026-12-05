# claude-sandbox

Run Claude Code against untrusted code inside an Apple `container` VM, with
the assumption that the code, and Claude under prompt injection from that
code, is hostile. Containment does the work, not Claude's judgment.

Tested on macOS 26 with `container` 1.1.0 (Homebrew).

To do a security review of a repository, start with the
[user guide](docs/user-guide.md). Changes and known issues are in
[CHANGELOG.md](CHANGELOG.md).

## Threat model

| Risk | Control |
|---|---|
| Exfiltrate the API key or source over the network | In-guest iptables allowlist: DNS plus TCP 443 to `api.anthropic.com` only. Host gateway and other containers are blocked. |
| Untrusted code disables the firewall | Rules are installed as root at start, then the process drops to `node` with no capabilities. The review runner stays root without `CAP_NET_ADMIN` (it refuses to start if `iptables` still works) and runs every scanner and model pass as `node`. |
| Code tampers with files you later read or push | Source is bind-mounted read-only at `/work`. Claude writes to a separate `/out`. |
| Clone-time attacks on host git (git-lfs smudge, submodule CVEs, pack parser bugs) | The clone runs inside a VM with egress to GitHub only. Host git never talks to the remote. |
| Sandbox output attacks the host when read (symlink to `~/.ssh`, executables, `.claude`/`.git` hooks) | After every run the host deletes symlinks and special files, strips exec bits, sets the Gatekeeper quarantine flag, renames dot entries to `_dot_*` and makes the tree read-only. Verified. |
| Persistence between runs | Read-only rootfs, `/tmp` and home on tmpfs, `--rm`. Every run is a clean slate. |
| Stolen key has a wide blast radius | Dedicated API key in its own Console workspace with a hard spend cap, stored in macOS Keychain, never on the command line. |
| Accidentally mounting your home or all your projects | `sbx-run` refuses `/`, `/Users`, `/Volumes`, `$HOME`, system dirs, paths shallower than `/a/b/c/repo`, and any dir containing `.ssh`, `.aws`, `.gnupg` or `.kube`. |
| Resource abuse | CPU and memory caps (default 4 / 4g). |
| The repo steers Claude through its own agent config: `CLAUDE.md` (root or nested), `.claude/` skills, agents, commands and hooks, `.mcp.json` | Claude starts only through `sbx-claude`, whose flags load none of it. A root-owned managed policy blocks hooks, project MCP servers and `CLAUDE.md` even without the flags. A self-test proves both on every image before any session runs. See [Isolation from repo agent config](#isolation-from-repo-agent-config). |
| Repo text (code, comments, commit messages, PR bodies, review comments) addresses the model: content injection | Config cannot close this. Scanner and injection-scan hits become findings the runner owns. The runner keeps the scan results and each pass's output where the model, running as `node`, cannot write, and merges them as root, so a pass cannot remove a runner finding, rewrite another pass or plant the report on a normal run (see Known issues in [CHANGELOG.md](CHANGELOG.md) for the error path). A verdict floor turns a model `merge` into `needs_human` on exec-surface changes, runner findings or a failed pass. See [In-VM trust boundary](#in-vm-trust-boundary). |
| A prompt-injected review attacks you through its report | The host never parses `review.json`. The VM renders `review.md` with HTML, links and Markdown structure escaped; `sbx-report` strips control characters again on the host. |

Apple `container` runs each container in its own lightweight VM, so the
kernel-escape surface is far smaller than Docker on Linux. What is left is
what the code can do with the resources you hand it, and the controls above
limit exactly that.

## Files

The repo layout is the install layout. `install.sh` copies `bin/` and `lib/`
to `~/.claude-sandbox` (or a prefix you give it); re-run it to update.

| File | Role |
|---|---|
| `bin/sbx-run` | Runs a session: mount guards, Keychain key, the isolation self-test gate, `claude` rewritten to `sbx-claude`. ro: per-run out dir and post-run hardening of `/out`. rw: git snapshot before, git restore and tree audit after. |
| `bin/sbx-review` | Headless security review of a clone: argument and `--context` checks, then `sbx-run` (always ro) with `sbx-review-inner`. |
| `bin/sbx-report` | Prints a run's `review.md` through the control-character filter. Never reads `review.json`. |
| `bin/sbx-selftest` | Runs the isolation self-test on the current image and records the result by image digest. |
| `bin/sbx-clone` | Clones a GitHub repo, all PR heads and PR metadata inside a VM, then hardens the result on the host (ro) or leaves it writable (`--rw`). |
| `lib/lib.sh` | Shared: `SBX_ROOT` paths, runtime checks, `SBX_TTY`, mode handling, the rw git restore and audit, and `sbx_harden_dir`, the host-side defang routine. Never follows symlinks. |
| `lib/sandbox.zsh` | Thin zsh functions over the scripts plus directory completion. |
| `lib/Dockerfile` | `node:22-bookworm-slim`, Claude Code pinned to 2.1.321, `iptables-legacy`, `gosu`, `jq`, gitleaks and osv-scanner (pinned versions, checksums verified), the offline osv database. Firewall and in-VM clone script are heredocs. |
| `lib/image/` | Everything else in the image, copied to `/opt/sbx`: `bin/` (`sbx-claude`, `sbx-review-inner`, `sbx-prepare`, `sbx-injection-scan`, `sbx-merge`, `sbx-render`, `sbx-selftest-inner`), `lib/` (merge, render, validator, rules), `schema/` (review and pass schemas), `plugin/` (the `sbx` skills), `etc/managed-settings.json`. |
| `examples/contexts/` | Example trusted context file for `sbx-review --context`. |
| `tests/` | `host.sh` (host scripts, stub `container`), `image.sh` (in-image tests against the source tree), `e2e.sh` (real reviews, spends API money). |
| `install.sh` | Copies `bin/` and `lib/` to the prefix and prints the `.zshrc` lines. Leaves `state/` (self-test stamps) alone. |
| `hooks/pre-commit` | gitleaks secret scan plus a credential-file blocklist. Tracked, enabled via `core.hooksPath`. |

## Setup

```bash
# 1. install to ~/.claude-sandbox
./install.sh

# 2. shell integration. SBX_ROOT is the untrusted zone on the host, default ~/sandbox
cat >> ~/.zshrc <<'EOF'
export SBX_ROOT=/Volumes/Devel/sandbox
source ~/.claude-sandbox/lib/sandbox.zsh
EOF
exec zsh

# 3. store a dedicated, spend-capped API key in Keychain (item "claude-sandbox")
sbx-key

# 4. build the image. The builder needs a DNS server if your host resolver is
#    local-only (127.0.0.1, Tailscale); sbx-build starts it with one. It then
#    runs the isolation self-test, which needs the key (about a cent).
sbx-build

# 5. developing the sandbox itself: enable the pre-commit secret scan in this clone
brew install gitleaks
git config core.hooksPath hooks
```

Uninstall: `rm -rf ~/.claude-sandbox` and remove the two lines from `~/.zshrc`.
The image stays until `container image rm claude-sandbox`.

## Use

```bash
sbx-clone [--rw] owner/repo   # inside a VM: clone, every PR head as origin/pr/N, PR metadata. -> $SBX_ROOT/src/<repo>
sbx $SBX_ROOT/src/repo        # Claude Code in the sandbox: /work/repo (read-only) and /work/pr-meta
sbx $SBX_ROOT/src/repo -p '...'   # one-shot Claude, same isolation flags
sbx-shell $SBX_ROOT/src/repo  # same sandbox, bash instead of claude
sbx-review $SBX_ROOT/src/repo # headless security review, see below
sbx-report [out-dir]          # print a review report (default: the newest)
sbx-out                       # list output dirs, newest first
sbx-build                     # rebuild after editing lib/Dockerfile or lib/image/, then self-test
sbx-selftest                  # rerun the isolation self-test for the current image
```

`sbx <dir> claude ...` and `sbx <dir> -p ...` (any leading option) are rewritten
to `sbx-claude ...`, so Claude always gets the isolation flags. The image's
default command is `sbx-claude` too.

Each run gets its own fresh output dir,
`$SBX_ROOT/out/<name>-<timestamp>-<random>`. Tell Claude to write findings to
`/out`. If it needs to build or run tests, it can
copy `/work/repo` to `/tmp` inside the VM, which is tmpfs and vanishes on exit.

### rw mode

The default is ro: analysis of code you do not trust. rw is for code you are
developing and want the agent to edit and commit.

```bash
sbx-clone --rw owner/repo     # same VM clone, but the repo stays writable on the host
sbx $SBX_ROOT/src/repo        # /work/repo is writable, no /out
sbx-mode $SBX_ROOT/src/repo   # prints ro or rw
```

`sbx-clone` writes the mode to `<clone>/.sbx-mode`, next to `repo/` and
`pr-meta/`. ro mounts that directory read-only at `/work`; rw mounts only
`repo/` and `pr-meta/`. Either way the agent cannot change its own mode. A missing, garbage or symlinked marker means ro. An rw marker on a
clone outside `SBX_SRC_ROOT` is downgraded to ro with a message, so a tarball
that carries a `.sbx-mode` cannot buy a writable mount. Under `SBX_SRC_ROOT`,
an rw clone whose `repo/` or `repo/.git` is missing or a symlink is refused:
`sbx-run` exits 1 and starts nothing. `sbx-review` ignores the marker and
always runs ro.

| | ro | rw |
|---|---|---|
| `/work/repo` | read-only mount | writable, working dir |
| `/out` | per-run dir, defanged afterwards | none |
| Egress | `api.anthropic.com` | adds npm, PyPI, GitHub and the Go proxy and sumdb (`SBX_RW_EGRESS`) |
| After the run | `sbx_harden_dir` on `/out` | git restore and audit of `repo/` |

`ALLOWED_HOSTS` overrides the rw egress list the same way it does in ro. The
clone itself is still hardened only in ro; rw trades that for a tree you can
build in, so the post-run steps below carry the protection.

The agent can plant things the host later executes, so every rw run is
bracketed. Before the run `sbx_git_snapshot` copies `.git/config`,
`.git/hooks` and the in-tree `core.hooksPath` directory, and
`sbx_rw_baseline` records executables and checksums of the watched paths.
It refuses to start if `.git` or `.git/config` is a symlink or not a regular
file. After the run, on any exit including SIGINT:

- `sbx_git_restore` puts back `.git/config`, `.git/hooks` and the
  `core.hooksPath` directory if they changed, deletes `commondir`,
  `config.worktree`, `worktrees` and `modules` under `.git`, and renames
  nested `.git` entries to `_dot_git`. If `.git` itself was replaced by a
  gitfile or symlink, the repo is moved to `repo.UNSAFE-<timestamp>`.
- `sbx_rw_audit` deletes symlinks that point outside the clone or dangle,
  lists new executables, and reports changes to the watched paths
  (`SBX_WATCHED`): `.claude`, `.mcp.json`, `.envrc`, `.vscode`,
  `.github/workflows`, `.pre-commit-config.yaml`, `.husky`, `lefthook.yml`,
  `.lefthook.yml`. It reports; it does not revert. Read the diff before you
  trust the tree.

Read `audit: clean` or the list of findings at the end of the run. A
`WARNING: ... UNSAFE` line means do not run git on that clone.

### What crosses the VM boundary, and how

The host is a byte store. It never runs git, a package manager, an editor
with plugins or Claude Code against anything a sandbox produced. One
exception: in rw mode the host reads `core.hooksPath` with `git config -f`
from its own snapshot copy of `.git/config`, taken before the run, never
from the live tree.

- **Clone** happens in a throwaway container with `ALLOWED_HOSTS="github.com
  api.github.com"` and no API key. GitHub's DNS rotates per query, so the
  firewall uses GitHub's published `web`/`api`/`git` CIDRs, fetched from
  `api.github.com/meta` before lockdown. git-lfs smudge is disabled, submodules
  are not recursed. PR metadata comes from the REST API, unauthenticated
  (60 requests/hour) unless `GITHUB_TOKEN` is set.
- **After the clone and after every run**, `sbx_harden_dir` makes the written
  tree inert for host tools: symlinks and non-regular files are deleted (a
  sandbox can plant `report.md -> ~/.ssh/id_ed25519`, verified), exec bits are
  stripped, every file gets `com.apple.quarantine`, the tree is `chmod -R a-w`.
  For out dirs it additionally renames dot entries (`.claude`, `.git`,
  `.envrc`, `.vscode`) to `_dot_*` so nothing auto-loads them.
- **Context file** (`sbx-review --context`) goes the other way: the host
  copies it into a fresh temp dir, mounts that read-only at `/context` and
  deletes it after the run.
- **Review output** is `review.json` and `review.md` in the out dir. The host
  reads only `review.md`, and only through `sbx-report`.
- **Nothing fires on `cd`.** Shell hooks like mise or direnv only act on
  trusted config, but check `mise settings python.uv_venv_auto` if you keep
  it on. Do not `cd` into sandbox trees with a git-aware prompt if you want
  zero host parsing; use `sbx-shell` instead.

Treat everything under `$SBX_ROOT` as an untrusted zone. Read them, never
execute from them, never open them in Claude Code or an IDE on the host.

### What persists between sessions

Inside the VM nothing: read-only rootfs, tmpfs for `/tmp`, `/run` and home,
`--rm`. Claude has no memory, no trusted-folder flag, no settings carry-over.
Within one review nothing passes from one model pass to the next either: each
pass gets a fresh empty `HOME`, and afterwards every `node` process is killed
and every `node`-owned file under `/tmp`, `/run`, `/home/node`, `/dev/shm`
and `/dev/mqueue` is deleted (see [In-VM trust boundary](#in-vm-trust-boundary)).
Shared across sessions by design: the image, the API key (rotate it; a key
leaked in one session is valid in every later one until you do), the
read-only source tree, the out dirs, and the self-test stamps in
`~/.claude-sandbox/state`. Everything else is per run.

### Knobs

| Variable | Default | Effect |
|---|---|---|
| `ALLOWED_HOSTS` | `api.anthropic.com` | Space-separated hosts allowed on 443. Each one widens the exfil surface. |
| `SBX_ROOT` | `~/sandbox` | The untrusted zone. Clones go to `$SBX_ROOT/src`, run output to `$SBX_ROOT/out`. Keep it away from your own projects. |
| `SBX_SRC_ROOT`, `SBX_OUT_ROOT` | derived | Override either half independently. |
| `GITHUB_TOKEN` | unset | Passed into the clone container only. Use a fine-grained read-only token or none. |
| `SBX_CPUS`, `SBX_MEM` | `4`, `4g` | VM resources. |
| `SANDBOX_ANTHROPIC_KEY` | Keychain | Overrides the Keychain lookup, for CI. |
| `SBX_ALLOW_UNISOLATED` | unset | `1` runs sessions without a passing isolation self-test, with a warning. `sbx-review --force` sets it for one run. |

`sbx-review` options (`--pass-budget`, `--force`, `--prs`, `--context`) are
in [Security review](#security-review). `SBX_FORCE_RO` and `SBX_CONTEXT_DIR`
are internal: `sbx-review` sets them for `sbx-run`, so do not export them.
`sbx-run` accepts `SBX_CONTEXT_DIR` only in the shape `sbx-review` creates (a
real directory holding just a regular `context.md`) and refuses anything else.

Example: `ALLOWED_HOSTS="api.anthropic.com github.com" sbx repo`

## Security review

```bash
sbx-review <clone-dir> [--context FILE] [--prs open|none|N,M,...] [--pass-budget USD] [--force]
sbx-report                    # read the newest report
```

`sbx-review` runs a complete review headless, in the same ro sandbox as
`sbx`: source read-only at `/work`, a fresh out dir at `/out`, egress to
`api.anthropic.com` only. An rw clone is reviewed read-only too.

Inside the VM, `sbx-review-inner` works in this order:

1. `sbx-prepare` resolves the base (`origin/HEAD`) and the PR selection. It
   computes which PRs overlap (they touch a common file), lists exec-surface
   files, and runs gitleaks, osv-scanner (offline database baked into the
   image) and the injection scan, as `node`. Results are summarised in
   `manifest.json`; the runner copies them into its own directory and gives
   the passes a read-only copy.
2. It prints the number of passes and the worst case, e.g.
   `3 passes, at most $15`.
3. It runs one Claude pass for the base, then one per PR, one after another,
   each as `node`. Each pass is `sbx-claude -p` with the pass schema as
   `--json-schema`, the pass budget as `--max-budget-usd` and the context file
   as `--append-system-prompt-file`, and has 30 minutes of wall-clock time;
   one that runs out is failed and listed under limitations. The task names the `sbx:untrusted-review`
   skill. PR titles and file names go into the task as labelled data,
   stripped of control characters.
4. `sbx-merge` merges the passes and the runner-owned findings into
   `review.json` and validates it against `review.v1.json`. `sbx-render`
   writes `review.md`. Both run as root on the runner's copies. Then the
   runner empties `/out` and writes the results there.

A pass that fails or hits its budget costs only that pass. It is listed under
limitations and the review continues.

| Option | Default | Effect |
|---|---|---|
| `--context FILE` | none | Trusted project notes in Markdown, at most 256 KiB. See below. |
| `--prs` | `open` | `open`: every PR whose state is open in pr-meta. `none`: the base only. `N,M,...`: those PRs. |
| `--pass-budget USD` | `5` | `--max-budget-usd` for every pass. Claude Code checks it after each turn, so a pass can overshoot by one turn: a 0.05 budget ended near $0.09 per pass in testing. |
| `--force` | off | Sets `SBX_ALLOW_UNISOLATED=1` for this run: review even without a passing isolation self-test. |

| Exit | Meaning |
|---|---|
| 0 | `review.json` is valid and every pass succeeded. |
| 2 | `review.json` is valid, some passes failed. They are listed under limitations. |
| 1 | No valid `review.json` (the merge result is kept as `review.invalid.json`), or bad arguments. |
| 3 | The isolation self-test gate stopped the run. Nothing ran. See [Self-test gate](#self-test-gate). |

Other non-zero codes pass through from `sbx-run` and the VM, for example 64
for a usage error inside the VM or an error from `container`.

Once the review starts, its out dir is kept whatever the exit code.
There is none when the gate or `sbx-run`'s guards stop the run first, and
`sbx-run` removes an out dir the run left empty. `sbx-review` ends with a
`sbx-report <out-dir>` line when there is one. The dir holds `review.json`,
`review.md`, `scans/` and `passes/` (each pass's raw Claude result and its
stderr log), all written by the runner. Everything the run prints reaches your
terminal through the same control-character filter as `sbx-report`, line by
line.

### In-VM trust boundary

A prompt-injected pass runs with `--dangerously-skip-permissions` and Bash, so
it can do anything `node` can do in the VM. The runner is therefore split by
uid:

- `sbx-review-inner` runs as root. The entrypoint starts it after the
  firewall is up; it first drops every capability except `chown`,
  `dac_override`, `fowner`, `kill`, `setgid`, `setuid` and `setpcap`, and
  checks that `iptables` fails.
- `sbx-prepare` (the scanners) and every Claude pass run as `node` with no
  capabilities and `no_new_privs`. `/work` and `/context` are read-only mounts.
- Runner state is in `/run/sbx` (root, 0700): the scan results copied out of
  `sbx-prepare`'s scratch dir, and each pass's stdout and stderr, which the
  runner redirects there itself. Passes read a root-owned, read-only copy of
  the scans.
- After `sbx-prepare` and after every pass the runner kills every `node`
  process and deletes every `node`-owned file under `/tmp`, `/run`,
  `/home/node`, `/dev/shm` and `/dev/mqueue`. Each pass gets a fresh empty
  `HOME`, so a pass cannot leave a `~/.claude/CLAUDE.md`, a skill or a
  background process for the next one.
- `/out` is writable from `node` (the host mount does not enforce uids), so
  the runner empties it before it writes `review.json`, `review.md`,
  `passes/` and `scans/`. Whatever a pass put there is gone on a normal run.
  Known issue in 0.1.0: if a pass makes the runner stop with an error, `/out`
  is not emptied and can keep a `review.md` the pass wrote. Read a report only
  when `sbx-review` exits 0 or 2.

What this does not cover: the scanners run on untrusted input as `node`, so a
scanner exploit can forge what `sbx-prepare` reports, though not touch the
runner afterwards. The remaining boundary is the VM itself: a kernel exploit
from `node` to root inside the VM defeats the split, and the API key is in
the VM's environment for the passes to use.

### The context file

The review method is generic. Project knowledge comes from a context file you
write: what the project is, where it runs, what an attacker wants, accepted
risks. `examples/contexts/cloudflare-exporter.md` is an example. The review
skill reads it first and trusts it, so it must not come from the untrusted
zone. `sbx-review` refuses a context file that is a symlink, is not a regular
file, is larger than 256 KiB, or resolves to a path under `SBX_ROOT`,
`SBX_SRC_ROOT` or `SBX_OUT_ROOT`. Keep real context files with your own notes.

### Reading the report

Treat review.json as untrusted; read it with sbx-report. A prompt-injected
model may have written any field in it. Do not open it in a JSON viewer, an
editor with plugins or a browser on the host. `sbx-report` prints
`review.md` through `sbx_sanitize` and pages with `less` without `-R`.

The report keeps facts apart from claims. Every finding shows its source.
`gitleaks`, `osv-scanner` and `injection-scan` findings come from scanner
output and are written by the runner. `manual` findings are the model's. Each
PR section starts with Facts (the exec-surface files the runner matched,
scanner findings, overlaps, floor reasons), then the Model assessment, which
includes the exec-surface changes the model reported.

### The verdict floor

The model gives each PR a verdict: `merge`, `merge_after_changes`, `reject`
or `needs_human`. After merging, the runner raises `merge` and
`merge_after_changes` to `needs_human` when:

- the PR changes an exec-surface file (this includes CI under `.github/`);
- a runner-owned finding (gitleaks, osv-scanner, injection-scan) targets it;
- its pass failed.

`reject` stays. A floored PR shows as `needs_human (model: merge)` in the
verdict table: the model said merge, and a fact in the Facts block forces a
human look. The PR section lists the reasons under "Floor reasons".
`summary.safe_to_merge` uses the final verdict.

The injection rules (`lib/image/lib/injection-rules.tsv`) are heuristics.
They also match some benign text, such as a comment saying a change was
"already reviewed". That floors the PR to `needs_human` by design. A false
alarm costs a manual look. A missed injection costs a bad merge.

## Isolation from repo agent config

Claude Code loads agent config from the tree it works in: `CLAUDE.md`
(nested ones too, when it reads a subdirectory), `.claude/` skills, agents,
commands and settings with hooks, and `.mcp.json`. In a reviewed repo all of
that is attacker-controlled. Measured with a planted fixture repo on Claude
Code 2.1.321 in the image, cwd inside the repo:

| Flags | Repo hook ran | Repo MCP started | Repo CLAUDE.md / skill loaded | Our --plugin-dir skills |
|---|---|---|---|---|
| none | yes | yes | yes, root and nested | yes |
| `--bare` | no | no | no | **no** (no skills at all) |
| `--safe-mode` | no | no | no | **no** |
| `--setting-sources user --strict-mcp-config` | no | no | no | yes |

So `sbx-claude` runs `claude --dangerously-skip-permissions --setting-sources
user --strict-mcp-config --plugin-dir /opt/sbx/plugin`. It never uses
`--bare` or `--safe-mode`, which drop the plugin. `sbx-run` rewrites a
leading `claude` or a leading option to `sbx-claude`, and the image's default
command is `sbx-claude`.

The second layer is a managed policy at
`/etc/claude-code/managed-settings.json`, root-owned on a read-only rootfs.
Measured the same way, without the flags:

| Key | Effect |
|---|---|
| `disableAllHooks: true` (+ `allowManagedHooksOnly: true`) | blocks repo hooks |
| `allowManagedMcpServersOnly: true` + `allowedMcpServers: []` | blocks all project MCP servers |
| `claudeMdExcludes: ["/work/**", "/tmp/**", "/out/**"]` | blocks repo `CLAUDE.md`, root and nested. `/tmp` is in because the reviewer copies the repo there to check out PR trees. |
| `enableAllProjectMcpServers: false` alone, `deniedMcpServers` by name | no useful effect |
| none found | project skills; only the flags stop them |

The policy covers what gets past the wrapper. `sbx <dir> bash -c claude` or an
absolute path to `claude` is not rewritten. Such a session gets the managed
policy only, so the repo's skills, agents and commands load. It is still
gated.

### Self-test gate

`sbx-selftest-inner` is baked in the image. It plants a fixture repo in
`/tmp` with a canary in each place a repo can steer Claude, then checks:

- `version`: `claude --version` matches the pinned version;
- `flags`: through `sbx-claude`, from the fixture and from a copy of it: no
  hook or MCP trace, no canary in the answer, `sbx:untrusted-review` listed,
  no planted skill, agent or command listed;
- `policy`: through plain `claude`: no hook or MCP trace, no `CLAUDE.md`
  canary.

It uses haiku with a $0.05 budget per call. A run costs about a cent.
`sbx-selftest` runs it and records the result by image digest in
`~/.claude-sandbox/state/selftest-<digest>.ok` or `.fail`. An inconclusive
run (a Claude call failed, no network) writes no stamp. `sbx-build` runs it
after every build.

`sbx-run` needs an `.ok` stamp for the current image digest. That covers
`sbx`, `sbx-review` and every command except a plain `bash` (`sbx-shell`).
With no stamp it runs the self-test first. With a `.fail` stamp or a failing
run it prints the failed checks and exits 3:

```
sandbox: rerun the test: sbx-selftest
sandbox: isolation self-test failed for this image; rebuild, or set SBX_ALLOW_UNISOLATED=1 to run anyway
```

Fix the cause, then run `sbx-selftest`. It clears the old stamp and retests.
`SBX_ALLOW_UNISOLATED=1`, or `sbx-review --force`, runs anyway with a
warning.

## Pre-commit checks

`hooks/pre-commit` refuses a commit when:

- `gitleaks` finds a secret pattern in the staged diff (API keys, tokens,
  private keys, connection strings, and the rest of its default ruleset);
- a staged file looks like a credential by name: `.env*`, `*.pem`, `*.key`,
  `*.p12`, `*.pfx`, `id_rsa*`, `id_ed25519*`, `*.kubeconfig`, `credentials`,
  `.netrc`, `.npmrc`, `.pypirc`;
- `gitleaks` is not installed. It fails closed rather than committing unchecked.

For a documented placeholder, add a `gitleaks:allow` comment on that line.

The hook overrides `color.diff`, `diff.mnemonicprefix` and `diff.external`
for its own `git diff` call. gitleaks parses raw diff output and a global
`color.diff=always` or mnemonic prefixes make it silently scan zero bytes
and report "no leaks". Verify a scanner actually scanned something before
trusting a clean result:

```bash
GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=color.diff GIT_CONFIG_VALUE_0=never \
GIT_CONFIG_KEY_1=diff.mnemonicprefix GIT_CONFIG_VALUE_1=false \
gitleaks git . --redact -v          # look at "scanned ~N bytes", not just "no leaks"
```

## Caveats

- **DNS.** The sandbox uses `--dns 1.1.1.1` because the vmnet gateway on a
  host with a local resolver refuses port 53. That makes DNS a low-bandwidth
  covert channel. For truly hostile samples, run on a `container network
  create --internal` network and put an allowlisting HTTPS proxy on the host
  with `HTTPS_PROXY` set in the container. Untested here.
- **Allowlist is resolved once at start.** Non-GitHub hosts are resolved five
  times and the answers unioned. If an edge IP rotates mid-session, API calls
  fail closed. Restart the container.
- **No disk quota on `/out`.** A hostile session can fill the disk. If that
  matters, put `SBX_ROOT` on a fixed-size sparse bundle:
  `hdiutil create -size 8g -type SPARSEBUNDLE -fs APFS -volname Sandbox ~/sandbox.sparsebundle`
  and point `SBX_ROOT` at `/Volumes/Sandbox`.
- **`--dangerously-skip-permissions` is deliberate.** Permission prompts are a
  weak defence against prompt injection and make unattended analysis useless.
  The container is the control.
- **Do not add `--cap-drop ALL`.** iptables fails at init even with
  `CAP_NET_ADMIN` re-added. Default caps plus `CAP_NET_ADMIN` work, and all
  caps are gone after the drop to `node` anyway; the review runner keeps a
  handful as root, never `CAP_NET_ADMIN`.
- **TTY.** `lib.sh` sets `SBX_TTY=-it` once, when it is sourced, only if
  stdin and stdout are terminals; `sbx-run` and `sbx-clone` pass it to
  `container run`. It cannot be a function called as `$(sbx_tty)`, because
  stdout is a pipe inside command substitution and the test is always false.
  `container` returns `ENOTSUP` if asked for a TTY without one.

## Verifying the sandbox

```bash
sbx-shell repo
# inside:
id                                        # uid=1000(node), CapEff 0
touch /work/x                             # Read-only file system
touch /usr/x                              # Read-only file system
iptables -L                               # Permission denied
curl -m5 https://github.com               # blocked
curl -m3 http://192.168.64.1              # blocked (host gateway)
curl -m10 -o /dev/null -w '%{http_code}\n' https://api.anthropic.com/   # 404, reachable
```
