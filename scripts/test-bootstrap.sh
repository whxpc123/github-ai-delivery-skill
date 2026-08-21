#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
BOOTSTRAP="$SCRIPT_DIR/bootstrap.sh"
VALIDATOR="$SCRIPT_DIR/validate-control-state.sh"
EVIDENCE_VERIFIER="$SCRIPT_DIR/verify-delivery-evidence.sh"
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
[ "$#" -le 1 ] || {
  printf 'test-bootstrap: expected at most one filter\n' >&2
  exit 2
}
TEST_FILTER=${1:-all}
AI_DELIVERY_TEST_PASSED=0
AI_DELIVERY_TEST_FAILED=0
AI_DELIVERY_TEST_MATCHED=0
AI_DELIVERY_CASE_ROOT=""

fail() {
  printf '    %s\n' "$*" >&2
  return 1
}

assert_contains() {
  haystack=$1
  needle=$2
  case "$haystack" in
    *"$needle"*) return 0 ;;
    *) fail "expected output to contain: $needle" ;;
  esac
}

new_case() {
  AI_DELIVERY_CASE_ROOT=$(mktemp -d /tmp/github-ai-delivery-test.XXXXXX)
}

cleanup_case() {
  case "$AI_DELIVERY_CASE_ROOT" in
    /tmp/github-ai-delivery-test.*)
      rm -rf -- "$AI_DELIVERY_CASE_ROOT"
      ;;
  esac
  AI_DELIVERY_CASE_ROOT=""
}

run_expect_failure() {
  output_file="$AI_DELIVERY_CASE_ROOT/command-output.txt"
  if "$@" >"$output_file" 2>&1; then
    fail "command unexpectedly succeeded: $*"
    return 1
  fi
  cat "$output_file"
}

install_fake_github_tools() {
  fake_bin="$AI_DELIVERY_CASE_ROOT/fake-bin"
  fake_root="$AI_DELIVERY_CASE_ROOT/fake-github"
  mkdir -p "$fake_bin" "$fake_root/repos" "$fake_root/errors" "$fake_root/errors-once"

  REAL_GIT=$(command -v git)
  export REAL_GIT
  export FAKE_GH_ROOT="$fake_root"

  python3 - "$fake_bin/gh" <<'PY'
from pathlib import Path
import json
import os
import subprocess
import sys

path = Path(sys.argv[1])
path.write_text(r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import subprocess
import sys

args = sys.argv[1:]
root = Path(os.environ["FAKE_GH_ROOT"])
real_git = os.environ["REAL_GIT"]
with (root / "gh.log").open("a") as log:
    log.write("hostenv=%s %s\n" % (os.environ.get("GH_HOST", ""), " ".join(args)))

def fail(message, status=1):
    print(message, file=sys.stderr)
    raise SystemExit(status)

def option_value(name):
    try:
        return args[args.index(name) + 1]
    except (ValueError, IndexError):
        return None

def key(full_name):
    return full_name.replace("/", "_")

def metadata_path(full_name):
    return root / "repos" / key(full_name) / "metadata.json"

def emit_repository(full_name):
    repository_key = key(full_name)
    once_error = root / "errors-once" / repository_key
    static_error = root / "errors" / repository_key
    error_path = once_error if once_error.exists() else static_error
    if error_path.exists():
        code = error_path.read_text().strip()
        if error_path == once_error:
            once_error.unlink()
        fail("gh: injected remote error (HTTP %s)" % code)
    metadata = metadata_path(full_name)
    if not metadata.exists():
        fail("gh: Not Found (HTTP 404)")
    print(metadata.read_text(), end="")

if args[:2] == ["auth", "status"]:
    if option_value("--hostname") != "github.com" or "--active" not in args:
        fail("auth status did not target active github.com account", 2)
    if os.environ.get("GH_HOST") != "github.com":
        fail("GH_HOST was not fixed to github.com", 2)
    raise SystemExit(0)

if args and args[0] == "api":
    if option_value("--hostname") != "github.com" or os.environ.get("GH_HOST") != "github.com":
        fail("api did not target github.com", 2)
    endpoint = next((item for item in args[1:] if item.startswith("repos/")), "")
    parts = endpoint.split("/")
    if len(parts) == 3:
        emit_repository(parts[1] + "/" + parts[2])
        raise SystemExit(0)
    if len(parts) == 5 and parts[3] == "pulls":
        print((root / "pr.json").read_text(), end="")
        raise SystemExit(0)
    if len(parts) == 6 and parts[3] == "commits" and parts[5] == "check-runs":
        print((root / "checks.json").read_text(), end="")
        raise SystemExit(0)
    fail("unsupported fake API endpoint: %s" % endpoint, 2)

if args[:2] == ["repo", "create"]:
    if len(args) < 3 or os.environ.get("GH_HOST") != "github.com":
        fail("repo create did not target github.com", 2)
    full_name = args[2]
    if "--private" not in args or "--public" in args:
        fail("repository creation was not private", 2)
    description = option_value("--description") or ""
    repository_dir = root / "repos" / key(full_name)
    metadata = repository_dir / "metadata.json"
    if metadata.exists():
        fail("gh: repository already exists (HTTP 422)")
    repository_dir.mkdir(parents=True)
    remote = repository_dir / "remote.git"
    subprocess.run([real_git, "init", "--bare", str(remote)], check=True, stdout=subprocess.DEVNULL)
    repository_id = 1000 + len(list((root / "repos").glob("*/metadata.json")))
    clone_url = "file://" + str(remote)
    metadata.write_text(json.dumps({
        "id": repository_id,
        "html_url": "https://github.com/" + full_name,
        "ssh_url": clone_url,
        "clone_url": clone_url,
        "private": True,
        "full_name": full_name,
        "description": description,
    }) + "\n")
    if os.environ.get("FAKE_GH_FAIL_AFTER_CREATE_FOR") == full_name:
        (root / "errors-once" / key(full_name)).write_text("500\n")
        fail("injected interruption after repository creation", 88)
    print("https://github.com/" + full_name)
    raise SystemExit(0)

fail("unsupported fake gh command: %s" % " ".join(args), 2)
''')
path.chmod(0o755)
PY

  PATH="$fake_bin:$PATH"
  export PATH
}

run_preview_does_not_create_workspace() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  output=$(bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only)
  [ ! -e "$workspace" ] || fail "preview created the workspace"
  assert_contains "$output" "Mode: preview"
  assert_contains "$output" "example-owner/demo-ai-control"
}

run_local_only_creates_two_clean_git_repositories() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null

  [ "$(git -C "$workspace/code" branch --show-current)" = "main" ] || fail "code branch is not main"
  [ "$(git -C "$workspace/control" branch --show-current)" = "main" ] || fail "control branch is not main"
  [ -z "$(git -C "$workspace/code" status --porcelain)" ] || fail "code worktree is dirty"
  [ -z "$(git -C "$workspace/control" status --porcelain)" ] || fail "control worktree is dirty"
  git -C "$workspace/code" log -1 --oneline >/dev/null
  git -C "$workspace/control" log -1 --oneline >/dev/null
  grep -F '"state": "LOCAL_CREATED"' "$workspace/control/project.yml" >/dev/null
}

run_tracked_repositories_do_not_contain_workspace_path() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  canonical_workspace=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$workspace")
  if git -C "$workspace/code" grep -F "$canonical_workspace" >/dev/null; then
    fail "code repository tracks the local workspace path"
  fi
  if git -C "$workspace/control" grep -F "$canonical_workspace" >/dev/null; then
    fail "control repository tracks the local workspace path"
  fi
}

run_rejects_relative_workspace() {
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace relative/path \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only)
  assert_contains "$output" "absolute"
}

run_rejects_invalid_project_slug() {
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$AI_DELIVERY_CASE_ROOT/demo-workspace" \
    --owner example-owner \
    --project 'bad project' \
    --visibility private \
    --local-only)
  assert_contains "$output" "project"
}

run_rejects_public_visibility() {
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$AI_DELIVERY_CASE_ROOT/demo-workspace" \
    --owner example-owner \
    --project demo \
    --visibility public \
    --local-only)
  assert_contains "$output" "private"
}

run_rejects_unrecognized_nonempty_workspace() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  mkdir -p "$workspace"
  touch "$workspace/user-file.txt"
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute)
  assert_contains "$output" "no trusted transaction"
  [ -f "$workspace/user-file.txt" ] || fail "existing file was removed"
}

run_resume_accepts_matching_control_state() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  output=$(bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute)
  assert_contains "$output" "Resuming recognized workspace"
  [ -z "$(git -C "$workspace/code" status --porcelain)" ] || fail "resume dirtied code"
  [ -z "$(git -C "$workspace/control" status --porcelain)" ] || fail "resume dirtied control"
}

run_publish_creates_only_missing_remote_with_fake_gh() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null

  install_fake_github_tools
  export FAKE_GH_FAIL_AFTER_CREATE_FOR=example-owner/demo
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute \
    --confirm-private-github-create)
  assert_contains "$output" "remote state is unknown"
  unset FAKE_GH_FAIL_AFTER_CREATE_FOR

  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute \
    --confirm-private-github-create >/dev/null

  grep -F 'repo create example-owner/demo-ai-control --private' "$FAKE_GH_ROOT/gh.log" >/dev/null || \
    fail "missing control repository was not created privately"
  [ "$(grep -c 'repo create example-owner/demo --private' "$FAKE_GH_ROOT/gh.log")" -eq 1 ] || \
    fail "code repository was created more than once during recovery"
  grep -F '"state": "GITHUB_CREATED"' "$workspace/control/project.yml" >/dev/null
  code_remote="$FAKE_GH_ROOT/repos/example-owner_demo/remote.git"
  control_remote="$FAKE_GH_ROOT/repos/example-owner_demo-ai-control/remote.git"
  [ "$(git --git-dir "$code_remote" rev-parse refs/heads/main)" = "$(git -C "$workspace/code" rev-parse HEAD)" ] || \
    fail "code remote main does not match local HEAD"
  [ "$(git --git-dir "$control_remote" rev-parse refs/heads/main)" = "$(git -C "$workspace/control" rev-parse HEAD)" ] || \
    fail "control remote main does not match local HEAD"
  if grep -E -- '--public|--visibility[[:space:]]+public|--force' "$FAKE_GH_ROOT/gh.log" 2>/dev/null; then
    fail "unsafe GitHub option was used"
  fi
}

run_rejects_existing_repo_without_matching_origin() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null

  install_fake_github_tools
  GH_HOST=github.com gh repo create example-owner/demo \
    --private \
    --description "unrelated pre-existing repository" >/dev/null
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute \
    --confirm-private-github-create)
  assert_contains "$output" "matching transaction evidence"
}

run_remote_permission_error_never_creates_repository() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  install_fake_github_tools
  printf '403\n' >"$FAKE_GH_ROOT/errors/example-owner_demo"

  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute \
    --confirm-private-github-create)
  assert_contains "$output" "HTTP 403"
  if grep -F 'repo create example-owner/demo ' "$FAKE_GH_ROOT/gh.log" >/dev/null; then
    fail "permission error incorrectly triggered repository creation"
  fi
}

run_publish_fixes_host_to_github_com() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  install_fake_github_tools
  GH_HOST=github.enterprise.example
  export GH_HOST
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute \
    --confirm-private-github-create >/dev/null
  if grep -F 'hostenv=github.enterprise.example' "$FAKE_GH_ROOT/gh.log" >/dev/null; then
    fail "a GitHub command inherited the caller's enterprise host"
  fi
  grep -F 'hostenv=github.com auth status' "$FAKE_GH_ROOT/gh.log" >/dev/null || \
    fail "authentication did not target github.com"
}

run_publish_requires_explicit_confirmation_flag() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  install_fake_github_tools
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute)
  assert_contains "$output" "requires --confirm-private-github-create"
  if grep -F 'repo create ' "$FAKE_GH_ROOT/gh.log" >/dev/null; then
    fail "repository creation occurred without the explicit confirmation flag"
  fi
}

run_rejects_forged_project_config_without_transaction() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  mkdir -p "$workspace/code" "$workspace/control"
  touch "$workspace/code/unrelated-customer-file.txt"
  python3 - "$workspace/control/project.yml" "$workspace" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
workspace = sys.argv[2]
path.write_text(json.dumps({
    "version": 1,
    "project_key": "demo",
    "github_owner": "example-owner",
    "workspace": workspace,
    "code_repository": "example-owner/demo",
    "control_repository": "example-owner/demo-ai-control",
    "default_branch": "main",
    "branch_prefix": "ai/",
    "state": "LOCAL_CREATED",
    "policies": {
        "repository_visibility": "private",
        "replan_after_consecutive_failures": 3,
        "human_review_after_consecutive_failures": 6
    }
}, indent=2) + "\n")
PY

  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute)
  assert_contains "$output" "transaction"
  [ ! -d "$workspace/code/.git" ] || fail "forged workspace code directory was initialized"
  [ ! -d "$workspace/control/.git" ] || fail "forged workspace control directory was initialized"
  [ -f "$workspace/code/unrelated-customer-file.txt" ] || fail "unrelated file was changed"
}

run_rejects_symlinked_repository_on_resume() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null

  mv "$workspace/code" "$workspace/code-real"
  ln -s code-real "$workspace/code"
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute)
  assert_contains "$output" "symbolic link"
}

run_rejects_multiline_project_name() {
  multiline_project=$(printf 'demo\nbad!')
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$AI_DELIVERY_CASE_ROOT/demo-workspace" \
    --owner example-owner \
    --project "$multiline_project" \
    --visibility private \
    --local-only)
  assert_contains "$output" "project"
  [ ! -e "$AI_DELIVERY_CASE_ROOT/demo-workspace" ] || fail "invalid project mutated the workspace"
}

run_quoted_workspace_renders_strict_json_compatible_yaml() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo\"quoted-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  python3 -m json.tool "$workspace/control/project.yml" >/dev/null
}

run_resumes_after_control_template_copy_failure() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  fake_bin="$AI_DELIVERY_CASE_ROOT/failing-copy-bin"
  mkdir -p "$fake_bin"
  REAL_CP=$(command -v cp)
  export REAL_CP
  export FAKE_CP_COUNT_FILE="$AI_DELIVERY_CASE_ROOT/cp-count"
  python3 - "$fake_bin/cp" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
path.write_text(r'''#!/usr/bin/env bash
set -eu
count=0
if [ -f "$FAKE_CP_COUNT_FILE" ]; then
  count=$(cat "$FAKE_CP_COUNT_FILE")
fi
count=$((count + 1))
printf '%s\n' "$count" >"$FAKE_CP_COUNT_FILE"
if [ "$count" -eq 2 ]; then
  printf 'injected control template copy failure\n' >&2
  exit 87
fi
exec "$REAL_CP" "$@"
''')
path.chmod(0o755)
PY

  original_path=$PATH
  PATH="$fake_bin:$PATH"
  export PATH
  run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  PATH=$original_path
  export PATH

  [ -f "$workspace.github-ai-delivery-transaction.json" ] || \
    fail "copy failure left no resumable transaction"

  output=$(bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute)
  assert_contains "$output" "Resuming"
  [ -d "$workspace/code/.git" ] || fail "code repository was not recovered"
  [ -d "$workspace/control/.git" ] || fail "control repository was not recovered"
}

run_commit_staging_refuses_nonempty_destination() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  transaction="$workspace.github-ai-delivery-transaction.json"
  "$STATE_TOOL" init-transaction \
    --file "$transaction" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo >/dev/null
  staging_path=$("$STATE_TOOL" get --file "$transaction" --path staging_path)
  mkdir -p "$staging_path" "$workspace"
  touch "$staging_path/staged-file.txt" "$workspace/user-file.txt"

  output=$(run_expect_failure "$STATE_TOOL" commit-staging --transaction "$transaction")
  assert_contains "$output" "workspace became non-empty"
  [ -f "$workspace/user-file.txt" ] || fail "existing workspace file was changed"
  [ -f "$staging_path/staged-file.txt" ] || fail "staging directory was moved into the destination"
  [ ! -e "$workspace/$(basename "$staging_path")" ] || fail "staging directory was nested into the destination"
}

replace_in_file() {
  target_file=$1
  old_text=$2
  new_text=$3
  python3 - "$target_file" "$old_text" "$new_text" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
old = sys.argv[2]
new = sys.argv[3]
content = path.read_text()
if old not in content:
    raise SystemExit(f"missing fixture text: {old}")
path.write_text(content.replace(old, new, 1))
PY
}

set_json_value() {
  target_file=$1
  dotted_path=$2
  json_value=$3
  python3 - "$target_file" "$dotted_path" "$json_value" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
components = sys.argv[2].split(".")
value = json.loads(sys.argv[3])
data = json.loads(path.read_text())
cursor = data
for component in components[:-1]:
    cursor = cursor[component]
cursor[components[-1]] = value
path.write_text(json.dumps(data, indent=2) + "\n")
PY
}

set_envelope_json_value() {
  target_file=$1
  start_marker=$2
  end_marker=$3
  dotted_path=$4
  json_value=$5
  python3 - "$target_file" "$start_marker" "$end_marker" "$dotted_path" "$json_value" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
start_marker = sys.argv[2]
end_marker = sys.argv[3]
components = sys.argv[4].split(".")
value = json.loads(sys.argv[5])
text = path.read_text()
start = text.index(start_marker) + len(start_marker)
end = text.index(end_marker)
prefix = text[:start]
suffix = text[end:]
data = json.loads(text[start:end])
cursor = data
for component in components[:-1]:
    cursor = cursor[int(component)] if isinstance(cursor, list) else cursor[component]
last = components[-1]
if isinstance(cursor, list):
    cursor[int(last)] = value
else:
    cursor[last] = value
path.write_text(prefix + "\n" + json.dumps(data, indent=2) + "\n" + suffix)
PY
}

create_valid_control_fixture() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  mkdir -p "$workspace/control"
  cp -R "$SCRIPT_DIR/../assets/control-repository/." "$workspace/control/"
  python3 - "$workspace/control/project.yml.template" "$workspace/control/project.yml" <<'PY'
import json
from pathlib import Path
import sys

template_path = Path(sys.argv[1])
output_path = Path(sys.argv[2])
replacements = {
    "@@PROJECT@@": "demo",
    "@@WORKSPACE_ID@@": "0123456789abcdef0123456789abcdef",
    "@@OWNER@@": "example-owner",
    "@@HOSTNAME@@": "github.com",
    "@@CODE_REPOSITORY@@": "example-owner/demo",
    "@@CONTROL_REPOSITORY@@": "example-owner/demo-ai-control",
}

def replace(value):
    if isinstance(value, str):
        return replacements.get(value, value)
    if isinstance(value, list):
        return [replace(item) for item in value]
    if isinstance(value, dict):
        return {key: replace(item) for key, item in value.items()}
    return value

data = replace(json.loads(template_path.read_text()))
data["commands"] = {
    "compile": "printf compile",
    "targeted_tests": "printf targeted",
    "full_verify": "printf full",
}
data["required_github_checks"] = ["verify"]
output_path.write_text(json.dumps(data, indent=2) + "\n")
template_path.unlink()
PY
  CONTROL_FIXTURE="$workspace/control"
  export CONTROL_FIXTURE
}

create_task_state_fixture() {
  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  mkdir -p "$task_dir"
  cp "$CONTROL_FIXTURE/tasks/task-template/state.yml" "$task_dir/state.yml"
  set_json_value "$task_dir/state.yml" project_key '"demo"'
  set_json_value "$task_dir/state.yml" github_issue '1'
  set_json_value "$task_dir/state.yml" github_pr '1'
  set_json_value "$task_dir/state.yml" base_branch '"main"'
  set_json_value "$task_dir/state.yml" head_repository '"example-owner/demo"'
  printf '%s\n' "$task_dir/state.yml"
}

validator_accepts_generated_control_state() {
  create_valid_control_fixture
  output=$(bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "structurally valid; external evidence not verified"
}

validator_rejects_missing_project_config() {
  create_valid_control_fixture
  rm "$CONTROL_FIXTURE/project.yml"
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "missing project.yml"
}

validator_rejects_unsupported_version() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" '"version": 1' '"version": 2'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "version must be 1"
}

validator_rejects_public_visibility() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    '"repository_visibility": "private"' \
    '"repository_visibility": "public"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "repository_visibility must be private"
}

validator_rejects_unknown_project_state() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    '"state": "LOCAL_CREATED"' \
    '"state": "UNKNOWN"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "unsupported project state"
}

validator_rejects_wrong_branch_prefix() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    '"branch_prefix": "ai/"' \
    '"branch_prefix": "feature/"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "branch_prefix must be ai/"
}

validator_rejects_wrong_replan_threshold() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    '"replan_after_consecutive_failures": 3' \
    '"replan_after_consecutive_failures": 4'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "replan_after_consecutive_failures must be 3"
}

validator_rejects_wrong_human_review_threshold() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    '"human_review_after_consecutive_failures": 6' \
    '"human_review_after_consecutive_failures": 7'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "human_review_after_consecutive_failures must be 6"
}

validator_rejects_task_round_below_one() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  replace_in_file "$state_file" '"round": 1' '"round": 0'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "round must be an integer >= 1"
}

validator_rejects_codex_pass_without_tested_sha() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  set_json_value "$state_file" state '"CODEX_PASS"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "CODEX_PASS requires a 40-character tested_sha"
}

validator_rejects_awaiting_chatgpt_with_codex_owner() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  set_json_value "$state_file" state '"AWAITING_CHATGPT"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "AWAITING_CHATGPT requires owner CHATGPT"
}

validator_rejects_codex_pass_with_not_run_evidence() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  set_json_value "$state_file" state '"CODEX_PASS"'
  set_json_value "$state_file" base_sha '"1111111111111111111111111111111111111111"'
  set_json_value "$state_file" tested_sha '"2222222222222222222222222222222222222222"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "CODEX_PASS requires last_validation.compile PASS"
}

validator_rejects_duplicate_top_level_state() {
  create_valid_control_fixture
  python3 - "$CONTROL_FIXTURE/project.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
content = path.read_text()
path.write_text(content.replace('"state": "LOCAL_CREATED",', '"state": "LOCAL_CREATED",\n  "state": "GITHUB_CREATED",', 1))
PY
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "duplicate JSON/YAML key: state"
}

validator_rejects_illegal_state_transition() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  set_json_value "$state_file" state '"AWAITING_CHATGPT"'
  set_json_value "$state_file" owner '"CHATGPT"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"AWAITING_CHATGPT","round":1}]'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "illegal state transition PLANNED -> AWAITING_CHATGPT"
}

validator_rejects_control_character_project_value() {
  create_valid_control_fixture
  set_json_value "$CONTROL_FIXTURE/project.yml" code_repository '"example-owner/demo\nsecond-line"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "code_repository contains control characters"
}

validator_requires_replan_after_third_failure() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  python3 - "$state_file" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
data = json.loads(path.read_text())
history = [
    {"from": None, "to": "PLANNED", "round": 1},
    {"from": "PLANNED", "to": "CONTRACT_FROZEN", "round": 1},
    {"from": "CONTRACT_FROZEN", "to": "AWAITING_CHATGPT", "round": 1},
]
for round_number in range(1, 4):
    history.extend([
        {"from": "AWAITING_CHATGPT", "to": "CHATGPT_RESULT_RECEIVED", "round": round_number},
        {"from": "CHATGPT_RESULT_RECEIVED", "to": "CODEX_APPLYING", "round": round_number},
        {"from": "CODEX_APPLYING", "to": "CODEX_VALIDATING", "round": round_number},
        {"from": "CODEX_VALIDATING", "to": "CODEX_FAIL", "round": round_number},
        {"from": "CODEX_FAIL", "to": "AWAITING_CHATGPT", "round": round_number + 1},
    ])
data.update({"round": 4, "state": "AWAITING_CHATGPT", "owner": "CHATGPT", "state_history": history})
path.write_text(json.dumps(data, indent=2) + "\n")
PY
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "third consecutive CODEX_FAIL must transition to REPLAN_REQUIRED"
}

validator_requires_blocked_after_sixth_failure() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  python3 - "$state_file" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
data = json.loads(path.read_text())
history = [
    {"from": None, "to": "PLANNED", "round": 1},
    {"from": "PLANNED", "to": "CONTRACT_FROZEN", "round": 1},
    {"from": "CONTRACT_FROZEN", "to": "AWAITING_CHATGPT", "round": 1},
]
for round_number in range(1, 7):
    history.extend([
        {"from": "AWAITING_CHATGPT", "to": "CHATGPT_RESULT_RECEIVED", "round": round_number},
        {"from": "CHATGPT_RESULT_RECEIVED", "to": "CODEX_APPLYING", "round": round_number},
        {"from": "CODEX_APPLYING", "to": "CODEX_VALIDATING", "round": round_number},
        {"from": "CODEX_VALIDATING", "to": "CODEX_FAIL", "round": round_number},
    ])
    if round_number < 3:
        history.append({"from": "CODEX_FAIL", "to": "AWAITING_CHATGPT", "round": round_number + 1})
    else:
        history.append({"from": "CODEX_FAIL", "to": "REPLAN_REQUIRED", "round": round_number})
        if round_number < 6:
            history.append({"from": "REPLAN_REQUIRED", "to": "AWAITING_CHATGPT", "round": round_number + 1})
data.update({"round": 6, "state": "REPLAN_REQUIRED", "owner": "CODEX", "state_history": history})
path.write_text(json.dumps(data, indent=2) + "\n")
PY
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "sixth consecutive CODEX_FAIL must transition to BLOCKED"
}

create_codex_pass_fixture() {
  create_valid_control_fixture
  code_repository="$AI_DELIVERY_CASE_ROOT/demo-workspace/code"
  mkdir -p "$code_repository"
  if ! git -C "$code_repository" init -b main >/dev/null 2>&1; then
    git -C "$code_repository" init >/dev/null
    git -C "$code_repository" checkout -b main >/dev/null
  fi
  git -C "$code_repository" config user.name "Test User"
  git -C "$code_repository" config user.email "test@example.invalid"
  printf 'baseline\n' >"$code_repository/README.md"
  git -C "$code_repository" add README.md
  git -C "$code_repository" commit -m "test: base fixture" >/dev/null
  base_sha=$(git -C "$code_repository" rev-parse HEAD)
  git -C "$code_repository" checkout -b ai/1-task-slug >/dev/null
  printf 'verified content\n' >"$code_repository/result.txt"
  git -C "$code_repository" add result.txt
  git -C "$code_repository" commit -m "test: evidence fixture" >/dev/null
  tested_sha=$(git -C "$code_repository" rev-parse HEAD)

  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  round_dir="$task_dir/rounds/R001"
  mkdir -p "$round_dir"
  cp "$CONTROL_FIXTURE/tasks/task-template/state.yml" "$task_dir/state.yml"
  git -C "$code_repository" diff --binary --full-index "$base_sha" "$tested_sha" >"$round_dir/patch.diff"
  python3 - \
    "$task_dir/state.yml" \
    "$task_dir/contract.md" \
    "$round_dir/request.md" \
    "$round_dir/response.md" \
    "$round_dir/patch.diff" \
    "$round_dir/validation.md" \
    "$base_sha" \
    "$tested_sha" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
contract_path = Path(sys.argv[2])
request_path = Path(sys.argv[3])
response_path = Path(sys.argv[4])
patch_path = Path(sys.argv[5])
validation_path = Path(sys.argv[6])
base_sha = sys.argv[7]
sha = sys.argv[8]
data = json.loads(path.read_text())
data.update({
    "project_key": "demo",
    "github_issue": 1,
    "github_pr": 1,
    "base_branch": "main",
    "head_repository": "example-owner/demo",
    "state": "CODEX_PASS",
    "owner": "CODEX",
    "base_sha": base_sha,
    "tested_sha": sha,
    "last_validation": {
        "compile": "PASS",
        "targeted_tests": "PASS",
        "full_verify": "PASS",
        "github_actions": "PASS",
    },
    "state_history": [
        {"from": None, "to": "PLANNED", "round": 1},
        {"from": "PLANNED", "to": "CONTRACT_FROZEN", "round": 1},
        {"from": "CONTRACT_FROZEN", "to": "AWAITING_CHATGPT", "round": 1},
        {"from": "AWAITING_CHATGPT", "to": "CHATGPT_RESULT_RECEIVED", "round": 1},
        {"from": "CHATGPT_RESULT_RECEIVED", "to": "CODEX_APPLYING", "round": 1},
        {"from": "CODEX_APPLYING", "to": "CODEX_VALIDATING", "round": 1},
        {"from": "CODEX_VALIDATING", "to": "EVIDENCE_VERIFIED", "round": 1},
        {"from": "EVIDENCE_VERIFIED", "to": "CODEX_PASS", "round": 1},
    ],
})
path.write_text(json.dumps(data, indent=2) + "\n")

contract = {
    "task_id": "TASK-0001",
    "contract_version": 1,
    "allowed_files": ["result.txt"],
}
contract_path.write_text(
    "<<<AI_FLOW_CONTRACT>>>\n"
    + json.dumps(contract, indent=2)
    + "\n<<<END_AI_FLOW_CONTRACT>>>\n\n# Acceptance Contract\n"
)

request = {
    "task_id": "TASK-0001",
    "round": 1,
    "contract_version": 1,
    "base_sha": base_sha,
    "github_issue": 1,
    "github_pr": 1,
    "branch": "ai/1-task-slug",
    "head_repository": "example-owner/demo",
}
request_path.write_text(
    "<<<AI_FLOW_REQUEST>>>\n"
    + json.dumps(request, indent=2)
    + "\n<<<END_AI_FLOW_REQUEST>>>\n\n# ChatGPT Work Request\n"
)

patch = patch_path.read_text()
response_path.write_text(
    "<<<AI_FLOW_WORK_RESULT>>>\n"
    "task_id: TASK-0001\n"
    "round: 1\n"
    "contract_version: 1\n"
    f"base_sha: {base_sha}\n"
    "status: PATCH\n\n"
    "## Changed Files\n\n"
    "- result.txt\n\n"
    "## Patch\n"
    "<<<PATCH>>>\n"
    + patch
    + "<<<END_PATCH>>>\n"
    "<<<END_AI_FLOW_WORK_RESULT>>>\n"
)

validation = {
    "task_id": "TASK-0001",
    "round": 1,
    "contract_version": 1,
    "base_sha": base_sha,
    "tested_sha": sha,
    "pr_discussions": "MANUALLY_VERIFIED",
    "gates": [
        {"name": "allowed_files", "method": "patch path comparison", "result": "PASS"},
        {"name": "secret_scan", "method": "added-line scan", "result": "PASS"},
        {"name": "test_integrity", "method": "diff review", "result": "PASS"},
        {"name": "compile", "command": "printf compile", "exit_code": 0, "result": "PASS"},
        {"name": "targeted_tests", "command": "printf targeted", "exit_code": 0, "result": "PASS"},
        {"name": "full_verify", "command": "printf full", "exit_code": 0, "result": "PASS"},
        {"name": "source_review", "method": "independent source review", "result": "PASS"},
        {"name": "acceptance", "method": "acceptance criteria evidence", "result": "PASS"},
    ],
}
validation_path.write_text(
    "<<<AI_FLOW_VALIDATION>>>\n"
    + json.dumps(validation, indent=2)
    + "\n<<<END_AI_FLOW_VALIDATION>>>\n\n# Codex Acceptance Report\n"
)
PY
  install_fake_github_tools
  printf '{"number":1,"head":{"sha":"%s","ref":"ai/1-task-slug","repo":{"full_name":"example-owner/demo"}},"base":{"ref":"main","repo":{"full_name":"example-owner/demo"}},"state":"open","draft":false}\n' "$tested_sha" >"$FAKE_GH_ROOT/pr.json"
  printf '{"total_count":1,"check_runs":[{"name":"verify","status":"completed","conclusion":"success","head_sha":"%s","app":{"slug":"github-actions"}}]}\n' "$tested_sha" >"$FAKE_GH_ROOT/checks.json"
  CODE_FIXTURE="$code_repository"
  TESTED_SHA="$tested_sha"
  BASE_SHA="$base_sha"
  export CODE_FIXTURE TESTED_SHA BASE_SHA
}

set_fixture_evidence_verified() {
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" state '"EVIDENCE_VERIFIED"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1},{"from":"CODEX_VALIDATING","to":"EVIDENCE_VERIFIED","round":1}]'
}

set_fixture_candidate() {
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" state '"CODEX_VALIDATING"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1}]'
  printf '{"number":1,"head":{"sha":"%s","ref":"ai/1-task-slug","repo":{"full_name":"example-owner/demo"}},"base":{"ref":"main","repo":{"full_name":"example-owner/demo"}},"state":"open","draft":true}\n' "$TESTED_SHA" >"$FAKE_GH_ROOT/pr.json"
}

evidence_verifier_accepts_matching_head_ci_and_artifacts() {
  create_codex_pass_fixture
  set_fixture_evidence_verified
  output=$(bash "$EVIDENCE_VERIFIER" \
    --phase ready \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "ready evidence verified"
}

evidence_candidate_accepts_validating_draft() {
  create_codex_pass_fixture
  set_fixture_candidate
  output=$(bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "candidate evidence verified"
}

evidence_candidate_rejects_one_byte_artifacts() {
  create_codex_pass_fixture
  set_fixture_candidate
  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  round_dir="$task_dir/rounds/R001"
  printf 'x' >"$task_dir/contract.md"
  for artifact in request.md response.md patch.diff validation.md; do
    printf 'x' >"$round_dir/$artifact"
  done
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "worker round"
}

evidence_candidate_rejects_missing_patch_end_marker() {
  create_codex_pass_fixture
  set_fixture_candidate
  replace_in_file \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md" \
    '<<<END_PATCH>>>' \
    'MISSING_END_PATCH'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "END_PATCH"
}

evidence_candidate_rejects_multiple_patch_blocks() {
  create_codex_pass_fixture
  set_fixture_candidate
  response_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md"
  replace_in_file "$response_file" '<<<PATCH>>>' $'<<<PATCH>>>\n<<<PATCH>>>'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "exactly one <<<PATCH>>>"
}

evidence_candidate_rejects_response_metadata_mismatch() {
  create_codex_pass_fixture
  set_fixture_candidate
  replace_in_file \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md" \
    'round: 1' \
    'round: 2'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "response.md round does not match state.yml"
}

evidence_candidate_rejects_patch_response_mismatch() {
  create_codex_pass_fixture
  set_fixture_candidate
  printf '\n' >>"$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/patch.diff"
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "patch.diff does not exactly match"
}

evidence_candidate_rejects_allowlist_escape() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_envelope_json_value \
    "$CONTROL_FIXTURE/tasks/TASK-0001/contract.md" \
    '<<<AI_FLOW_CONTRACT>>>' \
    '<<<END_AI_FLOW_CONTRACT>>>' \
    allowed_files \
    '["README.md"]'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "not allowed by the frozen contract"
}

evidence_candidate_rejects_patch_tree_mismatch() {
  create_codex_pass_fixture
  set_fixture_candidate
  patch_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/patch.diff"
  response_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md"
  replace_in_file "$patch_file" '+verified content' '+different content'
  replace_in_file "$response_file" '+verified content' '+different content'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "patch result tree does not match tested_sha"
}

evidence_candidate_rejects_patch_path_traversal() {
  create_codex_pass_fixture
  set_fixture_candidate
  patch_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/patch.diff"
  response_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md"
  replace_in_file "$patch_file" \
    'diff --git a/result.txt b/result.txt' \
    'diff --git a/../result.txt b/../result.txt'
  replace_in_file "$response_file" \
    'diff --git a/result.txt b/result.txt' \
    'diff --git a/../result.txt b/../result.txt'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "path traversal"
}

evidence_candidate_rejects_obvious_test_disable() {
  create_codex_pass_fixture
  set_fixture_candidate
  patch_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/patch.diff"
  response_file="$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md"
  printf '+test.skip("disabled", () => {})\n' >>"$patch_file"
  replace_in_file \
    "$response_file" \
    '<<<END_PATCH>>>' \
    $'+test.skip("disabled", () => {})\n<<<END_PATCH>>>'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "test-disable pattern"
}

evidence_candidate_rejects_test_file_deletion() {
  create_codex_pass_fixture
  git -C "$CODE_FIXTURE" checkout main >/dev/null 2>&1
  mkdir -p "$CODE_FIXTURE/tests"
  printf 'def test_baseline():\n    assert True\n' >"$CODE_FIXTURE/tests/test_example.py"
  git -C "$CODE_FIXTURE" add tests/test_example.py
  git -C "$CODE_FIXTURE" commit -m "test: add protected test" >/dev/null
  new_base_sha=$(git -C "$CODE_FIXTURE" rev-parse HEAD)
  git -C "$CODE_FIXTURE" branch -f ai/1-task-slug "$new_base_sha"
  git -C "$CODE_FIXTURE" checkout ai/1-task-slug >/dev/null 2>&1
  git -C "$CODE_FIXTURE" rm tests/test_example.py >/dev/null
  git -C "$CODE_FIXTURE" commit -m "test: delete protected test" >/dev/null
  new_tested_sha=$(git -C "$CODE_FIXTURE" rev-parse HEAD)

  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  round_dir="$task_dir/rounds/R001"
  git -C "$CODE_FIXTURE" diff --binary --full-index \
    "$new_base_sha" "$new_tested_sha" >"$round_dir/patch.diff"
  python3 - \
    "$task_dir/state.yml" \
    "$task_dir/contract.md" \
    "$round_dir/request.md" \
    "$round_dir/response.md" \
    "$round_dir/patch.diff" \
    "$round_dir/validation.md" \
    "$new_base_sha" \
    "$new_tested_sha" <<'PY'
import json
from pathlib import Path
import sys

state_path, contract_path, request_path, response_path, patch_path, validation_path = map(Path, sys.argv[1:7])
base_sha, tested_sha = sys.argv[7:9]

def update_envelope(path, start, end, changes):
    text = path.read_text()
    prefix, rest = text.split(start + "\n", 1)
    body, suffix = rest.split("\n" + end, 1)
    data = json.loads(body)
    data.update(changes)
    path.write_text(prefix + start + "\n" + json.dumps(data, indent=2) + "\n" + end + suffix)

state = json.loads(state_path.read_text())
state.update({"base_sha": base_sha, "tested_sha": tested_sha})
state_path.write_text(json.dumps(state, indent=2) + "\n")
update_envelope(
    contract_path,
    "<<<AI_FLOW_CONTRACT>>>",
    "<<<END_AI_FLOW_CONTRACT>>>",
    {"allowed_files": ["tests/test_example.py"]},
)
update_envelope(
    request_path,
    "<<<AI_FLOW_REQUEST>>>",
    "<<<END_AI_FLOW_REQUEST>>>",
    {"base_sha": base_sha},
)
update_envelope(
    validation_path,
    "<<<AI_FLOW_VALIDATION>>>",
    "<<<END_AI_FLOW_VALIDATION>>>",
    {"base_sha": base_sha, "tested_sha": tested_sha},
)
patch = patch_path.read_text()
response_path.write_text(
    "<<<AI_FLOW_WORK_RESULT>>>\n"
    "task_id: TASK-0001\n"
    "round: 1\n"
    "contract_version: 1\n"
    f"base_sha: {base_sha}\n"
    "status: PATCH\n\n"
    "## Changed Files\n\n"
    "- tests/test_example.py\n\n"
    "## Patch\n"
    "<<<PATCH>>>\n"
    + patch
    + "<<<END_PATCH>>>\n"
    "<<<END_AI_FLOW_WORK_RESULT>>>\n"
)
PY
  BASE_SHA="$new_base_sha"
  TESTED_SHA="$new_tested_sha"
  export BASE_SHA TESTED_SHA
  set_fixture_candidate
  printf '{"total_count":1,"check_runs":[{"name":"verify","status":"completed","conclusion":"success","head_sha":"%s","app":{"slug":"github-actions"}}]}\n' \
    "$TESTED_SHA" >"$FAKE_GH_ROOT/checks.json"

  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "patch deletes a test file"
}

evidence_candidate_rejects_nonexistent_base_sha() {
  create_codex_pass_fixture
  set_fixture_candidate
  missing_sha=ffffffffffffffffffffffffffffffffffffffff
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" base_sha '"ffffffffffffffffffffffffffffffffffffffff"'
  set_envelope_json_value \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/request.md" \
    '<<<AI_FLOW_REQUEST>>>' \
    '<<<END_AI_FLOW_REQUEST>>>' \
    base_sha \
    '"ffffffffffffffffffffffffffffffffffffffff"'
  set_envelope_json_value \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/validation.md" \
    '<<<AI_FLOW_VALIDATION>>>' \
    '<<<END_AI_FLOW_VALIDATION>>>' \
    base_sha \
    '"ffffffffffffffffffffffffffffffffffffffff"'
  replace_in_file \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md" \
    "base_sha: $BASE_SHA" \
    "base_sha: $missing_sha"
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "git cat-file"
}

evidence_candidate_rejects_validation_without_command() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_envelope_json_value \
    "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/validation.md" \
    '<<<AI_FLOW_VALIDATION>>>' \
    '<<<END_AI_FLOW_VALIDATION>>>' \
    gates.3.command \
    'null'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "compile gate command"
}

evidence_candidate_rejects_unconfigured_noop_check() {
  create_codex_pass_fixture
  set_fixture_candidate
  printf '{"total_count":1,"check_runs":[{"name":"noop","status":"completed","conclusion":"success","head_sha":"%s","app":{"slug":"github-actions"}}]}\n' "$TESTED_SHA" >"$FAKE_GH_ROOT/checks.json"
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "required GitHub check is missing: verify"
}

evidence_candidate_ignores_unrequired_skipped_check() {
  create_codex_pass_fixture
  set_fixture_candidate
  printf '{"total_count":2,"check_runs":[{"name":"verify","status":"completed","conclusion":"success","head_sha":"%s","app":{"slug":"github-actions"}},{"name":"optional","status":"completed","conclusion":"skipped","head_sha":"%s","app":{"slug":"github-actions"}}]}\n' "$TESTED_SHA" "$TESTED_SHA" >"$FAKE_GH_ROOT/checks.json"
  output=$(bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "candidate evidence verified"
}

evidence_candidate_rejects_wrong_pr_number() {
  create_codex_pass_fixture
  set_fixture_candidate
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 2)
  assert_contains "$output" "PR number does not match task state"
}

evidence_candidate_rejects_wrong_pr_branch() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_json_value "$FAKE_GH_ROOT/pr.json" head.ref '"wrong-branch"'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "PR head branch does not match task state"
}

evidence_candidate_rejects_wrong_pr_repository() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_json_value "$FAKE_GH_ROOT/pr.json" head.repo.full_name '"other/fork"'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "PR head repository does not match task state"
}

evidence_candidate_rejects_wrong_pr_base() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_json_value "$FAKE_GH_ROOT/pr.json" base.ref '"develop"'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "PR base branch does not match task state"
}

evidence_candidate_rejects_wrong_pr_base_repository() {
  create_codex_pass_fixture
  set_fixture_candidate
  set_json_value "$FAKE_GH_ROOT/pr.json" base.repo.full_name '"other/project"'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "PR base repository does not match project code repository"
}

validator_rejects_round_history_mismatch() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  set_json_value "$state_file" round '99'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "task round does not match final state_history round"
}

validator_rejects_one_byte_codex_pass_artifacts() {
  create_codex_pass_fixture
  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  round_dir="$task_dir/rounds/R001"
  printf 'x' >"$task_dir/contract.md"
  for artifact in request.md response.md patch.diff validation.md; do
    printf 'x' >"$round_dir/$artifact"
  done
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "worker-round"
}

evidence_ready_accepts_verified_ready_pr() {
  create_codex_pass_fixture
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" state '"EVIDENCE_VERIFIED"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1},{"from":"CODEX_VALIDATING","to":"EVIDENCE_VERIFIED","round":1}]'
  output=$(bash "$EVIDENCE_VERIFIER" \
    --phase ready \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "ready evidence verified"
}

evidence_two_phase_sequence_reaches_codex_pass() {
  create_codex_pass_fixture
  set_fixture_candidate
  bash "$EVIDENCE_VERIFIER" \
    --phase candidate \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1 >/dev/null

  set_fixture_evidence_verified
  set_json_value "$FAKE_GH_ROOT/pr.json" draft 'false'
  bash "$EVIDENCE_VERIFIER" \
    --phase ready \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1 >/dev/null

  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" state '"CODEX_PASS"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1},{"from":"CODEX_VALIDATING","to":"EVIDENCE_VERIFIED","round":1},{"from":"EVIDENCE_VERIFIED","to":"CODEX_PASS","round":1}]'
  output=$(bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "structurally valid"
}

validator_allows_verified_evidence_to_fail() {
  create_codex_pass_fixture
  set_fixture_evidence_verified
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  set_json_value "$state_file" state '"CODEX_FAIL"'
  set_json_value "$state_file" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1},{"from":"CODEX_VALIDATING","to":"EVIDENCE_VERIFIED","round":1},{"from":"EVIDENCE_VERIFIED","to":"CODEX_FAIL","round":1}]'
  output=$(bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "structurally valid"
}

validator_rejects_direct_validating_to_codex_pass() {
  create_codex_pass_fixture
  set_json_value "$CONTROL_FIXTURE/tasks/TASK-0001/state.yml" state_history \
    '[{"from":null,"to":"PLANNED","round":1},{"from":"PLANNED","to":"CONTRACT_FROZEN","round":1},{"from":"CONTRACT_FROZEN","to":"AWAITING_CHATGPT","round":1},{"from":"AWAITING_CHATGPT","to":"CHATGPT_RESULT_RECEIVED","round":1},{"from":"CHATGPT_RESULT_RECEIVED","to":"CODEX_APPLYING","round":1},{"from":"CODEX_APPLYING","to":"CODEX_VALIDATING","round":1},{"from":"CODEX_VALIDATING","to":"CODEX_PASS","round":1}]'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "illegal state transition CODEX_VALIDATING -> CODEX_PASS"
}

evidence_verifier_rejects_stale_pr_head() {
  create_codex_pass_fixture
  set_fixture_evidence_verified
  set_json_value "$FAKE_GH_ROOT/pr.json" head.sha '"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase ready \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "PR head SHA does not match tested_sha"
}

evidence_verifier_requires_github_actions_run() {
  create_codex_pass_fixture
  set_fixture_evidence_verified
  printf '{"total_count":1,"check_runs":[{"name":"external","status":"completed","conclusion":"success","head_sha":"%s","app":{"slug":"external-ci"}}]}\n' "$TESTED_SHA" >"$FAKE_GH_ROOT/checks.json"
  output=$(run_expect_failure bash "$EVIDENCE_VERIFIER" \
    --phase ready \
    --control "$CONTROL_FIXTURE" \
    --code "$CODE_FIXTURE" \
    --task TASK-0001 \
    --pr 1)
  assert_contains "$output" "GitHub Actions evidence is not successful"
}

validator_rejects_codex_pass_without_preserved_response() {
  create_codex_pass_fixture
  rm "$CONTROL_FIXTURE/tasks/TASK-0001/rounds/R001/response.md"
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "CODEX_PASS requires artifact"
  assert_contains "$output" "response.md"
}

validator_cannot_bypass_pass_gates_via_ready_state() {
  create_codex_pass_fixture
  state_file="$CONTROL_FIXTURE/tasks/TASK-0001/state.yml"
  python3 - "$state_file" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
data = json.loads(path.read_text())
data["state"] = "READY_TO_MERGE"
data["last_validation"]["github_actions"] = "NOT_RUN"
data["state_history"].append({"from": "CODEX_PASS", "to": "READY_TO_MERGE", "round": 1})
path.write_text(json.dumps(data, indent=2) + "\n")
PY
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "READY_TO_MERGE requires last_validation.github_actions PASS"
}

should_run() {
  test_name=$1
  case "$TEST_FILTER" in
    all) return 0 ;;
    bootstrap) case "$test_name" in validator_*|evidence_*) return 1 ;; *) return 0 ;; esac ;;
    validator) case "$test_name" in validator_*|evidence_*) return 0 ;; *) return 1 ;; esac ;;
    *) [ "$test_name" = "$TEST_FILTER" ] ;;
  esac
}

run_case() {
  test_name=$1
  test_function=$2
  if ! should_run "$test_name"; then
    return 0
  fi
  AI_DELIVERY_TEST_MATCHED=$((AI_DELIVERY_TEST_MATCHED + 1))
  new_case
  printf 'TEST %s\n' "$test_name"
  set +e
  (
    set -e
    "$test_function"
  )
  test_status=$?
  set -e
  cleanup_case
  if [ "$test_status" -eq 0 ]; then
    AI_DELIVERY_TEST_PASSED=$((AI_DELIVERY_TEST_PASSED + 1))
    printf 'PASS %s\n' "$test_name"
  else
    AI_DELIVERY_TEST_FAILED=$((AI_DELIVERY_TEST_FAILED + 1))
    printf 'FAIL %s\n' "$test_name" >&2
  fi
}

run_case preview_does_not_create_workspace run_preview_does_not_create_workspace
run_case local_only_creates_two_clean_git_repositories run_local_only_creates_two_clean_git_repositories
run_case tracked_repositories_do_not_contain_workspace_path run_tracked_repositories_do_not_contain_workspace_path
run_case rejects_relative_workspace run_rejects_relative_workspace
run_case rejects_invalid_project_slug run_rejects_invalid_project_slug
run_case rejects_public_visibility run_rejects_public_visibility
run_case rejects_unrecognized_nonempty_workspace run_rejects_unrecognized_nonempty_workspace
run_case resume_accepts_matching_control_state run_resume_accepts_matching_control_state
run_case publish_creates_only_missing_remote_with_fake_gh run_publish_creates_only_missing_remote_with_fake_gh
run_case rejects_existing_repo_without_matching_origin run_rejects_existing_repo_without_matching_origin
run_case remote_permission_error_never_creates_repository run_remote_permission_error_never_creates_repository
run_case publish_fixes_host_to_github_com run_publish_fixes_host_to_github_com
run_case publish_requires_explicit_confirmation_flag run_publish_requires_explicit_confirmation_flag
run_case rejects_forged_project_config_without_transaction run_rejects_forged_project_config_without_transaction
run_case rejects_symlinked_repository_on_resume run_rejects_symlinked_repository_on_resume
run_case rejects_multiline_project_name run_rejects_multiline_project_name
run_case quoted_workspace_renders_strict_json_compatible_yaml run_quoted_workspace_renders_strict_json_compatible_yaml
run_case resumes_after_control_template_copy_failure run_resumes_after_control_template_copy_failure
run_case commit_staging_refuses_nonempty_destination run_commit_staging_refuses_nonempty_destination
run_case validator_accepts_generated_control_state validator_accepts_generated_control_state
run_case validator_rejects_missing_project_config validator_rejects_missing_project_config
run_case validator_rejects_unsupported_version validator_rejects_unsupported_version
run_case validator_rejects_public_visibility validator_rejects_public_visibility
run_case validator_rejects_unknown_project_state validator_rejects_unknown_project_state
run_case validator_rejects_wrong_branch_prefix validator_rejects_wrong_branch_prefix
run_case validator_rejects_wrong_replan_threshold validator_rejects_wrong_replan_threshold
run_case validator_rejects_wrong_human_review_threshold validator_rejects_wrong_human_review_threshold
run_case validator_rejects_task_round_below_one validator_rejects_task_round_below_one
run_case validator_rejects_codex_pass_without_tested_sha validator_rejects_codex_pass_without_tested_sha
run_case validator_rejects_awaiting_chatgpt_with_codex_owner validator_rejects_awaiting_chatgpt_with_codex_owner
run_case validator_rejects_codex_pass_with_not_run_evidence validator_rejects_codex_pass_with_not_run_evidence
run_case validator_rejects_duplicate_top_level_state validator_rejects_duplicate_top_level_state
run_case validator_rejects_illegal_state_transition validator_rejects_illegal_state_transition
run_case validator_rejects_control_character_project_value validator_rejects_control_character_project_value
run_case validator_requires_replan_after_third_failure validator_requires_replan_after_third_failure
run_case validator_requires_blocked_after_sixth_failure validator_requires_blocked_after_sixth_failure
run_case evidence_verifier_accepts_matching_head_ci_and_artifacts evidence_verifier_accepts_matching_head_ci_and_artifacts
run_case evidence_candidate_accepts_validating_draft evidence_candidate_accepts_validating_draft
run_case evidence_candidate_rejects_one_byte_artifacts evidence_candidate_rejects_one_byte_artifacts
run_case evidence_candidate_rejects_missing_patch_end_marker evidence_candidate_rejects_missing_patch_end_marker
run_case evidence_candidate_rejects_multiple_patch_blocks evidence_candidate_rejects_multiple_patch_blocks
run_case evidence_candidate_rejects_response_metadata_mismatch evidence_candidate_rejects_response_metadata_mismatch
run_case evidence_candidate_rejects_patch_response_mismatch evidence_candidate_rejects_patch_response_mismatch
run_case evidence_candidate_rejects_allowlist_escape evidence_candidate_rejects_allowlist_escape
run_case evidence_candidate_rejects_patch_tree_mismatch evidence_candidate_rejects_patch_tree_mismatch
run_case evidence_candidate_rejects_patch_path_traversal evidence_candidate_rejects_patch_path_traversal
run_case evidence_candidate_rejects_obvious_test_disable evidence_candidate_rejects_obvious_test_disable
run_case evidence_candidate_rejects_test_file_deletion evidence_candidate_rejects_test_file_deletion
run_case evidence_candidate_rejects_nonexistent_base_sha evidence_candidate_rejects_nonexistent_base_sha
run_case evidence_candidate_rejects_validation_without_command evidence_candidate_rejects_validation_without_command
run_case evidence_candidate_rejects_unconfigured_noop_check evidence_candidate_rejects_unconfigured_noop_check
run_case evidence_candidate_ignores_unrequired_skipped_check evidence_candidate_ignores_unrequired_skipped_check
run_case evidence_candidate_rejects_wrong_pr_number evidence_candidate_rejects_wrong_pr_number
run_case evidence_candidate_rejects_wrong_pr_branch evidence_candidate_rejects_wrong_pr_branch
run_case evidence_candidate_rejects_wrong_pr_repository evidence_candidate_rejects_wrong_pr_repository
run_case evidence_candidate_rejects_wrong_pr_base evidence_candidate_rejects_wrong_pr_base
run_case evidence_candidate_rejects_wrong_pr_base_repository evidence_candidate_rejects_wrong_pr_base_repository
run_case validator_rejects_round_history_mismatch validator_rejects_round_history_mismatch
run_case validator_rejects_one_byte_codex_pass_artifacts validator_rejects_one_byte_codex_pass_artifacts
run_case evidence_ready_accepts_verified_ready_pr evidence_ready_accepts_verified_ready_pr
run_case evidence_two_phase_sequence_reaches_codex_pass evidence_two_phase_sequence_reaches_codex_pass
run_case validator_allows_verified_evidence_to_fail validator_allows_verified_evidence_to_fail
run_case validator_rejects_direct_validating_to_codex_pass validator_rejects_direct_validating_to_codex_pass
run_case evidence_verifier_rejects_stale_pr_head evidence_verifier_rejects_stale_pr_head
run_case evidence_verifier_requires_github_actions_run evidence_verifier_requires_github_actions_run
run_case validator_rejects_codex_pass_without_preserved_response validator_rejects_codex_pass_without_preserved_response
run_case validator_cannot_bypass_pass_gates_via_ready_state validator_cannot_bypass_pass_gates_via_ready_state

printf '%s passed, %s failed\n' "$AI_DELIVERY_TEST_PASSED" "$AI_DELIVERY_TEST_FAILED"
[ "$AI_DELIVERY_TEST_MATCHED" -gt 0 ] || {
  printf 'test-bootstrap: no tests matched filter: %s\n' "$TEST_FILTER" >&2
  exit 2
}
[ "$AI_DELIVERY_TEST_FAILED" -eq 0 ]
