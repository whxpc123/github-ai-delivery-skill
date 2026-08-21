<<<AI_FLOW_VALIDATION>>>
{
  "task_id": "TASK-0001",
  "round": 1,
  "contract_version": 1,
  "base_sha": "0000000000000000000000000000000000000000",
  "tested_sha": "0000000000000000000000000000000000000000",
  "pr_discussions": "MANUALLY_VERIFIED",
  "gates": [
    {"name": "allowed_files", "method": "patch path comparison", "result": "PASS"},
    {"name": "secret_scan", "method": "added-line scan", "result": "PASS"},
    {"name": "test_integrity", "method": "diff review", "result": "PASS"},
    {"name": "compile", "command": "REPLACE_WITH_PROJECT_COMMAND", "exit_code": 0, "result": "PASS"},
    {"name": "targeted_tests", "command": "REPLACE_WITH_PROJECT_COMMAND", "exit_code": 0, "result": "PASS"},
    {"name": "full_verify", "command": "REPLACE_WITH_PROJECT_COMMAND", "exit_code": 0, "result": "PASS"},
    {"name": "source_review", "method": "independent source review", "result": "PASS"},
    {"name": "acceptance", "method": "acceptance criteria evidence", "result": "PASS"}
  ]
}
<<<END_AI_FLOW_VALIDATION>>>

AI_FLOW_MARKER: PROJECT-TASK-0001-R001-CODEX-FAIL-000000

# Codex Acceptance Report

task_id: TASK-0001
round: 1
contract_version: 1
tested_sha: 0000000000000000000000000000000000000000
status: CODEX_FAIL

## Passed Gates

- List gates with evidence.

## Failed Gates

### F-001 Observable failure

- Severity: P0
- Command or review method:
- Expected result:
- Actual result:
- Bounded log or source evidence:

## Current Relevant Source and Diff

Include the current material needed for the repair.

## Required Repair

List the exact behaviors to correct against the tested SHA.
