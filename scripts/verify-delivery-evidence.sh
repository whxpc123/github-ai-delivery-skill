#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
STRUCTURAL_VALIDATOR="$SCRIPT_DIR/validate-control-state.sh"
GITHUB_HOSTNAME=github.com

usage() {
  printf '%s\n' \
    'Usage: verify-delivery-evidence.sh --control PATH --code PATH --task TASK-NNNN --pr NUMBER' >&2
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

while [ "$#" -gt 0 ]; do
  case "$1" in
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
[ "$task_state" = "CODEX_PASS" ] || die "task state must be CODEX_PASS"
tested_sha=$(strict_value "$task_file" tested_sha)
expected_branch=$(strict_value "$task_file" branch)
name_with_owner=$(strict_value "$project_file" code_repository)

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
pr_state=$(printf '%s' "$pr_json" | json_value state)
pr_draft=$(printf '%s' "$pr_json" | json_value draft)
[ "$pr_head" = "$tested_sha" ] || die "PR head SHA does not match tested_sha"
[ "$pr_state" = "open" ] || die "PR must be open"
[ "$pr_draft" = "false" ] || die "PR must be ready for review"

checks_json=$(GH_HOST=$GITHUB_HOSTNAME gh api \
  --hostname "$GITHUB_HOSTNAME" \
  "repos/$name_with_owner/commits/$tested_sha/check-runs") || \
  die "cannot verify GitHub Actions check runs"
printf '%s' "$checks_json" | python3 -c '
import json
import sys
expected_sha = sys.argv[1]
data = json.load(sys.stdin)
runs = data.get("check_runs", [])
total_count = data.get("total_count", len(runs))
if total_count < 1 or not runs:
    raise SystemExit("no GitHub check runs exist for tested_sha")
if total_count != len(runs):
    raise SystemExit("GitHub check-run response was paginated; refusing partial evidence")
has_github_actions = False
for run in runs:
    if run.get("head_sha") != expected_sha:
        raise SystemExit("a GitHub check run belongs to a different SHA")
    if run.get("status") != "completed" or run.get("conclusion") != "success":
        raise SystemExit("a GitHub check run did not complete successfully")
    if (run.get("app") or {}).get("slug") == "github-actions":
        has_github_actions = True
if not has_github_actions:
    raise SystemExit("no successful GitHub Actions run exists for tested_sha")
' "$tested_sha" || die "GitHub Actions evidence is not successful for tested_sha"

printf 'control state: delivery evidence verified for %s\n' "$tested_sha"
