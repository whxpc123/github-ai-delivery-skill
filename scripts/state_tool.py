#!/usr/bin/env python3
"""Strict state and transaction operations for github-ai-delivery."""

import argparse
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import sys
import tempfile


OWNER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
PROJECT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")
WORKSPACE_STATES = {
    "WORKSPACE_RESERVED",
    "FILES_STAGED",
    "LOCAL_REPOS_STAGED",
    "LOCAL_REPOS_CREATED",
    "CODE_REMOTE_CREATED",
    "CODE_ORIGIN_ADDED",
    "CODE_PUSHED",
    "CONTROL_REMOTE_CREATED",
    "CONTROL_ORIGIN_ADDED",
    "CONTROL_PUSHED",
    "STATE_COMMITTED",
}
PROJECT_STATES = {
    "PLANNED",
    "LOCAL_CREATED",
    "GITHUB_CREATED",
    "BOOTSTRAPPED",
    "CONTRACT_FROZEN",
    "AWAITING_CHATGPT",
    "CHATGPT_RESULT_RECEIVED",
    "CODEX_APPLYING",
    "CODEX_VALIDATING",
    "CODEX_FAIL",
    "EVIDENCE_VERIFIED",
    "CODEX_PASS",
    "READY_TO_MERGE",
    "MERGED",
    "BLOCKED",
    "REPLAN_REQUIRED",
}
FULL_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
PASS_EVIDENCE_STATES = {"EVIDENCE_VERIFIED", "CODEX_PASS", "READY_TO_MERGE", "MERGED"}
TASK_TRANSITIONS = {
    "PLANNED": {"CONTRACT_FROZEN", "BLOCKED"},
    "CONTRACT_FROZEN": {"AWAITING_CHATGPT", "BLOCKED"},
    "AWAITING_CHATGPT": {"CHATGPT_RESULT_RECEIVED", "BLOCKED"},
    "CHATGPT_RESULT_RECEIVED": {"CODEX_APPLYING", "BLOCKED"},
    "CODEX_APPLYING": {"CODEX_VALIDATING", "CODEX_FAIL", "BLOCKED"},
    "CODEX_VALIDATING": {"CODEX_FAIL", "EVIDENCE_VERIFIED", "BLOCKED"},
    "EVIDENCE_VERIFIED": {"CODEX_FAIL", "CODEX_PASS", "BLOCKED"},
    "CODEX_FAIL": {"AWAITING_CHATGPT", "REPLAN_REQUIRED", "BLOCKED"},
    "REPLAN_REQUIRED": {"AWAITING_CHATGPT", "BLOCKED"},
    "CODEX_PASS": {"READY_TO_MERGE"},
    "READY_TO_MERGE": {"MERGED"},
    "MERGED": set(),
    "BLOCKED": set(),
}


class StateError(ValueError):
    pass


def reject_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise StateError("duplicate JSON/YAML key: %s" % key)
        result[key] = value
    return result


def load_json(path):
    try:
        with Path(path).open("r", encoding="utf-8") as handle:
            return json.load(handle, object_pairs_hook=reject_duplicate_keys)
    except (OSError, json.JSONDecodeError, StateError) as exc:
        raise StateError("cannot parse strict JSON-compatible YAML %s: %s" % (path, exc))


def atomic_dump(path, value):
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=destination.name + ".tmp-", dir=str(destination.parent)
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(value, handle, indent=2, ensure_ascii=False, sort_keys=False)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary_name, destination)
    except BaseException:
        try:
            os.unlink(temporary_name)
        except OSError:
            pass
        raise


def reject_control_characters(label, value):
    if any(ord(character) < 32 or ord(character) == 127 for character in value):
        raise StateError("%s contains control characters" % label)


def validate_owner_project(owner, project):
    reject_control_characters("owner", owner)
    reject_control_characters("project", project)
    if not OWNER_RE.fullmatch(owner):
        raise StateError("owner is not a valid GitHub.com owner name")
    if not PROJECT_RE.fullmatch(project):
        raise StateError("project is not a valid GitHub repository name")


def canonical_workspace(value):
    reject_control_characters("workspace", value)
    path = Path(value)
    if not path.is_absolute():
        raise StateError("workspace must be an absolute path")
    if path.name in ("", ".", ".."):
        raise StateError("workspace must name a project directory")
    try:
        parent = path.parent.resolve(strict=True)
    except OSError as exc:
        raise StateError("workspace parent must already exist: %s" % exc)
    candidate = parent / path.name
    if candidate.is_symlink():
        raise StateError("workspace must not be a symbolic link")
    return str(candidate)


def validate_transaction_shape(data):
    if not isinstance(data, dict):
        raise StateError("transaction must be an object")
    required = {
        "version",
        "workspace_id",
        "workspace",
        "staging_path",
        "owner",
        "project",
        "hostname",
        "state",
        "repositories",
    }
    missing = sorted(required.difference(data))
    if missing:
        raise StateError("transaction is missing keys: %s" % ", ".join(missing))
    if data["version"] != 1:
        raise StateError("transaction version must be 1")
    if not re.fullmatch(r"[0-9a-f]{32}", str(data["workspace_id"])):
        raise StateError("transaction workspace_id is invalid")
    if data["hostname"] != "github.com":
        raise StateError("transaction hostname must be github.com")
    if data["state"] not in WORKSPACE_STATES:
        raise StateError("transaction state is unsupported: %s" % data["state"])
    validate_owner_project(data["owner"], data["project"])
    if canonical_workspace(data["workspace"]) != data["workspace"]:
        raise StateError("transaction workspace is not canonical")
    expected_staging = data["workspace"] + ".github-ai-delivery-staging." + data["workspace_id"]
    if data["staging_path"] != expected_staging:
        raise StateError("transaction staging_path does not match workspace_id")
    if set(data["repositories"]) != {"code", "control"}:
        raise StateError("transaction repositories must contain code and control")


def load_transaction(path):
    data = load_json(path)
    validate_transaction_shape(data)
    return data


def command_canonicalize(args):
    print(canonical_workspace(args.workspace))


def command_validate_inputs(args):
    validate_owner_project(args.owner, args.project)
    canonical_workspace(args.workspace)


def command_init_transaction(args):
    transaction_path = Path(args.file)
    if transaction_path.exists():
        raise StateError("transaction already exists")
    workspace = canonical_workspace(args.workspace)
    validate_owner_project(args.owner, args.project)
    workspace_id = secrets.token_hex(16)
    data = {
        "version": 1,
        "workspace_id": workspace_id,
        "workspace": workspace,
        "staging_path": workspace + ".github-ai-delivery-staging." + workspace_id,
        "owner": args.owner,
        "project": args.project,
        "hostname": "github.com",
        "state": "WORKSPACE_RESERVED",
        "repositories": {
            "code": {
                "name_with_owner": "%s/%s" % (args.owner, args.project),
                "stage": "LOCAL_PENDING",
                "repository_id": None,
                "url": None,
                "ssh_url": None,
                "clone_url": None,
            },
            "control": {
                "name_with_owner": "%s/%s-ai-control" % (args.owner, args.project),
                "stage": "LOCAL_PENDING",
                "repository_id": None,
                "url": None,
                "ssh_url": None,
                "clone_url": None,
            },
        },
    }
    atomic_dump(transaction_path, data)
    print(workspace_id)


def command_verify_transaction(args):
    data = load_transaction(args.file)
    expected_workspace = canonical_workspace(args.workspace)
    validate_owner_project(args.owner, args.project)
    expected = {
        "workspace": expected_workspace,
        "owner": args.owner,
        "project": args.project,
        "hostname": "github.com",
    }
    for key, value in expected.items():
        if data[key] != value:
            raise StateError("transaction %s does not match request" % key)


def dotted_value(data, dotted_path):
    value = data
    for component in dotted_path.split("."):
        if not isinstance(value, dict) or component not in value:
            raise StateError("state path does not exist: %s" % dotted_path)
        value = value[component]
    return value


def command_get(args):
    data = load_transaction(args.file)
    value = dotted_value(data, args.path)
    if value is None:
        return
    if isinstance(value, (dict, list)):
        print(json.dumps(value, ensure_ascii=False, separators=(",", ":")))
    else:
        print(value)


def command_read_value(args):
    data = load_json(args.file)
    value = dotted_value(data, args.path)
    if value is None:
        return
    if isinstance(value, (dict, list)):
        print(json.dumps(value, ensure_ascii=False, separators=(",", ":")))
    elif isinstance(value, bool):
        print(str(value).lower())
    else:
        print(value)


def command_set_state(args):
    if args.state not in WORKSPACE_STATES:
        raise StateError("unsupported transaction state: %s" % args.state)
    data = load_transaction(args.file)
    data["state"] = args.state
    atomic_dump(args.file, data)


def command_set_repository(args):
    data = load_transaction(args.file)
    repository = data["repositories"][args.kind]
    repository["stage"] = args.stage
    if args.repository_id is not None:
        repository["repository_id"] = args.repository_id
    if args.url is not None:
        repository["url"] = args.url
    if args.ssh_url is not None:
        repository["ssh_url"] = args.ssh_url
    if args.clone_url is not None:
        repository["clone_url"] = args.clone_url
    atomic_dump(args.file, data)


def replace_tokens(value, replacements):
    if isinstance(value, str):
        return replacements.get(value, value)
    if isinstance(value, list):
        return [replace_tokens(item, replacements) for item in value]
    if isinstance(value, dict):
        return {key: replace_tokens(item, replacements) for key, item in value.items()}
    return value


def command_render_project(args):
    transaction = load_transaction(args.transaction)
    template = load_json(args.template)
    replacements = {
        "@@PROJECT@@": transaction["project"],
        "@@OWNER@@": transaction["owner"],
        "@@WORKSPACE_ID@@": transaction["workspace_id"],
        "@@HOSTNAME@@": transaction["hostname"],
        "@@CODE_REPOSITORY@@": transaction["repositories"]["code"]["name_with_owner"],
        "@@CONTROL_REPOSITORY@@": transaction["repositories"]["control"]["name_with_owner"],
    }
    atomic_dump(args.output, replace_tokens(template, replacements))


def command_verify_project(args):
    transaction = load_transaction(args.transaction)
    project = load_json(args.file)
    expected = {
        "version": 1,
        "project_key": transaction["project"],
        "workspace_id": transaction["workspace_id"],
        "github_owner": transaction["owner"],
        "github_hostname": transaction["hostname"],
        "code_repository": transaction["repositories"]["code"]["name_with_owner"],
        "control_repository": transaction["repositories"]["control"]["name_with_owner"],
    }
    for key, value in expected.items():
        if project.get(key) != value:
            raise StateError("project.yml %s does not match transaction" % key)


def command_update_project_state(args):
    project = load_json(args.file)
    if "state" not in project:
        raise StateError("project.yml has no top-level state")
    project["state"] = args.state
    atomic_dump(args.file, project)


def marker_value(transaction, kind):
    return {
        "version": 1,
        "workspace_id": transaction["workspace_id"],
        "repository_kind": kind,
        "name_with_owner": transaction["repositories"][kind]["name_with_owner"],
    }


def command_write_marker(args):
    transaction = load_transaction(args.transaction)
    atomic_dump(args.output, marker_value(transaction, args.kind))


def command_verify_marker(args):
    transaction = load_transaction(args.transaction)
    marker = load_json(args.marker)
    if marker != marker_value(transaction, args.kind):
        raise StateError("%s repository marker does not match transaction" % args.kind)


def command_reset_staging(args):
    transaction = load_transaction(args.transaction)
    staging = Path(transaction["staging_path"])
    expected_prefix = transaction["workspace"] + ".github-ai-delivery-staging."
    if not str(staging).startswith(expected_prefix):
        raise StateError("refusing to reset an unrecognized staging path")
    if staging.is_symlink():
        raise StateError("staging path must not be a symbolic link")
    if staging.exists():
        shutil.rmtree(staging)


def command_commit_staging(args):
    transaction = load_transaction(args.transaction)
    staging = Path(transaction["staging_path"])
    destination = Path(transaction["workspace"])
    require(staging.is_dir() and not staging.is_symlink(), "transaction staging directory does not exist")
    if os.path.lexists(str(destination)):
        require(not destination.is_symlink(), "workspace must not be a symbolic link")
        require(destination.is_dir(), "workspace target exists and is not a directory")
        require(not any(destination.iterdir()), "workspace became non-empty during staged creation")
        destination.rmdir()
    try:
        os.rename(str(staging), str(destination))
    except OSError as exc:
        raise StateError("atomic staging commit failed: %s" % exc)


def require(condition, message):
    if not condition:
        raise StateError(message)


def validate_project_config(project):
    require(isinstance(project, dict), "project.yml must contain an object")
    require(project.get("version") == 1, "version must be 1")
    for key in (
        "project_key",
        "workspace_id",
        "github_owner",
        "github_hostname",
        "code_repository",
        "control_repository",
        "default_branch",
        "branch_prefix",
        "state",
        "policies",
        "commands",
        "required_github_checks",
    ):
        require(key in project, "project.yml %s is required" % key)
    for key in (
        "project_key",
        "workspace_id",
        "github_owner",
        "github_hostname",
        "code_repository",
        "control_repository",
        "default_branch",
        "branch_prefix",
        "state",
    ):
        require(isinstance(project[key], str), "project.yml %s must be a string" % key)
        reject_control_characters(key, project[key])
    validate_owner_project(project["github_owner"], project["project_key"])
    require(
        re.fullmatch(r"[0-9a-f]{32}", str(project["workspace_id"])) is not None,
        "workspace_id must be 32 lowercase hexadecimal characters",
    )
    require(project["github_hostname"] == "github.com", "github_hostname must be github.com")
    require(project["default_branch"] == "main", "default_branch must be main")
    require(project["branch_prefix"] == "ai/", "branch_prefix must be ai/")
    require(project["state"] in PROJECT_STATES, "unsupported project state: %s" % project["state"])
    owner = project["github_owner"]
    project_key = project["project_key"]
    require(project["code_repository"] == "%s/%s" % (owner, project_key), "code_repository does not match owner/project")
    require(
        project["control_repository"] == "%s/%s-ai-control" % (owner, project_key),
        "control_repository does not match owner/project",
    )
    policies = project["policies"]
    require(isinstance(policies, dict), "policies must be an object")
    require(policies.get("repository_visibility") == "private", "repository_visibility must be private")
    require(policies.get("replan_after_consecutive_failures") == 3, "replan_after_consecutive_failures must be 3")
    require(policies.get("human_review_after_consecutive_failures") == 6, "human_review_after_consecutive_failures must be 6")
    commands = project["commands"]
    require(isinstance(commands, dict), "commands must be an object")
    for command_name in ("compile", "targeted_tests", "full_verify"):
        require(isinstance(commands.get(command_name), str), "commands.%s must be a string" % command_name)
    required_checks = project["required_github_checks"]
    require(
        isinstance(required_checks, list)
        and all(isinstance(check, str) and check.strip() for check in required_checks),
        "required_github_checks must be a string list",
    )
    require(len(required_checks) == len(set(required_checks)), "required_github_checks must not contain duplicates")


def validate_state_history(task, state_file):
    history = task.get("state_history")
    require(isinstance(history, list) and history, "%s state_history is required" % state_file)
    first = history[0]
    require(
        isinstance(first, dict)
        and first.get("from") is None
        and first.get("to") == "PLANNED"
        and first.get("round") == 1,
        "%s state_history must start at PLANNED round 1" % state_file,
    )
    previous = "PLANNED"
    previous_round = 1
    failures = 0
    for entry in history[1:]:
        require(isinstance(entry, dict), "%s state_history entries must be objects" % state_file)
        source = entry.get("from")
        target = entry.get("to")
        entry_round = entry.get("round")
        require(source == previous, "%s state_history is not contiguous" % state_file)
        require(target in PROJECT_STATES, "%s state_history has unknown target state" % state_file)
        require(target in TASK_TRANSITIONS.get(source, set()), "%s has illegal state transition %s -> %s" % (state_file, source, target))
        require(isinstance(entry_round, int) and entry_round >= 1, "%s state_history round must be >= 1" % state_file)
        if source == "CODEX_FAIL" and target == "AWAITING_CHATGPT":
            require(entry_round == previous_round + 1, "%s retry transition must increment round by one" % state_file)
        elif source == "REPLAN_REQUIRED" and target == "AWAITING_CHATGPT":
            require(entry_round == previous_round + 1, "%s replan transition must increment round by one" % state_file)
        else:
            require(entry_round == previous_round, "%s state transition changed round at an invalid point" % state_file)
        if target == "CODEX_FAIL":
            failures += 1
        if source == "CODEX_FAIL":
            if failures >= 6:
                require(target == "BLOCKED", "%s sixth consecutive CODEX_FAIL must transition to BLOCKED" % state_file)
            elif failures >= 3:
                require(target == "REPLAN_REQUIRED", "%s third consecutive CODEX_FAIL must transition to REPLAN_REQUIRED" % state_file)
            else:
                require(target == "AWAITING_CHATGPT", "%s CODEX_FAIL must transition to AWAITING_CHATGPT" % state_file)
        previous = target
        previous_round = entry_round
    require(previous == task["state"], "%s state_history does not end at current state" % state_file)
    require(previous_round == task["round"], "%s task round does not match final state_history round" % state_file)


def validate_task_state(task, state_file, project):
    prefix = str(state_file)
    require(isinstance(task, dict), "%s must contain an object" % prefix)
    require(task.get("version") == 1, "%s version must be 1" % prefix)
    require(task.get("project_key") == project["project_key"], "%s project_key does not match project.yml" % prefix)
    require(task.get("task_id") == state_file.parent.name, "%s task_id does not match its directory" % prefix)
    require(isinstance(task.get("contract_version"), int) and task["contract_version"] >= 1, "%s contract_version must be an integer >= 1" % prefix)
    require(isinstance(task.get("round"), int) and task["round"] >= 1, "%s round must be an integer >= 1" % prefix)
    require(isinstance(task.get("github_issue"), int) and task["github_issue"] >= 1, "%s github_issue must be a positive integer" % prefix)
    require(isinstance(task.get("github_pr"), int) and task["github_pr"] >= 1, "%s github_pr must be a positive integer" % prefix)
    require(task.get("base_branch") == project["default_branch"], "%s base_branch does not match project default_branch" % prefix)
    require(task.get("head_repository") == project["code_repository"], "%s head_repository does not match project code_repository" % prefix)
    state = task.get("state")
    require(state in PROJECT_STATES, "%s has unsupported state: %s" % (prefix, state))
    require(isinstance(task.get("branch"), str) and task["branch"].startswith("ai/"), "%s branch must start with ai/" % prefix)
    owner = task.get("owner")
    if state == "AWAITING_CHATGPT":
        require(owner == "CHATGPT", "AWAITING_CHATGPT requires owner CHATGPT in %s" % prefix)
    if state in {"CODEX_APPLYING", "CODEX_VALIDATING", "CODEX_FAIL", "EVIDENCE_VERIFIED", "CODEX_PASS"}:
        require(owner == "CODEX", "%s requires owner CODEX in %s" % (state, prefix))
    if state in {"CODEX_FAIL"}.union(PASS_EVIDENCE_STATES):
        require(FULL_SHA_RE.fullmatch(str(task.get("tested_sha", ""))) is not None, "%s requires a 40-character tested_sha in %s" % (state, prefix))
    if state in PASS_EVIDENCE_STATES:
        require(FULL_SHA_RE.fullmatch(str(task.get("base_sha", ""))) is not None, "%s requires a 40-character base_sha in %s" % (state, prefix))
        validation = task.get("last_validation")
        require(isinstance(validation, dict), "%s requires last_validation in %s" % (state, prefix))
        for gate in ("compile", "targeted_tests", "full_verify", "github_actions"):
            require(validation.get(gate) == "PASS", "%s requires last_validation.%s PASS in %s" % (state, gate, prefix))
        round_directory = state_file.parent / "rounds" / ("R%03d" % task["round"])
        for artifact in (
            state_file.parent / "contract.md",
            round_directory / "request.md",
            round_directory / "response.md",
            round_directory / "patch.diff",
            round_directory / "validation.md",
        ):
            require(artifact.is_file() and artifact.stat().st_size > 0, "%s requires artifact %s" % (state, artifact))
    validate_state_history(task, state_file)


def command_lint_control(args):
    control_repository = Path(args.control).resolve()
    require(control_repository.is_dir(), "control repository directory does not exist")
    project_file = control_repository / "project.yml"
    require(project_file.is_file(), "missing project.yml")
    project = load_json(project_file)
    validate_project_config(project)
    for state_file in sorted((control_repository / "tasks").glob("TASK-*/state.yml")):
        validate_task_state(load_json(state_file), state_file, project)


def build_parser():
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    canonical = subparsers.add_parser("canonicalize")
    canonical.add_argument("--workspace", required=True)
    canonical.set_defaults(func=command_canonicalize)

    validate = subparsers.add_parser("validate-inputs")
    validate.add_argument("--workspace", required=True)
    validate.add_argument("--owner", required=True)
    validate.add_argument("--project", required=True)
    validate.set_defaults(func=command_validate_inputs)

    init = subparsers.add_parser("init-transaction")
    init.add_argument("--file", required=True)
    init.add_argument("--workspace", required=True)
    init.add_argument("--owner", required=True)
    init.add_argument("--project", required=True)
    init.set_defaults(func=command_init_transaction)

    verify = subparsers.add_parser("verify-transaction")
    verify.add_argument("--file", required=True)
    verify.add_argument("--workspace", required=True)
    verify.add_argument("--owner", required=True)
    verify.add_argument("--project", required=True)
    verify.set_defaults(func=command_verify_transaction)

    get = subparsers.add_parser("get")
    get.add_argument("--file", required=True)
    get.add_argument("--path", required=True)
    get.set_defaults(func=command_get)

    read_value = subparsers.add_parser("read-value")
    read_value.add_argument("--file", required=True)
    read_value.add_argument("--path", required=True)
    read_value.set_defaults(func=command_read_value)

    set_state = subparsers.add_parser("set-state")
    set_state.add_argument("--file", required=True)
    set_state.add_argument("--state", required=True)
    set_state.set_defaults(func=command_set_state)

    set_repository = subparsers.add_parser("set-repository")
    set_repository.add_argument("--file", required=True)
    set_repository.add_argument("--kind", choices=("code", "control"), required=True)
    set_repository.add_argument("--stage", required=True)
    set_repository.add_argument("--repository-id")
    set_repository.add_argument("--url")
    set_repository.add_argument("--ssh-url")
    set_repository.add_argument("--clone-url")
    set_repository.set_defaults(func=command_set_repository)

    render = subparsers.add_parser("render-project")
    render.add_argument("--transaction", required=True)
    render.add_argument("--template", required=True)
    render.add_argument("--output", required=True)
    render.set_defaults(func=command_render_project)

    verify_project = subparsers.add_parser("verify-project")
    verify_project.add_argument("--transaction", required=True)
    verify_project.add_argument("--file", required=True)
    verify_project.set_defaults(func=command_verify_project)

    update_project = subparsers.add_parser("update-project-state")
    update_project.add_argument("--file", required=True)
    update_project.add_argument("--state", required=True)
    update_project.set_defaults(func=command_update_project_state)

    write_marker = subparsers.add_parser("write-marker")
    write_marker.add_argument("--transaction", required=True)
    write_marker.add_argument("--kind", choices=("code", "control"), required=True)
    write_marker.add_argument("--output", required=True)
    write_marker.set_defaults(func=command_write_marker)

    verify_marker = subparsers.add_parser("verify-marker")
    verify_marker.add_argument("--transaction", required=True)
    verify_marker.add_argument("--kind", choices=("code", "control"), required=True)
    verify_marker.add_argument("--marker", required=True)
    verify_marker.set_defaults(func=command_verify_marker)

    reset = subparsers.add_parser("reset-staging")
    reset.add_argument("--transaction", required=True)
    reset.set_defaults(func=command_reset_staging)

    commit_staging = subparsers.add_parser("commit-staging")
    commit_staging.add_argument("--transaction", required=True)
    commit_staging.set_defaults(func=command_commit_staging)

    lint_control = subparsers.add_parser("lint-control")
    lint_control.add_argument("--control", required=True)
    lint_control.set_defaults(func=command_lint_control)
    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.func(args)
    except StateError as exc:
        print("state-tool: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
