#!/usr/bin/env bash
set -eu

die() {
  printf 'control state: invalid: %s\n' "$*" >&2
  exit 1
}

yaml_value() {
  key=$1
  file=$2
  awk -v wanted="$key" '
    $0 ~ "^[[:space:]]*" wanted ":[[:space:]]*" {
      value = $0
      sub("^[[:space:]]*" wanted ":[[:space:]]*", "", value)
      sub(/[[:space:]]+$/, "", value)
      if (value ~ /^\".*\"$/) {
        value = substr(value, 2, length(value) - 2)
      }
      print value
      exit
    }
  ' "$file"
}

is_known_state() {
  case "$1" in
    PLANNED|LOCAL_CREATED|GITHUB_CREATED|BOOTSTRAPPED|CONTRACT_FROZEN|\
    AWAITING_CHATGPT|CHATGPT_RESULT_RECEIVED|CODEX_APPLYING|CODEX_VALIDATING|\
    CODEX_FAIL|CODEX_PASS|READY_TO_MERGE|MERGED|BLOCKED) return 0 ;;
    *) return 1 ;;
  esac
}

is_full_sha() {
  printf '%s\n' "$1" | grep -Eq '^[0-9a-fA-F]{40}$'
}

[ "$#" -eq 1 ] || die "usage: validate-control-state.sh CONTROL_REPOSITORY"
control_repository=$1
[ -d "$control_repository" ] || die "control repository directory does not exist"

project_config=$control_repository/project.yml
[ -f "$project_config" ] || die "missing project.yml"

[ "$(yaml_value version "$project_config")" = "1" ] || die "version must be 1"
[ "$(yaml_value repository_visibility "$project_config")" = "private" ] || \
  die "repository_visibility must be private"
[ "$(yaml_value branch_prefix "$project_config")" = "ai/" ] || \
  die "branch_prefix must be ai/"
[ "$(yaml_value replan_after_consecutive_failures "$project_config")" = "3" ] || \
  die "replan_after_consecutive_failures must be 3"
[ "$(yaml_value human_review_after_consecutive_failures "$project_config")" = "6" ] || \
  die "human_review_after_consecutive_failures must be 6"

project_state=$(yaml_value state "$project_config")
is_known_state "$project_state" || die "unsupported project state: $project_state"

workspace_value=$(yaml_value workspace "$project_config")
case "$workspace_value" in
  /*) ;;
  *) die "workspace must be an absolute path" ;;
esac

[ -n "$(yaml_value project_key "$project_config")" ] || die "project_key is required"
[ -n "$(yaml_value github_owner "$project_config")" ] || die "github_owner is required"
[ -n "$(yaml_value code_repository "$project_config")" ] || die "code_repository is required"
[ -n "$(yaml_value control_repository "$project_config")" ] || die "control_repository is required"

for task_state_file in "$control_repository"/tasks/TASK-*/state.yml; do
  [ -f "$task_state_file" ] || continue

  task_state=$(yaml_value state "$task_state_file")
  is_known_state "$task_state" || die "$task_state_file has unsupported state: $task_state"

  task_round=$(yaml_value round "$task_state_file")
  case "$task_round" in
    ''|0|*[!0-9]*) die "$task_state_file round must be an integer >= 1" ;;
  esac

  task_owner=$(yaml_value owner "$task_state_file")
  case "$task_state" in
    AWAITING_CHATGPT)
      [ "$task_owner" = "CHATGPT" ] || \
        die "AWAITING_CHATGPT requires owner CHATGPT in $task_state_file"
      ;;
    CODEX_APPLYING|CODEX_VALIDATING|CODEX_FAIL|CODEX_PASS)
      [ "$task_owner" = "CODEX" ] || \
        die "$task_state requires owner CODEX in $task_state_file"
      ;;
  esac

  case "$task_state" in
    CODEX_FAIL|CODEX_PASS)
      tested_sha=$(yaml_value tested_sha "$task_state_file")
      is_full_sha "$tested_sha" || \
        die "$task_state requires a 40-character tested_sha in $task_state_file"
      ;;
  esac
done

printf 'control state: valid\n'
