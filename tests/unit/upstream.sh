#!/bin/sh

# Unit tests for check-pins.sh and watch-upstream.sh against a stubbed gh.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TESTS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
FIXTURES_DIR="$TESTS_DIR/fixtures/upstream"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/upstream.XXXXXX")"
STUB_LOG="$WORK_DIR/stub.log"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export PATH="$TESTS_DIR/stubs:$PATH"
export STUB_LOG

# stub_run [NAME=value...] <command...>
stub_run() {
  : >"$STUB_LOG"
  run_capture env "$@"
}

# --- check-pins.sh ---

pinned=$(sed -n 's/^readonly SQLCMD_VERSION="\([^"]*\)"$/\1/p' "$REPO_DIR/rdsclient.sh")
printf '{"tag_name": "v%s", "assets": []}\n' "$pinned" >"$WORK_DIR/release_current.json"

stub_run FIXTURE_GH_RELEASE="$WORK_DIR/release_current.json" "$TESTS_DIR/check-pins.sh"
assert_true "check-pins: the pinned release is the latest" "$RUN_STATUS"
assert_contains "check-pins: reports up to date" "$RUN_STDOUT" "go-sqlcmd: $pinned (up to date)"

stub_run FIXTURE_GH_RELEASE="$FIXTURES_DIR/release_newer.json" "$TESTS_DIR/check-pins.sh"
assert_eq "check-pins: a newer release exits 1" "1" "$RUN_STATUS"
assert_contains "check-pins: names the newer release" "$RUN_STDOUT" "go-sqlcmd: $pinned -> 9.9.9 available"
assert_contains "check-pins: prints the new version constant" "$RUN_STDOUT" 'SQLCMD_VERSION="9.9.9"'
assert_contains "check-pins: prints the amd64 digest" "$RUN_STDOUT" \
  'SQLCMD_SHA256_AMD64="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
assert_contains "check-pins: prints the arm64 digest" "$RUN_STDOUT" \
  'SQLCMD_SHA256_ARM64="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'

stub_run FIXTURE_GH_RELEASE="$FIXTURES_DIR/release_no_digest.json" "$TESTS_DIR/check-pins.sh"
assert_eq "check-pins: a release without tarball digests exits 2" "2" "$RUN_STATUS"
assert_contains "check-pins: says what the release lacks" "$RUN_STDOUT" "lacks a Linux tarball digest"
assert_not_contains "check-pins: a null digest is not a checksum" "$RUN_STDOUT" "null"

stub_run STUB_GH_API_FAILS=1 "$TESTS_DIR/check-pins.sh"
assert_eq "check-pins: an unreadable release exits 2" "2" "$RUN_STATUS"

mkdir -p "$WORK_DIR/repo/tests"
cp "$TESTS_DIR/check-pins.sh" "$WORK_DIR/repo/tests/"
printf '#!/bin/sh\n' >"$WORK_DIR/repo/rdsclient.sh"
stub_run FIXTURE_GH_RELEASE="$FIXTURES_DIR/release_newer.json" "$WORK_DIR/repo/tests/check-pins.sh"
assert_eq "check-pins: a missing pin exits 2" "2" "$RUN_STATUS"
assert_contains "check-pins: a missing pin is named" "$RUN_STDOUT" "SQLCMD_VERSION not found"

# --- watch-upstream.sh ---

printf '#!/bin/sh\nprintf "all good\\n"\n' >"$WORK_DIR/check-ok"
printf '#!/bin/sh\nprintf "pin behind\\n"\nexit 1\n' >"$WORK_DIR/check-finding"
printf '#!/bin/sh\nexit 2\n' >"$WORK_DIR/check-error"
chmod +x "$WORK_DIR/check-ok" "$WORK_DIR/check-finding" "$WORK_DIR/check-error"

stub_run "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-ok" "$WORK_DIR/check-finding"
log=$(cat "$STUB_LOG")
assert_true "watch: a finding is not a failed run" "$RUN_STATUS"
assert_contains "watch: a finding with no open issue creates the label" "$log" "label
create
upstream"
assert_contains "watch: a finding with no open issue creates one" "$log" "issue
create"
assert_contains "watch: the issue carries the finding" "$log" "pin behind"
assert_not_contains "watch: the issue leaves out clean checks" "$log" "all good"

stub_run FIXTURE_GH_ISSUE_NUMBER=7 "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-finding"
log=$(cat "$STUB_LOG")
assert_contains "watch: a finding updates the open issue" "$log" "issue
edit
7"
assert_not_contains "watch: a finding does not open a second issue" "$log" "issue
create"

stub_run FIXTURE_GH_ISSUE_NUMBER=7 "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-ok"
assert_true "watch: a clean run succeeds" "$RUN_STATUS"
assert_contains "watch: a clean run closes the open issue" "$(cat "$STUB_LOG")" "issue
close
7"

stub_run "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-ok"
log=$(cat "$STUB_LOG")
assert_not_contains "watch: a clean run with no issue closes nothing" "$log" "issue
close"
assert_not_contains "watch: a clean run with no issue creates nothing" "$log" "issue
create"

stub_run FIXTURE_GH_ISSUE_NUMBER=7 "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-ok" "$WORK_DIR/check-error"
log=$(cat "$STUB_LOG")
assert_eq "watch: a check that could not finish exits 2" "2" "$RUN_STATUS"
assert_not_contains "watch: an unfinished check does not close the issue" "$log" "issue
close"
assert_not_contains "watch: an unfinished check does not edit the issue" "$log" "issue
edit"

stub_run "$TESTS_DIR/watch-upstream.sh" "$WORK_DIR/check-error" "$WORK_DIR/check-finding"
assert_eq "watch: a finding beside an unfinished check still exits 2" "2" "$RUN_STATUS"
assert_contains "watch: a finding beside an unfinished check is reported" "$(cat "$STUB_LOG")" "issue
create"

stub_run "$TESTS_DIR/watch-upstream.sh"
assert_eq "watch: no checks is a usage error" "2" "$RUN_STATUS"

test_summary
