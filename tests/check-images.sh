#!/bin/sh

# Every image the root scripts name resolves without a registry login, and the
# SQL Server client image builds and runs. Needs Docker and network access, so
# tests/run.sh does not run it. Exits 1 when a reference or the build fails and
# 2 when a registry gave no verdict.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly REPO_DIR
# shellcheck source=extract.sh
. "$SCRIPT_DIR/lib/extract.sh"
readonly REFERENCE_PATTERN='^(readonly )?[A-Z_]*IMAGE="[^"]+"'
readonly MANIFEST_TYPES='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
readonly ATTEMPTS=3
readonly RETRY_DELAY=10
readonly TIMEOUT=30

WORK_DIR=""
FAILURES=0
UNKNOWNS=0

cleanup() {
  [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
}

require_tools() {
  for _require_tool in "$@"; do
    command -v "$_require_tool" >/dev/null 2>&1 || {
      printf 'check-images.sh: %s is required but not found\n' "$_require_tool" >&2
      exit 1
    }
  done
}

# Prints "NAME reference" per image constant in the root scripts.
list_image_references() {
  _list_refs_lines=$(grep -h -o -E "$REFERENCE_PATTERN" "$REPO_DIR"/*.sh) || {
    printf 'check-images.sh: no image references found in %s\n' "$REPO_DIR" >&2
    return 1
  }
  printf '%s\n' "$_list_refs_lines" | sed -e 's/^readonly //' -e 's/="/ /' -e 's/"$//'
}

# manifest_url [registry/]repository[:tag]
manifest_url() {
  _url_repository="$1"
  _url_tag="latest"
  case "${_url_repository##*/}" in
  *:*)
    _url_tag="${_url_repository##*:}"
    _url_repository="${_url_repository%:*}"
    ;;
  esac

  _url_registry="registry-1.docker.io"
  case "$_url_repository" in
  *.*/* | *:*/* | localhost/*)
    _url_registry="${_url_repository%%/*}"
    _url_repository="${_url_repository#*/}"
    ;;
  */*) ;;
  *) _url_repository="library/$_url_repository" ;;
  esac

  printf 'https://%s/v2/%s/manifests/%s' "$_url_registry" "$_url_repository" "$_url_tag"
}

# head_manifest <url> [token]
# Prints the HTTP status, 000 when the registry did not answer. The response
# headers land in $WORK_DIR/headers.
head_manifest() {
  _head_url="$1"
  _head_token="${2:-}"
  set -- -s -o /dev/null -D "$WORK_DIR/headers" -w '%{http_code}' --max-time "$TIMEOUT" \
    -I -H "Accept: $MANIFEST_TYPES"
  [ -z "$_head_token" ] || set -- "$@" -H "Authorization: Bearer $_head_token"
  curl "$@" "$_head_url" || true
}

# Prints one field of the last response's Bearer challenge.
challenge_field() {
  tr -d '\r' <"$WORK_DIR/headers" | sed -n "s/^[Ww][Ww][Ww]-[Aa]uthenticate:.*$1=\"\([^\"]*\)\".*/\1/p"
}

# Asks for the pull token a registry grants without credentials. Prints the
# token endpoint's HTTP status; the token, if one came, lands in
# $WORK_DIR/token.
request_anonymous_token() {
  : >"$WORK_DIR/token"
  _token_realm=$(challenge_field realm)
  if [ -z "$_token_realm" ]; then
    printf '401'
    return 0
  fi

  _token_service=$(challenge_field service)
  _token_scope=$(challenge_field scope)
  _token_code=$(curl -s -o "$WORK_DIR/token.json" -w '%{http_code}' --max-time "$TIMEOUT" -G \
    --data-urlencode "service=$_token_service" --data-urlencode "scope=$_token_scope" \
    "$_token_realm") || true
  if [ "$_token_code" = "200" ]; then
    jq -r '.token // .access_token // empty' "$WORK_DIR/token.json" >"$WORK_DIR/token" 2>/dev/null || true
  fi
  printf '%s' "$_token_code"
}

# Prints the HTTP status of an anonymous request for the image's manifest: the
# token endpoint's when it issued no token, 000 when it answered without one.
manifest_status() {
  _status_url=$(manifest_url "$1")
  _status_code=$(head_manifest "$_status_url")
  if [ "$_status_code" != "401" ]; then
    printf '%s' "$_status_code"
    return 0
  fi

  _status_code=$(request_anonymous_token)
  _status_token=$(cat "$WORK_DIR/token")
  if [ -n "$_status_token" ]; then
    _status_code=$(head_manifest "$_status_url" "$_status_token")
  elif [ "$_status_code" = "200" ]; then
    _status_code="000"
  fi
  printf '%s' "$_status_code"
}

# A registry's refusal is a verdict; a rate limit or an outage is retried.
check_reference() {
  _check_ref_name="$1"
  _check_ref_image="$2"
  _check_ref_attempt=1
  while true; do
    _check_ref_code=$(manifest_status "$_check_ref_image")
    case "$_check_ref_code" in
    200)
      printf 'ok          %s %s\n' "$_check_ref_name" "$_check_ref_image"
      return 0
      ;;
    401 | 403 | 404)
      printf 'UNRESOLVED  %s %s (HTTP %s)\n' "$_check_ref_name" "$_check_ref_image" "$_check_ref_code"
      FAILURES=$((FAILURES + 1))
      return 0
      ;;
    esac
    [ "$_check_ref_attempt" -lt "$ATTEMPTS" ] || break
    _check_ref_attempt=$((_check_ref_attempt + 1))
    sleep "$RETRY_DELAY"
  done
  printf 'UNKNOWN     %s %s (HTTP %s after %d attempts)\n' \
    "$_check_ref_name" "$_check_ref_image" "$_check_ref_code" "$ATTEMPTS"
  UNKNOWNS=$((UNKNOWNS + 1))
}

check_references() {
  _check_refs_list=$(list_image_references) || exit 1
  while read -r _check_refs_name _check_refs_image; do
    [ -n "$_check_refs_name" ] || continue
    check_reference "$_check_refs_name" "$_check_refs_image"
  done <<EOF
$_check_refs_list
EOF
}

# Builds through rdsclient.sh's own function, in a subshell that holds its
# definitions.
check_sqlcmd_build() (
  load_script_functions "$REPO_DIR/rdsclient.sh" "$WORK_DIR/rdsclient.sh"
  # shellcheck source=/dev/null
  . "$WORK_DIR/rdsclient.sh"
  _check_build_image=$(ensure_sqlcmd_image) || exit 1
  _check_build_output=$(docker run --rm "$_check_build_image" sqlcmd --version) || exit 1
  case "$_check_build_output" in
  *"Version: v$SQLCMD_VERSION"*)
    printf 'ok          %s runs sqlcmd %s\n' "$_check_build_image" "$SQLCMD_VERSION"
    ;;
  *)
    printf '            %s does not report sqlcmd %s\n' "$_check_build_image" "$SQLCMD_VERSION"
    exit 1
    ;;
  esac
)

main() {
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  require_tools curl jq docker
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/check-images.XXXXXX")"

  check_references
  if ! check_sqlcmd_build; then
    printf 'FAILED      SQL Server client image build\n'
    FAILURES=$((FAILURES + 1))
  fi

  if [ "$FAILURES" -gt 0 ]; then
    printf 'check-images.sh: %d failure(s)\n' "$FAILURES"
    exit 1
  fi
  if [ "$UNKNOWNS" -gt 0 ]; then
    printf 'check-images.sh: %d reference(s) without a verdict\n' "$UNKNOWNS"
    exit 2
  fi
}

main "$@"
