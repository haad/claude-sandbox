# Project context: OWNER/REPO

Trusted notes for `sbx-review --context`. The review skill reads this file
before it reads the repository. Keep this file outside `$SBX_ROOT`. Do not copy
text from the repository into it.

Write short facts. Delete a section if you do not know the answer.

## What the project is

- What the code does, in one or two sentences.
- The languages and the main frameworks.
- How it is shipped: container image, package, binary, Helm chart, library.
- The base branch, if it is not `main`.

## Where it runs and what it can reach

- Where the code runs: customer clusters, your servers, user laptops, CI.
- The credentials it has, and what they allow.
- The networks and services it can reach.

## What an attacker wants here

List the targets in order of impact. For example:

1. The credential in `ENV_VAR_NAME`.
2. Code execution in the systems that run the code.
3. Code execution in the release pipeline.
4. A denial of service.

## Who sends pull requests

- Maintainers only, or outside contributors from forks.
- Bots, for example Dependabot or Renovate.

## Accepted risks and known false alarms

- Risks that you accept. The reviewer will not report them as new.
- Files that look dangerous but are safe, and why.

## What to check first

- Areas of the code that you think are weak.
- Files that a pull request must not change without a maintainer.
