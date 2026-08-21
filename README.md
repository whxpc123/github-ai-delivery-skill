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
- Python 3 for the bundled network-free test harness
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
```

The test suite uses temporary local repositories and fake GitHub commands. It
does not create live GitHub repositories.

To run Codex's official structural validator, point `quick_validate.py` from the
installed `skill-creator` package at this repository.

## Safety model

- Generated GitHub repositories default to private.
- Preview mode performs no filesystem or GitHub mutation.
- Mutation requires `--execute`.
- `--local-only` performs no GitHub calls.
- Existing non-empty directories and unproven same-name remote repositories are
  rejected rather than adopted.
- No force-push, repository deletion, public project publication, or automatic
  final merge is part of the default workflow.

## Review with ChatGPT Pro

Copy the prompt in [CHATGPT_PRO_REVIEW_PROMPT.md](CHATGPT_PRO_REVIEW_PROMPT.md)
into a ChatGPT Pro conversation and ask it to inspect this public repository.

## License

No license has been granted yet. Public visibility does not by itself grant
permission to copy, modify, or redistribute this project.
