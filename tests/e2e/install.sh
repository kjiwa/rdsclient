#!/bin/sh

# End-to-end tests for install.sh against a temporary HOME and a stubbed docker.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
STUBS_DIR="$SCRIPT_DIR/../stubs"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/e2e-install.XXXXXX")"
# TMPDIR may end in a slash; awsenv compares canonical paths.
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
STUB_LOG="$WORK_DIR/stub.log"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$WORK_DIR/home" "$WORK_DIR/elsewhere"
export PATH="$STUBS_DIR:$PATH"
export STUB_LOG
export HOME="$WORK_DIR/home"
export AWSENV_TTY=never

# install_into_bin [option...]
install_into_bin() {
  (cd "$WORK_DIR" && "$REPO_DIR/install.sh" -d bin "$@")
}

# --- a relative -d install works from any directory ---

: >"$STUB_LOG"
run_capture env STUB_DOCKER_BUILD_STDOUT_NOISE=1 "$REPO_DIR/install.sh" -d "$WORK_DIR/abs"
assert_true "install: exits successfully" "$RUN_STATUS"
assert_contains "install: verification shows the build output" "$RUN_STDOUT" "SIMULATED_BUILD_PROGRESS"
for name in awsenv ec2client rdsclient aws aws_completer session-manager-plugin; do
  assert_true "install: $name is executable" "$([ -x "$WORK_DIR/abs/$name" ] && echo 0 || echo 1)"
  assert_contains "install: $name is in the summary" "$RUN_STDOUT" "  - $name"
done

run_capture install_into_bin
assert_true "install -d bin: exits successfully" "$RUN_STATUS"

: >"$STUB_LOG"
set +e
(cd "$WORK_DIR/elsewhere" && "$WORK_DIR/bin/aws" --version) >"$WORK_DIR/wrapper.log" 2>&1
wrapper_status=$?
set -e
assert_true "aws wrapper from another directory: exits successfully" "$wrapper_status"
assert_contains "aws wrapper from another directory: invokes docker" "$(cat "$STUB_LOG")" "=== docker ==="

# --- completion is appended to the rc file once ---

run_capture install_into_bin -c bash
assert_true "install -c bash: exits successfully" "$RUN_STATUS"
run_capture install_into_bin -c bash
assert_true "install -c bash rerun: exits successfully" "$RUN_STATUS"
assert_eq "install -c bash twice: completion appended once" "1" \
  "$(grep -c '^complete -C aws_completer aws$' "$HOME/.bashrc")"

# --- a symlinked wrapper finds awsenv beside its target ---

ln -s "$WORK_DIR/bin/aws" "$WORK_DIR/elsewhere/aws-absolute"
ln -s ../bin/aws "$WORK_DIR/elsewhere/aws-relative"
ln -s aws-relative "$WORK_DIR/elsewhere/aws-chain"
mkdir "$WORK_DIR/links"
for link in absolute relative chain; do
  # The wrapper passes its own name on, so the link must be named aws.
  ln -sf "../elsewhere/aws-$link" "$WORK_DIR/links/aws"
  : >"$STUB_LOG"
  # shellcheck disable=SC2016
  run_capture sh -c 'cd "$1" && "$2" --version' sh "$WORK_DIR/home" "$WORK_DIR/links/aws"
  assert_true "$link symlink to the aws wrapper: exits successfully" "$RUN_STATUS"
  assert_contains "$link symlink to the aws wrapper: invokes docker" "$(cat "$STUB_LOG")" "=== docker ==="
done

test_summary
