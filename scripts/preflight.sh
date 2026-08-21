#!/usr/bin/env bash
set -eu

usage() {
  printf '%s\n' \
    'Usage: preflight.sh --workspace ABSOLUTE_PATH --owner OWNER --project PROJECT [--local-only]' >&2
}

die() {
  printf 'preflight: %s\n' "$*" >&2
  exit 1
}

workspace=""
owner=""
project=""
local_only=0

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
    --local-only)
      local_only=1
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

[ -n "$workspace" ] || die "--workspace is required"
[ -n "$owner" ] || die "--owner is required"
[ -n "$project" ] || die "--project is required"

case "$workspace" in
  /*) ;;
  *) die "workspace must be an absolute path" ;;
esac

printf '%s\n' "$owner" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || \
  die "owner contains unsupported characters"
printf '%s\n' "$project" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || \
  die "project contains unsupported characters"

command -v git >/dev/null 2>&1 || die "git is required"

if [ -e "$workspace" ] && [ ! -d "$workspace" ]; then
  die "workspace exists and is not a directory"
fi

if [ -d "$workspace" ] && \
   [ -n "$(find "$workspace" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] && \
   [ ! -f "$workspace/control/project.yml" ]; then
  die "workspace is non-empty and unrecognized; refusing to overwrite it"
fi

if [ "$local_only" -eq 0 ]; then
  command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is required"
  gh auth status >/dev/null 2>&1 || die "GitHub CLI is not authenticated"
fi

printf 'Preflight: PASS\n'
printf 'Workspace: %s\n' "$workspace"
printf 'Code repository: %s/%s\n' "$owner" "$project"
printf 'Control repository: %s/%s-ai-control\n' "$owner" "$project"
printf 'Visibility: private\n'
if [ "$local_only" -eq 1 ]; then
  printf 'Network: disabled\n'
else
  printf 'Network: GitHub authenticated\n'
fi
