---
name: github-ai-delivery
description: Plan and bootstrap new projects into local workspaces and two private GitHub repositories, then optionally run a ChatGPT Pro patch and Codex acceptance workflow. Use when a user asks Codex to create and publish a new project, start an AI-delivered GitHub task, or resume this workflow.
---

# GitHub AI Delivery

Turn a project goal into a traceable GitHub delivery process while keeping
repository creation, implementation authorship, and acceptance authority clear.

## Select the mode

- **Bootstrap:** The user has a new project goal or asks to create local and
  GitHub repositories. Read [references/bootstrap-workflow.md](references/bootstrap-workflow.md).
- **Delivery:** The user asks to implement an Issue, create a ChatGPT work
  round, receive a patch, validate a round, or prepare a PR. Read
  [references/delivery-workflow.md](references/delivery-workflow.md) and, when
  exchanging or validating patches, [references/protocol.md](references/protocol.md).
- **Resume:** The user asks to continue an interrupted bootstrap or delivery.
  Read the reference for the state discovered. Read
  [references/protocol.md](references/protocol.md) when task state exists.

Do not load the Delivery or Protocol reference for an ordinary Bootstrap unless
the user also asks to begin implementation.

## Shared invariants

1. Create `<project>` and `<project>-ai-control` as private repositories.
2. Never overwrite an unrelated non-empty directory or silently adopt an
   existing GitHub repository.
3. Never force-push, delete a repository, publish it publicly by default, or
   merge without explicit authorization.
4. Resolve scripts and assets relative to this `SKILL.md`, never relative to the
   caller's current working directory.
5. Treat explicit language such as "create and push" or "publish the project"
   as authorization for the described local and GitHub creation. For an
   idea-only request, plan and preview first, then wait for confirmation before
   external writes.
6. Preserve partial local work and report an exact resume action when GitHub
   authentication, permissions, creation, or push fails.
7. Pass `--confirm-private-github-create` only when the current user request
   explicitly authorizes creation of the named private GitHub repositories.
   `--execute` alone is not GitHub publication authority.

## Role boundary in Delivery mode

ChatGPT Pro is the sole author of production-code and test-code patches. Codex
investigates, prepares context, preserves responses, applies exact patches,
operates GitHub, runs validation, performs independent review, and alone may
declare `CODEX_PASS`.

Codex must not repair a rejected implementation patch manually, weaken tests,
use `git apply --3way`, alter a frozen contract without a new version, or claim
success without evidence from the tested HEAD and required CI.

## Deterministic operations

Use the bundled scripts for repeatable mechanics:

```text
scripts/preflight.sh
scripts/bootstrap.sh
scripts/validate-control-state.sh
scripts/verify-delivery-evidence.sh
```

Run `bootstrap.sh` without `--execute` for a mutation-free preview. Use
`--local-only --execute` to create the two local repositories without GitHub.
Use `--execute` without `--local-only` to publish or resume publication.
Publication also requires `--confirm-private-github-create`; never infer that
flag from Skill invocation, planning approval, or a generic "continue".

`validate-control-state.sh` is an offline structural gate. Its success means
only `structurally valid; external evidence not verified`. Before declaring
`CODEX_PASS`, run `verify-delivery-evidence.sh` with the control repository,
code repository, task ID, and PR number. That second gate checks the current
Git HEAD, branch, PR head, PR readiness, and GitHub check runs for the same SHA.

## Completion reporting

Report the selected mode, state, absolute local paths, repository URLs when
created, verification commands and results, any remaining manual action, and
the next safe workflow entrypoint. Never report a later state than the evidence
supports.
