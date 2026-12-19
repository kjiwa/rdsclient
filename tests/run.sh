#!/bin/sh

# Single entry point for the test suite: shellcheck, shfmt, dash syntax, the
# shared-block and usage drift checks, unit tests, and stubbed end-to-end tests. Runnable
# from any working directory.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly REPO_DIR

SUITES_RUN=0
SUITES_FAILED=0

section() {
  printf '\n== %s ==\n' "$1"
}

record_result() {
  _record_label="$1"
  _record_status="$2"
  SUITES_RUN=$((SUITES_RUN + 1))
  if [ "$_record_status" -ne 0 ]; then
    SUITES_FAILED=$((SUITES_FAILED + 1))
    printf 'FAILED: %s\n' "$_record_label"
  fi
}

run_script_suite() {
  _run_script="$1"
  section "$(basename "$_run_script")"
  set +e
  "$_run_script"
  _run_status=$?
  set -e
  record_result "$(basename "$_run_script")" "$_run_status"
}

# run_tool_suite <tool> <label> <command...>
run_tool_suite() {
  _tool_suite_tool="$1"
  _tool_suite_label="$2"
  shift 2
  section "$_tool_suite_label"
  if ! command -v "$_tool_suite_tool" >/dev/null 2>&1; then
    printf '%s not found on PATH\n' "$_tool_suite_tool"
    record_result "$_tool_suite_label (missing $_tool_suite_tool)" 1
    return 0
  fi
  set +e
  "$@"
  _tool_suite_status=$?
  set -e
  record_result "$_tool_suite_label" "$_tool_suite_status"
}

lint_sh() {
  shellcheck -s sh -x --source-path="$SCRIPT_DIR/lib" \
    "$REPO_DIR"/*.sh \
    "$REPO_DIR"/demo/docker-stub \
    "$SCRIPT_DIR"/*.sh \
    "$SCRIPT_DIR"/unit/*.sh \
    "$SCRIPT_DIR"/e2e/*.sh \
    "$SCRIPT_DIR"/lib/*.sh \
    "$SCRIPT_DIR"/stubs/*
}

check_dash_syntax() {
  _dash_syntax_status=0
  for _dash_syntax_file in "$REPO_DIR"/*.sh; do
    dash -n "$_dash_syntax_file" || _dash_syntax_status=1
  done
  return "$_dash_syntax_status"
}

main() {
  run_tool_suite shellcheck "shellcheck" lint_sh
  run_tool_suite shellcheck "shellcheck (bash)" shellcheck -s bash "$REPO_DIR/demo/env.sh"
  run_tool_suite shfmt "shfmt" shfmt -i 2 -d "$REPO_DIR"
  run_tool_suite dash "dash -n" check_dash_syntax
  run_script_suite "$SCRIPT_DIR/check-shared.sh"
  run_script_suite "$SCRIPT_DIR/check-usage.sh"

  for _main_unit in "$SCRIPT_DIR"/unit/*.sh; do
    [ -f "$_main_unit" ] || continue
    run_script_suite "$_main_unit"
  done

  for _main_e2e in "$SCRIPT_DIR"/e2e/*.sh; do
    [ -f "$_main_e2e" ] || continue
    run_script_suite "$_main_e2e"
  done

  printf '\n===================================\n'
  printf '%d suite(s) run, %d failed\n' "$SUITES_RUN" "$SUITES_FAILED"

  [ "$SUITES_FAILED" -eq 0 ]
}

main "$@"
