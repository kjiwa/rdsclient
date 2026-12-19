#!/bin/sh

# Unit tests for awsenv.sh helper functions.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"
# shellcheck source=../lib/extract.sh
. "$SCRIPT_DIR/../lib/extract.sh"

TMP_SCRIPT="$(mktemp "${TMPDIR:-/tmp}/awsenv-helpers.XXXXXX")"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/awsenv-helpers.XXXXXX")"
# TMPDIR may end in a slash; awsenv compares canonical paths.
TMP_DIR="$(cd "$TMP_DIR" && pwd)"
cleanup() {
  rm -f "$TMP_SCRIPT"
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

load_script_functions "$REPO_DIR/awsenv.sh" "$TMP_SCRIPT"
# shellcheck source=/dev/null
. "$TMP_SCRIPT"

# --- should_allocate_tty: auto mode must not always allocate ---

# allocates_tty <mode>
allocates_tty() {
  # A fresh shell: AWSENV_TTY is read once, when the script loads.
  # shellcheck disable=SC2016
  run_capture env AWSENV_TTY="$1" sh -c '. "$1"; should_allocate_tty' sh "$TMP_SCRIPT" </dev/null
}

allocates_tty always
assert_true "should_allocate_tty: always mode allocates" "$RUN_STATUS"
allocates_tty never
assert_false "should_allocate_tty: never mode does not allocate" "$RUN_STATUS"
allocates_tty auto
assert_false "should_allocate_tty: auto mode with non-tty stdin does not allocate" "$RUN_STATUS"

# --- validate_mount_format: accept files as well as directories ---

test_dir="$TMP_DIR/mountdir"
mkdir -p "$test_dir"
test_file="$TMP_DIR/mountfile"
: >"$test_file"

run_capture validate_mount_format "$test_dir:/container/dir"
assert_true "validate_mount_format accepts a directory" "$RUN_STATUS"

run_capture validate_mount_format "$test_file:/container/file"
assert_true "validate_mount_format accepts a plain file" "$RUN_STATUS"

run_capture validate_mount_format "$test_dir:/container/dir:ro"
assert_true "validate_mount_format accepts an explicit ro mode" "$RUN_STATUS"

run_capture validate_mount_format "$test_dir:/container/dir:bogus"
assert_false "validate_mount_format rejects an invalid mode" "$RUN_STATUS"

run_capture validate_mount_format "$TMP_DIR/does-not-exist:/container/dir"
assert_false "validate_mount_format rejects a nonexistent path" "$RUN_STATUS"

run_capture validate_mount_format "onlyonefield"
assert_false "validate_mount_format rejects too few fields" "$RUN_STATUS"

# --- classify_aws_command: skip values of global AWS CLI options ---

classify_aws_command sso login
assert_eq "classify_aws_command: simple case (service)" "sso" "$AWS_SERVICE"
assert_eq "classify_aws_command: simple case (operation)" "login" "$AWS_OPERATION"

classify_aws_command --profile myprofile sso login
assert_eq "classify_aws_command: skips --profile VALUE (service)" "sso" "$AWS_SERVICE"
assert_eq "classify_aws_command: skips --profile VALUE (operation)" "login" "$AWS_OPERATION"

classify_aws_command --profile=myprofile sso login
assert_eq "classify_aws_command: skips --profile=VALUE (service)" "sso" "$AWS_SERVICE"
assert_eq "classify_aws_command: skips --profile=VALUE (operation)" "login" "$AWS_OPERATION"

classify_aws_command --region us-east-1 configure sso
assert_eq "classify_aws_command: skips --region VALUE (service)" "configure" "$AWS_SERVICE"
assert_eq "classify_aws_command: skips --region VALUE (operation)" "sso" "$AWS_OPERATION"

# --- requested_profile and profile_uses_sso_or_role ---

unset AWS_PROFILE
assert_eq "requested_profile: --profile VALUE" "dev/admin" "$(requested_profile s3 ls --profile dev/admin)"
assert_eq "requested_profile: --profile=VALUE" "a.b" "$(requested_profile --profile=a.b s3 ls)"
assert_eq "requested_profile: defaults to AWS_PROFILE" "fromenv" "$(AWS_PROFILE=fromenv requested_profile s3 ls)"
assert_eq "requested_profile: falls back to default" "default" "$(requested_profile s3 ls)"

config="$TMP_DIR/config"
printf '%s\n' \
  '[default]' 'role_arn = arn' \
  '[profile dev/admin]' 'sso_session = corp' \
  '[profile aXb]' 'sso_session = corp' \
  '[profile plain]' 'region = us-east-1' \
  '[bare]' 'sso_start_url = url' >"$config"

run_capture profile_uses_sso_or_role "$config" dev/admin
assert_true "profile_uses_sso_or_role: name with a slash" "$RUN_STATUS"
run_capture profile_uses_sso_or_role "$config" a.b
assert_false "profile_uses_sso_or_role: a.b does not match [profile aXb]" "$RUN_STATUS"
run_capture profile_uses_sso_or_role "$config" default
assert_true "profile_uses_sso_or_role: [default] section" "$RUN_STATUS"
run_capture profile_uses_sso_or_role "$config" bare
assert_true "profile_uses_sso_or_role: header without the profile word" "$RUN_STATUS"
run_capture profile_uses_sso_or_role "$config" plain
assert_false "profile_uses_sso_or_role: settings of a later section do not count" "$RUN_STATUS"
run_capture profile_uses_sso_or_role "$config" absent
assert_false "profile_uses_sso_or_role: absent profile" "$RUN_STATUS"

# --- cmd_mount_shadowed_by_pwd ---

export CMD_MOUNT_DIR
cd "$TMP_DIR"
CMD_MOUNT_DIR="$TMP_DIR"
run_capture cmd_mount_shadowed_by_pwd "rw"
assert_true "cmd_mount_shadowed_by_pwd: exact match with rw pwd is shadowed" "$RUN_STATUS"

mkdir -p "$TMP_DIR/sub"
CMD_MOUNT_DIR="$TMP_DIR/sub"
run_capture cmd_mount_shadowed_by_pwd "rw"
assert_true "cmd_mount_shadowed_by_pwd: subdirectory under rw pwd is shadowed" "$RUN_STATUS"

run_capture cmd_mount_shadowed_by_pwd "ro"
assert_false "cmd_mount_shadowed_by_pwd: subdirectory under ro pwd is not shadowed" "$RUN_STATUS"

run_capture cmd_mount_shadowed_by_pwd "off"
assert_false "cmd_mount_shadowed_by_pwd: pwd mode off never shadows" "$RUN_STATUS"

CMD_MOUNT_DIR="/some/unrelated/dir"
run_capture cmd_mount_shadowed_by_pwd "rw"
assert_false "cmd_mount_shadowed_by_pwd: unrelated directory is not shadowed" "$RUN_STATUS"

# --- determine_image: the tag covers everything that goes into the image ---

# image_name_for <script> <packages>
image_name_for() {
  # A fresh shell: the script's readonly globals cannot be sourced twice.
  sh -c '. "$1"
    build_custom_image() { :; }
    PACKAGES="$2"
    PACKAGE_FILE=""
    determine_image
    printf "%s" "$IMAGE"' sh "$1" "$2"
}

newer_script="$TMP_DIR/awsenv-newer.sh"
sed 's/^SMP_MIN_VERSION=.*/SMP_MIN_VERSION="99.0.0.0"/' "$TMP_SCRIPT" >"$newer_script"

base_name=$(image_name_for "$TMP_SCRIPT" "")
jq_name=$(image_name_for "$TMP_SCRIPT" "jq git")

run_capture test "$base_name" != "$jq_name"
assert_true "determine_image: package set changes the tag" "$RUN_STATUS"
assert_eq "determine_image: package order does not change the tag" "$jq_name" "$(image_name_for "$TMP_SCRIPT" "git jq")"
run_capture test "$base_name" != "$(image_name_for "$newer_script" "")"
assert_true "determine_image: plugin minimum version changes the tag" "$RUN_STATUS"

# --- create_dockerfile: the build rejects a plugin older than the minimum ---

dockerfile=$(create_dockerfile "git jq")
assert_contains "create_dockerfile: includes the plugin version check" "$dockerfile" "$SMP_VERSION_CHECK"
assert_contains "create_dockerfile: passes packages as a build argument" "$dockerfile" 'ARG PACKAGES="git jq"'
assert_contains "create_dockerfile: passes the minimum as a build argument" "$dockerfile" "ARG SMP_MIN_VERSION=\"$SMP_MIN_VERSION\""

smp_bin="$TMP_DIR/smp-bin"
mkdir -p "$smp_bin"

# check_plugin <version-output> <exit-status>
check_plugin() {
  printf '#!/bin/sh\necho "%s"\nexit %s\n' "$1" "$2" >"$smp_bin/session-manager-plugin"
  chmod +x "$smp_bin/session-manager-plugin"
  run_capture env PATH="$smp_bin:$PATH" SMP_MIN_VERSION="$SMP_MIN_VERSION" sh -c "$SMP_VERSION_CHECK"
}

check_plugin "1.2.694.0" 0
assert_false "version check: older plugin fails" "$RUN_STATUS"
check_plugin "$SMP_MIN_VERSION" 0
assert_true "version check: minimum passes" "$RUN_STATUS"
check_plugin "1.2.1000.0" 0
assert_true "version check: newer plugin passes numerically" "$RUN_STATUS"
check_plugin "1.2.896.0" 1
assert_false "version check: failing plugin fails" "$RUN_STATUS"

# --- package names: nothing may alter the RUN line ---

printf '%s\n' "jq # json tool" "# comment" "  git" >"$TMP_DIR/packages"
assert_eq "read_packages_from_file: strips comments" "jq git " "$(read_packages_from_file "$TMP_DIR/packages")"

run_capture validate_package_names "gcc-c++ jq python3.11"
assert_true "validate_package_names: accepts package names" "$RUN_STATUS"
while IFS= read -r bad; do
  run_capture image_name_for "$TMP_SCRIPT" "$bad"
  assert_false "determine_image: rejects package list '$bad'" "$RUN_STATUS"
done <"$SCRIPT_DIR/../fixtures/awsenv/bad-packages"

# --- validate_mount_format: fields are not glob patterns ---

mkdir "$TMP_DIR/glob*" "$TMP_DIR/globbed"
run_capture validate_mount_format "$TMP_DIR/glob*:/container/dir"
assert_true "validate_mount_format takes a glob character literally" "$RUN_STATUS"
assert_not_contains "validate_mount_format restores globbing" "$(
  validate_mount_format "$test_dir:/container/dir"
  printf '%s' "$-"
)" "f"

test_summary
