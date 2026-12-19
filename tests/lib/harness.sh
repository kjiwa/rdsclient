#!/bin/sh

# Minimal test harness sourced by unit/e2e test scripts.
#
# Usage in a test script:
#   #!/bin/sh
#   set -eu
#   SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
#   . "$SCRIPT_DIR/../lib/harness.sh"
#   assert_eq "description" "expected" "actual"
#   ...
#   test_summary
#
# assert_* helpers never propagate failure through their own exit status
# (they always return 0), so a test script may keep `set -eu` without a
# failed assertion aborting the rest of the file.

TESTS_RUN=0
TESTS_FAILED=0

pass() {
  TESTS_RUN=$((TESTS_RUN + 1))
  printf "ok - %s\n" "$1"
  return 0
}

fail() {
  TESTS_RUN=$((TESTS_RUN + 1))
  TESTS_FAILED=$((TESTS_FAILED + 1))
  printf "not ok - %s\n" "$1"
  [ -n "${2:-}" ] && printf "  # %s\n" "$2"
  return 0
}

assert_eq() {
  _assert_eq_desc="$1"
  _assert_eq_expected="$2"
  _assert_eq_actual="$3"
  if [ "$_assert_eq_expected" = "$_assert_eq_actual" ]; then
    pass "$_assert_eq_desc"
  else
    fail "$_assert_eq_desc" "expected [$_assert_eq_expected] got [$_assert_eq_actual]"
  fi
}

assert_contains() {
  _assert_contains_desc="$1"
  _assert_contains_haystack="$2"
  _assert_contains_needle="$3"
  case "$_assert_contains_haystack" in
  *"$_assert_contains_needle"*) pass "$_assert_contains_desc" ;;
  *) fail "$_assert_contains_desc" "expected to find [$_assert_contains_needle] in [$_assert_contains_haystack]" ;;
  esac
}

assert_not_contains() {
  _assert_not_contains_desc="$1"
  _assert_not_contains_haystack="$2"
  _assert_not_contains_needle="$3"
  case "$_assert_not_contains_haystack" in
  *"$_assert_not_contains_needle"*) fail "$_assert_not_contains_desc" "did not expect to find [$_assert_not_contains_needle] in [$_assert_not_contains_haystack]" ;;
  *) pass "$_assert_not_contains_desc" ;;
  esac
}

assert_true() {
  _assert_true_desc="$1"
  _assert_true_status="$2"
  assert_eq "$_assert_true_desc" "0" "$_assert_true_status"
}

assert_false() {
  _assert_false_desc="$1"
  _assert_false_status="$2"
  if [ "$_assert_false_status" -ne 0 ]; then
    pass "$_assert_false_desc"
  else
    fail "$_assert_false_desc" "expected non-zero exit status, got 0"
  fi
}

# run_capture <command...>
# Runs a command (which may be a shell function) and captures its combined
# stdout+stderr into RUN_STDOUT and its exit status into RUN_STATUS, without
# ever tripping the caller's `set -e` regardless of the command's outcome.
run_capture() {
  # shellcheck disable=SC2034
  if RUN_STDOUT=$("$@" 2>&1); then
    RUN_STATUS=0
  else
    RUN_STATUS=$?
  fi
}

test_summary() {
  printf "\n%d run, %d failed\n" "$TESTS_RUN" "$TESTS_FAILED"
  [ "$TESTS_FAILED" -eq 0 ]
}
