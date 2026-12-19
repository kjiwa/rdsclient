#!/bin/sh

# Runs each check given as an argument and keeps one issue in step with what
# they find. A check that exits 1 has a finding: the issue is opened or
# updated. A run with no finding closes it. A check that exits with any other
# failure could not finish: the issue is left alone and this script exits 2.

set -eu

readonly ISSUE_TITLE="Upstream images or pins need attention"
readonly ISSUE_LABEL="upstream"

REPORT=""
FINDINGS=0
ERRORS=0

usage() {
  printf 'Usage: %s CHECK...\n' "$0" >&2
  exit 2
}

run_check() {
  _run_check_status=0
  _run_check_output=$("$1") || _run_check_status=$?
  printf '%s\n' "$_run_check_output"

  case "$_run_check_status" in
  0) ;;
  1)
    FINDINGS=$((FINDINGS + 1))
    REPORT="$REPORT$_run_check_output
"
    ;;
  *)
    printf 'watch-upstream.sh: %s exited %d\n' "$1" "$_run_check_status" >&2
    ERRORS=$((ERRORS + 1))
    ;;
  esac
}

open_issue_number() {
  gh issue list --state open --label "$ISSUE_LABEL" --json number,title \
    --jq "map(select(.title == \"$ISSUE_TITLE\")) | .[0].number // empty"
}

issue_body() {
  # shellcheck disable=SC2016
  printf 'The upstream watch found:\n\n```\n%s```\n\nReproduce with `./tests/check-images.sh` and `./tests/check-pins.sh`.\n' "$REPORT"
}

report_findings() {
  _report_number=$(open_issue_number)
  _report_body=$(issue_body)
  if [ -n "$_report_number" ]; then
    gh issue edit "$_report_number" --body "$_report_body"
    return 0
  fi

  gh label create "$ISSUE_LABEL" --force --description "An upstream image or pin changed"
  gh issue create --title "$ISSUE_TITLE" --label "$ISSUE_LABEL" --body "$_report_body"
}

close_resolved() {
  _close_number=$(open_issue_number)
  [ -n "$_close_number" ] || return 0
  gh issue close "$_close_number" --comment "The upstream watch found nothing."
}

main() {
  [ "$#" -gt 0 ] || usage
  command -v gh >/dev/null 2>&1 || {
    printf 'watch-upstream.sh: gh is required but not found\n' >&2
    exit 2
  }

  for _main_check in "$@"; do
    run_check "$_main_check"
  done

  if [ "$FINDINGS" -gt 0 ]; then
    report_findings
  elif [ "$ERRORS" -eq 0 ]; then
    close_resolved
  fi

  [ "$ERRORS" -eq 0 ] || exit 2
}

main "$@"
