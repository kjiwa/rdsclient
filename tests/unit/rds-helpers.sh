#!/bin/sh

# Unit tests for rdsclient.sh: the database listing, authentication type
# resolution, and terminal restoration.

# The sourced script reads the globals and calls the stubs set here.
# shellcheck disable=SC2034,SC2317,SC2329

set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
FIXTURES_DIR="$SCRIPT_DIR/../fixtures/rds"
# shellcheck source=../lib/harness.sh
. "$SCRIPT_DIR/../lib/harness.sh"
# shellcheck source=../lib/extract.sh
. "$SCRIPT_DIR/../lib/extract.sh"

export PATH="$SCRIPT_DIR/../stubs:$PATH"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rds-helpers.XXXXXX")"
remove_work_dir() {
  rm -rf "$WORK_DIR"
}
trap remove_work_dir EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

load_script_functions "$REPO_DIR/rdsclient.sh" "$WORK_DIR/functions.sh"
# shellcheck source=/dev/null
. "$WORK_DIR/functions.sh"
trap remove_work_dir EXIT

# list_fixtures <instances-fixture> <clusters-fixture> [tag-value]
# Runs the listing step in a subshell and prints DATABASE_LIST.
list_fixtures() (
  FIXTURE_DB_INSTANCES="$1"
  FIXTURE_DB_CLUSTERS="$2"
  export FIXTURE_DB_INSTANCES FIXTURE_DB_CLUSTERS
  if [ -n "${3:-}" ]; then
    accumulate_tags Environment "$3"
  fi
  query_databases 2>/dev/null
  printf '%s\n' "$DATABASE_LIST"
)

field() {
  printf '%s\n' "$1" | cut -d "$FIELD_SEPARATOR" -f"$2"
}

printf '{"DBInstances":[]}' >"$WORK_DIR/no_instances.json"
printf '{"DBClusters":[]}' >"$WORK_DIR/no_clusters.json"
clusters="$FIXTURES_DIR/clusters_mixed.json"

# --- listing: tags are data, not program text ---

run_capture list_fixtures "$FIXTURES_DIR/instances_basic.json" "$clusters" 'x" or true or "'
assert_false "listing: a tag value holding jq syntax matches nothing" "$RUN_STATUS"
assert_not_contains "listing: injected tag value selects no rows" "$RUN_STDOUT" "standalone-postgres"

tagged=$(list_fixtures "$FIXTURES_DIR/instances_basic.json" "$clusters" production)
assert_eq "listing: tag filter keeps matching rows" "4" "$(count_lines "$tagged")"

# --- listing: rows ---

rows=$(list_fixtures "$FIXTURES_DIR/instances_unlistable.json" "$WORK_DIR/no_clusters.json")
assert_not_contains "listing: an instance without an endpoint is dropped" "$rows" "creating-postgres"
assert_not_contains "listing: an engine without a client is dropped" "$rows" "warehouse-db2"
assert_eq "listing: the connectable instance remains" "ready-mariadb" "$(field "$rows" 1)"
assert_eq "listing: mariadb connects with mysql" "mysql" "$(field "$rows" 10)"

all=$(list_fixtures "$FIXTURES_DIR/instances_basic.json" "$clusters")
assert_eq "listing: instance, aurora writer and reader, multi-az writer" "4" "$(count_lines "$all")"
assert_eq "listing: every row has ten fields" "" \
  "$(printf '%s\n' "$all" | awk -F "$FIELD_SEPARATOR" 'NF != 10')"
assert_not_contains "listing: docdb is excluded" "$all" "docdb"
assert_not_contains "listing: neptune is excluded" "$all" "neptune"
instance=$(printf '%s\n' "$all" | sed -n 1p)
assert_eq "listing: instances come first" "standalone-postgres" "$(field "$instance" 1)"
assert_eq "listing: instance kind" "rds" "$(field "$instance" 4)"
assert_eq "listing: missing DBName is empty" "" "$(field "$instance" 6)"
assert_eq "listing: postgres connects with psql" "psql" "$(field "$instance" 10)"
assert_contains "listing: writer precedes reader" "$(field "$(printf '%s\n' "$all" | sed -n 2p)" 3)" ".cluster-abc123"
assert_contains "listing: reader follows writer" "$(field "$(printf '%s\n' "$all" | sed -n 3p)" 3)" ".cluster-ro-abc123"

secret=$(list_fixtures "$FIXTURES_DIR/instances_with_secret.json" "$WORK_DIR/no_clusters.json")
assert_contains "listing: secret ARN is captured" "$(field "$secret" 9)" "arn:aws:secretsmanager"
assert_eq "listing: IAM disabled is captured" "false" "$(field "$secret" 8)"

writer=$(
  ENDPOINT_TYPE=writer
  list_fixtures "$WORK_DIR/no_instances.json" "$clusters"
)
assert_eq "listing: writer endpoint type" "2" "$(count_lines "$writer")"
assert_not_contains "listing: writer excludes reader endpoint" "$writer" "cluster-ro-abc123"

reader=$(
  ENDPOINT_TYPE=reader
  list_fixtures "$WORK_DIR/no_instances.json" "$clusters"
)
assert_eq "listing: reader skips clusters without a reader" "1" "$(count_lines "$reader")"

# --- authentication type precedence ---

# resolved_auth <client> <-a> <-u> <iam-enabled> <secret-arn>
resolved_auth() (
  CLIENT="$1"
  AUTH_TYPE="$2"
  DB_USER="$3"
  IAM_ENABLED="$4"
  SECRET_ARN="$5"
  resolve_auth_type 2>/dev/null
  printf '%s' "$AUTH_TYPE"
)

assert_eq "auth: -a wins" "secret" "$(resolved_auth psql secret bob true arn)"
assert_eq "auth: -u means manual" "manual" "$(resolved_auth psql "" bob true arn)"
assert_eq "auth: then IAM" "iam" "$(resolved_auth psql "" "" true arn)"
assert_eq "auth: then secret" "secret" "$(resolved_auth psql "" "" false arn)"
assert_eq "auth: then manual" "manual" "$(resolved_auth psql "" "" false "")"

# --- sqlcmd image: every build input is in the Dockerfile text ---

dockerfile=$(create_sqlcmd_dockerfile)
assert_contains "sqlcmd dockerfile: names the base image" "$dockerfile" "FROM $SQLCMD_BASE_IMAGE"
assert_contains "sqlcmd dockerfile: passes the version as a build argument" "$dockerfile" "ARG SQLCMD_VERSION=\"$SQLCMD_VERSION\""
assert_contains "sqlcmd dockerfile: holds the amd64 checksum" "$dockerfile" "ARG SQLCMD_SHA256_AMD64=\"$SQLCMD_SHA256_AMD64\""
assert_contains "sqlcmd dockerfile: holds the arm64 checksum" "$dockerfile" "ARG SQLCMD_SHA256_ARM64=\"$SQLCMD_SHA256_ARM64\""
assert_contains "sqlcmd dockerfile: matches amd64 by name" "$dockerfile" "x86_64 | amd64) _sqlcmd_arch=amd64"
assert_contains "sqlcmd dockerfile: refuses an architecture without a release" "$dockerfile" ">&2; exit 1 ;;"
assert_eq "sqlcmd checksums: two distinct sha256 values" "2" \
  "$(printf '%s\n' "$SQLCMD_SHA256_AMD64" "$SQLCMD_SHA256_ARM64" | sort -u | grep -c -E '^[0-9a-f]{64}$')"

# --- an interrupted password prompt restores terminal echo ---

set +e
(
  set -e
  trap cleanup EXIT
  stty() { printf '%s\n' "$*" >>"$WORK_DIR/stty.log"; }
  read() { exit 130; }
  read_password
) >/dev/null 2>&1
set -e
assert_eq "cleanup: restores echo after an interrupted prompt" "echo" "$(tail -n 1 "$WORK_DIR/stty.log")"

# --- a manual password keeps its surrounding spaces ---

sed 's| </dev/tty||' "$WORK_DIR/functions.sh" >"$WORK_DIR/notty.sh"
password=$(printf '  pa ss  \n' | sh -c '. "$1"; stty() { :; }; read_password 2>/dev/null
  printf "[%s]" "$FINAL_PASSWORD"' sh "$WORK_DIR/notty.sh")
assert_eq "read_password: leading and trailing spaces survive" "[  pa ss  ]" "$password"

test_summary
