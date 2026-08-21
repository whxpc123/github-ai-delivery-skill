#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
SKILL_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)
PREFLIGHT="$SCRIPT_DIR/preflight.sh"
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
GITHUB_HOSTNAME=github.com

usage() {
  printf '%s\n' \
    'Usage: bootstrap.sh --workspace ABSOLUTE_PATH --owner OWNER --project PROJECT --visibility private [--local-only] [--execute] [--confirm-private-github-create]' >&2
}

die() {
  printf 'bootstrap: %s\n' "$*" >&2
  exit 1
}

state_get() {
  "$STATE_TOOL" get --file "$transaction_file" --path "$1"
}

canonical_path() {
  python3 - "$1" <<'PY'
import os
import sys
print(os.path.realpath(sys.argv[1]))
PY
}

configure_git_identity() {
  repository=$1
  git -C "$repository" config user.name >/dev/null 2>&1 || \
    git -C "$repository" config user.name "Codex AI Delivery"
  git -C "$repository" config user.email >/dev/null 2>&1 || \
    git -C "$repository" config user.email "codex-ai-delivery@local.invalid"
}

initialize_new_repository() {
  repository=$1
  kind=$2
  message=$3
  workspace_id=$(state_get workspace_id)

  [ ! -e "$repository/.git" ] || die "new $kind staging repository already has .git"
  if ! git -C "$repository" init -b main >/dev/null 2>&1; then
    git -C "$repository" init >/dev/null
    git -C "$repository" checkout -b main >/dev/null
  fi
  configure_git_identity "$repository"
  git -C "$repository" config github-ai-delivery.workspace-id "$workspace_id"
  git -C "$repository" config github-ai-delivery.workspace-path "$workspace"
  git -C "$repository" config github-ai-delivery.repository-kind "$kind"
  git -C "$repository" config github-ai-delivery.transaction-file "$transaction_file"
  git -C "$repository" add .
  git -C "$repository" commit -m "$message" >/dev/null
}

verify_repository_identity() {
  repository=$1
  kind=$2
  expected_path=$workspace/$kind
  workspace_id=$(state_get workspace_id)

  [ ! -L "$repository" ] || die "$kind repository must not be a symbolic link"
  [ -d "$repository" ] || die "recognized workspace is missing $kind directory"
  [ "$(canonical_path "$repository")" = "$expected_path" ] || \
    die "$kind repository resolves outside the workspace"
  [ ! -L "$repository/.git" ] || \
    die "$kind repository .git must not be a symbolic link"
  [ -d "$repository/.git" ] || \
    die "recognized $kind directory is not an initialized Git repository"
  "$STATE_TOOL" verify-marker \
    --transaction "$transaction_file" \
    --kind "$kind" \
    --marker "$repository/.github-ai-delivery.json" || exit 1
  [ "$(git -C "$repository" config --get github-ai-delivery.workspace-id 2>/dev/null || true)" = "$workspace_id" ] || \
    die "$kind Git repository has no matching workspace_id"
  [ "$(git -C "$repository" config --get github-ai-delivery.workspace-path 2>/dev/null || true)" = "$workspace" ] || \
    die "$kind Git repository has no matching workspace path"
  [ "$(git -C "$repository" config --get github-ai-delivery.repository-kind 2>/dev/null || true)" = "$kind" ] || \
    die "$kind Git repository has no matching repository kind"
  [ "$(git -C "$repository" config --get github-ai-delivery.transaction-file 2>/dev/null || true)" = "$transaction_file" ] || \
    die "$kind Git repository has no matching transaction file"
  [ "$(git -C "$repository" branch --show-current)" = "main" ] || \
    die "$kind repository must remain on main during bootstrap"
  git -C "$repository" rev-parse --verify HEAD >/dev/null 2>&1 || \
    die "$kind repository has no initial commit"
}

verify_local_workspace() {
  [ ! -L "$workspace" ] || die "workspace must not be a symbolic link"
  [ -d "$workspace" ] || die "transaction exists but workspace is missing"
  verify_repository_identity "$workspace/code" code
  verify_repository_identity "$workspace/control" control
  "$STATE_TOOL" verify-project \
    --transaction "$transaction_file" \
    --file "$workspace/control/project.yml" || exit 1
}

create_or_recover_local_workspace() {
  staging_path=$(state_get staging_path)

  "$STATE_TOOL" reset-staging --transaction "$transaction_file"
  mkdir -p "$staging_path/code" "$staging_path/control"
  cp -R "$SKILL_DIR/assets/code-repository/." "$staging_path/code/"
  cp -R "$SKILL_DIR/assets/control-repository/." "$staging_path/control/"
  "$STATE_TOOL" render-project \
    --transaction "$transaction_file" \
    --template "$staging_path/control/project.yml.template" \
    --output "$staging_path/control/project.yml"
  rm "$staging_path/control/project.yml.template"
  "$STATE_TOOL" write-marker \
    --transaction "$transaction_file" \
    --kind code \
    --output "$staging_path/code/.github-ai-delivery.json"
  "$STATE_TOOL" write-marker \
    --transaction "$transaction_file" \
    --kind control \
    --output "$staging_path/control/.github-ai-delivery.json"
  "$STATE_TOOL" set-state --file "$transaction_file" --state FILES_STAGED

  initialize_new_repository \
    "$staging_path/code" code "chore: initialize project delivery workflow"
  initialize_new_repository \
    "$staging_path/control" control "chore: initialize AI control repository"
  "$STATE_TOOL" set-state --file "$transaction_file" --state LOCAL_REPOS_STAGED

  "$STATE_TOOL" commit-staging --transaction "$transaction_file"
  "$STATE_TOOL" set-state --file "$transaction_file" --state LOCAL_REPOS_CREATED
}

json_field() {
  field=$1
  python3 -c 'import json,sys; value=json.load(sys.stdin)[sys.argv[1]]; print("" if value is None else str(value).lower() if isinstance(value, bool) else value)' "$field"
}

github_api() {
  GH_HOST=$GITHUB_HOSTNAME gh api --hostname "$GITHUB_HOSTNAME" "$@"
}

probe_repository() {
  full_name=$1
  repository_probe_status=0
  repository_probe_output=$(github_api "repos/$full_name" 2>&1) || \
    repository_probe_status=$?
  if [ "$repository_probe_status" -eq 0 ]; then
    REPOSITORY_JSON=$repository_probe_output
    export REPOSITORY_JSON
    return 0
  fi
  case "$repository_probe_output" in
    *"(HTTP 404)"*) return 1 ;;
    *)
      printf 'bootstrap: remote state is unknown for %s: %s\n' \
        "$full_name" "$repository_probe_output" >&2
      return 2
      ;;
  esac
}

record_repository_json() {
  kind=$1
  stage=$2
  repository_id=$(printf '%s' "$REPOSITORY_JSON" | json_field id)
  repository_url=$(printf '%s' "$REPOSITORY_JSON" | json_field html_url)
  repository_ssh_url=$(printf '%s' "$REPOSITORY_JSON" | json_field ssh_url)
  repository_clone_url=$(printf '%s' "$REPOSITORY_JSON" | json_field clone_url)
  repository_private=$(printf '%s' "$REPOSITORY_JSON" | json_field private)
  repository_full_name=$(printf '%s' "$REPOSITORY_JSON" | json_field full_name)
  [ "$repository_private" = "true" ] || die "$repository_full_name is not private"
  [ "$repository_full_name" = "$(state_get repositories.$kind.name_with_owner)" ] || \
    die "GitHub returned an unexpected repository name"
  "$STATE_TOOL" set-repository \
    --file "$transaction_file" \
    --kind "$kind" \
    --stage "$stage" \
    --repository-id "$repository_id" \
    --url "$repository_url" \
    --ssh-url "$repository_ssh_url" \
    --clone-url "$repository_clone_url"
}

remote_matches_metadata() {
  actual=$1
  kind=$2
  recorded_ssh=$(state_get repositories.$kind.ssh_url)
  recorded_clone=$(state_get repositories.$kind.clone_url)
  [ "$actual" = "$recorded_ssh" ] || [ "$actual" = "$recorded_clone" ]
}

repository_transaction_description() {
  kind=$1
  printf 'github-ai-delivery transaction:%s kind:%s' "$(state_get workspace_id)" "$kind"
}

publish_repository() {
  kind=$1
  repository=$workspace/$kind
  full_name=$(state_get repositories.$kind.name_with_owner)
  recorded_id=$(state_get repositories.$kind.repository_id)
  expected_description=$(repository_transaction_description "$kind")

  probe_status=0
  probe_repository "$full_name" || probe_status=$?
  case "$probe_status" in
    0)
      api_id=$(printf '%s' "$REPOSITORY_JSON" | json_field id)
      api_description=$(printf '%s' "$REPOSITORY_JSON" | json_field description)
      if [ -n "$recorded_id" ]; then
        [ "$api_id" = "$recorded_id" ] || die "$full_name repository ID does not match the transaction"
      else
        [ "$api_description" = "$expected_description" ] || \
          die "$full_name already exists without matching transaction evidence"
      fi
      record_repository_json "$kind" REMOTE_CREATED
      ;;
    1)
      [ -z "$recorded_id" ] || \
        die "$full_name was recorded by the transaction but is now absent"
      create_status=0
      create_output=$(GH_HOST=$GITHUB_HOSTNAME gh repo create "$full_name" \
        --private \
        --description "$expected_description" 2>&1) || create_status=$?
      created_probe_status=0
      probe_repository "$full_name" || created_probe_status=$?
      if [ "$created_probe_status" -ne 0 ]; then
        [ "$create_status" -eq 0 ] || \
          die "repository creation failed for $full_name: $create_output"
        die "repository creation returned success but $full_name cannot be verified"
      fi
      api_description=$(printf '%s' "$REPOSITORY_JSON" | json_field description)
      [ "$api_description" = "$expected_description" ] || \
        die "$full_name exists but has no matching transaction description"
      record_repository_json "$kind" REMOTE_CREATED
      ;;
    *) die "remote state is unknown for $full_name" ;;
  esac

  origin_url=$(git -C "$repository" remote get-url origin 2>/dev/null || true)
  if [ -z "$origin_url" ]; then
    git -C "$repository" remote add origin "$(state_get repositories.$kind.clone_url)"
  else
    remote_matches_metadata "$origin_url" "$kind" || \
      die "$full_name exists but the local origin does not match canonical GitHub metadata"
  fi
  "$STATE_TOOL" set-repository \
    --file "$transaction_file" \
    --kind "$kind" \
    --stage ORIGIN_ADDED

  git -C "$repository" push -u origin main
  "$STATE_TOOL" set-repository \
    --file "$transaction_file" \
    --kind "$kind" \
    --stage PUSHED
}

workspace=""
owner=""
project=""
visibility=""
local_only=0
execute=0
confirmed_private_create=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --workspace)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      workspace=$2
      shift 2
      ;;
    --owner)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      owner=$2
      shift 2
      ;;
    --project)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      project=$2
      shift 2
      ;;
    --visibility)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      visibility=$2
      shift 2
      ;;
    --local-only) local_only=1; shift ;;
    --execute) execute=1; shift ;;
    --confirm-private-github-create) confirmed_private_create=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ "$visibility" = "private" ] || die "visibility must be private"
workspace=$("$STATE_TOOL" canonicalize --workspace "$workspace") || exit 1

if [ "$local_only" -eq 1 ]; then
  "$PREFLIGHT" \
    --workspace "$workspace" \
    --owner "$owner" \
    --project "$project" \
    --local-only
else
  "$PREFLIGHT" \
    --workspace "$workspace" \
    --owner "$owner" \
    --project "$project"
fi

if [ "$execute" -eq 0 ]; then
  printf 'Mode: preview\n'
  printf 'No filesystem or GitHub changes were made.\n'
  exit 0
fi

if [ "$local_only" -eq 0 ] && [ "$confirmed_private_create" -eq 0 ]; then
  die "publishing requires --confirm-private-github-create after explicit user authorization"
fi

transaction_file=$workspace.github-ai-delivery-transaction.json
resuming=0
if [ -f "$transaction_file" ]; then
  "$STATE_TOOL" verify-transaction \
    --file "$transaction_file" \
    --workspace "$workspace" \
    --owner "$owner" \
    --project "$project" || exit 1
  resuming=1
else
  if [ -d "$workspace" ] && \
     [ -n "$(find "$workspace" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    die "workspace is non-empty and has no trusted transaction; refusing to adopt it"
  fi
  "$STATE_TOOL" init-transaction \
    --file "$transaction_file" \
    --workspace "$workspace" \
    --owner "$owner" \
    --project "$project" >/dev/null
fi

if [ -d "$workspace" ] && \
   [ -n "$(find "$workspace" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
  verify_local_workspace
  "$STATE_TOOL" set-state --file "$transaction_file" --state LOCAL_REPOS_CREATED
else
  create_or_recover_local_workspace
  verify_local_workspace
fi

if [ "$resuming" -eq 1 ]; then
  printf 'Resuming recognized workspace: %s\n' "$workspace"
else
  printf 'Created local workspace: %s\n' "$workspace"
fi

if [ "$local_only" -eq 1 ]; then
  printf 'Mode: local-only\n'
  printf 'State: LOCAL_REPOS_CREATED\n'
  exit 0
fi

publish_repository code
"$STATE_TOOL" set-state --file "$transaction_file" --state CODE_PUSHED
publish_repository control
"$STATE_TOOL" set-state --file "$transaction_file" --state CONTROL_PUSHED
"$STATE_TOOL" update-project-state \
  --file "$workspace/control/project.yml" \
  --state GITHUB_CREATED
git -C "$workspace/control" add project.yml
if ! git -C "$workspace/control" diff --cached --quiet; then
  git -C "$workspace/control" commit -m "control: record GitHub repository creation" >/dev/null
fi
git -C "$workspace/control" push origin main
"$STATE_TOOL" set-state --file "$transaction_file" --state STATE_COMMITTED

printf 'Mode: published\n'
printf 'State: STATE_COMMITTED\n'
printf 'Code URL: %s\n' "$(state_get repositories.code.url)"
printf 'Control URL: %s\n' "$(state_get repositories.control.url)"
