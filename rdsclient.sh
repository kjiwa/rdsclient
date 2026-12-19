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

# --- BEGIN SHARED: field_separator ---
# Tab is IFS whitespace, so `read` drops an empty tab-separated field.
FIELD_SEPARATOR=$(printf '\037')
# shellcheck disable=SC2034
readonly FIELD_SEPARATOR
# --- END SHARED: field_separator ---

readonly POSTGRES_IMAGE="postgres:alpine"
readonly MYSQL_IMAGE="mysql:latest"
readonly ORACLE_IMAGE="ghcr.io/oracle/oraclelinux9-instantclient:23"
# The only platform the Oracle image is published for; other hosts emulate it.
readonly ORACLE_PLATFORM="linux/amd64"
readonly SQLCMD_BASE_IMAGE="alpine:latest"
readonly SQLCMD_VERSION="1.11.0"
readonly SQLCMD_SHA256_AMD64="2e41111d2e00782d50b9f8887bf603890af1e85e308708703e4ce27dc3c410e7"
readonly SQLCMD_SHA256_ARM64="9e8540e7d8e6d9941a73846b7cf9bbbe20d20b2abb9b0f0fa43fdc35ea9f157f"

# Fields: id, engine, endpoint, kind, port, database, master user, IAM enabled,
# secret ARN, client.
# shellcheck disable=SC2016
readonly DATABASE_ROWS_JQ='
  def clients: {
    "postgres": "psql", "aurora-postgresql": "psql",
    "mysql": "mysql", "aurora-mysql": "mysql", "mariadb": "mysql",
    "oracle-ee": "sqlplus", "oracle-ee-cdb": "sqlplus",
    "oracle-se2": "sqlplus", "oracle-se2-cdb": "sqlplus",
    "sqlserver-ee": "sqlcmd", "sqlserver-se": "sqlcmd",
    "sqlserver-ex": "sqlcmd", "sqlserver-web": "sqlcmd"
  };
  def tagged:
    [.TagList[]? | {Key, Value}] as $have
    | all($tags[]; . as $tag | any($have[]; . == $tag));
  def row($id; $endpoint; $kind; $port; $database):
    select(($endpoint // "") != "" and clients[.Engine] != null)
    | [$id, .Engine, $endpoint, $kind, ($port // "" | tostring),
       ($database // ""), (.MasterUsername // ""),
       (if .IAMDatabaseAuthenticationEnabled then "true" else "false" end),
       (.MasterUserSecret.SecretArn // ""), clients[.Engine]]
    | join($separator);
  def cluster_row($endpoint):
    row(.DBClusterIdentifier; $endpoint; "cluster"; .Port; .DatabaseName);
  (.DBInstances // [] | sort_by(.DBInstanceIdentifier)[]
    | select((.DBClusterIdentifier // "") == "" and tagged)
    | row(.DBInstanceIdentifier; .Endpoint.Address; "rds"; .Endpoint.Port; .DBName)),
  (.DBClusters // [] | sort_by(.DBClusterIdentifier)[]
    | select(tagged)
    | (select($endpoint_type != "reader") | cluster_row(.Endpoint)),
      (select($endpoint_type != "writer") | cluster_row(.ReaderEndpoint)))'

# Set by parse_options.
ENDPOINT_TYPE=""
AUTH_TYPE=""
TAG_KEYS=""
TAG_VALUES=""
TAG_COUNT=0
PARSED_KEY=""
PARSED_VALUE=""
DB_USER=""
SSL_MODE="true"
SELECTOR=""
SQL_COMMAND=""

# Set by get_tag_at_index.
TAG_KEY_AT_INDEX=""
TAG_VALUE_AT_INDEX=""

# Set by query_databases.
DATABASE_LIST=""

# Set by load_selected_database.
DB_IDENTIFIER=""
ENDPOINT=""
PORT=""
DB_NAME=""
MASTER_USER=""
IAM_ENABLED=""
SECRET_ARN=""
CLIENT=""

# Set by authenticate.
ECHO_DISABLED=0
FINAL_USER=""
FINAL_PASSWORD=""

# Set by connect_database.
CONTAINER_NAME=""

usage() {
  _usage_exit_code="${1:-1}"

  cat >&2 <<EOF
Usage: $0 [OPTIONS]

Optional:
  -t TAG=VALUE      Tag filter (can be specified multiple times for AND logic)
  -i INDEX|ID       Select database by 1-based list index or identifier
  -e ENDPOINT_TYPE  Aurora/cluster endpoint type (reader or writer)
  -a AUTH_TYPE      Authentication type (iam, secret, or manual)
  -c SQL            Run SQL non-interactively and exit (not for Oracle)
  -u DB_USER        Database user (sets auth to manual unless -a is also given)
  -s SSL_MODE       Use SSL connection (true or false, default: true)
  -h                Show this help message

Environment Variables:
  AWS_PROFILE              AWS profile
  AWS_REGION               AWS region
  AWS_DEFAULT_REGION       AWS region fallback if AWS_REGION not set
  AWS_ACCESS_KEY_ID        AWS access key ID
  AWS_SECRET_ACCESS_KEY    AWS secret access key
  AWS_SESSION_TOKEN        AWS session token for temporary credentials

Profile and region are resolved by the AWS CLI itself from the environment
variables above or from ~/.aws/config; this tool passes no --profile or
--region flags.

Examples:
  $0
  $0 -t Environment=prod
  $0 -t Environment=prod -t Application=api -a iam
  $0 -t Environment=staging -e writer
  $0 -t Environment=prod -i my-database
  $0 -t Environment=prod -i 1 -a iam -c "select now()"
  $0 -u myuser -a manual
  $0 -t Environment=dev -s false
EOF
  exit "$_usage_exit_code"
}

# --- BEGIN SHARED: error_exit ---
error_exit() {
  printf "ERROR: %s\n" "$1" >&2
  exit 1
}
# --- END SHARED: error_exit ---

cleanup() {
  if [ "$ECHO_DISABLED" -eq 1 ]; then
    stty echo 2>/dev/null || true
  fi
  if [ -n "$CONTAINER_NAME" ]; then
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
}

# --- BEGIN SHARED: trim_whitespace ---
trim_whitespace() {
  printf "%s" "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}
# --- END SHARED: trim_whitespace ---

read_password() {
  printf "Enter database password: " >&2
  ECHO_DISABLED=1
  stty -echo 2>/dev/null || true
  IFS= read -r FINAL_PASSWORD </dev/tty
  stty echo 2>/dev/null || true
  ECHO_DISABLED=0
  printf "\n" >&2

  [ -n "$FINAL_PASSWORD" ] || error_exit "Password cannot be empty"
}

# --- BEGIN SHARED: parse_tag_argument ---
parse_tag_argument() {
  _parse_arg="$1"

  case "$_parse_arg" in
  *=*)
    PARSED_KEY="${_parse_arg%%=*}"
    PARSED_VALUE="${_parse_arg#*=}"
    ;;
  *)
    PARSED_KEY=""
    PARSED_VALUE=""
    ;;
  esac
}
# --- END SHARED: parse_tag_argument ---

# --- BEGIN SHARED: validate_tag_format ---
validate_tag_format() {
  _val_original="$1"
  _val_key="$2"
  _val_value="$3"

  [ -z "$_val_key" ] && error_exit "Invalid tag format '$_val_original': must contain '=' character"

  _val_trimmed_key=$(trim_whitespace "$_val_key")
  [ -z "$_val_trimmed_key" ] && error_exit "Invalid tag format '$_val_original': key cannot be empty"
  case "$_val_trimmed_key" in
  *[\$\`\\\"\']*) error_exit "Invalid tag format '$_val_original': key contains unsafe characters" ;;
  esac

  _val_trimmed_value=$(trim_whitespace "$_val_value")
  [ -z "$_val_trimmed_value" ] && error_exit "Invalid tag format '$_val_original': value cannot be empty"
  case "$_val_trimmed_value" in
  *[\$\`\\\"\']*) error_exit "Invalid tag format '$_val_original': value contains unsafe characters" ;;
  esac

  PARSED_KEY="$_val_trimmed_key"
  PARSED_VALUE="$_val_trimmed_value"
}
# --- END SHARED: validate_tag_format ---

# --- BEGIN SHARED: accumulate_tags ---
accumulate_tags() {
  _acc_key="$1"
  _acc_value="$2"

  if [ -z "$TAG_KEYS" ]; then
    TAG_KEYS="$_acc_key"
    TAG_VALUES="$_acc_value"
  else
    TAG_KEYS="$TAG_KEYS
$_acc_key"
    TAG_VALUES="$TAG_VALUES
$_acc_value"
  fi

  TAG_COUNT=$((TAG_COUNT + 1))
}
# --- END SHARED: accumulate_tags ---

# --- BEGIN SHARED: get_tag_at_index ---
get_tag_at_index() {
  _get_idx="$1"
  TAG_KEY_AT_INDEX=$(printf "%s" "$TAG_KEYS" | sed -n "${_get_idx}p")
  TAG_VALUE_AT_INDEX=$(printf "%s" "$TAG_VALUES" | sed -n "${_get_idx}p")
}
# --- END SHARED: get_tag_at_index ---

parse_options() {
  while getopts "e:a:t:i:c:u:s:h" _parse_opt; do
    case "$_parse_opt" in
    e) ENDPOINT_TYPE="$OPTARG" ;;
    a) AUTH_TYPE="$OPTARG" ;;
    t)
      parse_tag_argument "$OPTARG"
      validate_tag_format "$OPTARG" "$PARSED_KEY" "$PARSED_VALUE"
      accumulate_tags "$PARSED_KEY" "$PARSED_VALUE"
      ;;
    i)
      [ -n "$OPTARG" ] || error_exit "Selector cannot be empty"
      SELECTOR="$OPTARG"
      ;;
    c)
      [ -n "$OPTARG" ] || error_exit "SQL command cannot be empty"
      SQL_COMMAND="$OPTARG"
      ;;
    u) DB_USER="$OPTARG" ;;
    s) SSL_MODE="$OPTARG" ;;
    h) usage 0 ;;
    *) usage ;;
    esac
  done

  shift $((OPTIND - 1))
  [ $# -gt 0 ] && error_exit "Unexpected argument: $1"

  return 0
}

validate_endpoint_type() {
  [ -n "$ENDPOINT_TYPE" ] || return 0
  case "$ENDPOINT_TYPE" in
  reader | writer) ;;
  *) error_exit "Endpoint type must be: reader or writer" ;;
  esac
}

validate_auth_type() {
  [ -n "$AUTH_TYPE" ] || return 0
  case "$AUTH_TYPE" in
  iam | secret | manual) ;;
  *) error_exit "Authentication type must be: iam, secret, or manual" ;;
  esac
}

validate_ssl_mode() {
  case "$SSL_MODE" in
  true | false) ;;
  *) error_exit "SSL mode must be: true or false" ;;
  esac
}

validate_database_selector() {
  [ -n "$SELECTOR" ] || return 0
  printf "%s" "$SELECTOR" | grep -Eq '^([0-9]+|[A-Za-z][A-Za-z0-9-]*)$' ||
    error_exit "Selector must be a list index or a database identifier: $SELECTOR"
}

validate_parameters() {
  validate_database_selector
  validate_endpoint_type
  validate_auth_type
  validate_ssl_mode
}

check_dependencies() {
  for _check_tool in aws jq docker; do
    command -v "$_check_tool" >/dev/null 2>&1 || error_exit "'$_check_tool' is required but not found"
  done
}

build_tags_json() {
  jq -nc --arg keys "$TAG_KEYS" --arg values "$TAG_VALUES" \
    '($values | split("\n")) as $v | [$keys | split("\n") | to_entries[] | {Key: .value, Value: $v[.key]}]'
}

# Reads describe-db-instances and describe-db-clusters responses on stdin.
list_database_rows() {
  _rows_tags=$(build_tags_json)
  jq -r --argjson tags "$_rows_tags" --arg endpoint_type "$ENDPOINT_TYPE" \
    --arg separator "$FIELD_SEPARATOR" "$DATABASE_ROWS_JQ"
}

build_tag_display_message() {
  if [ "$TAG_COUNT" -eq 0 ]; then
    printf "all databases"
    return
  fi

  if [ "$TAG_COUNT" -eq 1 ]; then
    get_tag_at_index 1
    printf "databases with %s=%s" "$TAG_KEY_AT_INDEX" "$TAG_VALUE_AT_INDEX"
    return
  fi

  printf "databases with %d tag filters" "$TAG_COUNT"
}

query_databases() {
  _query_msg=$(build_tag_display_message)
  printf "Searching for %s...\n" "$_query_msg" >&2

  _query_inst_json=$(AWSENV_TTY=never aws rds describe-db-instances --output json) ||
    error_exit "Failed to query RDS instances"
  _query_clust_json=$(AWSENV_TTY=never aws rds describe-db-clusters --output json) ||
    error_exit "Failed to query RDS clusters"

  DATABASE_LIST=$(printf "%s\n%s\n" "$_query_inst_json" "$_query_clust_json" | list_database_rows) ||
    error_exit "Failed to list databases"

  [ -n "$DATABASE_LIST" ] || error_exit "No databases found"
}

# --- BEGIN SHARED: count_lines ---
count_lines() {
  _count_text="$1"
  if [ -z "$_count_text" ]; then
    printf "0"
    return
  fi

  printf "%s\n" "$_count_text" | grep -c .
}
# --- END SHARED: count_lines ---

display_databases() {
  printf "\n" >&2
  _disp_db_i=1
  while IFS="$FIELD_SEPARATOR" read -r _disp_id _disp_engine _disp_endpoint _disp_kind _disp_rest; do
    [ -n "$_disp_id" ] || continue
    _disp_label="RDS"
    [ "$_disp_kind" != "cluster" ] || _disp_label="Cluster"
    printf "%d. [%s] %s (%s): %s\n" "$_disp_db_i" "$_disp_label" "$_disp_id" "$_disp_engine" "$_disp_endpoint" >&2
    _disp_db_i=$((_disp_db_i + 1))
  done <<EOF
$DATABASE_LIST
EOF
  printf "\n" >&2
}

# --- BEGIN SHARED: read_user_selection ---
read_user_selection() {
  _rus_max="$1"
  _rus_noun="$2"

  while true; do
    printf "Select %s (1-%d): " "$_rus_noun" "$_rus_max" >&2
    read -r _rus_selection </dev/tty || exit 1

    case "$_rus_selection" in
    '' | *[!0-9]*)
      printf "ERROR: Invalid selection\n" >&2
      continue
      ;;
    esac

    if [ "$_rus_selection" -ge 1 ] && [ "$_rus_selection" -le "$_rus_max" ]; then
      printf "%s" "$_rus_selection"
      return 0
    fi

    printf "ERROR: Selection must be between 1 and %d\n" "$_rus_max" >&2
  done
}
# --- END SHARED: read_user_selection ---

# --- BEGIN SHARED: resolve_selection ---
resolve_selection() {
  _rs_ids="$1"
  _rs_count="$2"
  _rs_selector="$3"
  _rs_noun="$4"

  case "$_rs_selector" in
  *[!0-9]*)
    _rs_line=$(printf "%s\n" "$_rs_ids" | grep -n -x -F -- "$_rs_selector" | head -n 1 | cut -d: -f1)
    [ -n "$_rs_line" ] || error_exit "$_rs_noun '$_rs_selector' not found"
    printf "%s" "$_rs_line"
    return 0
    ;;
  esac

  if [ "$_rs_selector" -lt 1 ] || [ "$_rs_selector" -gt "$_rs_count" ]; then
    error_exit "$_rs_noun index $_rs_selector out of range (1-$_rs_count)"
  fi

  printf "%s" "$_rs_selector"
}
# --- END SHARED: resolve_selection ---

load_selected_database() {
  IFS="$FIELD_SEPARATOR" read -r DB_IDENTIFIER _load_engine ENDPOINT _load_kind \
    PORT DB_NAME MASTER_USER IAM_ENABLED SECRET_ARN CLIENT <<EOF
$1
EOF
}

select_database() {
  _select_db_count=$(count_lines "$DATABASE_LIST")

  if [ -n "$SELECTOR" ]; then
    _select_db_ids=$(printf "%s\n" "$DATABASE_LIST" | cut -d "$FIELD_SEPARATOR" -f1)
    _select_db_choice=$(resolve_selection "$_select_db_ids" "$_select_db_count" "$SELECTOR" "database")
  elif [ "$_select_db_count" -eq 1 ]; then
    printf "Connecting to database...\n" >&2
    _select_db_choice=1
  else
    display_databases
    _select_db_choice=$(read_user_selection "$_select_db_count" "database")
  fi

  _select_db_row=$(printf "%s\n" "$DATABASE_LIST" | sed -n "${_select_db_choice}p")
  load_selected_database "$_select_db_row"
}

report_selected_database() {
  [ -n "$PORT" ] || error_exit "Failed to retrieve database port"

  if [ -z "$MASTER_USER" ] && [ -z "$DB_USER" ]; then
    error_exit "Failed to retrieve master username. Specify username with -u"
  fi

  _report_db_name=""
  [ -z "$DB_NAME" ] || _report_db_name="/$DB_NAME"
  printf "Found database: %s (%s:%s%s)\n" "$DB_IDENTIFIER" "$ENDPOINT" "$PORT" "$_report_db_name" >&2
}

validate_client_options() {
  [ "$CLIENT" != "sqlplus" ] || [ -z "$SQL_COMMAND" ] ||
    error_exit "-c is not supported for Oracle (sqlplus prompts for the password)"
}

# sqlplus prompts for the password itself, so it takes no authentication type.
resolve_auth_type() {
  [ "$CLIENT" != "sqlplus" ] || return 0
  [ -z "$AUTH_TYPE" ] || return 0

  if [ -n "$DB_USER" ]; then
    AUTH_TYPE="manual"
    return 0
  fi

  printf "Auto-detecting authentication method...\n" >&2
  if [ "$IAM_ENABLED" = "true" ]; then
    AUTH_TYPE="iam"
  elif [ -n "$SECRET_ARN" ]; then
    AUTH_TYPE="secret"
  else
    AUTH_TYPE="manual"
  fi
}

authenticate_manual() {
  FINAL_USER="${DB_USER:-$MASTER_USER}"
  read_password
}

authenticate_iam() {
  printf "Generating IAM authentication token...\n" >&2

  FINAL_USER="${DB_USER:-$MASTER_USER}"
  _auth_token=$(AWSENV_TTY=never aws rds generate-db-auth-token \
    --hostname "$ENDPOINT" \
    --port "$PORT" \
    --username "$FINAL_USER" \
    --output text) || error_exit "Failed to generate IAM authentication token"

  [ -z "$_auth_token" ] && error_exit "Failed to generate IAM authentication token"
  FINAL_PASSWORD="$_auth_token"
}

authenticate_secret() {
  [ -z "$SECRET_ARN" ] && error_exit "No AWS Secrets Manager secret found for this database"

  printf "Retrieving credentials from AWS Secrets Manager...\n" >&2
  _auth_secret_val=$(AWSENV_TTY=never aws secretsmanager get-secret-value \
    --secret-id "$SECRET_ARN" \
    --query SecretString \
    --output text) || error_exit "Failed to retrieve secret from Secrets Manager"

  [ -z "$_auth_secret_val" ] && error_exit "Failed to retrieve secret from Secrets Manager"

  FINAL_USER=$(printf "%s" "$_auth_secret_val" | jq -r '.username // empty')
  FINAL_PASSWORD=$(printf "%s" "$_auth_secret_val" | jq -r '.password // empty')
  if [ -z "$FINAL_USER" ] || [ -z "$FINAL_PASSWORD" ]; then
    error_exit "Failed to parse credentials from Secrets Manager"
  fi

  return 0
}

authenticate() {
  if [ "$CLIENT" = "sqlplus" ]; then
    FINAL_USER="${DB_USER:-$MASTER_USER}"
    return 0
  fi

  case "$AUTH_TYPE" in
  manual) authenticate_manual ;;
  iam) authenticate_iam ;;
  secret) authenticate_secret ;;
  esac
}

run_client() {
  if [ -n "$SQL_COMMAND" ]; then
    docker run --rm --name "$CONTAINER_NAME" "$@"
  else
    docker run --rm -it --name "$CONTAINER_NAME" "$@"
  fi
}

connect_to_postgresql() {
  export PGPASSWORD="$FINAL_PASSWORD"
  set -- psql -h "$ENDPOINT" -p "$PORT" -U "$FINAL_USER" -d "${DB_NAME:-postgres}"
  [ -z "$SQL_COMMAND" ] || set -- "$@" -c "$SQL_COMMAND"

  set -- "$POSTGRES_IMAGE" "$@"
  [ "$SSL_MODE" = "false" ] || set -- -e PGSSLMODE=require "$@"

  run_client -e PGPASSWORD "$@"
}

connect_to_mysql() {
  export MYSQL_PWD="$FINAL_PASSWORD"
  set -- mysql -h "$ENDPOINT" -P "$PORT" -u "$FINAL_USER"
  [ -n "$DB_NAME" ] && set -- "$@" -D "$DB_NAME"
  [ "$SSL_MODE" = "true" ] && set -- "$@" --ssl-mode=REQUIRED
  # The server's IAM plugin takes the token as a cleartext password.
  [ "$AUTH_TYPE" = "iam" ] && set -- "$@" --enable-cleartext-plugin
  if [ -n "$SQL_COMMAND" ]; then
    set -- "$@" -e "$SQL_COMMAND"
  fi

  run_client -e MYSQL_PWD "$MYSQL_IMAGE" "$@"
}

connect_to_oracle() {
  # Oracle's DatabaseName maps to the connect descriptor's service name, so
  # unlike the other engines it cannot be defaulted or omitted.
  [ -z "$DB_NAME" ] && error_exit "Failed to retrieve Oracle service name (DatabaseName). Oracle requires it to connect"

  printf "sqlplus will prompt for the password interactively.\n" >&2
  run_client --platform "$ORACLE_PLATFORM" "$ORACLE_IMAGE" \
    sqlplus "$FINAL_USER@//$ENDPOINT:$PORT/$DB_NAME"
}

# --- BEGIN SHARED: hash_text ---
hash_text() {
  printf "%s" "$1" | cksum | awk '{print $1}'
}
# --- END SHARED: hash_text ---

# --- BEGIN SHARED: image_exists ---
image_exists() {
  docker image inspect "$1" >/dev/null 2>&1
}
# --- END SHARED: image_exists ---

# go-sqlcmd ships one tarball per architecture, so the build asks for the
# image's architecture, not the host's.
create_sqlcmd_dockerfile() {
  printf 'FROM %s\nARG SQLCMD_VERSION="%s"\nARG SQLCMD_SHA256_AMD64="%s"\nARG SQLCMD_SHA256_ARM64="%s"\n' \
    "$SQLCMD_BASE_IMAGE" "$SQLCMD_VERSION" "$SQLCMD_SHA256_AMD64" "$SQLCMD_SHA256_ARM64"
  cat <<'EOF'
RUN case "$(uname -m)" in \
    aarch64 | arm64) _sqlcmd_arch=arm64 _sqlcmd_sha256=$SQLCMD_SHA256_ARM64 ;; \
    x86_64 | amd64) _sqlcmd_arch=amd64 _sqlcmd_sha256=$SQLCMD_SHA256_AMD64 ;; \
    *) echo "go-sqlcmd has no build for $(uname -m)" >&2; exit 1 ;; \
    esac && \
    wget -q -O /tmp/sqlcmd.tar.bz2 \
    "https://github.com/microsoft/go-sqlcmd/releases/download/v${SQLCMD_VERSION}/sqlcmd-linux-${_sqlcmd_arch}.tar.bz2" && \
    printf '%s  /tmp/sqlcmd.tar.bz2\n' "$_sqlcmd_sha256" | sha256sum -c - && \
    tar -xjf /tmp/sqlcmd.tar.bz2 -C /usr/local/bin sqlcmd && \
    rm -f /tmp/sqlcmd.tar.bz2
EOF
}

# Prints the image name. Build output goes to stderr.
ensure_sqlcmd_image() {
  _ensure_dockerfile=$(create_sqlcmd_dockerfile)
  _ensure_tag=$(hash_text "$_ensure_dockerfile")
  _ensure_image="rdsclient-sqlcmd:$_ensure_tag"

  if ! image_exists "$_ensure_image"; then
    printf "Building SQL Server client image: %s\n" "$_ensure_image" >&2
    printf "%s\n" "$_ensure_dockerfile" | docker build --pull -t "$_ensure_image" - >&2 || return 1
  fi

  printf "%s" "$_ensure_image"
}

connect_to_sqlserver() {
  _sqlserver_image=$(ensure_sqlcmd_image) || error_exit "Failed to build the SQL Server client image"

  export SQLCMDPASSWORD="$FINAL_PASSWORD"
  set -- sqlcmd -S "$ENDPOINT,$PORT" -U "$FINAL_USER"
  [ -n "$DB_NAME" ] && set -- "$@" -d "$DB_NAME"

  # -C trusts the server certificate: the image holds no RDS certificate
  # authority.
  if [ "$SSL_MODE" = "true" ]; then
    set -- "$@" -N m -C
  else
    set -- "$@" -N o -C
  fi

  if [ -n "$SQL_COMMAND" ]; then
    set -- "$@" -b -Q "$SQL_COMMAND"
  fi

  run_client -e SQLCMDPASSWORD "$_sqlserver_image" "$@"
}

connect_database() {
  printf "Connecting to %s as %s...\n" "$DB_IDENTIFIER" "$FINAL_USER" >&2

  CONTAINER_NAME="dbclient-$$-$(date +%s%N 2>/dev/null || date +%s)"

  case "$CLIENT" in
  psql) connect_to_postgresql ;;
  mysql) connect_to_mysql ;;
  sqlplus) connect_to_oracle ;;
  sqlcmd) connect_to_sqlserver ;;
  esac
}

main() {
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  parse_options "$@"
  validate_parameters
  check_dependencies
  query_databases
  select_database
  report_selected_database
  validate_client_options
  resolve_auth_type
  authenticate
  connect_database
}

main "$@"
