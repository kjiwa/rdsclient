#!/bin/sh

# Root scripts stay standalone, so functions they share are duplicated between
# "# --- BEGIN SHARED: <name> ---" and "# --- END SHARED: <name> ---" markers.
# Fails when a marker is unclosed or two copies of a block differ.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly REPO_DIR

TMP_REFERENCE=""
TMP_COPY=""
CHECKED=0
FAILURES=0

cleanup() {
  rm -f "$TMP_REFERENCE" "$TMP_COPY"
}

list_root_scripts() {
  for _list_root_scripts_file in "$REPO_DIR"/*.sh; do
    [ -f "$_list_root_scripts_file" ] || continue
    printf '%s\n' "$_list_root_scripts_file"
  done
}

list_marker_names() {
  _list_marker_names_status=0
  _list_marker_names_lines=$(grep -h -o -E '(BEGIN|END) SHARED: [A-Za-z0-9_-]+' "$REPO_DIR"/*.sh) ||
    _list_marker_names_status=$?
  [ "$_list_marker_names_status" -le 1 ] || return "$_list_marker_names_status"
  [ -n "$_list_marker_names_lines" ] || return 0
  printf '%s\n' "$_list_marker_names_lines" | sed 's/^.* SHARED: //' | sort -u
}

check_markers_balanced() {
  _check_balanced_marker="$1"
  _check_balanced_scripts="$2"
  while IFS= read -r _check_balanced_file; do
    _check_balanced_begins=$(grep -c "BEGIN SHARED: $_check_balanced_marker ---" "$_check_balanced_file") || true
    _check_balanced_ends=$(grep -c "END SHARED: $_check_balanced_marker ---" "$_check_balanced_file") || true
    if [ "$_check_balanced_begins" -ne "$_check_balanced_ends" ]; then
      echo "UNBALANCED: shared block '$_check_balanced_marker' in $_check_balanced_file"
      FAILURES=$((FAILURES + 1))
    fi
  done <<SCRIPTS
$_check_balanced_scripts
SCRIPTS
}

compare_marker() {
  _compare_marker="$1"
  _compare_scripts="$2"
  _compare_reference=""
  while IFS= read -r _compare_file; do
    grep -q "BEGIN SHARED: $_compare_marker ---" "$_compare_file" || continue

    if [ -z "$_compare_reference" ]; then
      _compare_reference="$_compare_file"
      awk -v m="$_compare_marker" -f "$SCRIPT_DIR/lib/shared-block.awk" "$_compare_file" >"$TMP_REFERENCE"
      continue
    fi

    awk -v m="$_compare_marker" -f "$SCRIPT_DIR/lib/shared-block.awk" "$_compare_file" >"$TMP_COPY"
    CHECKED=$((CHECKED + 1))

    if ! diff -q "$TMP_REFERENCE" "$TMP_COPY" >/dev/null 2>&1; then
      echo "DRIFT: shared block '$_compare_marker' differs between $_compare_reference and $_compare_file"
      diff "$TMP_REFERENCE" "$TMP_COPY" || true
      FAILURES=$((FAILURES + 1))
    fi
  done <<SCRIPTS
$_compare_scripts
SCRIPTS
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  TMP_REFERENCE="$(mktemp "${TMPDIR:-/tmp}/check-shared.XXXXXX")"
  TMP_COPY="$(mktemp "${TMPDIR:-/tmp}/check-shared.XXXXXX")"

  _main_scripts=$(list_root_scripts)
  _main_markers=$(list_marker_names)

  for _main_marker in $_main_markers; do
    check_markers_balanced "$_main_marker" "$_main_scripts"
    compare_marker "$_main_marker" "$_main_scripts"
  done

  if [ "$FAILURES" -gt 0 ]; then
    echo "check-shared.sh: $FAILURES shared block failure(s)"
  else
    printf 'check-shared.sh: %d marker(s) verified byte-identical across copies\n' "$CHECKED"
  fi

  [ "$FAILURES" -eq 0 ]
}

main "$@"
