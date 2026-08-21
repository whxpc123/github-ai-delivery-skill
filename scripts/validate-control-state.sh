#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
STATE_TOOL="$SCRIPT_DIR/state_tool.py"
WORKER_ROUND_VALIDATOR="$SCRIPT_DIR/validate-worker-round.py"

if [ "$#" -ne 1 ]; then
  printf 'control state: invalid: usage: validate-control-state.sh CONTROL_REPOSITORY\n' >&2
  exit 1
fi

if ! validation_output=$("$STATE_TOOL" lint-control --control "$1" 2>&1); then
  printf 'control state: invalid: %s\n' "$validation_output" >&2
  exit 1
fi

for task_state_file in "$1"/tasks/TASK-*/state.yml; do
  [ -f "$task_state_file" ] || continue
  task_state=$("$STATE_TOOL" read-value --file "$task_state_file" --path state)
  case "$task_state" in
    EVIDENCE_VERIFIED|CODEX_PASS|READY_TO_MERGE|MERGED)
      task_id=$(basename "$(dirname "$task_state_file")")
      if ! worker_output=$("$WORKER_ROUND_VALIDATOR" \
        --control "$1" \
        --task "$task_id" \
        --structural-only 2>&1); then
        printf 'control state: invalid: %s\n' "$worker_output" >&2
        exit 1
      fi
      ;;
  esac
done

printf 'control state: structurally valid; external evidence not verified\n'
