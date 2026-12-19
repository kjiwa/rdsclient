#!/bin/sh

# Fails when a tool README's "## Usage" block differs from the script's -h output.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly REPO_DIR

FAILURES=0

compare_usage() {
  _compare_name="$1"
  # Run by bare name, which is what $0 prints in the usage text.
  _compare_actual=$(cd "$REPO_DIR" && sh "$_compare_name.sh" -h 2>&1)
  _compare_documented=$(awk -f "$SCRIPT_DIR/lib/usage-block.awk" "$REPO_DIR/README-$_compare_name.md")

  if [ "$_compare_actual" != "$_compare_documented" ]; then
    echo "DRIFT: README-$_compare_name.md Usage differs from $_compare_name.sh -h"
    FAILURES=$((FAILURES + 1))
  fi
}

main() {
  for _main_name in awsenv ec2client rdsclient; do
    compare_usage "$_main_name"
  done

  if [ "$FAILURES" -gt 0 ]; then
    echo "check-usage.sh: $FAILURES usage block(s) differ"
  else
    echo "check-usage.sh: usage blocks match"
  fi

  [ "$FAILURES" -eq 0 ]
}

main "$@"
