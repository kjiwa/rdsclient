#!/bin/sh

# End-to-end tests for awsenv.sh against a stubbed docker.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
STUBS_DIR="$SCRIPT_DIR/../stubs"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/e2e-awsenv.XXXXXX")"
# TMPDIR may end in a slash; awsenv compares canonical paths.
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
STUB_LOG="$WORK_DIR/stub.log"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export PATH="$STUBS_DIR:$PATH"
export STUB_LOG

# Prints the last `docker run` argv logged, one word per line.
docker_argv() {
  awk -f "$SCRIPT_DIR/../lib/last-docker-run.awk" "$STUB_LOG"
}

# --- basic passthrough: IMAGE and CMD_PATH reach the final docker run call ---

: >"$STUB_LOG"
set +e
AWSENV_TTY=never "$REPO_DIR/awsenv.sh" aws --version >"$WORK_DIR/out.log" 2>&1
status=$?
set -e
assert_true "awsenv aws --version: exits successfully" "$status"
argv=$(docker_argv)
assert_contains "awsenv: docker run invoked" "$argv" "run"
set +e
printf '%s\n' "$argv" | grep -q '^awsenv-cli:[0-9][0-9]*$'
image_status=$?
set -e
assert_true "awsenv: tagged image name passed to docker run" "$image_status"
assert_contains "awsenv: aws builtin command passed through" "$argv" "aws"
assert_contains "awsenv: trailing --version arg passed through" "$argv" "--version"

# --- AWSENV_TTY=never yields -i, not -it ---

assert_contains "awsenv: AWSENV_TTY=never uses -i" "$argv" "-i"
assert_not_contains "awsenv: AWSENV_TTY=never does not use -it" "$argv" "-it"

# --- AWSENV_TTY=always yields -it even with non-tty stdin ---

: >"$STUB_LOG"
set +e
AWSENV_TTY=always "$REPO_DIR/awsenv.sh" aws --version </dev/null >"$WORK_DIR/out2.log" 2>&1
status2=$?
set -e
assert_true "awsenv AWSENV_TTY=always: exits successfully" "$status2"
assert_contains "awsenv: AWSENV_TTY=always uses -it" "$(docker_argv)" "-it"

# --- mount paths with spaces survive as a single argv word ---

space_dir="$WORK_DIR/dir with space"
mkdir -p "$space_dir"
: >"$STUB_LOG"
set +e
(cd "$space_dir" && AWSENV_TTY=never "$REPO_DIR/awsenv.sh" aws --version) >"$WORK_DIR/out3.log" 2>&1
status3=$?
set -e
assert_true "awsenv: cwd with a space in the path succeeds" "$status3"
assert_contains "awsenv: cwd-with-space mount is one argv word" "$(docker_argv)" "$space_dir:$space_dir:rw"

# --- AWSENV_PWD_MODE=off skips the cwd mount ---

: >"$STUB_LOG"
set +e
AWSENV_TTY=never AWSENV_PWD_MODE=off "$REPO_DIR/awsenv.sh" aws --version >"$WORK_DIR/out4.log" 2>&1
status4=$?
set -e
assert_true "awsenv AWSENV_PWD_MODE=off: exits successfully" "$status4"
assert_not_contains "awsenv: AWSENV_PWD_MODE=off has no rw cwd mount" "$(docker_argv)" ":$REPO_DIR:rw"

# --- first-run image build output never pollutes captured stdout ---

: >"$STUB_LOG"
set +e
captured=$(AWSENV_TTY=never STUB_DOCKER_IMAGE_EXISTS=0 STUB_DOCKER_BUILD_STDOUT_NOISE=1 "$REPO_DIR/awsenv.sh" aws --version 2>"$WORK_DIR/stderr.log")
status5=$?
set -e
assert_true "awsenv first-run build: exits successfully" "$status5"
assert_not_contains "awsenv: build progress noise does not leak into captured stdout" "$captured" "SIMULATED_BUILD_PROGRESS"
assert_contains "awsenv: build progress noise goes to stderr instead" "$(cat "$WORK_DIR/stderr.log")" "SIMULATED_BUILD_PROGRESS"

# --- -h exits 0 ---

set +e
"$REPO_DIR/awsenv.sh" -h >/dev/null 2>&1
h_status=$?
set -e
assert_eq "awsenv -h exits 0" "0" "$h_status"

# --- invalid AWSENV_TTY value is rejected ---

set +e
AWSENV_TTY=bogus "$REPO_DIR/awsenv.sh" aws --version >/dev/null 2>&1
bogus_status=$?
set -e
assert_false "awsenv: invalid AWSENV_TTY is rejected" "$bogus_status"

# --- AWSENV_TTY=auto needs both stdin and stdout on a terminal ---

# Opening /dev/ptmx yields a terminal; >&0 puts stdout on it too.
: >"$STUB_LOG"
set +e
captured=$(AWSENV_TTY=auto "$REPO_DIR/awsenv.sh" aws --version </dev/ptmx 2>"$WORK_DIR/stderr-tty.log")
captured_status=$?
set -e
assert_true "awsenv auto TTY, stdout captured: exits successfully" "$captured_status"
assert_not_contains "awsenv: auto TTY with stdout captured does not use -it" "$(docker_argv)" "-it"

: >"$STUB_LOG"
set +e
AWSENV_TTY=auto "$REPO_DIR/awsenv.sh" aws --version </dev/ptmx >&0 2>"$WORK_DIR/stderr-tty2.log"
terminal_status=$?
set -e
assert_true "awsenv auto TTY on a terminal: exits successfully" "$terminal_status"
assert_contains "awsenv: auto TTY on a terminal uses -it" "$(docker_argv)" "-it"

# --- auto AWS dir mode: profile names are matched as strings ---

unset AWS_PROFILE AWS_CONFIG_FILE
aws_home="$WORK_DIR/home"
mkdir -p "$aws_home/.aws"
printf '%s\n' \
  '[profile dev/admin]' 'sso_session = corp' \
  '[profile aXb]' 'role_arn = arn:aws:iam::000000000000:role/x' \
  '[profile plain]' 'region = us-east-1' >"$aws_home/.aws/config"

# aws_dir_mount <profile>
aws_dir_mount() {
  : >"$STUB_LOG"
  HOME="$aws_home" AWSENV_TTY=never "$REPO_DIR/awsenv.sh" aws --profile "$1" s3 ls >"$WORK_DIR/profile.log" 2>&1 || true
  docker_argv | grep ':/root/.aws:' || true
}

assert_eq "awsenv: SSO profile with a slash mounts ~/.aws rw" "$aws_home/.aws:/root/.aws:rw" "$(aws_dir_mount dev/admin)"
assert_eq "awsenv: a dot in a profile name is not a wildcard" "$aws_home/.aws:/root/.aws:ro" "$(aws_dir_mount a.b)"
assert_eq "awsenv: role profile mounts ~/.aws rw" "$aws_home/.aws:/root/.aws:rw" "$(aws_dir_mount aXb)"
assert_eq "awsenv: plain profile mounts ~/.aws ro" "$aws_home/.aws:/root/.aws:ro" "$(aws_dir_mount plain)"

# --- command paths may contain shell metacharacters ---

meta_dir="$WORK_DIR/a (b)"
mkdir -p "$meta_dir"
printf '#!/bin/sh\n' >"$meta_dir/cmd"
chmod +x "$meta_dir/cmd"
: >"$STUB_LOG"
set +e
AWSENV_TTY=never "$REPO_DIR/awsenv.sh" "$meta_dir/cmd" 'x y' >"$WORK_DIR/meta.log" 2>&1
meta_status=$?
set -e
assert_true "awsenv: command under a directory named 'a (b)' runs" "$meta_status"
assert_contains "awsenv: that command and its argument reach docker intact" "$(docker_argv)" "a (b)/cmd
x y"

# --- environment forwarding goes by variable name, not by output line ---

: >"$STUB_LOG"
AWSENV_TTY=never AWS_TEST_MULTI="first
LC_FROM_AWS_VALUE=1" LC_TEST_EMPTY="" PAGER="" LANG=C \
  "$REPO_DIR/awsenv.sh" aws --version >"$WORK_DIR/env.log" 2>&1 || true
argv=$(docker_argv)
assert_contains "awsenv: AWS_ variable with a multi-line value is forwarded" "$argv" "-e
AWS_TEST_MULTI"
assert_contains "awsenv: empty LC_ variable is forwarded" "$argv" "-e
LC_TEST_EMPTY"
assert_contains "awsenv: LANG is forwarded" "$argv" "-e
LANG"
assert_not_contains "awsenv: empty PAGER is not forwarded" "$argv" "PAGER"
assert_not_contains "awsenv: a line inside a value is not a variable" "$argv" "LC_FROM_AWS_VALUE"

# --- every -m mount reaches docker ---

: >"$STUB_LOG"
AWSENV_TTY=never "$REPO_DIR/awsenv.sh" -m "$space_dir:/one:ro" -m "$meta_dir:/two" aws --version >"$WORK_DIR/mounts.log" 2>&1 || true
argv=$(docker_argv)
assert_contains "awsenv: first -m mount passed" "$argv" "$space_dir:/one:ro"
assert_contains "awsenv: second -m mount passed" "$argv" "$meta_dir:/two"

test_summary
