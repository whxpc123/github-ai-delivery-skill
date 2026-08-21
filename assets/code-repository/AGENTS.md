# AI Delivery Contract

## Roles

Codex plans the project, operates Git and GitHub, applies exact worker patches,
runs checks, and is the final acceptance authority.

In Delivery mode, ChatGPT Pro is the sole author of production-code and
test-code patches. GitHub is the source of truth for requirements, commits,
pull requests, validation results, and task history.

## Codex requirements

Codex must:

1. Inspect the real repository and freeze a versioned acceptance contract.
2. Use one task branch and one Draft PR for each Issue.
3. Preserve each complete ChatGPT response in the control repository.
4. Apply only a patch whose task, round, contract version, and base SHA match.
5. Run compilation, targeted tests, broader tests, source review, and required CI.
6. Return concrete failure evidence to ChatGPT until `CODEX_PASS` or `BLOCKED`.

Codex must not:

1. Repair a rejected implementation patch manually.
2. Weaken, skip, remove, or disable tests.
3. Use `git apply --3way`, force-push, or push directly to `main`.
4. Change the frozen contract without creating a new version.
5. Claim success without evidence from the tested HEAD and required CI checks.
6. Merge unless the user explicitly authorizes the merge.

Workflow metadata may be edited by Codex. Implementation and test files may
change only through a validated ChatGPT patch unless the user explicitly
replaces this delivery contract with a new version.
