#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
BOOTSTRAP="$SCRIPT_DIR/bootstrap.sh"
VALIDATOR="$SCRIPT_DIR/validate-control-state.sh"
TEST_FILTER=${1:-all}
AI_DELIVERY_TEST_PASSED=0
AI_DELIVERY_TEST_FAILED=0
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
  mkdir -p "$fake_bin" "$fake_root/repos"

  REAL_GIT=$(command -v git)
  export REAL_GIT
  export FAKE_GH_ROOT="$fake_root"

  python3 - "$fake_bin/gh" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
path.write_text(r'''#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$FAKE_GH_ROOT/gh.log"

repo_key() {
  printf '%s' "$1" | tr '/' '_'
}

if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
  exit 0
fi

if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ]; then
  full_name=${3:-}
  key=$(repo_key "$full_name")
  if [ ! -f "$FAKE_GH_ROOT/repos/$key" ]; then
    exit 1
  fi
  case " $* " in
    *" --json visibility "*) printf 'PRIVATE\n' ;;
  esac
  exit 0
fi

if [ "${1:-}" = "repo" ] && [ "${2:-}" = "create" ]; then
  full_name=${3:-}
  key=$(repo_key "$full_name")
  source_path=""
  previous=""
  for argument in "$@"; do
    if [ "$previous" = "--source" ]; then
      source_path=$argument
    fi
    previous=$argument
  done
  [ -n "$source_path" ] || exit 2
  touch "$FAKE_GH_ROOT/repos/$key"
  "$REAL_GIT" -C "$source_path" remote add origin "git@github.com:$full_name.git"
  exit 0
fi

exit 2
''')
path.chmod(0o755)
PY

  python3 - "$fake_bin/git" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
path.write_text(r'''#!/usr/bin/env bash
set -eu
for argument in "$@"; do
  if [ "$argument" = "push" ]; then
    printf '%s\n' "$*" >>"$FAKE_GH_ROOT/git-push.log"
    exit 0
  fi
done
exec "$REAL_GIT" "$@"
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
  grep -F 'state: "LOCAL_CREATED"' "$workspace/control/project.yml" >/dev/null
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
  assert_contains "$output" "unrecognized"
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
  touch "$FAKE_GH_ROOT/repos/example-owner_demo"
  "$REAL_GIT" -C "$workspace/code" remote add origin git@github.com:example-owner/demo.git

  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute >/dev/null

  grep -F 'repo create example-owner/demo-ai-control --private' "$FAKE_GH_ROOT/gh.log" >/dev/null || \
    fail "missing control repository was not created privately"
  if grep -F 'repo create example-owner/demo --private' "$FAKE_GH_ROOT/gh.log" >/dev/null; then
    fail "existing code repository was created again"
  fi
  grep -F 'state: "GITHUB_CREATED"' "$workspace/control/project.yml" >/dev/null
  if grep -E -- '--public|--visibility[[:space:]]+public|--force' "$FAKE_GH_ROOT/gh.log" "$FAKE_GH_ROOT/git-push.log" 2>/dev/null; then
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
  touch "$FAKE_GH_ROOT/repos/example-owner_demo"
  output=$(run_expect_failure bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --execute)
  assert_contains "$output" "matching origin"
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

create_valid_control_fixture() {
  workspace="$AI_DELIVERY_CASE_ROOT/demo-workspace"
  bash "$BOOTSTRAP" \
    --workspace "$workspace" \
    --owner example-owner \
    --project demo \
    --visibility private \
    --local-only \
    --execute >/dev/null
  CONTROL_FIXTURE="$workspace/control"
  export CONTROL_FIXTURE
}

create_task_state_fixture() {
  task_dir="$CONTROL_FIXTURE/tasks/TASK-0001"
  mkdir -p "$task_dir"
  cp "$CONTROL_FIXTURE/tasks/task-template/state.yml" "$task_dir/state.yml"
  printf '%s\n' "$task_dir/state.yml"
}

validator_accepts_generated_control_state() {
  create_valid_control_fixture
  output=$(bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "control state: valid"
}

validator_rejects_missing_project_config() {
  create_valid_control_fixture
  rm "$CONTROL_FIXTURE/project.yml"
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "missing project.yml"
}

validator_rejects_unsupported_version() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" 'version: 1' 'version: 2'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "version must be 1"
}

validator_rejects_public_visibility() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    'repository_visibility: "private"' \
    'repository_visibility: "public"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "repository_visibility must be private"
}

validator_rejects_unknown_project_state() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    'state: "LOCAL_CREATED"' \
    'state: "UNKNOWN"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "unsupported project state"
}

validator_rejects_wrong_branch_prefix() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    'branch_prefix: "ai/"' \
    'branch_prefix: "feature/"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "branch_prefix must be ai/"
}

validator_rejects_wrong_replan_threshold() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    'replan_after_consecutive_failures: 3' \
    'replan_after_consecutive_failures: 4'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "replan_after_consecutive_failures must be 3"
}

validator_rejects_wrong_human_review_threshold() {
  create_valid_control_fixture
  replace_in_file "$CONTROL_FIXTURE/project.yml" \
    'human_review_after_consecutive_failures: 6' \
    'human_review_after_consecutive_failures: 7'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "human_review_after_consecutive_failures must be 6"
}

validator_rejects_task_round_below_one() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  replace_in_file "$state_file" 'round: 1' 'round: 0'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "round must be an integer >= 1"
}

validator_rejects_codex_pass_without_tested_sha() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  replace_in_file "$state_file" 'state: "PLANNED"' 'state: "CODEX_PASS"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "CODEX_PASS requires a 40-character tested_sha"
}

validator_rejects_awaiting_chatgpt_with_codex_owner() {
  create_valid_control_fixture
  state_file=$(create_task_state_fixture)
  replace_in_file "$state_file" 'state: "PLANNED"' 'state: "AWAITING_CHATGPT"'
  output=$(run_expect_failure bash "$VALIDATOR" "$CONTROL_FIXTURE")
  assert_contains "$output" "AWAITING_CHATGPT requires owner CHATGPT"
}

should_run() {
  test_name=$1
  case "$TEST_FILTER" in
    all) return 0 ;;
    bootstrap) case "$test_name" in validator_*) return 1 ;; *) return 0 ;; esac ;;
    validator) case "$test_name" in validator_*) return 0 ;; *) return 1 ;; esac ;;
    *) case "$test_name" in *"$TEST_FILTER"*) return 0 ;; *) return 1 ;; esac ;;
  esac
}

run_case() {
  test_name=$1
  test_function=$2
  if ! should_run "$test_name"; then
    return 0
  fi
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
run_case rejects_relative_workspace run_rejects_relative_workspace
run_case rejects_invalid_project_slug run_rejects_invalid_project_slug
run_case rejects_public_visibility run_rejects_public_visibility
run_case rejects_unrecognized_nonempty_workspace run_rejects_unrecognized_nonempty_workspace
run_case resume_accepts_matching_control_state run_resume_accepts_matching_control_state
run_case publish_creates_only_missing_remote_with_fake_gh run_publish_creates_only_missing_remote_with_fake_gh
run_case rejects_existing_repo_without_matching_origin run_rejects_existing_repo_without_matching_origin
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

printf '%s passed, %s failed\n' "$AI_DELIVERY_TEST_PASSED" "$AI_DELIVERY_TEST_FAILED"
[ "$AI_DELIVERY_TEST_FAILED" -eq 0 ]
