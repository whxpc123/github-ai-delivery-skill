#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
GITHUB_HOSTNAME=github.com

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
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$workspace" ] || die "--workspace is required"
[ -n "$owner" ] || die "--owner is required"
[ -n "$project" ] || die "--project is required"
command -v git >/dev/null 2>&1 || die "git is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

"$STATE_TOOL" validate-inputs \
  --workspace "$workspace" \
  --owner "$owner" \
  --project "$project" || exit 1
workspace=$("$STATE_TOOL" canonicalize --workspace "$workspace") || exit 1
transaction_file=$workspace.github-ai-delivery-transaction.json

if [ -L "$workspace" ]; then
  die "workspace must not be a symbolic link"
fi

if [ -e "$workspace" ] && [ ! -d "$workspace" ]; then
  die "workspace exists and is not a directory"
fi

if [ -d "$workspace" ] && \
   [ -n "$(find "$workspace" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] && \
   [ ! -f "$transaction_file" ]; then
  die "workspace is non-empty and has no trusted transaction; refusing to adopt it"
fi

if [ -f "$transaction_file" ]; then
  "$STATE_TOOL" verify-transaction \
    --file "$transaction_file" \
    --workspace "$workspace" \
    --owner "$owner" \
    --project "$project" || exit 1
elif [ -e "$transaction_file" ]; then
  die "transaction path exists and is not a regular file"
fi

if [ "$local_only" -eq 0 ]; then
  command -v gh >/dev/null 2>&1 || die "GitHub CLI (gh) is required"
  GH_HOST=$GITHUB_HOSTNAME gh auth status \
    --active \
    --hostname "$GITHUB_HOSTNAME" >/dev/null 2>&1 || \
    die "GitHub CLI is not authenticated for github.com"
fi

printf 'Preflight: PASS\n'
printf 'Workspace: %s\n' "$workspace"
printf 'Transaction: %s\n' "$transaction_file"
printf 'Code repository: %s/%s\n' "$owner" "$project"
printf 'Control repository: %s/%s-ai-control\n' "$owner" "$project"
printf 'GitHub host: %s\n' "$GITHUB_HOSTNAME"
printf 'Visibility: private\n'
if [ "$local_only" -eq 1 ]; then
  printf 'Network: disabled\n'
else
  printf 'Network: github.com authenticated\n'
fi
