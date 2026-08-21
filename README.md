# GitHub AI Delivery

A Codex Skill that turns a project goal into a planned local workspace and two
private GitHub repositories, then optionally coordinates a ChatGPT Pro patch and
Codex acceptance loop.

## What it does

- **Bootstrap:** plan a project, create local `code` and `control` repositories,
  and publish both repositories privately to GitHub.
- **Delivery:** freeze a GitHub Issue contract, create a Draft PR, exchange exact
  patches with ChatGPT Pro, and validate each round through local checks and CI.
- **Resume:** recover a recognized partial bootstrap or delivery without
  overwriting unrelated local or remote resources.

The Skill repository is public. Repositories created by the Skill remain private
by default.

## Requirements

- Codex with local Skill support
- Bash 3.2 or newer
- Git
- GitHub CLI (`gh`), authenticated for repository creation
- Python 3 for strict state serialization, validation, and the test harness
- A ChatGPT Project with GitHub access to both generated private repositories
  when using Delivery mode

## Install

```bash
git clone https://github.com/whxpc123/github-ai-delivery-skill.git \
  ~/.codex/skills/github-ai-delivery
```

Restart or refresh Codex so it discovers `$github-ai-delivery`.

## Use

```text
Use $github-ai-delivery to plan this project, create it locally, and publish its
two private GitHub repositories:

<describe the project goal, users, scope, and important constraints>
```

For idea-only requests, the Skill plans and previews before external writes. An
explicit request to create and push authorizes the described local and GitHub
creation.

At the script boundary, private GitHub creation requires both `--execute` and
`--confirm-private-github-create`. The latter is deliberately separate so an
implicit Skill invocation or a planning-only confirmation cannot publish.

## Repository layout

```text
SKILL.md
agents/openai.yaml
scripts/
references/
assets/code-repository/
assets/control-repository/
```

`SKILL.md` routes among the three modes. Detailed Bootstrap, Delivery, and patch
protocol instructions are loaded from `references/` only when relevant.

## Validate

From the repository root:

```bash
bash -n scripts/*.sh
bash scripts/test-bootstrap.sh
bash scripts/test-review-regressions.sh
```

The test suite uses temporary local repositories, a deterministic fake GitHub
API, and real local bare Git remotes. It verifies actual pushed refs without
creating live GitHub repositories.

To run Codex's official structural validator, point `quick_validate.py` from the
installed `skill-creator` package at this repository.

## Safety model

- Generated GitHub repositories default to private.
- Preview mode performs no filesystem or GitHub mutation.
- Local mutation requires `--execute`; GitHub creation additionally requires
  `--confirm-private-github-create`.
- `--local-only` performs no GitHub calls.
- Local creation is staged and atomically moved into place. Resume requires a
  matching sidecar transaction, repository markers, Git configuration bindings,
  initialized repositories, and existing commits. It never initializes an
  arbitrary pre-existing directory.
- GitHub operations are fixed to `github.com`. Only a confirmed API 404 enters
  the create path; authentication, permission, rate-limit, server, and network
  failures stop without attempting creation.
- Existing same-name remotes require matching transaction evidence and a stable
  GitHub repository ID before they can be resumed.
- `project.yml` and task `state.yml` use strict JSON-compatible YAML. Duplicate
  keys and ambiguous nested-key lookups are rejected.
- Tracked repository markers and project state contain no local absolute
  workspace or transaction paths; those remain in the untracked sidecar and
  local Git configuration.
- Structural state validation never claims that external evidence was checked.
  A semantic round validator binds the unique worker envelope, exact patch,
  frozen allowed paths, validation commands, base commit, and resulting tested
  tree.
- Final acceptance uses a two-phase external gate: validate the Draft candidate,
  record `EVIDENCE_VERIFIED`, mark the PR ready, validate readiness, and only
  then record `CODEX_PASS`. The gate verifies the recorded PR identity and the
  explicitly configured GitHub Actions check names on the tested SHA.
- PR-discussion resolution remains a recorded manual review gate; the scripts
  do not claim to verify discussion state through the GitHub API.
- No force-push, repository deletion, public project publication, or automatic
  final merge is part of the default workflow.

## Review with ChatGPT Pro

Copy the prompt in [CHATGPT_PRO_REVIEW_PROMPT.md](CHATGPT_PRO_REVIEW_PROMPT.md)
into a ChatGPT Pro conversation and ask it to inspect this public repository.

## License

No license has been granted yet. Public visibility does not by itself grant
permission to copy, modify, or redistribute this project.
