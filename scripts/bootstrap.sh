#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
SKILL_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)
PREFLIGHT="$SCRIPT_DIR/preflight.sh"

usage() {
  printf '%s\n' \
    'Usage: bootstrap.sh --workspace ABSOLUTE_PATH --owner OWNER --project PROJECT --visibility private [--local-only] [--execute]' >&2
}

die() {
  printf 'bootstrap: %s\n' "$*" >&2
  exit 1
}

yaml_value() {
  key=$1
  file=$2
  awk -F ':' -v wanted="$key" '
    $1 == wanted {
      sub(/^[^:]*:[[:space:]]*/, "", $0)
      gsub(/^"|"$/, "", $0)
      print $0
      exit
    }
  ' "$file"
}

sed_replacement() {
  printf '%s' "$1" | sed 's/[&|\\]/\\&/g'
}

configure_git_identity() {
  repository=$1
  git -C "$repository" config user.name >/dev/null 2>&1 || \
    git -C "$repository" config user.name "Codex AI Delivery"
  git -C "$repository" config user.email >/dev/null 2>&1 || \
    git -C "$repository" config user.email "codex-ai-delivery@local.invalid"
}

initialize_repository() {
  repository=$1
  message=$2

  if [ ! -d "$repository/.git" ]; then
    if ! git -C "$repository" init -b main >/dev/null 2>&1; then
      git -C "$repository" init >/dev/null
      git -C "$repository" checkout -b main >/dev/null
    fi
  fi

  configure_git_identity "$repository"
  current_branch=$(git -C "$repository" branch --show-current)
  [ "$current_branch" = "main" ] || die "$repository must use the main branch during bootstrap"

  if ! git -C "$repository" rev-parse --verify HEAD >/dev/null 2>&1; then
    git -C "$repository" add .
    git -C "$repository" commit -m "$message" >/dev/null
  fi
}

render_project_config() {
  template=$1
  destination=$2
  escaped_project=$(sed_replacement "$project")
  escaped_owner=$(sed_replacement "$owner")
  escaped_workspace=$(sed_replacement "$workspace")
  escaped_code=$(sed_replacement "$owner/$project")
  escaped_control=$(sed_replacement "$owner/$project-ai-control")

  sed \
    -e "s|@@PROJECT@@|$escaped_project|g" \
    -e "s|@@OWNER@@|$escaped_owner|g" \
    -e "s|@@WORKSPACE@@|$escaped_workspace|g" \
    -e "s|@@CODE_REPOSITORY@@|$escaped_code|g" \
    -e "s|@@CONTROL_REPOSITORY@@|$escaped_control|g" \
    "$template" >"$destination"
}

verify_recognized_workspace() {
  config=$workspace/control/project.yml
  [ -f "$config" ] || die "workspace is non-empty and unrecognized; refusing to overwrite it"
  [ "$(yaml_value project_key "$config")" = "$project" ] || die "recognized workspace project does not match --project"
  [ "$(yaml_value github_owner "$config")" = "$owner" ] || die "recognized workspace owner does not match --owner"
  [ "$(yaml_value workspace "$config")" = "$workspace" ] || die "recognized workspace path does not match --workspace"
  [ "$(yaml_value code_repository "$config")" = "$owner/$project" ] || die "recognized code repository does not match"
  [ "$(yaml_value control_repository "$config")" = "$owner/$project-ai-control" ] || die "recognized control repository does not match"
  [ -d "$workspace/code" ] || die "recognized workspace is missing code directory"
  [ -d "$workspace/control" ] || die "recognized workspace is missing control directory"
}

create_local_workspace() {
  mkdir -p "$workspace/code" "$workspace/control"
  cp -R "$SKILL_DIR/assets/code-repository/." "$workspace/code/"
  cp -R "$SKILL_DIR/assets/control-repository/." "$workspace/control/"
  render_project_config \
    "$workspace/control/project.yml.template" \
    "$workspace/control/project.yml"
  rm "$workspace/control/project.yml.template"
  initialize_repository "$workspace/code" "chore: initialize project delivery workflow"
  initialize_repository "$workspace/control" "chore: initialize AI control repository"
}

remote_matches() {
  actual=$1
  full_name=$2
  case "$actual" in
    "git@github.com:$full_name.git"|"git@github.com:$full_name"|\
    "https://github.com/$full_name.git"|"https://github.com/$full_name") return 0 ;;
    *) return 1 ;;
  esac
}

verify_private_repository() {
  full_name=$1
  visibility_value=$(gh repo view "$full_name" --json visibility --jq .visibility 2>/dev/null) || \
    die "could not verify visibility for $full_name"
  case "$visibility_value" in
    PRIVATE|private) ;;
    *) die "$full_name is not private" ;;
  esac
}

publish_repository() {
  full_name=$1
  repository=$2
  origin_url=$(git -C "$repository" remote get-url origin 2>/dev/null || true)

  if gh repo view "$full_name" >/dev/null 2>&1; then
    [ -n "$origin_url" ] || die "$full_name already exists without a matching origin; refusing to adopt it"
    remote_matches "$origin_url" "$full_name" || \
      die "$full_name exists but the local origin does not match"
    verify_private_repository "$full_name"
    git -C "$repository" push -u origin main
    return
  fi

  if [ -n "$origin_url" ]; then
    die "$full_name is absent but origin already exists; inspect the interrupted operation before resuming"
  fi

  gh repo create "$full_name" \
    --private \
    --source "$repository" \
    --remote origin \
    --push
  verify_private_repository "$full_name"
}

update_project_state() {
  next_state=$1
  config=$workspace/control/project.yml
  temporary=$workspace/control/project.yml.github-ai-delivery.tmp
  awk -v next_state="$next_state" '
    BEGIN { replaced = 0 }
    /^state:[[:space:]]/ && replaced == 0 {
      print "state: \"" next_state "\""
      replaced = 1
      next
    }
    { print }
    END { if (replaced == 0) exit 1 }
  ' "$config" >"$temporary" || {
    rm -f "$temporary"
    die "project.yml has no top-level state"
  }
  mv "$temporary" "$config"
}

workspace=""
owner=""
project=""
visibility=""
local_only=0
execute=0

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
    --local-only)
      local_only=1
      shift
      ;;
    --execute)
      execute=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ "$visibility" = "private" ] || die "visibility must be private"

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

if [ ! -e "$workspace" ] || \
   [ -z "$(find "$workspace" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
  create_local_workspace
  printf 'Created local workspace: %s\n' "$workspace"
else
  verify_recognized_workspace
  initialize_repository "$workspace/code" "chore: initialize project delivery workflow"
  initialize_repository "$workspace/control" "chore: initialize AI control repository"
  printf 'Resuming recognized workspace: %s\n' "$workspace"
fi

if [ "$local_only" -eq 1 ]; then
  printf 'Mode: local-only\n'
  printf 'State: LOCAL_CREATED\n'
  exit 0
fi

publish_repository "$owner/$project" "$workspace/code"
publish_repository "$owner/$project-ai-control" "$workspace/control"
update_project_state "GITHUB_CREATED"
git -C "$workspace/control" add project.yml
if ! git -C "$workspace/control" diff --cached --quiet; then
  git -C "$workspace/control" commit -m "control: record GitHub repository creation" >/dev/null
fi
git -C "$workspace/control" push origin main

printf 'Mode: published\n'
printf 'State: GITHUB_CREATED\n'
printf 'Code URL: https://github.com/%s/%s\n' "$owner" "$project"
printf 'Control URL: https://github.com/%s/%s-ai-control\n' "$owner" "$project"
