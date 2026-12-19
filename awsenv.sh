#!/bin/sh

# MIT License
#
# Copyright (c) 2025 Kamil Jiwa
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

set -eu

BASE_IMAGE="public.ecr.aws/aws-cli/aws-cli:latest"
readonly BASE_IMAGE
# Oldest plugin that signs OpenDataChannel with SigV4.
SMP_MIN_VERSION="1.2.764.0"
readonly SMP_MIN_VERSION
IMAGE_PREFIX="awsenv-cli"
readonly IMAGE_PREFIX
TTY_MODE="${AWSENV_TTY:-auto}"
readonly TTY_MODE
AWS_DIR_MODE="${AWSENV_AWS_DIR_MODE:-auto}"
readonly AWS_DIR_MODE
PWD_MODE="${AWSENV_PWD_MODE:-rw}"
readonly PWD_MODE
# shellcheck disable=SC2016
SMP_VERSION_CHECK='{ { _smp_version=$(session-manager-plugin --version) && printf "%s\n" "$SMP_MIN_VERSION" "$_smp_version" | sort -V -C; } || { echo "session-manager-plugin does not meet the $SMP_MIN_VERSION minimum" >&2; exit 1; }; }'
readonly SMP_VERSION_CHECK

usage() {
  _usage_exit_code="${1:-1}"

  cat >&2 <<EOF
Usage: $0 [OPTIONS] <command> [args...]

Optional:
  -p PACKAGE        Additional package to install (repeatable)
  -f FILE           File containing packages to install (one per line)
  -m MOUNT          Mount path as <local_path>:<docker_dir>[:(ro|rw)]
                    <local_path> may be a directory or a file
                    Default is read-write (rw) if not specified
                    Can be specified multiple times
  -h                Show this help message

Environment Variables:
  AWSENV_TTY            TTY allocation (always|never|auto, default: auto)
  AWSENV_AWS_DIR_MODE   Control AWS directory mount (ro|rw|auto, default: auto)
                        'auto' uses read-write for aws configure and sso
                        commands and for SSO or role profiles
  AWSENV_PWD_MODE       Control current directory mount (rw|ro|off, default: rw)

Examples:
  $0 aws s3 ls
  $0 -p vim ./my-script.sh
  $0 -f packages.txt ./ec2client.sh -t Environment=prod
  $0 -m \$(pwd)/logs:/logs:ro -m /data:/mnt/data:rw ./process.sh
  AWSENV_TTY=never $0 aws ec2 describe-instances
  $0 aws configure sso
  $0 aws configure sso --use-device-code
  AWSENV_AWS_DIR_MODE=rw $0 aws s3 ls
  AWSENV_PWD_MODE=off $0 aws --version
EOF
  exit "$_usage_exit_code"
}

# --- BEGIN SHARED: error_exit ---
error_exit() {
  printf "ERROR: %s\n" "$1" >&2
  exit 1
}
# --- END SHARED: error_exit ---

validate_command_name() {
  [ -n "$1" ] || error_exit "Command name cannot be empty"
}

validate_docker_path() {
  _vdp_path="$1"
  case "$_vdp_path" in
  *..*) error_exit "Docker path '$_vdp_path' cannot contain '..'" ;;
  esac
}

validate_mount_format() {
  _vmf_mount="$1"

  _vmf_old_ifs="$IFS"
  IFS=":"
  set -f

  # shellcheck disable=SC2086
  set -- $_vmf_mount
  set +f
  IFS="$_vmf_old_ifs"

  _vmf_count=$#
  [ "$_vmf_count" -lt 2 ] && error_exit "Invalid mount format '$_vmf_mount'"
  [ "$_vmf_count" -gt 3 ] && error_exit "Invalid mount format '$_vmf_mount'"

  _vmf_local_path="$1"
  _vmf_docker_dir="$2"

  if [ "$_vmf_count" -eq 3 ]; then
    _vmf_mode="$3"
    case "$_vmf_mode" in
    ro | rw) ;;
    *) error_exit "Invalid mount mode '$_vmf_mode'. Expected 'ro' or 'rw'" ;;
    esac
  fi

  [ ! -e "$_vmf_local_path" ] && error_exit "Mount path '$_vmf_local_path' does not exist"
  [ ! -r "$_vmf_local_path" ] && error_exit "Mount path '$_vmf_local_path' is not readable"
  validate_docker_path "$_vmf_docker_dir"

  return 0
}

validate_mounts() {
  while IFS= read -r _vm_mount; do
    [ -n "$_vm_mount" ] || continue
    validate_mount_format "$_vm_mount"
  done <<EOF
$MOUNTS
EOF
}

validate_aws_dir_mode() {
  case "$AWS_DIR_MODE" in
  auto | ro | rw) ;;
  *) error_exit "Invalid AWSENV_AWS_DIR_MODE '$AWS_DIR_MODE'. Expected 'auto', 'ro', or 'rw'" ;;
  esac
}

validate_pwd_mode() {
  case "$PWD_MODE" in
  rw | ro | off) ;;
  *) error_exit "Invalid AWSENV_PWD_MODE '$PWD_MODE'. Expected 'rw', 'ro', or 'off'" ;;
  esac
}

validate_tty_mode() {
  case "$TTY_MODE" in
  always | never | auto) ;;
  *) error_exit "Invalid AWSENV_TTY '$TTY_MODE'. Expected 'always', 'never', or 'auto'" ;;
  esac
}

validate_parameters() {
  validate_command_name "$CMD"
  validate_mounts
  validate_aws_dir_mode
  validate_pwd_mode
  validate_tty_mode
}

parse_options() {
  PACKAGES=""
  PACKAGE_FILE=""
  MOUNTS=""

  while getopts "p:f:m:h" _parse_opt; do
    case "$_parse_opt" in
    p) PACKAGES="$PACKAGES $OPTARG" ;;
    f) PACKAGE_FILE="$OPTARG" ;;
    m)
      if [ -z "$MOUNTS" ]; then
        MOUNTS="$OPTARG"
      else
        MOUNTS="$MOUNTS
$OPTARG"
      fi
      ;;
    h) usage 0 ;;
    *) usage ;;
    esac
  done

  OPTIONS_END=$((OPTIND - 1))
}

read_packages_from_file() {
  _read_file="$1"
  [ ! -f "$_read_file" ] && error_exit "Package file '$_read_file' does not exist"
  [ ! -r "$_read_file" ] && error_exit "Package file '$_read_file' is not readable"

  while IFS= read -r _read_line || [ -n "$_read_line" ]; do
    _read_line=$(printf "%s" "$_read_line" | sed 's/^[[:space:]]*//;s/[[:space:]]#.*//;s/[[:space:]]*$//')
    case "$_read_line" in
    '' | '#'*) continue ;;
    *) printf "%s " "$_read_line" ;;
    esac
  done <"$_read_file"
}

merge_and_sort_packages() {
  _merge_all="$1"
  [ -z "$_merge_all" ] && return
  printf "%s" "$_merge_all" | tr ' ' '\n' | grep -v '^[[:space:]]*$' | sort -u | tr '\n' ' '
}

# Package names are interpolated into the Dockerfile RUN line.
validate_package_names() {
  case "$1" in
  *[!A-Za-z0-9\ ._+:/@~^=*-]*) error_exit "Invalid package name in '$1'" ;;
  esac
}

# --- BEGIN SHARED: hash_text ---
hash_text() {
  printf "%s" "$1" | cksum | awk '{print $1}'
}
# --- END SHARED: hash_text ---

generate_image_name() {
  printf "%s:%s" "$IMAGE_PREFIX" "$(hash_text "$1")"
}

# --- BEGIN SHARED: image_exists ---
image_exists() {
  docker image inspect "$1" >/dev/null 2>&1
}
# --- END SHARED: image_exists ---

# session-manager-plugin ships per-architecture RPMs, so the build asks for the
# image's architecture, not the host's.
create_dockerfile() {
  printf 'FROM %s\nARG PACKAGES="%s"\nARG SMP_MIN_VERSION="%s"\n' \
    "$BASE_IMAGE" "$1" "$SMP_MIN_VERSION"
  cat <<'EOF'
RUN yum install -y unzip $PACKAGES && \
    case "$(uname -m)" in \
    aarch64 | arm64) _smp_arch=linux_arm64 ;; \
    *) _smp_arch=linux_64bit ;; \
    esac && \
    curl -fsSL -o /tmp/session-manager-plugin.rpm \
    "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/${_smp_arch}/session-manager-plugin.rpm" && \
    yum install -y /tmp/session-manager-plugin.rpm && \
    rm -f /tmp/session-manager-plugin.rpm && \
    yum clean all && \
EOF
  printf '    %s\n' "$SMP_VERSION_CHECK"
}

build_custom_image() {
  _build_dockerfile="$1"
  _build_pkgs="$2"

  image_exists "$IMAGE" && return 0

  echo "Building custom image: $IMAGE" >&2
  [ -n "$_build_pkgs" ] && echo "Installing packages: $_build_pkgs" >&2
  printf "%s\n" "$_build_dockerfile" | docker build --pull -t "$IMAGE" - >&2
}

determine_image() {
  _det_file_pkgs=""
  [ -n "$PACKAGE_FILE" ] && _det_file_pkgs=$(read_packages_from_file "$PACKAGE_FILE")
  _det_all_pkgs="$PACKAGES $_det_file_pkgs"
  _det_sorted_pkgs=$(merge_and_sort_packages "$_det_all_pkgs")
  _det_sorted_pkgs=$(printf "%s" "$_det_sorted_pkgs" | sed 's/[[:space:]]*$//')
  validate_package_names "$_det_sorted_pkgs"
  _det_dockerfile=$(create_dockerfile "$_det_sorted_pkgs")
  IMAGE=$(generate_image_name "$_det_dockerfile")
  build_custom_image "$_det_dockerfile" "$_det_sorted_pkgs"
}

is_aws_cli_builtin() {
  test "$1" = "aws" || test "$1" = "aws_completer" || test "$1" = "session-manager-plugin"
}

try_readlink_f() {
  _try_target="$1"
  command -v readlink >/dev/null 2>&1 || return 1
  readlink -f "$_try_target" 2>/dev/null
}

resolve_link_target() {
  _link_curr="$1"
  _link_target="$2"

  case "$_link_target" in
  /*) printf "%s" "$_link_target" ;;
  *) printf "%s/%s" "$(dirname "$_link_curr")" "$_link_target" ;;
  esac
}

canonicalize_path() {
  _canon_path="$1"
  [ ! -e "$_canon_path" ] && return 1

  (
    cd -P "$(dirname "$_canon_path")" >/dev/null 2>&1 || exit 1
    printf "%s/%s" "$(pwd -P)" "$(basename "$_canon_path")"
  )
}

resolve_symlink_manually() {
  _rsm_curr="$1"
  _rsm_depth=40

  while [ "$_rsm_depth" -gt 0 ]; do
    if [ ! -L "$_rsm_curr" ]; then
      canonicalize_path "$_rsm_curr"
      return $?
    fi

    _rsm_target=$(readlink "$_rsm_curr")
    _rsm_curr=$(resolve_link_target "$_rsm_curr" "$_rsm_target")
    _rsm_depth=$((_rsm_depth - 1))
  done

  return 1
}

resolve_symlink() {
  _res_target="$1"
  if _res_resolved=$(try_readlink_f "$_res_target"); then
    printf "%s" "$_res_resolved"
    return 0
  fi

  resolve_symlink_manually "$_res_target"
}

find_command_path() {
  [ -d "$CMD" ] && return 1

  if [ -f "./$CMD" ] && [ -x "./$CMD" ]; then
    printf "%s" "$(pwd)/$CMD"
    return 0
  fi

  _find_cmd_loc=$(command -v "$CMD" 2>/dev/null || true)
  if [ -n "$_find_cmd_loc" ]; then
    printf "%s" "$_find_cmd_loc"
    return 0
  fi

  return 1
}

resolve_command_location() {
  CMD_PATH=""
  CMD_MOUNT_DIR=""

  if is_aws_cli_builtin "$CMD"; then
    CMD_PATH="$CMD"
    return 0
  fi

  _rcl_found=$(find_command_path) || error_exit "Command '$CMD' does not exist or is not an executable file"
  _rcl_resolved=$(resolve_symlink "$_rcl_found") || error_exit "Failed to resolve symlink for '$_rcl_found'"
  CMD_PATH="$_rcl_resolved"
  [ -e "$CMD_PATH" ] && CMD_MOUNT_DIR="$(dirname "$CMD_PATH")"
}

GLOBAL_OPTS_WITH_VALUE=" --profile --region --output --endpoint-url --ca-bundle --cli-read-timeout --cli-connect-timeout --color --query --cli-binary-format "
readonly GLOBAL_OPTS_WITH_VALUE

classify_aws_command() {
  AWS_SERVICE=""
  AWS_OPERATION=""
  _cac_skip_next=0

  for _cac_arg in "$@"; do
    if [ "$_cac_skip_next" -eq 1 ]; then
      _cac_skip_next=0
      continue
    fi

    case "$_cac_arg" in
    --*=*) continue ;;
    --*)
      case "$GLOBAL_OPTS_WITH_VALUE" in
      *" $_cac_arg "*) _cac_skip_next=1 ;;
      esac
      continue
      ;;
    -*) continue ;;
    *)
      if [ -z "$AWS_SERVICE" ]; then
        AWS_SERVICE="$_cac_arg"
      elif [ -z "$AWS_OPERATION" ]; then
        AWS_OPERATION="$_cac_arg"
        break
      fi
      ;;
    esac
  done
}

has_device_code_flag() {
  for _hdc_arg in "$@"; do
    case "$_hdc_arg" in
    --use-device-code) return 0 ;;
    esac
  done
  return 1
}

requested_profile() {
  _rp_profile=""

  while [ $# -gt 0 ]; do
    case "$1" in
    --profile)
      _rp_profile="${2:-}"
      break
      ;;
    --profile=*)
      _rp_profile="${1#--profile=}"
      break
      ;;
    esac
    shift
  done

  printf "%s" "${_rp_profile:-${AWS_PROFILE:-default}}"
}

# profile_uses_sso_or_role <config> <profile>
profile_uses_sso_or_role() {
  awk -v long="[profile $2]" -v short="[$2]" '/^\[/ { s = index($0, long) == 1 ? "long" : index($0, short) == 1 ? "short" : ""; seen[s] = 1; next } /^(sso_|role_arn)/ { hit[s] = 1 } END { exit !(("long" in seen) ? hit["long"] : hit["short"]) }' "$1"
}

profile_needs_write_access() {
  [ "$CMD" != "aws" ] && return 1
  [ ! -d "$HOME/.aws" ] && return 1

  _pnw_config="${AWS_CONFIG_FILE:-$HOME/.aws/config}"
  [ ! -f "$_pnw_config" ] && return 1

  _pnw_profile=$(requested_profile "$@")
  profile_uses_sso_or_role "$_pnw_config" "$_pnw_profile"
}

needs_aws_dir_writable() {
  [ "$CMD" != "aws" ] && return 1

  case "$AWS_SERVICE" in
  configure)
    case "$AWS_OPERATION" in
    "" | set | sso | sso-session | import) return 0 ;;
    esac
    ;;
  sso)
    case "$AWS_OPERATION" in
    login | logout) return 0 ;;
    esac
    ;;
  esac

  profile_needs_write_access "$@" && return 0

  return 1
}

needs_host_network() {
  [ "$CMD" != "aws" ] && return 1

  has_device_code_flag "$@" && return 1

  case "$AWS_SERVICE" in
  configure)
    test "$AWS_OPERATION" = "sso" && return 0
    ;;
  sso)
    test "$AWS_OPERATION" = "login" && return 0
    ;;
  esac

  return 1
}

should_allocate_tty() {
  case "$TTY_MODE" in
  always) return 0 ;;
  never) return 1 ;;
  *) [ -t 0 ] && [ -t 1 ] ;;
  esac
}

determine_aws_dir_mode() {
  case "$AWS_DIR_MODE" in
  ro | rw)
    printf "%s" "$AWS_DIR_MODE"
    return 0
    ;;
  esac

  if needs_aws_dir_writable "$@"; then
    printf "rw"
  else
    printf "ro"
  fi
}

cmd_mount_shadowed_by_pwd() {
  _cmsp_pwd_mode="$1"

  [ -z "$CMD_MOUNT_DIR" ] && return 1
  [ "$_cmsp_pwd_mode" = "off" ] && return 1

  [ "$CMD_MOUNT_DIR" = "$(pwd)" ] && return 0

  if [ "$_cmsp_pwd_mode" = "rw" ]; then
    case "$CMD_MOUNT_DIR" in
    "$(pwd)"/*) return 0 ;;
    esac
  fi

  return 1
}

check_dependencies() {
  command -v docker >/dev/null 2>&1 || error_exit "docker is required but not found"
}

# list_volume_specs <aws-dir-mode>
list_volume_specs() {
  [ -d "$HOME/.aws" ] && printf '%s:/root/.aws:%s\n' "$HOME/.aws" "$1"
  [ -n "$MOUNTS" ] && printf '%s\n' "$MOUNTS"
  if [ -n "$CMD_MOUNT_DIR" ] && ! cmd_mount_shadowed_by_pwd "$PWD_MODE"; then
    printf '%s:%s:ro\n' "$CMD_MOUNT_DIR" "$CMD_MOUNT_DIR"
  fi
  [ "$PWD_MODE" = "off" ] || printf '%s:%s:%s\n' "$(pwd)" "$(pwd)" "$PWD_MODE"
}

list_forwarded_env() {
  awk 'BEGIN { for (n in ENVIRON) if (n ~ /^LC_[A-Za-z0-9_]*$/ || (n ~ /^(AWS_[A-Za-z0-9_]*|TERM|COLUMNS|LINES|COLORTERM|PAGER|LANG)$/ && ENVIRON[n] != "")) print n }'
}

run_container() {
  _rc_aws_dir_mode=$(determine_aws_dir_mode "$@")
  _rc_volumes=$(list_volume_specs "$_rc_aws_dir_mode")
  _rc_env_names=$(list_forwarded_env)

  # Not in a command substitution, where stdout is never a terminal.
  _rc_tty_flags="-i"
  should_allocate_tty && _rc_tty_flags="-it"

  _rc_host_network=0
  needs_host_network "$@" && _rc_host_network=1

  set -- -w "$(pwd)" "$IMAGE" "$CMD_PATH" "$@"

  while IFS= read -r _rc_volume; do
    [ -n "$_rc_volume" ] && set -- -v "$_rc_volume" "$@"
  done <<EOF
$_rc_volumes
EOF

  [ "$_rc_host_network" -eq 1 ] && set -- --network host "$@"

  while IFS= read -r _rc_env_name; do
    [ -n "$_rc_env_name" ] && set -- -e "$_rc_env_name" "$@"
  done <<EOF
$_rc_env_names
EOF

  exec docker run "$_rc_tty_flags" --rm --entrypoint= "$@"
}

main() {
  parse_options "$@"
  shift "$OPTIONS_END"
  [ $# -gt 0 ] || error_exit "No command specified"
  CMD="$1"
  shift

  validate_parameters
  check_dependencies
  determine_image
  resolve_command_location
  classify_aws_command "$@"
  run_container "$@"
}

main "$@"
