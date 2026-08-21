# Delivery Workflow

Use this workflow after Bootstrap when the user asks to implement a feature,
bug, refactor, or other bounded GitHub task through ChatGPT Pro.

## Role contract

- The user owns product decisions and the final merge decision.
- Codex investigates, freezes the contract, creates GitHub objects, packages
  context, applies exact patches, validates, reviews, and accepts or rejects.
- ChatGPT Pro designs and authors production-code and test-code patches.
- GitHub Actions validates the pushed commit in a clean environment.

Codex may edit control metadata, Issue and PR text, labels, orchestration
scripts, and validation reports. It must not author or manually repair business
or test implementation in this mode.

## 1. Intake and freeze the contract

Create or read a GitHub Issue containing:

- goal and current behavior;
- independently testable acceptance criteria;
- non-goals;
- compatibility requirements;
- security, performance, and reliability constraints;
- related modules and evidence.

Inspect the actual code, data model, integration points, tests, build commands,
and applicable `AGENTS.md` files without modifying implementation. Write the
result to `tasks/TASK-NNNN/contract.md` in the control repository and mark it
`CONTRACT_FROZEN_V1`.

Never edit a frozen contract silently. Create `CONTRACT_V2` with an explicit
change record when the user changes the requirement.

## 2. Create the task workspace

Create exactly one branch and one Draft PR:

```text
branch: ai/<issue-number>-<slug>
PR title: [AI] #<issue-number> <summary>
```

Record the Issue number, PR number, base branch, head repository, task branch,
contract version, base SHA, round, state, and owner in
`tasks/TASK-NNNN/state.yml`. Append every change to `state_history`; do not
replace history. State files remain strict JSON-compatible YAML so duplicate
keys and ambiguous paths are rejected. Validate the control repository after
every state change.

## 3. Publish a ChatGPT work request

Create `rounds/RNNN/request.md` using the schema in `protocol.md`. Populate its
unique strict-JSON request envelope with the task, round, contract, base, Issue,
PR, branch, and head-repository identity. Include:

- a unique `AI_FLOW_MARKER`;
- exact task, round, contract version, branch, and base SHA;
- frozen criteria and non-goals;
- an exact allowed-file list;
- verified repository facts;
- complete relevant methods, interfaces, tests, and configuration;
- current branch diff;
- bounded validation evidence and failure logs;
- the required result envelope.

Commit and push the request to the control repository `main`. Tell the user the
control repository and marker to send to the ChatGPT Project that is authorized
for both private repositories.

## 4. Receive and preserve the result

Accept the complete ChatGPT response from the user or an authorized input
channel. Save the unmodified response as `response.md`, then extract its one
patch block byte-for-byte to `patch.diff`. Do not discard analysis, assumptions,
or error status. The response must have one complete Worker Result envelope and
one patch block; its Changed Files list must match the patch headers.

For `NEED_MORE_CONTEXT`, provide only the missing verified material and publish
a new request for the same round. For `BLOCKED`, record the conflicting facts
and ask the user for the product or authority decision.

## 5. Validate before applying

Reject the result unless all checks pass:

1. task ID, round, contract version, and base SHA match current state;
2. status and envelope are complete;
3. every changed file is authorized;
4. no secret, credential, generated junk, or unexpected dependency is added;
5. no test is removed, disabled, skipped, weakened, or made nondeterministic;
6. `git apply --check patch.diff` succeeds against the current HEAD.

Never use `git apply --3way`. Never resolve a rejected patch by editing an
implementation file. Publish `CODEX_FAIL` evidence and request a patch against
the current SHA.

## 6. Apply and validate the round

After the integrity gates pass, apply the exact patch and run these gates in
order:

1. scope and generated-file review;
2. test-integrity and anti-cheating review;
3. compile or typecheck;
4. targeted tests for the changed behavior;
5. module or integration tests;
6. required full verification;
7. public API, serialization, migration, and compatibility review;
8. independent source review for root cause, concurrency, transactions,
   recovery, security, and test discrimination;
9. commit and push the round to the task branch;
10. GitHub Actions validation on that exact HEAD SHA.

Preserve bounded command output and source evidence in `validation.md`. Populate
the strict-JSON validation envelope with the matching task, round, contract,
base SHA, tested SHA, manual PR-discussion decision, and every required gate's
command or review method, exit code where applicable, and result. A ChatGPT
claim that code or tests work is never acceptance evidence.

## 7. Fail, replan, or pass

On any failed gate:

- publish `CODEX_FAIL` with passed gates, failed gates, severity, commands,
  expected and actual results, current source, current diff, tested SHA, and
  exact repair requirements;
- increment the round and base the next request on the current HEAD;
- keep the PR in Draft.

After three consecutive failed rounds, require `REPLAN_REQUIRED`: ChatGPT must
explain why the rejected design failed, propose a different root-cause model and
design, provide a new test matrix, and return a new patch.

After six consecutive failed rounds, set `BLOCKED` and ask the user to resolve
requirements, missing external evidence, architecture scope, or task splitting.
Do not convert this state into a success.

Do not predeclare `CODEX_PASS`. Complete acceptance in this order:

1. With task state `CODEX_VALIDATING` and the PR still Draft, run the offline
   structural validator and then:

   ```bash
   scripts/verify-delivery-evidence.sh \
     --phase candidate \
     --control /absolute/control \
     --code /absolute/code \
     --task TASK-NNNN \
     --pr NUMBER
   ```

2. If candidate verification succeeds, append the `EVIDENCE_VERIFIED` state.
3. Mark only the recorded PR ready using the fixed host:

   ```bash
   GH_HOST=github.com gh pr ready NUMBER \
     --repo OWNER/PROJECT
   ```

4. Run the same evidence command with `--phase ready`. It rechecks the saved
   worker round, complete patch-to-commit tree, local HEAD and branch, recorded
   PR number/head/base/repositories, PR readiness, and every exact check name in
   `project.yml.required_github_checks` on the tested SHA.
5. Only after ready verification succeeds, append `CODEX_PASS` and post the
   evidence to the PR. A failure before or after readiness may transition to
   `CODEX_FAIL`; keep or return the PR to Draft before requesting another round.

The validator requires `pr_discussions: MANUALLY_VERIFIED` in the validation
envelope but does not query discussion-resolution state through the GitHub API.
Leave the final merge to the user unless the user explicitly authorizes it.

## 8. Archive after merge

Write `tasks/TASK-NNNN/final-report.md` with Issue, PR, contract version, total
rounds, final HEAD, merge SHA, delivered behavior, validation evidence, rejected
approaches, and remaining risks. Set the task to `MERGED`, close the Issue when
appropriate, and delete the task branch only after confirming the merge.
