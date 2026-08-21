#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)
BOOTSTRAP_TESTS="$SCRIPT_DIR/test-bootstrap.sh"

fail() {
  printf 'review regression: %s\n' "$*" >&2
  exit 1
}

unknown_filter_output=$(
  bash "$BOOTSTRAP_TESTS" definitely-not-a-test 2>&1
) && fail "an unknown test filter returned success"
case "$unknown_filter_output" in
  *"no tests matched"*) ;;
  *) fail "unknown filter did not explain that no tests matched" ;;
esac

partial_filter_output=$(
  bash "$BOOTSTRAP_TESTS" preview 2>&1
) && fail "a partial test-name filter returned success"
case "$partial_filter_output" in
  *"no tests matched"*) ;;
  *) fail "partial filter did not explain that no tests matched" ;;
esac

extra_argument_output=$(
  bash "$BOOTSTRAP_TESTS" bootstrap unexpected 2>&1
) && fail "extra test-runner arguments returned success"
case "$extra_argument_output" in
  *"at most one filter"*) ;;
  *) fail "extra arguments did not produce a usage error" ;;
esac

exact_filter_output=$(bash "$BOOTSTRAP_TESTS" preview_does_not_create_workspace)
case "$exact_filter_output" in
  *"1 passed, 0 failed"*) ;;
  *) fail "an exact test-name filter did not run exactly one test" ;;
esac

default_prompt=$(awk -F ': ' '/default_prompt:/ { sub(/^  default_prompt: /, ""); print; exit }' \
  "$REPOSITORY_ROOT/agents/openai.yaml")
case "$default_prompt" in
  *"plan"*"preview"*) ;;
  *) fail "implicit default prompt does not require planning and preview" ;;
esac
case "$default_prompt" in
  *"publish"*) fail "implicit default prompt requests publication" ;;
esac

printf 'review regressions: PASS\n'
