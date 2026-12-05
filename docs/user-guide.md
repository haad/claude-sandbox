# User guide: security review of a GitHub repository

This guide tells you how to do a security review of a GitHub repository and its
pull requests with claude-sandbox. It is for the person who reviews. You do not
need to know how the sandbox works inside.

The text uses the writing rules of ASD-STE100 (Simplified Technical English).
Each step has one action. Warnings come before the step that they apply to.

## 1. What the tool does

`sbx-review` reads a repository and its open pull requests. It writes a report
that tells you which pull requests you can merge and which need your attention.

The review runs in a virtual machine (VM). The VM can only send data to
`api.anthropic.com`. The code that you review cannot change files on your Mac.

The review has two parts:

- Scanners find secrets, known vulnerable packages and text that tries to
  control the reviewer. These results are facts.
- Claude reads the code and the pull requests. These results are opinions.

The report shows the facts and the opinions in different sections. Facts can
make a verdict stricter. Claude cannot remove a fact.

## 2. Before you start

You must have these items:

| Item | How to get it |
|---|---|
| A Mac with Apple silicon and macOS 26 | |
| Apple `container` 1.x | `brew install container`, then `container system start` |
| An Anthropic API key for the sandbox only | Make a new key in a separate Console workspace. Set a low spend limit on that workspace. |
| A folder for untrusted files | For example `/Volumes/Devel/sandbox`. Do not use a folder with your own projects. |

> **WARNING:** Do not use your main Anthropic API key. Code in the VM can read
> the key. Use a key with a low spend limit, and rotate it when you stop a
> project.

## 3. Install the tool

Do these steps one time.

1. Go to the folder of this repository.
2. Type `./install.sh`.
3. Add these two lines to `~/.zshrc`. Change the path to your untrusted folder.

   ```bash
   export SBX_ROOT=/Volumes/Devel/sandbox
   source ~/.claude-sandbox/lib/sandbox.zsh
   ```

4. Type `exec zsh`.
5. Type `sbx-key`. Paste the sandbox API key when the prompt shows.
6. Type `sbx-build`. The build takes some minutes.
7. Make sure that `sbx-build` shows the line `sbx-selftest: PASS`.

If it shows `FAIL` or `INCONCLUSIVE`, do not continue. Go to section 9.

## 4. Do a review

### 4.1 Clone the repository

1. Type `sbx-clone owner/repo`. For example: `sbx-clone lablabs/cloudflare-exporter`.
2. Wait for the line `sandbox: ro clone at ...`.

The clone goes to `$SBX_ROOT/src/<repo>`. It contains the code, every pull
request and the pull request comments.

> **CAUTION:** The clone is untrusted. Do not open it in an editor, an IDE or
> Claude Code on your Mac. Do not run `git` in it. Do not `cd` into it with a
> shell prompt that shows git status.

Note: `sbx-clone` can only clone public repositories. To get more than 60
GitHub API requests in one hour, set `GITHUB_TOKEN` to a read-only token before
you clone.

### 4.2 Write a context file

A context file tells the reviewer what the project is and what an attacker
wants. The review is better with a context file. It is optional.

1. Copy `examples/contexts/TEMPLATE.md` to a folder with your own notes.
2. Complete each section. Use short facts.
3. Keep the file outside `$SBX_ROOT`.

> **WARNING:** The reviewer trusts the context file. Do not copy text from the
> repository into it. `sbx-review` refuses a context file that is in `$SBX_ROOT`.

`examples/contexts/cloudflare-exporter.md` is a complete example.

### 4.3 Start the review

1. Type the command for your type of review. Section 5 shows the commands.
2. Read the line `N passes, at most $X`. This is the maximum cost.
3. Wait until the command stops. Each pass can take some minutes.
4. Read the exit code with `echo $?`.

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | All passes are complete. | Read the report. |
| 2 | Some passes failed. The report lists them under limitations. | Read the report. Review the failed pull requests by hand. |
| 1 | No valid report, or a wrong option. | Do not read the report. Read the error. |
| 3 | The isolation self-test did not pass. Nothing ran. | Go to section 9. |

> **WARNING:** Read the report only if the exit code is 0 or 2. In version
> 0.1.0, a failed run can leave a report that a pull request wrote. See
> "Known issues" in `CHANGELOG.md`.

### 4.4 Read the report

1. Type `sbx-report`. The command shows the newest report.
2. Read the summary at the top.
3. Read the verdict table.
4. For each pull request that is not `merge`, read its section.

> **CAUTION:** Read the report only with `sbx-report`. Do not open
> `review.json` or `review.md` in an editor, a browser or a JSON viewer. Text
> in the report can come from an attacker.

## 5. Types of review

Use the type that agrees with your task.

| Task | Command |
|---|---|
| Review all open pull requests of a project | `sbx-review $SBX_ROOT/src/repo --context ctx.md` |
| Review one or two pull requests before you merge them | `sbx-review $SBX_ROOT/src/repo --context ctx.md --prs 216,218` |
| Audit a dependency or a vendor repository, no pull requests | `sbx-review $SBX_ROOT/src/repo --prs none` |
| Look at a repository that you think is hostile | `sbx-review $SBX_ROOT/src/repo --prs none --pass-budget 2` |

### 5.1 All open pull requests

Use this type for a project that gets pull requests from outside contributors.
The tool makes one pass for the base branch and one pass for each open pull
request.

The default budget is $5 for each pass. A project with 20 open pull requests
can cost up to $105. To make the cost lower, select some pull requests with
`--prs`, or set a lower `--pass-budget`.

Note: Claude Code checks the budget after each turn. A pass can cost a little
more than its budget.

### 5.2 One pull request

Use this type before you merge a specific pull request. Write the numbers of
the pull requests after `--prs`, with commas and no spaces.

The report shows other pull requests that change the same files. If two pull
requests overlap, select both. Then the report can compare them.

### 5.3 The base branch only

Use this type to audit code that you do not maintain, for example a library
that you want to use. `--prs none` makes one pass only. The context file can
tell the reviewer how you will use the code.

### 5.4 A hostile repository

Use this type when you think that the repository contains malware or attacks
on the reviewer. Do not give a context file that describes your systems. Use a
low budget.

The scanners still run. Read the injection findings and the
exec-surface section first. The exec surface is the list of files that can run
code when somebody clones, installs, opens or builds the repository.

### 5.5 Review again later

A clone does not change. To review new pull requests, make a new clone.

1. Type `sbx-clone owner/repo $SBX_ROOT/src/repo-2`. Use a new folder name.
2. Start the review on the new folder.

## 6. Understand the report

### 6.1 Verdicts

| Verdict | Meaning |
|---|---|
| `merge` | Claude found no problem, and no fact needs your attention. |
| `merge_after_changes` | Claude found problems that the author must fix first. |
| `reject` | Claude recommends that you do not merge. |
| `needs_human` | A person must look at the pull request. |

A verdict such as `needs_human (model: merge)` means: Claude said merge, but a
fact needs your attention. The section "Floor reasons" gives the facts.

The tool always gives `needs_human` when one of these is true:

- The pull request changes an exec-surface file. This includes CI files in
  `.github/`.
- A scanner found a secret, a vulnerable package or injection text in the pull
  request.
- The review pass for the pull request failed.

### 6.2 Sources of findings

Each finding shows its source.

| Source | Who wrote it | How much to trust it |
|---|---|---|
| `gitleaks` | The secret scanner | A fact. It can be a false alarm. |
| `osv-scanner` | The vulnerability scanner, with a database from the day of `sbx-build` | A fact for that date. |
| `injection-scan` | The injection scanner | A fact. Normal text such as "already reviewed" can cause a false alarm. |
| `manual` | Claude | An opinion. Find it in the code before you act. |

### 6.3 Confidence

| Confidence | Meaning |
|---|---|
| `confirmed` | The reviewer followed the full path in the code. |
| `likely` | The path is probable but not fully traced. |
| `speculative` | A possible problem. Examine it in the code. |

## 7. Decide what to do

The report helps you decide. It does not decide for you.

1. Merge only pull requests with the final verdict `merge`.
2. For `needs_human`, read the Facts block. Then read the diff yourself.
3. For a `manual` finding, find the file and line in the code. Make sure that
   the problem is real.
4. For a `gitleaks` finding that is a real secret, tell the owner to rotate it.

## 8. Safety rules

Obey these rules for each review.

- Read reports only with `sbx-report`.
- Read a report only if `sbx-review` gave exit code 0 or 2.
- Do not run programs from `$SBX_ROOT`.
- Do not open files from `$SBX_ROOT` in an editor, an IDE or Claude Code.
- Do not export `SBX_ALLOW_UNISOLATED` in your shell.
- Rotate the sandbox API key when you stop a project.

## 9. Troubleshooting

| Problem | Cause | Do this |
|---|---|---|
| Exit code 3, "isolation self-test failed" | The self-test found a problem, or it could not finish. | Type `sbx-selftest`. If it shows `FAIL`, type `sbx-build`. If it shows `INCONCLUSIVE`, examine your network and API key, then type `sbx-selftest` again. |
| "no API key" | The key is not in the Keychain. | Type `sbx-key`. |
| "'...' already exists" from `sbx-clone` | The folder is there from an older clone. | Use a new folder name. |
| "refusing --context" | The context file is a link, is too large, or is in `$SBX_ROOT`. | Move the file to your own notes folder. |
| A pass shows `budget` under limitations | The pass used its full budget. | Run that pull request again with a higher `--pass-budget`. |
| "'container system start' first" | Apple `container` does not run. | Type `container system start`. |

> **WARNING:** `--force` and `SBX_ALLOW_UNISOLATED=1` run a review without a
> passing self-test. Then the repository can control the reviewer. Use them
> only if you know why the self-test failed.

## 10. More information

- `README.md` tells how the sandbox works and what it protects against.
- `CHANGELOG.md` lists the changes and the known issues of each version.
- `docs/superpowers/specs/2026-12-04-sbx-security-review-design.md` is the
  design of the review.
