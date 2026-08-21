#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
STRUCTURAL_VALIDATOR="$SCRIPT_DIR/validate-control-state.sh"
WORKER_ROUND_VALIDATOR="$SCRIPT_DIR/validate-worker-round.py"
GITHUB_HOSTNAME=github.com

usage() {
  printf '%s\n' \
    'Usage: verify-delivery-evidence.sh --phase candidate|ready --control PATH --code PATH --task TASK-NNNN --pr NUMBER' >&2
}

die() {
  printf 'delivery evidence: invalid: %s\n' "$*" >&2
  exit 1
}

strict_value() {
  "$STATE_TOOL" read-value --file "$1" --path "$2"
}

json_value() {
  field_path=$1
  python3 -c '
import json
import sys
value = json.load(sys.stdin)
for component in sys.argv[1].split("."):
    value = value[component]
if isinstance(value, bool):
    print(str(value).lower())
else:
    print(value)
' "$field_path"
}

control_repository=""
code_repository_path=""
task_id=""
pr_number=""
phase=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --phase)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      phase=$2
      shift 2
      ;;
    --control)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      control_repository=$2
      shift 2
      ;;
    --code)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      code_repository_path=$2
      shift 2
      ;;
    --task)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      task_id=$2
      shift 2
      ;;
    --pr)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      pr_number=$2
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$phase" = "candidate" ] || [ "$phase" = "ready" ] || \
  die "phase must be candidate or ready"
[ -d "$control_repository" ] || die "control repository directory does not exist"
[ -d "$code_repository_path/.git" ] || die "code repository is not a Git repository"
case "$task_id" in TASK-[0-9][0-9][0-9][0-9]) ;; *) die "task must match TASK-NNNN" ;; esac
case "$pr_number" in ''|*[!0-9]*) die "PR number must be a positive integer" ;; esac
[ "$pr_number" -ge 1 ] || die "PR number must be a positive integer"
command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is required"

"$STRUCTURAL_VALIDATOR" "$control_repository" >/dev/null || \
  die "control repository is not structurally valid"

project_file=$control_repository/project.yml
task_file=$control_repository/tasks/$task_id/state.yml
[ -f "$task_file" ] || die "task state file does not exist"
task_state=$(strict_value "$task_file" state)
if [ "$phase" = "candidate" ]; then
  [ "$task_state" = "CODEX_VALIDATING" ] || \
    die "candidate phase requires task state CODEX_VALIDATING"
else
  [ "$task_state" = "EVIDENCE_VERIFIED" ] || \
    die "ready phase requires task state EVIDENCE_VERIFIED"
fi
tested_sha=$(strict_value "$task_file" tested_sha)
expected_branch=$(strict_value "$task_file" branch)
name_with_owner=$(strict_value "$project_file" code_repository)
recorded_pr=$(strict_value "$task_file" github_pr)
[ "$pr_number" = "$recorded_pr" ] || die "PR number does not match task state"

if ! worker_output=$("$WORKER_ROUND_VALIDATOR" \
  --control "$control_repository" \
  --code "$code_repository_path" \
  --task "$task_id" 2>&1); then
  die "worker round evidence is invalid: $worker_output"
fi

actual_head=$(git -C "$code_repository_path" rev-parse HEAD)
[ "$actual_head" = "$tested_sha" ] || die "local HEAD does not match tested_sha"
[ "$(git -C "$code_repository_path" branch --show-current)" = "$expected_branch" ] || \
  die "local branch does not match task state"
[ -z "$(git -C "$code_repository_path" status --porcelain)" ] || \
  die "code repository worktree is not clean"

GH_HOST=$GITHUB_HOSTNAME gh auth status \
  --active \
  --hostname "$GITHUB_HOSTNAME" >/dev/null 2>&1 || \
  die "GitHub CLI is not authenticated for github.com"

pr_json=$(GH_HOST=$GITHUB_HOSTNAME gh api \
  --hostname "$GITHUB_HOSTNAME" \
  "repos/$name_with_owner/pulls/$pr_number") || \
  die "cannot verify GitHub PR"
pr_head=$(printf '%s' "$pr_json" | json_value head.sha)
pr_api_number=$(printf '%s' "$pr_json" | json_value number)
pr_head_branch=$(printf '%s' "$pr_json" | json_value head.ref)
pr_head_repository=$(printf '%s' "$pr_json" | json_value head.repo.full_name)
pr_base_branch=$(printf '%s' "$pr_json" | json_value base.ref)
pr_base_repository=$(printf '%s' "$pr_json" | json_value base.repo.full_name)
pr_state=$(printf '%s' "$pr_json" | json_value state)
pr_draft=$(printf '%s' "$pr_json" | json_value draft)
[ "$pr_api_number" = "$recorded_pr" ] || die "GitHub API PR number does not match task state"
[ "$pr_head" = "$tested_sha" ] || die "PR head SHA does not match tested_sha"
[ "$pr_head_branch" = "$(strict_value "$task_file" branch)" ] || \
  die "PR head branch does not match task state"
[ "$pr_head_repository" = "$(strict_value "$task_file" head_repository)" ] || \
  die "PR head repository does not match task state"
[ "$pr_base_branch" = "$(strict_value "$task_file" base_branch)" ] || \
  die "PR base branch does not match task state"
[ "$pr_base_repository" = "$name_with_owner" ] || \
  die "PR base repository does not match project code repository"
[ "$pr_state" = "open" ] || die "PR must be open"
if [ "$phase" = "candidate" ]; then
  [ "$pr_draft" = "true" ] || die "candidate phase requires a Draft PR"
else
  [ "$pr_draft" = "false" ] || die "ready phase requires a PR ready for review"
fi

checks_json=$(GH_HOST=$GITHUB_HOSTNAME gh api \
  --hostname "$GITHUB_HOSTNAME" \
  "repos/$name_with_owner/commits/$tested_sha/check-runs") || \
  die "cannot verify GitHub Actions check runs"
required_checks=$(strict_value "$project_file" required_github_checks)
printf '%s' "$checks_json" | python3 -c '
import json
import sys
expected_sha = sys.argv[1]
required_names = json.loads(sys.argv[2])
if not isinstance(required_names, list) or not required_names or not all(isinstance(name, str) and name for name in required_names):
    raise SystemExit("project.yml required_github_checks must be a non-empty string list")
data = json.load(sys.stdin)
runs = data.get("check_runs", [])
total_count = data.get("total_count", len(runs))
if total_count < 1 or not runs:
    raise SystemExit("no GitHub check runs exist for tested_sha")
if total_count != len(runs):
    raise SystemExit("GitHub check-run response was paginated; refusing partial evidence")
successful_actions = set()
for run in runs:
    if run.get("head_sha") != expected_sha:
        raise SystemExit("a GitHub check run belongs to a different SHA")
    if ((run.get("app") or {}).get("slug") == "github-actions"
            and run.get("status") == "completed"
            and run.get("conclusion") == "success"):
        successful_actions.add(run.get("name"))
for required_name in required_names:
    if required_name not in successful_actions:
        raise SystemExit("required GitHub check is missing: %s" % required_name)
' "$tested_sha" "$required_checks" || die "GitHub Actions evidence is not successful for tested_sha"

printf 'control state: %s evidence verified for %s\n' "$phase" "$tested_sha"
