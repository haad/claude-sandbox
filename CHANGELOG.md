# Changelog

This file lists the changes of each version. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). The versions follow
[Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-12-05

The first release.

### Added

- `sbx-run` runs Claude Code in an Apple `container` VM against an untrusted
  repository. The source is read-only. Egress goes only to `api.anthropic.com`.
- `sbx-clone` clones a GitHub repository, every pull request head and the pull
  request metadata inside a VM. Host git does not touch the remote.
- rw mode: `sbx-clone --rw` gives the agent a writable clone for development.
  After each run, the host restores the git configuration and hooks and
  audits the tree.
- `sbx-review` does a headless security review. It makes one Claude pass for
  the base branch and one pass for each selected pull request. It writes
  `review.json` and `review.md`.
- `sbx-report` shows a report through a control-character filter.
- Review skills in the image: `sbx:untrusted-review`, `sbx:exec-surface` and
  `sbx:pr-triage`.
- Offline scanners in the image: gitleaks 8.30.1, osv-scanner 2.7.1 with an
  offline database, and an injection scanner.
- A versioned output contract: `review.v1.json`.
- Context files: trusted project notes for a review.
  `examples/contexts/TEMPLATE.md` is a template.
- `docs/user-guide.md`: how to do a review, in Simplified Technical English.

### Security

- The image blocks repository-provided agent configuration (`CLAUDE.md`,
  `.claude/`, `.mcp.json`, hooks) with CLI flags and a managed policy.
- Claude Code is pinned to 2.1.321.
- An isolation self-test runs after each `sbx-build`. `sbx-run` stops with exit
  code 3 if the current image has no passing self-test.
- The runner adds scanner findings itself. The model cannot remove them.
- A verdict floor changes `merge` to `needs_human` when a pull request changes
  exec-surface files, has scanner findings or has a failed pass.
- In the VM, the review runner runs as root. Scanners and Claude passes run as
  `node` without capabilities. The runner removes all `node` processes and
  files between passes.
- `sbx-review` sets review egress to `api.anthropic.com` only.
- The host removes symlinks, executable bits and dotfiles from sandbox output,
  and makes it read-only.

### Known issues

- A Claude pass can make the review runner stop with an error. Then `/out` can
  keep a `review.md` that the pass wrote, and `sbx-report` shows it. Read a
  report only when `sbx-review` gives exit code 0 or 2.
- The injection rules are broad. Normal comments such as "already reviewed"
  set the verdict to `needs_human`.
- rw mode was tested only with a stub `container`, not with a real rw clone.
- `--max-budget-usd` is a soft limit. A pass can cost a little more than its
  budget.
- `sbx-clone` can clone public repositories only.

[0.1.0]: https://github.com/haad/claude-sandbox/releases/tag/v0.1.0
