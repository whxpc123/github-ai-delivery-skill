# AI Delivery Protocol

Use this reference when creating, receiving, or validating a delivery round.

## Repository truth

- The code repository holds implementation, tests, branches, PRs, and CI.
- The control repository `main` holds frozen contracts, work requests, complete
  worker responses, exact patches, validation evidence, state, and final reports.
- A state claim is valid only when it matches observable local Git and GitHub
  state. When they disagree, record the discrepancy and recover from evidence.

## Project state

`project.yml` and every task `state.yml` use strict JSON-compatible YAML. Keep
them valid JSON, use explicit top-level paths, and never add duplicate keys.
Required fixed `project.yml` values include:

```json
{
  "version": 1,
  "github_hostname": "github.com",
  "code_repository": "OWNER/PROJECT",
  "default_branch": "main",
  "branch_prefix": "ai/",
  "policies": {
    "repository_visibility": "private",
    "chatgpt_is_sole_implementation_author": true,
    "codex_may_only_apply_exact_patch": true,
    "manual_merge_required": true,
    "forbid_test_weakening": true,
    "forbid_force_push": true,
    "replan_after_consecutive_failures": 3,
    "human_review_after_consecutive_failures": 6
  },
  "commands": {
    "compile": "PROJECT_COMPILE_COMMAND",
    "targeted_tests": "PROJECT_TARGETED_TEST_COMMAND",
    "full_verify": "PROJECT_FULL_VERIFY_COMMAND"
  },
  "required_github_checks": ["ci / verify"]
}
```

Add project-specific `stack` values without changing these fixed policies.
`required_github_checks` contains exact GitHub check-run names, not workflow
filenames or a generic statement that Actions ran. Tracked state must not contain
the local workspace or transaction path.

## Task state

Each `tasks/TASK-NNNN/state.yml` records:

```json
{
  "version": 1,
  "project_key": "PROJECT",
  "task_id": "TASK-0001",
  "github_issue": 42,
  "github_pr": 57,
  "base_branch": "main",
  "head_repository": "OWNER/PROJECT",
  "contract_version": 1,
  "round": 1,
  "state": "AWAITING_CHATGPT",
  "owner": "CHATGPT",
  "branch": "ai/1-task-slug",
  "base_sha": "0000000000000000000000000000000000000000",
  "tested_sha": "",
  "last_validation": {
    "compile": "NOT_RUN",
    "targeted_tests": "NOT_RUN",
    "full_verify": "NOT_RUN",
    "github_actions": "NOT_RUN"
  },
  "state_history": [
    {"from": null, "to": "PLANNED", "round": 1},
    {"from": "PLANNED", "to": "CONTRACT_FROZEN", "round": 1},
    {"from": "CONTRACT_FROZEN", "to": "AWAITING_CHATGPT", "round": 1}
  ],
  "next_action": "CHATGPT_IMPLEMENT"
}
```

Allowed states:

```text
PLANNED
LOCAL_CREATED
GITHUB_CREATED
BOOTSTRAPPED
CONTRACT_FROZEN
AWAITING_CHATGPT
CHATGPT_RESULT_RECEIVED
CODEX_APPLYING
CODEX_VALIDATING
CODEX_FAIL
EVIDENCE_VERIFIED
CODEX_PASS
READY_TO_MERGE
MERGED
BLOCKED
REPLAN_REQUIRED
```

Normal delivery transitions:

```text
CONTRACT_FROZEN
  -> AWAITING_CHATGPT
  -> CHATGPT_RESULT_RECEIVED
  -> CODEX_APPLYING
  -> CODEX_VALIDATING
       |-> CODEX_FAIL -> AWAITING_CHATGPT
       `-> EVIDENCE_VERIFIED
             |-> CODEX_FAIL
             `-> CODEX_PASS -> READY_TO_MERGE -> MERGED
```

`AWAITING_CHATGPT` requires owner `CHATGPT`. Applying, validating,
`EVIDENCE_VERIFIED`, fail, and pass states require owner `CODEX`. `CODEX_FAIL`
and all pass-evidence states require a full tested commit SHA. `BLOCKED` requires
a written reason and a specific human decision or missing external fact.

`state_history` is append-only. Its final `to` value must equal `state`, every
transition must be legal, and every entry records its round. The final history
round must equal the task round. A retry increments the round exactly once;
other transitions keep it unchanged. After the third consecutive `CODEX_FAIL`,
transition through `REPLAN_REQUIRED`; after the sixth, transition to `BLOCKED`.

## Unique markers

Use uppercase project and task keys plus a random six-character uppercase hex
suffix:

```text
<PROJECT>-TASK-0042-R001-REQUEST-7D9E31
<PROJECT>-TASK-0042-R001-CODEX-FAIL-06F3B2
<PROJECT>-TASK-0042-CODEX-PASS-A42C11
```

Never reuse a marker. Tell ChatGPT to search for the marker rather than relying
only on a filename.

## Work request

Every request must contain one unique strict-JSON metadata envelope between
`<<<AI_FLOW_REQUEST>>>` and `<<<END_AI_FLOW_REQUEST>>>`. It binds the task,
round, contract version, base SHA, Issue, PR, branch, and head repository to
`state.yml`. The human-readable request must also contain:

```text
AI_FLOW_MARKER
task_id
round
contract_version
code_repository
control_repository
github_issue
github_pr
branch
base_sha
status
goal
acceptance criteria
non-goals
allowed files
confirmed repository facts
complete relevant source
current diff
current validation
required result
```

Keep logs bounded to the smallest section that proves the failure. Include
complete relevant methods and interfaces rather than disconnected snippets that
hide contracts.

## Worker result

Accept only `PATCH`, `NEED_MORE_CONTEXT`, or `BLOCKED`:

```text
<<<AI_FLOW_WORK_RESULT>>>
task_id: TASK-0042
round: 1
contract_version: 1
base_sha: 0000000000000000000000000000000000000000
status: PATCH

## Analysis

## Assumptions

## Changed Files

## Patch
<<<PATCH>>>
diff --git a/path/to/file b/path/to/file
...
<<<END_PATCH>>>
<<<END_AI_FLOW_WORK_RESULT>>>
```

Reject a `PATCH` with mismatched metadata, missing or repeated delimiters,
unauthorized files, path traversal, an old base SHA, or a diff that fails
`git apply --check`. `response.md` must preserve the complete response, and its
single patch block must byte-match `patch.diff`. The declared Changed Files must
match the diff headers.

## CODEX_FAIL report

Include:

- marker, task, round, contract version, and tested SHA;
- passed gates;
- each failed gate with ID, severity, command or review method, expected result,
  actual result, and bounded evidence;
- current complete relevant source and branch diff;
- exact repair requirements and forbidden rejected approaches.

The next round uses the current branch HEAD as its new base SHA and requests an
incremental patch. Do not ask ChatGPT to replay an old patch.

## CODEX_PASS gates

All must pass for the same current HEAD:

1. frozen contract version matches;
2. result and patch metadata match current state;
3. patch source and exact response are preserved;
4. allowed-file and secret checks pass;
5. no test is weakened or removed;
6. compile or typecheck passes;
7. targeted tests pass;
8. required module, integration, and full tests pass;
9. every exact check name in `project.yml.required_github_checks` passes through
   GitHub Actions on the same SHA;
10. public API and data compatibility pass;
11. every acceptance criterion has evidence;
12. no P0 or P1 review finding remains;
13. Codex manually verifies that required PR discussions are resolved and
    records `pr_discussions: MANUALLY_VERIFIED` in the validation envelope.

Do not announce success before validation. Use this order:

```text
CODEX_VALIDATING + Draft PR
  -> candidate evidence verification
  -> EVIDENCE_VERIFIED
  -> mark PR ready for review
  -> ready evidence verification
  -> CODEX_PASS
```

Any failed candidate or ready gate may transition to `CODEX_FAIL`. The user
performs the final merge unless explicit merge authorization is given.

Enforce the claim with three gates:

1. `validate-control-state.sh` rejects malformed or duplicate state, illegal
   transitions, incomplete SHAs, and malformed pass-evidence artifacts. Its
   success is structural only.
2. `validate-worker-round.py` validates the unique JSON envelopes, response and
   patch equality, normalized allowed paths, structured validation commands and
   results, base ancestry, and that applying the saved patch to `base_sha`
   produces exactly the complete `tested_sha` tree. It rejects binary patches,
   symlink or submodule targets, test deletion, credential patterns, and obvious
   test-disable patterns. Independent review remains responsible for semantic
   test weakening that cannot be determined mechanically.
3. `verify-delivery-evidence.sh --phase candidate` requires
   `CODEX_VALIDATING`, a Draft PR, and all local, worker, PR, and CI evidence.
   `--phase ready` requires `EVIDENCE_VERIFIED` and the same PR ready for review.
   Both phases bind the recorded PR number, head branch and repository, base
   branch and repository, tested SHA, clean worktree, and configured successful
   GitHub check names. It records but does not query PR-discussion resolution.
