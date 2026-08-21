#!/usr/bin/env python3
"""Validate one preserved ChatGPT worker round against state and Git evidence."""

import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import subprocess
import sys
import tempfile


class RoundError(ValueError):
    pass


def reject_duplicate_keys(pairs):
    value = {}
    for key, item in pairs:
        if key in value:
            raise RoundError("duplicate JSON key: %s" % key)
        value[key] = item
    return value


def load_json(path):
    try:
        with Path(path).open("r", encoding="utf-8") as handle:
            return json.load(handle, object_pairs_hook=reject_duplicate_keys)
    except (OSError, json.JSONDecodeError, RoundError) as exc:
        raise RoundError("cannot parse %s: %s" % (path, exc))


def require(condition, message):
    if not condition:
        raise RoundError(message)


def extract_between(text, start_marker, end_marker, label):
    require(text.count(start_marker) == 1, "%s must contain exactly one %s" % (label, start_marker))
    require(text.count(end_marker) == 1, "%s must contain exactly one %s" % (label, end_marker))
    start = text.index(start_marker) + len(start_marker)
    end = text.index(end_marker)
    require(start <= end, "%s envelope markers are out of order" % label)
    content = text[start:end]
    if content.startswith("\n"):
        content = content[1:]
    if content.endswith("\n"):
        content = content[:-1]
    return content


def extract_json_envelope(path, start_marker, end_marker, label):
    try:
        text = Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise RoundError("cannot read %s: %s" % (path, exc))
    content = extract_between(text, start_marker, end_marker, label)
    try:
        value = json.loads(content, object_pairs_hook=reject_duplicate_keys)
    except (json.JSONDecodeError, RoundError) as exc:
        raise RoundError("%s envelope is not strict JSON: %s" % (label, exc))
    require(isinstance(value, dict), "%s envelope must be an object" % label)
    return value


def metadata_value(text, key, label):
    values = re.findall(r"^%s:[ \t]*(.*)$" % re.escape(key), text, flags=re.MULTILINE)
    require(len(values) == 1, "%s must contain exactly one %s" % (label, key))
    return values[0].strip()


def normalized_relative_path(value, label):
    require(isinstance(value, str) and value, "%s must be a non-empty string" % label)
    require("\\" not in value, "%s must use POSIX path separators" % label)
    path = PurePosixPath(value)
    require(not path.is_absolute(), "%s must not be absolute: %s" % (label, value))
    require(".." not in path.parts, "%s must not contain path traversal: %s" % (label, value))
    require("." not in path.parts and "" not in path.parts, "%s is not normalized: %s" % (label, value))
    require(path.parts[0] != ".git", "%s must not target .git: %s" % (label, value))
    return path.as_posix()


def patch_paths(patch_text):
    paths = []
    for line in patch_text.splitlines():
        if not line.startswith("diff --git "):
            continue
        try:
            tokens = shlex.split(line)
        except ValueError as exc:
            raise RoundError("patch has an invalid diff header: %s" % exc)
        require(len(tokens) == 4, "patch diff header must contain exactly two paths")
        old_path, new_path = tokens[2], tokens[3]
        require(old_path.startswith("a/") and new_path.startswith("b/"), "patch diff paths must use a/ and b/ prefixes")
        old_normalized = normalized_relative_path(old_path[2:], "patch path")
        new_normalized = normalized_relative_path(new_path[2:], "patch path")
        require(old_normalized == new_normalized, "renames are not accepted by this delivery validator")
        paths.append(new_normalized)
    require(paths, "patch.diff contains no diff --git entries")
    require(len(paths) == len(set(paths)), "patch.diff contains duplicate file diffs")
    return paths


def is_allowed(path, allowed_files):
    for allowed in allowed_files:
        if allowed.endswith("/"):
            if path.startswith(allowed):
                return True
        elif path == allowed:
            return True
    return False


def run_git(code_repository, arguments, env=None, input_text=None):
    command = ["git", "-C", str(code_repository)] + list(arguments)
    result = subprocess.run(
        command,
        input=input_text,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip().splitlines()
        raise RoundError("git %s failed: %s" % (" ".join(arguments), detail[-1] if detail else "unknown error"))
    return result.stdout.strip()


def ensure_commit(code_repository, sha, label):
    run_git(code_repository, ["cat-file", "-e", "%s^{commit}" % sha])


def ensure_no_symlink_or_submodule(code_repository, sha, path):
    output = run_git(code_repository, ["ls-tree", sha, "--", path])
    if not output:
        return
    mode = output.split(None, 1)[0]
    require(mode not in {"120000", "160000"}, "patch must not modify symlink or submodule path: %s" % path)


def validate_patch_safety(patch_text, changed_paths):
    require("GIT binary patch" not in patch_text and "Binary files " not in patch_text, "binary patches are not accepted")
    generated_parts = {"node_modules", "dist", "build", "target", "__pycache__", ".idea", ".vscode"}
    for path in changed_paths:
        parts = set(PurePosixPath(path).parts)
        require(not parts.intersection(generated_parts), "generated or local junk path is not allowed: %s" % path)
        require(not path.endswith((".pyc", ".class", ".o", ".DS_Store")), "generated binary path is not allowed: %s" % path)
    added_lines = [line[1:] for line in patch_text.splitlines() if line.startswith("+") and not line.startswith("+++")]
    added_text = "\n".join(added_lines)
    secret_patterns = (
        r"ghp_[A-Za-z0-9]{20,}",
        r"github_pat_[A-Za-z0-9_]{20,}",
        r"AKIA[0-9A-Z]{16}",
        r"BEGIN (?:RSA |OPENSSH |EC )?PRIVATE KEY",
    )
    for pattern in secret_patterns:
        require(re.search(pattern, added_text) is None, "patch contains a credential-like value")
    weakening_patterns = (
        r"\b(?:test|describe|it)\.skip\s*\(",
        r"\b(?:xit|xdescribe)\s*\(",
        r"@Disabled\b",
        r"pytest\.mark\.skip",
        r"unittest\.skip",
    )
    for pattern in weakening_patterns:
        require(re.search(pattern, added_text) is None, "patch contains an obvious test-disable pattern")


def validate_response(response_path, state, patch_text):
    text = Path(response_path).read_text(encoding="utf-8")
    body = extract_between(text, "<<<AI_FLOW_WORK_RESULT>>>", "<<<END_AI_FLOW_WORK_RESULT>>>", "response.md")
    expected_metadata = {
        "task_id": state["task_id"],
        "round": str(state["round"]),
        "contract_version": str(state["contract_version"]),
        "base_sha": state["base_sha"],
        "status": "PATCH",
    }
    for key, expected in expected_metadata.items():
        require(metadata_value(body, key, "response.md") == expected, "response.md %s does not match state.yml" % key)
    require(body.count("<<<PATCH>>>") == 1, "response.md must contain exactly one <<<PATCH>>>")
    require(body.count("<<<END_PATCH>>>") == 1, "response.md must contain exactly one <<<END_PATCH>>>")
    patch_start = body.index("<<<PATCH>>>") + len("<<<PATCH>>>")
    patch_end = body.index("<<<END_PATCH>>>")
    require(patch_start <= patch_end, "response.md patch markers are out of order")
    embedded_patch = body[patch_start:patch_end]
    if embedded_patch.startswith("\n"):
        embedded_patch = embedded_patch[1:]
    require(embedded_patch == patch_text, "patch.diff does not exactly match the response patch block")
    changed_section = re.search(r"(?ms)^## Changed Files[ \t]*\n(.*?)(?=^## |\Z)", body)
    require(changed_section is not None, "response.md must contain a Changed Files section")
    declared = [match.strip() for match in re.findall(r"(?m)^-[ \t]+(.+)$", changed_section.group(1))]
    return [normalized_relative_path(item, "Changed Files entry") for item in declared]


def validate_document_metadata(contract, request, validation, state, project):
    common = {"task_id": state["task_id"], "contract_version": state["contract_version"]}
    for key, expected in common.items():
        require(contract.get(key) == expected, "contract.md %s does not match state.yml" % key)
        require(request.get(key) == expected, "request.md %s does not match state.yml" % key)
        require(validation.get(key) == expected, "validation.md %s does not match state.yml" % key)
    request_expected = {
        "round": state["round"],
        "base_sha": state["base_sha"],
        "github_issue": state["github_issue"],
        "github_pr": state["github_pr"],
        "branch": state["branch"],
        "head_repository": state["head_repository"],
    }
    for key, expected in request_expected.items():
        require(request.get(key) == expected, "request.md %s does not match state.yml" % key)
    for key, expected in {
        "round": state["round"],
        "base_sha": state["base_sha"],
        "tested_sha": state["tested_sha"],
    }.items():
        require(validation.get(key) == expected, "validation.md %s does not match state.yml" % key)
    require(validation.get("pr_discussions") == "MANUALLY_VERIFIED", "validation.md must record pr_discussions MANUALLY_VERIFIED")
    allowed = contract.get("allowed_files")
    require(isinstance(allowed, list) and allowed, "contract.md allowed_files must be a non-empty list")
    normalized_allowed = []
    for item in allowed:
        directory = isinstance(item, str) and item.endswith("/")
        normalized = normalized_relative_path(item[:-1] if directory else item, "allowed_files entry")
        normalized_allowed.append(normalized + "/" if directory else normalized)

    gates = validation.get("gates")
    require(isinstance(gates, list), "validation.md gates must be a list")
    gate_map = {}
    for gate in gates:
        require(isinstance(gate, dict) and isinstance(gate.get("name"), str), "validation.md gate entries must be objects with names")
        require(gate["name"] not in gate_map, "validation.md contains duplicate gate: %s" % gate["name"])
        gate_map[gate["name"]] = gate
    required_gates = {
        "allowed_files",
        "secret_scan",
        "test_integrity",
        "compile",
        "targeted_tests",
        "full_verify",
        "source_review",
        "acceptance",
    }
    require(required_gates.issubset(gate_map), "validation.md is missing required gates: %s" % ", ".join(sorted(required_gates.difference(gate_map))))
    for name in required_gates:
        require(gate_map[name].get("result") == "PASS", "validation.md gate %s must be PASS" % name)
    commands = project.get("commands")
    require(isinstance(commands, dict), "project.yml commands must be an object")
    for name in ("compile", "targeted_tests", "full_verify"):
        expected_command = commands.get(name)
        require(isinstance(expected_command, str) and expected_command.strip(), "project.yml command %s must be configured" % name)
        require(gate_map[name].get("command") == expected_command, "%s gate command does not match project.yml" % name)
        require(gate_map[name].get("exit_code") == 0, "%s gate exit_code must be 0" % name)
    for name in ("allowed_files", "secret_scan", "test_integrity", "source_review", "acceptance"):
        require(isinstance(gate_map[name].get("method"), str) and gate_map[name]["method"].strip(), "%s gate method is required" % name)
    return normalized_allowed


def validate_git_evidence(code_repository, state, patch_path, patch_text, changed_paths):
    base_sha = state["base_sha"]
    tested_sha = state["tested_sha"]
    ensure_commit(code_repository, base_sha, "base_sha")
    ensure_commit(code_repository, tested_sha, "tested_sha")
    run_git(code_repository, ["merge-base", "--is-ancestor", base_sha, tested_sha])
    for path in changed_paths:
        ensure_no_symlink_or_submodule(code_repository, base_sha, path)
        ensure_no_symlink_or_submodule(code_repository, tested_sha, path)
    name_status = run_git(code_repository, ["diff", "--name-status", base_sha, tested_sha])
    for line in name_status.splitlines():
        fields = line.split("\t")
        if fields and fields[0].startswith("D") and len(fields) > 1:
            lowered = fields[-1].lower()
            require(not ("test" in PurePosixPath(lowered).name or "tests" in PurePosixPath(lowered).parts), "patch deletes a test file: %s" % fields[-1])
    with tempfile.TemporaryDirectory(prefix="github-ai-delivery-index-") as temporary:
        index_path = str(Path(temporary) / "index")
        environment = os.environ.copy()
        environment["GIT_INDEX_FILE"] = index_path
        run_git(code_repository, ["read-tree", base_sha], env=environment)
        run_git(code_repository, ["apply", "--cached", "--check", "--whitespace=nowarn", str(patch_path)], env=environment)
        run_git(code_repository, ["apply", "--cached", "--whitespace=nowarn", str(patch_path)], env=environment)
        patched_tree = run_git(code_repository, ["write-tree"], env=environment)
    tested_tree = run_git(code_repository, ["rev-parse", "%s^{tree}" % tested_sha])
    require(patched_tree == tested_tree, "patch result tree does not match tested_sha")


def validate_round(control_repository, task_id, code_repository=None, structural_only=False):
    control = Path(control_repository).resolve()
    task_directory = control / "tasks" / task_id
    state_path = task_directory / "state.yml"
    project = load_json(control / "project.yml")
    state = load_json(state_path)
    require(state.get("task_id") == task_id, "state.yml task_id does not match task directory")
    round_directory = task_directory / "rounds" / ("R%03d" % state["round"])
    contract_path = task_directory / "contract.md"
    request_path = round_directory / "request.md"
    response_path = round_directory / "response.md"
    patch_path = round_directory / "patch.diff"
    validation_path = round_directory / "validation.md"
    for artifact in (contract_path, request_path, response_path, patch_path, validation_path):
        require(artifact.is_file(), "worker round artifact is missing: %s" % artifact)
    contract = extract_json_envelope(contract_path, "<<<AI_FLOW_CONTRACT>>>", "<<<END_AI_FLOW_CONTRACT>>>", "contract.md")
    request = extract_json_envelope(request_path, "<<<AI_FLOW_REQUEST>>>", "<<<END_AI_FLOW_REQUEST>>>", "request.md")
    validation = extract_json_envelope(validation_path, "<<<AI_FLOW_VALIDATION>>>", "<<<END_AI_FLOW_VALIDATION>>>", "validation.md")
    allowed_files = validate_document_metadata(contract, request, validation, state, project)
    patch_text = patch_path.read_text(encoding="utf-8")
    changed_paths = patch_paths(patch_text)
    declared_paths = validate_response(response_path, state, patch_text)
    require(set(declared_paths) == set(changed_paths), "response Changed Files does not match patch.diff")
    for path in changed_paths:
        require(is_allowed(path, allowed_files), "patch path is not allowed by the frozen contract: %s" % path)
    validate_patch_safety(patch_text, changed_paths)
    if not structural_only:
        require(code_repository is not None, "code repository is required for full worker round validation")
        validate_git_evidence(Path(code_repository).resolve(), state, patch_path, patch_text, changed_paths)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--control", required=True)
    parser.add_argument("--task", required=True)
    parser.add_argument("--code")
    parser.add_argument("--structural-only", action="store_true")
    args = parser.parse_args()
    try:
        validate_round(args.control, args.task, args.code, args.structural_only)
    except (RoundError, OSError, KeyError, TypeError) as exc:
        print("worker-round: %s" % exc, file=sys.stderr)
        return 1
    print("worker round: valid")
    return 0


if __name__ == "__main__":
    sys.exit(main())
