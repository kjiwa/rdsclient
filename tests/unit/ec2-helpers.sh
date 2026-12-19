#!/bin/sh

# Unit tests for ec2client.sh helper functions.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
FIXTURES_DIR="$SCRIPT_DIR/../fixtures/ec2"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"
# shellcheck source=../lib/extract.sh
. "$SCRIPT_DIR/../lib/extract.sh"

TMP_SCRIPT="$(mktemp "${TMPDIR:-/tmp}/ec2-helpers.XXXXXX")"
cleanup() {
  rm -f "$TMP_SCRIPT"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

load_script_functions "$REPO_DIR/ec2client.sh" "$TMP_SCRIPT"
# shellcheck source=/dev/null
. "$TMP_SCRIPT"

# rows <fixture>
# Prints the instance rows with the field separator shown as '|'.
rows() {
  list_instance_rows <"$FIXTURES_DIR/$1.json" | tr "$FIELD_SEPARATOR" '|'
}

# listing <fixture>
listing() {
  display_instances "$(list_instance_rows <"$FIXTURES_DIR/$1.json")" 2>&1
}

# --- INSTANCE_ROWS_JQ ---

assert_eq "instance rows: unnamed instance keeps an empty name" \
  "i-0unnamed000000000||198.51.100.7" "$(rows instance_unnamed_public)"
assert_eq "instance rows: no tags and no public IP" \
  "i-0noname00000000000||" "$(rows instance_bare)"
assert_eq "instance rows: same name sorts by id" \
  "i-0aaaaaaaaaaaaaaaa|web|198.51.100.1
i-0bbbbbbbbbbbbbbbb|web|198.51.100.2" "$(rows instances_same_name)"
assert_eq "instance rows: sorted by name across reservations" \
  "i-0fedcba987654321||
i-0123456789abcdef0|Web Server|54.123.45.67
i-0a1b2c3d4e5f6g7h8|api-server-01|203.0.113.10" "$(rows instances_mixed)"
assert_eq "instance rows: no instances" "" "$(printf '{"Reservations":[]}' | list_instance_rows)"

# --- display_instances ---

assert_contains "listing: unnamed instance with a public IP" "$(listing instance_unnamed_public)" \
  "1. i-0unnamed000000000 (i-0unnamed000000000): 198.51.100.7"
assert_contains "listing: instance with neither name nor IP" "$(listing instance_bare)" \
  "1. i-0noname00000000000 (i-0noname00000000000): no-public-ip"

# --- validate_ssh_key_file ---

: >"$TMP_SCRIPT.a key"
SSH_KEY_FILE="$TMP_SCRIPT.a key"
run_capture validate_ssh_key_file
rm -f "$SSH_KEY_FILE"
assert_true "validate_ssh_key_file accepts a path with spaces" "$RUN_STATUS"

SSH_KEY_FILE="$TMP_SCRIPT.missing"
run_capture validate_ssh_key_file
assert_false "validate_ssh_key_file rejects a missing file" "$RUN_STATUS"

# --- control characters in a Name tag ---

assert_eq "instance rows: control characters in the name become spaces" \
  "i-0ctl|a b c|198.51.100.9" \
  "$(printf '%s' '{"Reservations":[{"Instances":[{"InstanceId":"i-0ctl","PublicIpAddress":"198.51.100.9","Tags":[{"Key":"Name","Value":"a\nb\u001fc"}]}]}]}' |
    list_instance_rows | tr "$FIELD_SEPARATOR" '|')"

# --- escape_filter_value ---

assert_eq "escape_filter_value: wildcards and backslash are literal" \
  'a\*b\?c\\d' "$(escape_filter_value 'a*b?c\d')"

# --- quote_argument ---

assert_eq "quote_argument: a safe word is unquoted" "ec2-user@198.51.100.5" \
  "$(quote_argument "ec2-user@198.51.100.5")"
assert_eq "quote_argument: a space is quoted" "'a b'" "$(quote_argument "a b")"
assert_eq "quote_argument: an embedded single quote is escaped" "'a'\\''b'" "$(quote_argument "a'b")"
assert_eq "quote_argument: an empty argument is kept" "''" "$(quote_argument "")"

test_summary
