#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
STATE_TOOL="$SCRIPT_DIR/state_tool.py"

if [ "$#" -ne 1 ]; then
  printf 'control state: invalid: usage: validate-control-state.sh CONTROL_REPOSITORY\n' >&2
  exit 1
fi

if ! validation_output=$("$STATE_TOOL" lint-control --control "$1" 2>&1); then
  printf 'control state: invalid: %s\n' "$validation_output" >&2
  exit 1
fi

printf 'control state: structurally valid; external evidence not verified\n'
