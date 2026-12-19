#!/bin/sh

# The go-sqlcmd release pinned in rdsclient.sh is the latest one. Needs gh and
# network access, so tests/run.sh does not run it. Exits 1 when a newer release
# exists and 2 when the pin or the release cannot be read.

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly SCRIPT_DIR
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly REPO_DIR
readonly LATEST_RELEASE="repos/microsoft/go-sqlcmd/releases/latest"

fail() {
  printf 'check-pins.sh: %s\n' "$1" >&2
  exit 2
}

require_tools() {
  for _require_tool in "$@"; do
    command -v "$_require_tool" >/dev/null 2>&1 || fail "$_require_tool is required but not found"
  done
}

pinned_version() {
  sed -n 's/^readonly SQLCMD_VERSION="\([^"]*\)"$/\1/p' "$REPO_DIR/rdsclient.sh"
}

# asset_digest <release-json> <asset-name>
asset_digest() {
  printf '%s' "$1" | jq -r --arg name "$2" '.assets[] | select(.name == $name) | .digest // empty | ltrimstr("sha256:")'
}

# report_newer <pinned> <latest> <release-json>
report_newer() {
  _report_amd64=$(asset_digest "$3" "sqlcmd-linux-amd64.tar.bz2") || fail "cannot read the release assets"
  _report_arm64=$(asset_digest "$3" "sqlcmd-linux-arm64.tar.bz2") || fail "cannot read the release assets"
  if [ -z "$_report_amd64" ] || [ -z "$_report_arm64" ]; then
    fail "release $2 lacks a Linux tarball digest"
  fi

  printf 'go-sqlcmd: %s -> %s available\n' "$1" "$2"
  printf '  SQLCMD_VERSION="%s"\n' "$2"
  printf '  SQLCMD_SHA256_AMD64="%s"\n' "$_report_amd64"
  printf '  SQLCMD_SHA256_ARM64="%s"\n' "$_report_arm64"
}

main() {
  require_tools gh jq
  _main_pinned=$(pinned_version) || fail "cannot read rdsclient.sh"
  [ -n "$_main_pinned" ] || fail "SQLCMD_VERSION not found in rdsclient.sh"

  _main_release=$(gh api "$LATEST_RELEASE") || fail "cannot read $LATEST_RELEASE"
  _main_latest=$(printf '%s' "$_main_release" | jq -r '.tag_name // empty | ltrimstr("v")') ||
    fail "cannot parse $LATEST_RELEASE"
  [ -n "$_main_latest" ] || fail "$LATEST_RELEASE has no tag name"

  if [ "$_main_pinned" = "$_main_latest" ]; then
    printf 'go-sqlcmd: %s (up to date)\n' "$_main_pinned"
    return 0
  fi

  report_newer "$_main_pinned" "$_main_latest" "$_main_release"
  exit 1
}

main "$@"
