#!/usr/bin/env bash
# Harklight Server self-host PostgreSQL management: preflight, setup, status,
# backup and restore. Packaged as bin/harklight-postgres.
#
# The PostgreSQL storage backend is opt-in and off by default. Nothing here is
# run by the package, the release installer or Server start; this command only
# acts when an operator invokes it, and it never edits server.env.
set -euo pipefail
umask 077

MIN_PG_MAJOR=16
TESTED_PG_MAJOR=16
DEFAULT_PORT=15432
ROLE=harklight
MIGRATOR=harklight_migrator
ADMIN_ROLE=harklight_admin
DBNAME=harklight
UNIT=harklight-postgres.service
SERVER_UNIT=harklight-server.service
BACKUP_FORMAT=1

usage() {
  cat >&2 <<'EOF'
usage: harklight-postgres COMMAND [options]

  preflight              check platform, PostgreSQL version, disk, port and data location
  setup                  create one dedicated local PostgreSQL cluster, role and database
  setup --resume FILE    verify or recover this install's recorded local setup
  setup --remote-url URL --password-file FILE --migrator-url URL --migrator-password-file FILE
                         use an operator-supplied empty PostgreSQL database instead
  apply-grants           give the runtime role its privileges on the migrated schema
  verify-roles           check the runtime role cannot own, alter or truncate anything
  status                 report the configured database, service and connection
  migrate --backup FILE  verify the original backup, create local PostgreSQL, copy the stopped store,
  migrate --resume DIR   resume the same owned destination and original backup,
                         validate, prepare ranks and stage identity material; never activates
  backup ARCHIVE         write one archive: stopped FORMAT32 installation, or configured PostgreSQL
  restore ARCHIVE        restore that archive (add --replace to overwrite existing data)

options:
  --root DIR             install root (default $HOME/.local/share/harklight-server)
  --state DIR            state directory (default ROOT/state)
  --pg-bin DIR           PostgreSQL binaries (default: pg_config, then /usr/lib/postgresql/*/bin)
  --port N               local cluster loopback port (default 15432)
  --min-free-mb N        override the disk requirement for preflight and setup
  --ca-file FILE         with --remote-url: server CA certificate
  --schema NAME          schema for apply-grants (default harklight)
  --no-service           run the local cluster with pg_ctl instead of a user service
                         (containers and tests; not supervised)
  --online               backup or restore while Harklight Server is running (not advised)
  --replace              restore over a database that already holds data
  --resume PATH          with migrate: its work directory; with setup: its setup journal
  --backup FILE          with migrate: verified stopped FORMAT32 archive made before setup
  --migration-bin PATH   with migrate: the importer executable (default: harklight-migration beside this command)
EOF
  exit 2
}

fail() {
  printf 'harklight-postgres: %s\n' "$1" >&2
  exit 1
}

note() { printf '%s\n' "$*"; }

cmd=${1:-}
[[ -n "$cmd" ]] || usage
shift

root="${HARKLIGHT_ROOT:-$HOME/.local/share/harklight-server}"
state=""
pg_bin="${HARKLIGHT_PG_BIN:-}"
port=$DEFAULT_PORT
min_free_mb=""
remote_url=""
password_file=""
migrator_url=""
migrator_password_file=""
schema=harklight
ca_file=""
use_service=1
online=0
replace=0
resume_dir=""
migration_bin=""
original_backup=""
positional=()
while (($#)); do
  case "$1" in
    --root) root=${2:?}; shift 2 ;;
    --state) state=${2:?}; shift 2 ;;
    --pg-bin) pg_bin=${2:?}; shift 2 ;;
    --port) port=${2:?}; shift 2 ;;
    --min-free-mb) min_free_mb=${2:?}; shift 2 ;;
    --remote-url) remote_url=${2:?}; shift 2 ;;
    --password-file) password_file=${2:?}; shift 2 ;;
    --ca-file) ca_file=${2:?}; shift 2 ;;
    --migrator-url) migrator_url=${2:?}; shift 2 ;;
    --migrator-password-file) migrator_password_file=${2:?}; shift 2 ;;
    --schema) schema=${2:?}; shift 2 ;;
    --no-service) use_service=0; shift ;;
    --online) online=1; shift ;;
    --replace) replace=1; shift ;;
    --resume) resume_dir=${2:?}; shift 2 ;;
    --backup) original_backup=${2:?}; shift 2 ;;
    --migration-bin) migration_bin=${2:?}; shift 2 ;;
    -h|--help) usage ;;
    --*) fail "unknown option $1" ;;
    *) positional+=("$1"); shift ;;
  esac
done

[[ "$root" = /* ]] || fail "--root must be an absolute path"
state=${state:-$root/state}
[[ "$state" = /* ]] || fail "--state must be an absolute path"
[[ "$port" =~ ^[0-9]+$ ]] && ((port >= 1024 && port <= 65535)) || fail "--port must be 1024-65535"
[[ -z "$min_free_mb" || "$min_free_mb" =~ ^[0-9]+$ ]] || fail "--min-free-mb must be a whole number"

pgroot="$root/postgres"
data_dir="$pgroot/data"
run_dir="$pgroot/run"
local_password_file="$pgroot/$ROLE.password"
env_file="$state/postgres.env"
migrator_env="$pgroot/migrator.env"
migrator_password="$pgroot/$MIGRATOR.password"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
setup_journal="$root/postgres-setup.json"

# ---------------------------------------------------------------- helpers

find_pg_bin() {
  local dir candidate
  if [[ -n "$pg_bin" ]]; then
    [[ -x "$pg_bin/postgres" ]] || fail "no postgres executable in $pg_bin"
    return
  fi
  if command -v pg_config >/dev/null 2>&1; then
    dir="$(pg_config --bindir 2>/dev/null || true)"
    if [[ -n "$dir" && -x "$dir/postgres" ]]; then pg_bin=$dir; return; fi
  fi
  for candidate in $(printf '%s\n' /usr/lib/postgresql/*/bin 2>/dev/null | sort -t/ -k5 -n -r); do
    if [[ -x "$candidate/postgres" ]]; then pg_bin=$candidate; return; fi
  done
  fail "PostgreSQL $MIN_PG_MAJOR or newer server and client programs were not found; on Ubuntu install the postgresql package, or use --remote-url with a PostgreSQL you operate"
}

pg_major() {
  local out
  out="$("$pg_bin/postgres" --version 2>/dev/null)" || fail "cannot run $pg_bin/postgres"
  [[ "$out" =~ ([0-9]+)(\.[0-9]+)* ]] || fail "cannot read the PostgreSQL version from: $out"
  printf '%s' "${BASH_REMATCH[1]}"
}

require_tools() {
  local tool
  for tool in "$@"; do
    [[ -x "$pg_bin/$tool" ]] || fail "$tool is missing from $pg_bin; install the PostgreSQL server and client packages"
  done
}

check_version() {
  local major
  major="$(pg_major)"
  ((major >= MIN_PG_MAJOR)) || fail "PostgreSQL $major is older than the required $MIN_PG_MAJOR; install PostgreSQL $MIN_PG_MAJOR or newer, or use --remote-url"
  if ((major != TESTED_PG_MAJOR)); then
    note "notice: PostgreSQL $major is newer than the tested version $TESTED_PG_MAJOR."
  fi
}

nearest_existing() {
  local path=$1
  while [[ ! -e "$path" && "$path" != / ]]; do path=$(dirname -- "$path"); done
  printf '%s' "$path"
}

free_mb() { df --output=avail -BM -- "$(nearest_existing "$1")" | tail -n 1 | tr -d "M "; }

tree_mb() {
  local path total=0 size
  for path in "$@"; do
    [[ -e "$path" ]] || continue
    size="$(du -sm -- "$path" | cut -f1)"
    total=$((total + size))
  done
  printf '%s' "$total"
}

port_in_use() {
  python3 - "$1" <<'PY'
import socket, sys
s = socket.socket()
# Match PostgreSQL's listener: a stopped server's TIME_WAIT connections must
# not prevent immediate recovery, while a live listener still prevents bind.
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(0)
sys.exit(1)
PY
}

systemctl_user() { systemctl --user "$@"; }

server_running() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl_user is-active --quiet "$SERVER_UNIT" 2>/dev/null
}

read_env_var() { (set +u; source "$1" >/dev/null 2>&1; printf '%s' "${!2:-}"); }

load_config() {
  [[ -f "$env_file" ]] || fail "no PostgreSQL configuration at $env_file; run setup first"
  [[ -f "$migrator_env" ]] || fail "no migration-role configuration at $migrator_env; run setup first"
  pg_url="$(read_env_var "$env_file" ATTENTION_SERVER_POSTGRES_URL)"
  pg_pwfile="$(read_env_var "$env_file" ATTENTION_SERVER_POSTGRES_PASSWORD_FILE)"
  pg_ca="$(read_env_var "$env_file" ATTENTION_SERVER_POSTGRES_CA_FILE)"
  mg_url="$(read_env_var "$migrator_env" HARKLIGHT_MIGRATOR_URL)"
  mg_pwfile="$(read_env_var "$migrator_env" HARKLIGHT_MIGRATOR_PASSWORD_FILE)"
  [[ -n "$pg_url" && -f "$pg_pwfile" && -n "$mg_url" && -f "$mg_pwfile" ]] ||
    fail "PostgreSQL configuration is incomplete; run setup again on a clean install"
  if [[ -f "$pgroot/cluster.port" ]]; then port="$(< "$pgroot/cluster.port")"; fi
  detect_roles
}

detect_roles() {
  rt_name="$(psql_rt -c 'select current_user')" || fail "cannot connect as the runtime role"
  mg_name="$(psql_mg -c 'select current_user')" || fail "cannot connect as the migration role"
}

# Run a client program as the runtime or the migration role. Passwords go in
# the child's environment, never on a command line.
# The Server verifies TLS for any non-loopback host, and for a loopback host
# when a CA file is configured, unless the URL says sslmode=disable. Connect
# the same way so a setup or backup never silently uses an unencrypted link.
url_host() {
  local rest="${1#*@}"
  if [[ "$rest" == \[* ]]; then printf '%s' "${rest%%]*}]"; else printf '%s' "${rest%%[:/?]*}"; fi
}
ssl_default() {
  local url=$1 host
  [[ "$url" == *sslmode=* ]] && return 0
  host="$(url_host "$url")"
  case "$host" in
    127.0.0.1|localhost|::1|\[::1\]) [[ -z "${pg_ca:-}" ]] || printf 'verify-full' ;;
    *) printf 'verify-full' ;;
  esac
}
db_run() {
  local url=$1 pwfile=$2 mode; shift 2
  local program=$1; shift
  mode="$(ssl_default "$url")"
  PGPASSWORD="$(< "$pwfile")" PGSSLROOTCERT="${pg_ca:-}" PGCONNECT_TIMEOUT=10 PGOPTIONS="-c client_min_messages=warning" \
    env ${mode:+PGSSLMODE=$mode} "$pg_bin/$program" "$@"
}
rt_run() { db_run "$pg_url" "$pg_pwfile" "$@"; }
mg_run() { db_run "$mg_url" "$mg_pwfile" "$@"; }
psql_flags=(--no-psqlrc --quiet --tuples-only --no-align --set ON_ERROR_STOP=1)
psql_rt() { rt_run psql "${psql_flags[@]}" "$pg_url" "$@"; }
psql_mg() { mg_run psql "${psql_flags[@]}" "$mg_url" "$@"; }

psql_admin() {
  "$pg_bin/psql" "${psql_flags[@]}" -h "$run_dir" -p "$port" -U "$ADMIN_ROLE" -d "${1:-postgres}" "${@:2}"
}

user_table_count() {
  psql_mg -c "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('r','p','v','m') and n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%'"
}

# Privileges the runtime role gets on one schema. Run as the migration role.
# Objects the migration role creates later get the same data privileges by
# default; lifecycle tables are read-only for the runtime role and
# are re-restricted whenever grants are applied.
grants_sql() {
  local sch=$1
  cat <<SQL
GRANT USAGE ON SCHEMA $sch TO "$rt_name";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA $sch TO "$rt_name";
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA $sch TO "$rt_name";
ALTER DEFAULT PRIVILEGES FOR ROLE "$mg_name" IN SCHEMA $sch GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO "$rt_name";
ALTER DEFAULT PRIVILEGES FOR ROLE "$mg_name" IN SCHEMA $sch GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO "$rt_name";
DO \$\$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['schema_migrations', 'import_state', 'server_identity', 'serve_publication'] LOOP
    IF to_regclass(format('%I.%I', '$sch', t)) IS NOT NULL THEN
      EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON %I.%I FROM "$rt_name"', '$sch', t);
    END IF;
  END LOOP;
END \$\$;
SQL
}

# Catalog check that the runtime role cannot own, alter, truncate, disable
# triggers on or create anything. Prints one problem per line; empty = pass.
role_problems() {
  psql_mg <<SQL
select 'runtime role has a privileged attribute' from pg_roles
  where rolname = '$rt_name' and (rolsuper or rolcreatedb or rolcreaterole or rolreplication or rolbypassrls);
select 'runtime role is a member of ' || r.rolname from pg_auth_members m
  join pg_roles r on r.oid = m.roleid join pg_roles u on u.oid = m.member where u.rolname = '$rt_name';
select 'runtime role owns or can act as the owner of ' || n.nspname || '.' || c.relname
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%'
    and c.relkind in ('r','p','v','m','S') and pg_has_role('$rt_name', c.relowner, 'USAGE');
select 'runtime role can ' || p || ' ' || n.nspname || '.' || c.relname
  from pg_class c join pg_namespace n on n.oid = c.relnamespace, unnest(array['TRUNCATE','REFERENCES','TRIGGER']) p
  where n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%'
    and c.relkind in ('r','p') and has_table_privilege('$rt_name', c.oid, p);
select 'runtime role can write lifecycle table ' || n.nspname || '.' || c.relname
  from pg_class c join pg_namespace n on n.oid = c.relnamespace, unnest(array['INSERT','UPDATE','DELETE']) p
  where n.nspname = '$schema' and c.relname in ('schema_migrations','import_state','server_identity','serve_publication')
    and has_table_privilege('$rt_name', c.oid, p);
select 'runtime role can create in schema ' || n.nspname from pg_namespace n
  where n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%'
    and (has_schema_privilege('$rt_name', n.oid, 'CREATE') or pg_has_role('$rt_name', n.nspowner, 'USAGE'));
select 'runtime role can create schemas in the database'
  where has_database_privilege('$rt_name', current_database(), 'CREATE');
select 'runtime role and migration role are the same' where '$rt_name' = '$mg_name';
SQL
}

check_roles() {
  local problems
  problems="$(role_problems)" || fail "could not check the runtime role's privileges"
  if [[ -n "$problems" ]]; then
    printf '%s\n' "$problems" >&2
    fail "the runtime role has more privilege than allowed; refusing"
  fi
}

# Exercise the privilege boundary for real in a throwaway schema.
probe_boundary() {
  local sch=hk_probe_$$
  if ! ( probe_body "$sch" ); then
    psql_mg -c "drop schema if exists $sch cascade" >/dev/null 2>&1 || true
    exit 1
  fi
  psql_mg -c "drop schema if exists $sch cascade" >/dev/null
  note "privilege boundary verified: runtime role cannot truncate, alter, drop, create, disable triggers or write lifecycle tables"
}

probe_body() {
  local sch=$1 sql
  psql_mg >/dev/null <<SQL
create schema $sch;
create table $sch.t(id int primary key, v text);
create function $sch.noop() returns trigger language plpgsql as \$\$ begin return new; end \$\$;
create trigger t_noop before insert on $sch.t for each row execute function $sch.noop();
create table $sch.schema_migrations(version int);
create table $sch.import_state(x int);
create table $sch.server_identity(x int);
create table $sch.serve_publication(x int);
$(grants_sql "$sch")
SQL
  psql_rt >/dev/null -c "insert into $sch.t values (1,'a'); update $sch.t set v='b'; select * from $sch.t; delete from $sch.t" ||
    fail "the runtime role cannot use its granted data privileges"
  psql_rt >/dev/null -c "select * from $sch.import_state; select * from $sch.schema_migrations; select * from $sch.server_identity; select * from $sch.serve_publication" ||
    fail "the runtime role cannot read the lifecycle tables"
  local -a denied=(
    "truncate $sch.t"
    "alter table $sch.t add column z int"
    "alter table $sch.t disable trigger all"
    "alter table $sch.t disable trigger t_noop"
    "alter table $sch.t owner to \"$rt_name\""
    "drop table $sch.t"
    "create table $sch.extra(i int)"
    "create schema hk_runtime_schema_$$"
    "insert into $sch.import_state values (1)"
    "update $sch.schema_migrations set version = 1"
    "delete from $sch.server_identity"
    "insert into $sch.serve_publication values (1)"
    "drop trigger t_noop on $sch.t"
  )
  for sql in "${denied[@]}"; do
    if psql_rt >/dev/null 2>&1 -c "$sql"; then
      fail "boundary failure: the runtime role was allowed to: $sql"
    fi
  done
}

wait_ready() {
  local _
  for _ in $(seq 1 60); do
    if "$pg_bin/pg_isready" -q -h "$run_dir" -p "$port"; then return 0; fi
    sleep 1
  done
  return 1
}

# ---------------------------------------------------------------- preflight

required_mb() {
  if [[ -n "$min_free_mb" ]]; then printf '%s' "$min_free_mb"; return; fi
  local existing
  existing="$(tree_mb "$state")"
  local need=$((1024 + 3 * existing))
  printf '%s' $((need < 2048 ? 2048 : need))
}

do_preflight() {
  local mode=${1:-local}
  [[ "$(uname -s)" == Linux && "$(uname -m)" == x86_64 ]] || fail "this package supports Linux x86_64 only"
  command -v python3 >/dev/null || fail "python3 is required"
  find_pg_bin
  require_tools postgres initdb psql pg_dump pg_restore pg_isready
  check_version
  note "PostgreSQL programs: $pg_bin (major $(pg_major))"
  [[ -d "$state" ]] || fail "state directory $state does not exist; bootstrap Harklight first"
  if [[ "$mode" == local || "$mode" == resume ]]; then
    [[ "$mode" == resume || ! -e "$pgroot" ]] || fail "$pgroot already exists; it is never reused or overwritten. Move it away deliberately or choose another --root"
    ((${#run_dir} <= 90)) || fail "the socket directory path is too long for PostgreSQL; use a shorter --root"
    if port_in_use "$port"; then fail "loopback port $port is already in use; choose another with --port"; fi
    if ((use_service)); then
      command -v systemctl >/dev/null || fail "systemctl is required for service supervision (or pass --no-service)"
      systemctl_user show-environment >/dev/null 2>&1 || fail "the systemd user manager is unavailable; log in with a user session (or enable linger) or pass --no-service"
      [[ "$mode" == resume || ! -e "$unit_dir/$UNIT" ]] || fail "$unit_dir/$UNIT already exists; one supervised local cluster per user. Remove that install deliberately or use --no-service"
      [[ "$mode" == resume || ! -e "$unit_dir/$SERVER_UNIT.d/postgres.conf" ]] || fail "the Server already has a PostgreSQL service dependency; preserve it and inspect the existing setup"
    fi
    local need have
    need="$(required_mb)"
    have="$(free_mb "$root")"
    ((have >= need)) || fail "not enough free disk space under $root: ${have} MB free, ${need} MB required"
    note "disk: ${have} MB free under $root, ${need} MB required"
  fi
  note "preflight passed"
}

# ---------------------------------------------------------------- setup

write_env_file() {
  local url=$1 pwfile=$2 ca=${3:-}
  {
    printf '# Written by harklight-postgres setup. Runtime (non-owner) PostgreSQL connection.\n'
    printf '# The backend stays off until you also set ATTENTION_SERVER_STORE_BACKEND=postgres in server.env.\n'
    printf 'export ATTENTION_SERVER_POSTGRES_URL=%q\n' "$url"
    printf 'export ATTENTION_SERVER_POSTGRES_PASSWORD_FILE=%q\n' "$pwfile"
    if [[ -n "$ca" ]]; then printf 'export ATTENTION_SERVER_POSTGRES_CA_FILE=%q\n' "$ca"; fi
  } > "$env_file.tmp"
  mv -- "$env_file.tmp" "$env_file"
}

write_migrator_env() {
  local url=$1 pwfile=$2
  {
    printf '# Migration/owner role. Never source this into server.env or the Server process.\n'
    printf 'export HARKLIGHT_MIGRATOR_URL=%q\n' "$url"
    printf 'export HARKLIGHT_MIGRATOR_PASSWORD_FILE=%q\n' "$pwfile"
  } > "$migrator_env"
  chmod 600 "$migrator_env"
}

created_pgroot=0
unit_created=0
work=""
verified_setup_operation=""
migration_setup_operation=""

setup_record() {
  python3 -I - "$setup_journal" "$1" "$root" "$state" "$pg_bin" "$port" "$use_service" "$unit_dir" "$verified_setup_operation" "$migration_setup_operation" <<'PY_SETUP'
import json, os, sys, uuid
path, phase, root, state, pg_bin, port, service, unit_dir, verified_operation, migration_operation = sys.argv[1:]
if phase == 'planned':
    expected = dict(version=1, root=root, state=state, pg_bin=os.path.realpath(pg_bin),
                    port=int(port), service=int(service), unit_dir=unit_dir,
                    uid=os.getuid(), gid=os.getgid())
    previous = {}
    if os.path.exists(path):
        previous = json.load(open(path))
        if (previous.get('phase') != 'recreating' or not verified_operation
                or previous.get('operation_id') != verified_operation
                or any(previous.get(key) != value for key, value in expected.items())):
            raise SystemExit('setup journal already exists; use setup --resume')
    migration_operation = migration_operation or previous.get('migration_operation_id', '')
    value = dict(expected, operation_id=migration_operation or str(uuid.uuid4()),
                 attempt_id=str(uuid.uuid4()))
    if migration_operation:
        value['migration_operation_id'] = migration_operation
else:
    with open(path) as f: value = json.load(f)
value['phase'] = phase
if phase == 'unit-intent':
    import hashlib
    value['unit_sha256'] = hashlib.sha256(open(root + '/postgres/intended-unit', 'rb').read()).hexdigest()
    value['dropin_sha256'] = hashlib.sha256(open(root + '/postgres/intended-dropin', 'rb').read()).hexdigest()
def save(dest):
    with open(dest + '.partial', 'w') as f:
        os.chmod(f.name, 0o600)
        json.dump(value, f, sort_keys=True); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.replace(dest + '.partial', dest)
    fd = os.open(os.path.dirname(dest), os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
save(path)
if phase == 'owned': save(root + '/postgres/.setup-owner.json')
PY_SETUP
}

setup_stop_proven() {
  if ((use_service && unit_created)); then
    systemctl_user stop "$UNIT" || return 1
    [[ "$(systemctl_user show --property=MainPID --value "$UNIT")" == 0 ]] || return 1
    local active
    active="$(systemctl_user show --property=ActiveState --value "$UNIT")" || return 1
    [[ "$active" == inactive || "$active" == failed ]] || return 1
  fi
  if [[ -f "$data_dir/PG_VERSION" ]]; then
    local rc=0
    "$pg_bin/pg_ctl" -D "$data_dir" status >/dev/null 2>&1 || rc=$?
    if ((rc == 0)); then "$pg_bin/pg_ctl" -D "$data_dir" -m fast -w stop >/dev/null || return 1; fi
    rc=0
    "$pg_bin/pg_ctl" -D "$data_dir" status >/dev/null 2>&1 || rc=$?
    ((rc == 3)) || return 1
  else
    [[ ! -e "$data_dir/postmaster.pid" ]] || return 1
  fi
}

setup_cleanup() {
  local status=$?
  if ((status != 0 && created_pgroot)); then
    if setup_stop_proven; then
      printf 'setup failed; owned files and journal preserved, PostgreSQL stop verified\n' >&2
    else
      printf 'setup failed; PostgreSQL stop is unconfirmed, all files preserved\n' >&2
    fi
    printf 'Inspect the failure, then retry the same setup options with --resume %s\n' "$setup_journal" >&2
  fi
}

preserve_setup_publication() {
  python3 -I - "$setup_journal" "$1" "$2" <<'PY_PRESERVE'
import hashlib, json, os, stat, sys
from pathlib import Path
setup = json.loads(Path(sys.argv[1]).read_text())
source, destination = map(Path, sys.argv[2:])
temporary = destination.with_name(destination.name + '.copy')
record = destination.with_name(destination.name + '.inventory.json')
identity = dict(operation_id=setup['operation_id'],
                attempt_id=setup.get('attempt_id') or setup['operation_id'], uid=setup['uid'])
identity.update(source=str(source), destination=str(destination))

def refuse():
    raise SystemExit('publication preservation differs; retain source and destination for repair')

def sync(path):
    fd = os.open(path, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)

def files(path):
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != setup['uid'] or stat.S_IMODE(st.st_mode) & 0o077:
        refuse()
    result = {}
    for entry in path.iterdir():
        st = entry.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid'] or stat.S_IMODE(st.st_mode) & 0o077:
            refuse()
        data = entry.read_bytes()
        result[entry.name] = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest(), mode=stat.S_IMODE(st.st_mode))
    return result

def save(value):
    pending = record.with_name(record.name + '.tmp')
    data = json.dumps(value, sort_keys=True).encode()
    if os.path.lexists(pending):
        st = pending.lstat()
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid']
                or not data.startswith(pending.read_bytes())): refuse()
    with pending.open('wb') as out:
        out.write(data); out.flush(); os.fsync(out.fileno())
    os.replace(pending, record); sync(record.parent)

if not os.path.lexists(source) and not os.path.lexists(record):
    if os.path.lexists(destination) or os.path.lexists(temporary): refuse()
    sys.exit(0)
if os.path.lexists(record):
    if record.is_symlink(): refuse()
    receipt = json.loads(record.read_text())
    if any(receipt.get(k) != v for k, v in identity.items()): refuse()
else:
    if os.path.lexists(destination) or os.path.lexists(temporary): refuse()
    receipt = dict(identity, phase='copying', inventory=files(source))
    save(receipt)
expected = receipt['inventory']
if receipt['phase'] not in ('copying', 'published'): refuse()
remaining = files(source) if os.path.lexists(source) else {}
if receipt['phase'] == 'copying':
    if not os.path.lexists(source) or remaining != expected: refuse()
elif any(expected.get(k) != v for k, v in remaining.items()):
    refuse()
if not os.path.lexists(destination):
    if receipt['phase'] != 'copying': refuse()
    if not os.path.lexists(temporary):
        temporary.mkdir(mode=0o700)
        sync(temporary.parent)
    copied = files(temporary)
    if not copied.keys() <= expected.keys(): refuse()
    for name in copied:
        if not (source / name).read_bytes().startswith((temporary / name).read_bytes()): refuse()
    for name, metadata in expected.items():
        copy_path = temporary / name
        with copy_path.open('wb') as out:
            out.write((source / name).read_bytes()); out.flush(); os.fsync(out.fileno())
        os.chmod(copy_path, metadata['mode'])
    if files(temporary) != expected: refuse()
    sync(temporary)
    os.replace(temporary, destination)
    sync(destination.parent)
if files(destination) != expected or os.path.lexists(temporary): refuse()
# A durable verified-copy receipt makes source-removal interruptions resumable.
receipt['phase'] = 'published'
save(receipt)
if os.path.lexists(source):
    remaining = files(source)
    if any(expected.get(k) != v for k, v in remaining.items()): refuse()
    for name in sorted(remaining, key=lambda n: n == '.owner.json'):
        (source / name).unlink()
    source.rmdir(); sync(source.parent)
PY_PRESERVE
}

resume_local_setup() {
  [[ "$resume_dir" == "$setup_journal" ]] || fail "setup resume must name this install's $setup_journal"
  find_pg_bin
  require_tools pg_ctl psql postgres
  local phase
  phase="$(python3 -I - "$setup_journal" "$root" "$state" "$pg_bin" "$port" "$use_service" "$unit_dir" <<'PY_RESUME'
import hashlib, json, os, sys
path, root, state, pg_bin, port, service, unit_dir = sys.argv[1:]
def verify_setup_publication(root, unit_dir, setup):
    from pathlib import Path
    import hashlib, json, os, stat
    attempt = setup.get('attempt_id') or setup.get('operation_id')
    if not attempt: return
    for parent, name, source, digest in [
            (Path(unit_dir), 'harklight-postgres.service.partial', 'intended-unit', 'unit_sha256'),
            (Path(unit_dir) / 'harklight-server.service.d', 'postgres.conf.partial', 'intended-dropin', 'dropin_sha256')]:
        stage = parent / ('.harklight-setup-' + attempt)
        if not os.path.lexists(stage): continue
        st = stage.lstat()
        if (not stat.S_ISDIR(st.st_mode) or st.st_uid != setup['uid']
                or stat.S_IMODE(st.st_mode) & 0o077 or setup['phase'] == 'complete'):
            raise ValueError('unowned publication stage')
        names = {p.name for p in stage.iterdir()}
        owner = stage / '.owner.json'
        identity = {k: setup[k] for k in ('operation_id', 'attempt_id', 'uid')}
        if not os.path.lexists(owner):
            if setup['phase'] not in ('unit-intent', 'recreating') or not names <= {'.owner.json.partial'}:
                raise ValueError('publication ownership missing')
            partial = stage / '.owner.json.partial'
            if os.path.lexists(partial):
                st = partial.lstat()
                if (not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid']
                        or stat.S_IMODE(st.st_mode) & 0o077
                        or not json.dumps(identity).encode().startswith(partial.read_bytes())):
                    raise ValueError('publication ownership partial differs')
            continue
        if owner.is_symlink() or json.loads(owner.read_text()) != identity:
            raise ValueError('publication ownership differs')
        if not names <= {'.owner.json', name}: raise ValueError('unknown publication file')
        pending = stage / name
        if not os.path.lexists(pending): continue
        st = pending.lstat()
        intended = (Path(root) / 'postgres' / source).read_bytes()
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != setup['uid'] or stat.S_IMODE(st.st_mode) & 0o077
                or hashlib.sha256(intended).hexdigest() != setup.get(digest)
                or not intended.startswith(pending.read_bytes())):
            raise ValueError('publication partial differs from owned intent')

try:
    v = json.load(open(path))
    expected = dict(version=1, root=root, state=state, pg_bin=os.path.realpath(pg_bin),
                    port=int(port), service=int(service), unit_dir=unit_dir, uid=os.getuid(), gid=os.getgid())
    if any(v.get(k) != value for k, value in expected.items()): raise ValueError()
    pgroot = root + '/postgres'
    if os.path.exists(pgroot):
        marker = pgroot + '/.setup-owner.json'
        if os.path.exists(marker):
            owner = json.load(open(marker))
            if (owner.get('operation_id') != v['operation_id']
                    or owner.get('attempt_id') != v.get('attempt_id')): raise ValueError()
        elif v['phase'] not in ('planned', 'owned') or os.listdir(pgroot):
            raise ValueError()
        for parent, dirs, files in os.walk(pgroot):
            if os.lstat(parent).st_uid != v['uid']: raise ValueError()
            for name in dirs + files:
                if os.lstat(parent + '/' + name).st_uid != v['uid']: raise ValueError()
    if int(service):
        verify_setup_publication(root, unit_dir, v)
        for filename, field in [('harklight-postgres.service', 'unit_sha256'),
                                ('harklight-server.service.d/postgres.conf', 'dropin_sha256')]:
            filename = unit_dir + '/' + filename
            if os.path.lexists(filename):
                if hashlib.sha256(open(filename, 'rb').read()).hexdigest() != v.get(field):
                    raise ValueError()
            elif v['phase'] == 'complete':
                raise ValueError()
            partial = filename + '.partial'
            if os.path.lexists(partial):
                if (v['phase'] == 'complete' or os.path.islink(partial)
                        or hashlib.sha256(open(partial, 'rb').read()).hexdigest() != v.get(field)):
                    raise ValueError()
    print(v['phase'], v['operation_id'])
except (OSError, ValueError, KeyError, TypeError):
    raise SystemExit('local setup ownership or pinned options cannot be established; preserve it')
PY_RESUME
)" || fail "local setup identity check refused; nothing was removed"
  read -r phase verified_setup_operation <<< "$phase"
  if [[ "$phase" == complete ]]; then
    [[ -f "$env_file" && -f "$migrator_env" ]] || fail "completed setup is missing configuration; preserve it for repair"
    [[ "$(read_env_var "$env_file" ATTENTION_SERVER_POSTGRES_URL)" == "postgres://$ROLE@127.0.0.1:$port/$DBNAME?sslmode=disable" &&
       "$(read_env_var "$migrator_env" HARKLIGHT_MIGRATOR_URL)" == "postgres://$MIGRATOR@127.0.0.1:$port/$DBNAME?sslmode=disable" &&
       "$(read_env_var "$env_file" ATTENTION_SERVER_POSTGRES_PASSWORD_FILE)" == "$local_password_file" &&
       "$(read_env_var "$migrator_env" HARKLIGHT_MIGRATOR_PASSWORD_FILE)" == "$migrator_password" &&
       -f "$pgroot/cluster.port" && "$(< "$pgroot/cluster.port")" == "$port" ]] ||
      fail "completed setup configuration differs from the recorded local destination"
    load_config
    [[ "$(psql_rt -c 'select current_database()')" == "$DBNAME" &&
       "$(psql_mg -c 'select current_database()')" == "$DBNAME" ]] || fail "completed setup database differs"
    [[ "$rt_name" == "$ROLE" && "$mg_name" == "$MIGRATOR" ]] || fail "completed setup roles differ"
    [[ "$(psql_admin postgres -c 'show data_directory')" == "$data_dir" ]] || fail "completed setup points at a different cluster"
    check_roles
    note "Recorded local setup verified; no database or configuration was replaced."
    return 0
  fi
  if ((use_service)); then require_stopped; fi
  if ((use_service)) && [[ -e "$unit_dir/$UNIT" ]]; then unit_created=1; fi
  created_pgroot=1
  trap setup_cleanup EXIT
  setup_stop_proven || fail "partial setup could not be confirmed stopped; preserving it"
  if [[ -f "$data_dir/PG_VERSION" ]]; then
    [[ ! -e "$pgroot/cluster.port" || "$(< "$pgroot/cluster.port")" == "$port" ]] ||
      fail "partial cluster has different pinned connection settings; preserving it"
    # Inspection works even when initdb finished before configuration publication.
    # Use a private socket and explicit peer mapping; never expose this cluster.
    mkdir -p -m 700 -- "$run_dir"
    printf 'local all %s peer map=harklight\n' "$ADMIN_ROLE" > "$pgroot/inspect-hba.conf"
    printf 'harklight %s %s\n' "$(id -un)" "$ADMIN_ROLE" > "$pgroot/inspect-ident.conf"
    "$pg_bin/pg_ctl" -D "$data_dir" -l "$pgroot/postgres.log" \
      -o "-c listen_addresses='' -c port=$port -c unix_socket_directories='$run_dir' -c hba_file='$pgroot/inspect-hba.conf' -c ident_file='$pgroot/inspect-ident.conf'" -w start >/dev/null ||
      fail "partial cluster cannot be inspected; preserving it"
    [[ "$(psql_admin postgres -c 'show data_directory')" == "$data_dir" ]] || fail "partial setup connects to another cluster"
    [[ "$(psql_admin postgres -c "select count(*) from pg_database where datname not in ('template0','template1','postgres','$DBNAME')")" == 0 ]] ||
      fail "partial cluster has unexpected databases; preserving it"
    [[ "$(psql_admin postgres -c "select count(*) from pg_roles where rolname not in ('$ADMIN_ROLE','$ROLE','$MIGRATOR') and left(rolname, 3) <> 'pg_'")" == 0 ]] ||
      fail "partial cluster has application roles or cannot inspect roles; preserving it"
    local db count exists
    for db in postgres template1 "$DBNAME"; do
      exists="$(psql_admin postgres -c "select count(*) from pg_database where datname='$db'")" ||
        fail "partial cluster database inventory is unreadable; preserving it"
      [[ "$exists" == 0 || "$exists" == 1 ]] || fail "invalid database inventory; preserving it"
      [[ "$exists" == 1 ]] || continue
      count="$(psql_admin "$db" <<'SQL_OBJECTS'
select
 (select count(*) from pg_class where relnamespace not in
   (select oid from pg_namespace where nspname in ('pg_catalog','information_schema') or nspname like 'pg_toast%')) +
 (select count(*) from pg_proc where pronamespace not in
   (select oid from pg_namespace where nspname in ('pg_catalog','information_schema'))) +
 (select count(*) from pg_type where typnamespace not in
   (select oid from pg_namespace where nspname in ('pg_catalog','information_schema') or nspname like 'pg_toast%')) +
 (select count(*) from pg_namespace where nspname not in ('pg_catalog','information_schema','public') and nspname not like 'pg_toast%') +
 (select count(*) from pg_largeobject_metadata) +
 (select count(*) from pg_default_acl) +
 (select count(*) from pg_extension where extname <> 'plpgsql') +
 (select count(*) from pg_foreign_server) +
 (select count(*) from pg_foreign_data_wrapper) +
 (select count(*) from pg_language where lanname not in ('internal','c','sql','plpgsql')) +
 (select count(*) from pg_collation where collnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_conversion where connamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_operator where oprnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_opclass where opcnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_opfamily where opfnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_ts_config where cfgnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_ts_dict where dictnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_ts_parser where prsnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_ts_template where tmplnamespace <> 'pg_catalog'::regnamespace) +
 (select count(*) from pg_event_trigger) +
 (select count(*) from pg_publication) +
 (select count(*) from pg_subscription);
SQL_OBJECTS
)" || fail "partial cluster cannot be checked for application objects; preserving it"
      [[ "$count" == 0 ]] || fail "partial cluster contains application objects; preserving it for import recovery"
    done
    setup_stop_proven || fail "inspected partial cluster could not be confirmed stopped; preserving it"
  else
    [[ "$phase" == planned || "$phase" == owned || "$phase" == recreating ]] || fail "partial cluster files are inconsistent with its journal; preserving it"
  fi
  # Check recreation prerequisites before changing the resumable installation.
  do_preflight resume
  setup_record recreating
  # Preserve the stopped cluster, even after the empty-catalog check.
  local preserved="$root/postgres.previous-$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])); print(v.get("attempt_id", v["operation_id"]))' "$setup_journal")"
  if ((unit_created)); then
    systemctl_user disable "$UNIT" >/dev/null
  fi
  if ((use_service)); then
    # Each remaining file was verified against its recorded digest. An
    # interrupted unlink of the unit must not strand the owned drop-in.
    rm -f -- "$unit_dir/$UNIT"
    rm -f -- "$unit_dir/$SERVER_UNIT.d/postgres.conf"
    rm -f -- "$unit_dir/$UNIT.partial" "$unit_dir/$SERVER_UNIT.d/postgres.conf.partial"
    systemctl_user daemon-reload
    local publication_stage="$unit_dir/.harklight-setup-$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])); print(v.get("attempt_id", v["operation_id"]))' "$setup_journal")"
    preserve_setup_publication "$publication_stage" "$pgroot/publication-pending"
    publication_stage="$unit_dir/$SERVER_UNIT.d/${publication_stage##*/}"
    preserve_setup_publication "$publication_stage" "$pgroot/publication-dropin-pending"
  fi
  if [[ -e "$pgroot" ]]; then
    [[ ! -e "$preserved" ]] || fail "preserved cluster already exists; keep both for repair"
    mv -- "$pgroot" "$preserved"
  fi
  if [[ -e "$env_file" ]]; then mv -- "$env_file" "$preserved/previous-postgres.env"; fi
  if [[ -e "$env_file.tmp" ]]; then mv -- "$env_file.tmp" "$preserved/previous-postgres.env.tmp"; fi
  trap - EXIT
  created_pgroot=0 unit_created=0
  resume_dir=""
  do_setup_local
}

new_password() { openssl rand -hex 24; }

do_setup_local() {
  if [[ -n "$resume_dir" ]]; then resume_local_setup; return; fi
  do_preflight local
  [[ ! -e "$env_file" ]] || fail "$env_file already exists; PostgreSQL is already configured for this state"
  require_tools pg_ctl
  trap setup_cleanup EXIT
  mkdir -m 700 -p -- "$root"
  setup_record planned
  mkdir -m 700 -- "$pgroot"
  created_pgroot=1
  setup_record owned
  mkdir -m 700 -- "$run_dir"

  local rt_pw mg_pw
  rt_pw="$(new_password)"; mg_pw="$(new_password)"
  printf '%s\n' "$rt_pw" > "$local_password_file"
  printf '%s\n' "$mg_pw" > "$migrator_password"
  chmod 600 "$local_password_file" "$migrator_password"

  "$pg_bin/initdb" -D "$data_dir" -U "$ADMIN_ROLE" --auth-local=peer --auth-host=reject \
    --encoding=UTF8 --locale=C.UTF-8 --data-checksums >/dev/null
  cat > "$data_dir/pg_hba.conf" <<EOF
# Harklight dedicated cluster: loopback only, two roles, one database.
local   all        $ADMIN_ROLE   peer map=harklight
host    $DBNAME    $ROLE         127.0.0.1/32   scram-sha-256
host    $DBNAME    $MIGRATOR     127.0.0.1/32   scram-sha-256
EOF
  printf 'harklight   %s   %s\n' "$(id -un)" "$ADMIN_ROLE" > "$data_dir/pg_ident.conf"
  chmod 600 "$data_dir/pg_hba.conf" "$data_dir/pg_ident.conf"
  cat >> "$data_dir/postgresql.conf" <<EOF

# Harklight dedicated cluster settings.
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$run_dir'
unix_socket_permissions = 0700
password_encryption = scram-sha-256
EOF
  printf '%s\n' "$port" > "$pgroot/cluster.port"

  if ((use_service)); then
    mkdir -p -- "$unit_dir"
    unit_created=1
    cat > "$pgroot/intended-unit" <<EOF
[Unit]
Description=Harklight Server PostgreSQL (dedicated cluster)
After=network.target

[Service]
Type=simple
ExecStart=$pg_bin/postgres -D $data_dir
KillSignal=SIGINT
TimeoutStopSec=120
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF
    mkdir -p -- "$unit_dir/$SERVER_UNIT.d"
    cat > "$pgroot/intended-dropin" <<EOF
[Unit]
Wants=$UNIT
After=$UNIT
EOF
    setup_record unit-intent
    python3 -I - "$pgroot" "$unit_dir" "$setup_journal" <<'PY_UNITS'
import json, os, sys
from pathlib import Path
root, units, journal = map(Path, sys.argv[1:])
setup = json.loads(journal.read_text())
for source, dest in [(root / 'intended-unit', units / 'harklight-postgres.service'),
                     (root / 'intended-dropin', units / 'harklight-server.service.d/postgres.conf')]:
    # Stage on the destination mount so publication remains an atomic rename.
    stage = dest.parent / ('.harklight-setup-' + setup['attempt_id'])
    stage.mkdir(mode=0o700)
    owner = stage / '.owner.json'
    with (stage / '.owner.json.partial').open('x') as f:
        json.dump({k: setup[k] for k in ('operation_id', 'attempt_id', 'uid')}, f)
        f.flush(); os.fsync(f.fileno())
    os.replace(stage / '.owner.json.partial', owner)
    for directory in (stage, dest.parent):
        fd = os.open(directory, os.O_RDONLY)
        try: os.fsync(fd)
        finally: os.close(fd)
    pending = stage / (dest.name + '.partial')
    with pending.open('xb') as f:
        f.write(source.read_bytes()); f.flush(); os.fsync(f.fileno())
    os.replace(pending, dest)
    fd = os.open(dest.parent, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
    owner.unlink(); stage.rmdir()
    fd = os.open(dest.parent, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
PY_UNITS
    setup_record unit-written
    systemctl_user daemon-reload
    systemctl_user enable --now "$UNIT" >/dev/null 2>&1
  else
    "$pg_bin/pg_ctl" -D "$data_dir" -l "$pgroot/postgres.log" -w start >/dev/null
  fi
  wait_ready || fail "the new PostgreSQL cluster did not become ready; see $pgroot/postgres.log or journalctl --user -u $UNIT"
  setup_record started

  psql_admin postgres >/dev/null <<EOF
CREATE ROLE $MIGRATOR LOGIN PASSWORD '$mg_pw' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
CREATE ROLE $ROLE LOGIN PASSWORD '$rt_pw' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE DATABASE $DBNAME OWNER $MIGRATOR ENCODING 'UTF8' TEMPLATE template0;
REVOKE ALL ON DATABASE $DBNAME FROM PUBLIC;
GRANT CONNECT ON DATABASE $DBNAME TO $ROLE;
EOF
  setup_record env-intent
  write_env_file "postgres://$ROLE@127.0.0.1:$port/$DBNAME?sslmode=disable" "$local_password_file"
  write_migrator_env "postgres://$MIGRATOR@127.0.0.1:$port/$DBNAME?sslmode=disable" "$migrator_password"
  load_config
  psql_mg -c 'revoke create on schema public from public' >/dev/null
  [[ "$(psql_rt -c 'select current_user')" == "$ROLE" ]] || fail "the runtime role cannot connect over loopback"
  [[ "$(psql_mg -c 'select current_user')" == "$MIGRATOR" ]] || fail "the migration role cannot connect over loopback"
  check_roles
  probe_boundary
  setup_record complete
  trap - EXIT
  note "PostgreSQL cluster created: data $data_dir, loopback port $port, database $DBNAME."
  note "Roles: $MIGRATOR owns the schema and runs migrations (credentials in $pgroot, outside the state directory); $ROLE is the non-owner runtime login."
  note "Runtime connection settings: $env_file"
  note "To use it, add these lines to $state/server.env and restart Harklight Server (the backend is opt-in):"
  note "  export ATTENTION_SERVER_STORE_BACKEND=postgres"
  note "  source $env_file"
  note "After the schema is migrated, run: harklight-postgres apply-grants && harklight-postgres verify-roles"
}

# The Server accepts only these runtime URL forms; the migration URL is held to the same rule: a user, no password, a
# database, and either no query, sslmode=verify-full, or sslmode=disable on a
# loopback host. Anything else would be rejected at Server start.
validate_role_url() {
  python3 -I - "$1" "${ca_file:-}" <<'PY' || exit 1
import sys
from urllib.parse import urlsplit, parse_qsl, unquote
u = urlsplit(sys.argv[1])
def bad(msg):
    sys.stderr.write("harklight-postgres: " + msg + "\n"); sys.exit(1)
if not u.hostname or not u.username or u.password is not None or u.fragment:
    bad("each database URL needs a host and a user, and no password")
db = unquote(u.path.lstrip("/"))
if not db or "/" in db or ":" in unquote(u.username):
    bad("each database URL needs a plain database name and user")
q = parse_qsl(u.query, keep_blank_values=True)
loop = u.hostname in ("127.0.0.1", "localhost", "::1")
if q == [] or q == [("sslmode", "verify-full")]:
    pass
elif q == [("sslmode", "disable")]:
    if not loop:
        bad("sslmode=disable is only accepted for a loopback host; use sslmode=verify-full")
    if sys.argv[2]:
        bad("sslmode=disable cannot be combined with a CA file; the Server rejects that combination")
else:
    bad("a database URL may carry only sslmode=verify-full (or sslmode=disable on loopback); other query parameters, including any that carry credentials, are refused")
PY
}

do_setup_remote() {
  [[ ! -e "$setup_journal" ]] || fail "a local setup journal exists; use setup --resume before changing the destination"
  [[ "$password_file" = /* && "${migrator_password_file:-/}" = /* ]] || fail "password files must be absolute paths"
  [[ -n "$password_file" && -f "$password_file" ]] || fail "--password-file must name the runtime role's password file"
  [[ -n "$migrator_url" && -n "$migrator_password_file" && -f "$migrator_password_file" ]] ||
    fail "a remote database needs --migrator-url and --migrator-password-file for a separate owner role"
  find_pg_bin
  require_tools psql pg_dump pg_restore
  [[ -d "$state" ]] || fail "state directory $state does not exist; bootstrap Harklight first"
  [[ ! -e "$env_file" && ! -e "$pgroot" ]] || fail "PostgreSQL is already configured for this install"
  local u
  for u in "$remote_url" "$migrator_url"; do
    [[ "$u" =~ ^postgres(ql)?:// ]] || fail "database URLs must be postgres:// URLs without a password"
    if [[ "$u" =~ ://[^/@]*:[^/@]*@ ]]; then fail "do not put a password in a URL; use password files"; fi
  done
  [[ -z "$ca_file" || "$ca_file" = /* ]] || fail "--ca-file must be an absolute path"
  [[ -z "$ca_file" || -f "$ca_file" ]] || fail "--ca-file does not exist"
  validate_role_url "$remote_url"
  validate_role_url "$migrator_url"
  [[ "$remote_url" != "$migrator_url" ]] || fail "the runtime and migration roles must be different roles"
  pg_url=$remote_url pg_pwfile=$password_file pg_ca=$ca_file
  mg_url=$migrator_url mg_pwfile=$migrator_password_file
  local num count major
  num="$(psql_mg -c 'show server_version_num')" || fail "cannot connect to the remote database as the migration role"
  psql_rt -c 'select 1' >/dev/null || fail "cannot connect to the remote database as the runtime role"
  [[ "$(psql_rt -c 'select current_user')" != "$(psql_mg -c 'select current_user')" ]] || fail "the runtime and migration roles must be different roles"
  major=$((num / 10000))
  ((major >= MIN_PG_MAJOR)) || fail "the remote PostgreSQL is version $major; $MIN_PG_MAJOR or newer is required"
  count="$(user_table_count)"
  [[ "$count" == 0 ]] || fail "the remote database already holds $count objects; Harklight never repurposes an existing database. Create an empty database with a dedicated owner and runtime role"
  detect_roles
  check_roles
  probe_boundary
  mkdir -m 700 -p -- "$pgroot"
  write_migrator_env "$migrator_url" "$migrator_password_file"
  write_env_file "$remote_url" "$password_file" "$ca_file"
  note "Remote PostgreSQL recorded (server version $major, database empty, runtime role verified non-owner)."
  note "Runtime connection settings: $env_file; migration role: $migrator_env"
  note "To use it, add these lines to $state/server.env and restart Harklight Server (the backend is opt-in):"
  note "  export ATTENTION_SERVER_STORE_BACKEND=postgres"
  note "  source $env_file"
  note "After the schema is migrated, run: harklight-postgres apply-grants && harklight-postgres verify-roles"
}

do_apply_grants() {
  find_pg_bin
  load_config
  [[ "$schema" =~ ^[a-z_][a-z0-9_]*$ ]] || fail "invalid schema name"
  [[ "$(psql_mg -c "select count(*) from pg_namespace where nspname = '$schema'")" == 1 ]] ||
    fail "schema $schema does not exist yet; run the migration first"
  grants_sql "$schema" | psql_mg >/dev/null
  note "runtime role privileges applied to schema $schema"
  check_roles
  note "runtime role verified: non-owner, no TRUNCATE, no ALTER, no trigger control, lifecycle tables read-only"
}

do_verify_roles() {
  find_pg_bin
  load_config
  check_roles
  probe_boundary
  note "runtime role verified"
}

do_status() {
  find_pg_bin
  load_config
  note "runtime configuration:   $env_file"
  note "runtime database url:    $pg_url"
  if command -v systemctl >/dev/null 2>&1 && [[ -f "$unit_dir/$UNIT" ]]; then
    note "service:                 $(systemctl_user is-active "$UNIT" 2>/dev/null || true)"
  fi
  if psql_rt -c 'select 1' >/dev/null 2>&1 && psql_mg -c 'select 1' >/dev/null 2>&1; then
    note "connections:             ok (runtime and migration roles), server $(psql_mg -c 'show server_version'), $(user_table_count) tables, $(psql_mg -c 'select pg_size_pretty(pg_database_size(current_database()))')"
  else
    note "connections:             FAILED"
    exit 1
  fi
  local problems
  problems="$(role_problems 2>/dev/null || true)"
  if [[ -n "$problems" ]]; then note "role boundary:           PROBLEMS"; printf '%s\n' "$problems"; exit 1; fi
  note "role boundary:           ok"
  note "free disk:               $(free_mb "$root") MB under $root"
}

# ----------------------------------------------------------- migrate

json_field() {
  printf '%s' "$1" | python3 -I -c 'import json,sys
d = json.load(sys.stdin); v = d.get(sys.argv[1])
print(json.dumps(v, sort_keys=True) if isinstance(v, (dict, list)) else "" if v is None else v)' "$2"
}

migrate_failed() {
  local step=$1 work_dir=$2
  cat >&2 <<EOF
harklight-postgres: migration step "$step" failed.
Nothing was activated and no backend setting was changed. Keep the old Server stopped.
Do not delete the destination, rerun bootstrap, or touch the original archive recorded in $work_dir/migration.json.
Check progress: run the importer's status command with receipt $work_dir/receipt.json.
Fix the reported problem and continue with: harklight-postgres migrate --resume $work_dir
Or abandon this unpublished destination and restore the original backup; that rollback
is only valid before PostgreSQL has accepted any new writes.
EOF
  exit 2
}

# Exit 75 from the importer means a concurrent-write retry: nothing is lost and
# nothing advances. Keep every artifact, keep the Server stopped, do not apply
# grants or install material, and let the operator retry the same command.
migrate_retryable() {
  local step=$1 work_dir=$2
  cat >&2 <<EOF
harklight-postgres: migration step "$step" asked to be retried (validation_retry_required).
The destination, receipt, bundle and staged material were left exactly as they are. Nothing was
activated, no grants were applied, no material was installed and no backend setting was changed.
Keep the old Server stopped, then retry the same migration: harklight-postgres migrate --resume $work_dir
EOF
  exit 75
}

# Run one importer step. Exit 0 and a JSON object on stdout are required.
migration_step() {
  local step=$1; shift
  local out
  local rc=0
  out="$("$migration_bin" "$@" 2> "$work_dir/$step.err")" || rc=$?
  if ((rc == 75)); then migrate_retryable "$step" "$work_dir"; fi   # the importer's retry contract
  if ((rc != 0)); then migrate_failed "$step" "$work_dir"; fi
  case "$step" in
    export|verify)   # their existing output shape is preserved by the contract
      [[ "$(json_field "$out" result 2>/dev/null || true)" == verified_export ]] || migrate_failed "$step (unexpected output)" "$work_dir" ;;
    *)
      [[ "$(json_field "$out" contract_version 2>/dev/null || true)" == 1 ]] || migrate_failed "$step (unexpected output)" "$work_dir" ;;
  esac
  migration_save "$work_dir/$step.json" "$out"
  printf '%s' "$out"
}

# Publish reports and stage markers before the next irreversible stage. In
# particular, preparation must never precede durable validation evidence.
migration_save() {
  printf '%s' "$2" | python3 -I -c '
import os, sys
path, text = sys.argv[1], sys.stdin.read()
tmp = path + ".partial"
with open(tmp, "w") as f:
    os.chmod(tmp, 0o600)
    f.write(text + "\n")
    f.flush(); os.fsync(f.fileno())
os.replace(tmp, path)
fd = os.open(os.path.dirname(path), os.O_RDONLY)
try: os.fsync(fd)
finally: os.close(fd)
' "$1" || migrate_failed "saving migration progress" "$work_dir"
}

# Status is read-only even after preparation, unlike validate. Bind the live
# destination and preparation report to the saved validation and pinned receipt.
verify_migration_stage() {
  local report_helper="$(cd -- "$(dirname -- "$0")" && pwd)/../libexec/validation-report.py" accounts
  [[ -f "$report_helper" ]] || report_helper="$(dirname -- "$0")/postgres/validation-report.py"
  python3 -I "$report_helper" "$work_dir/validate.json" || migrate_failed "saved validation comparison report" "$work_dir"
  # Check the complete inventory without copying any file before preparation.
  install_material verify-only || material_failed
  if [[ "$1" == prepared ]]; then
    accounts="$(psql_mg -c "SELECT coalesce(json_agg(person_id ORDER BY person_id),'[]'::json) FROM (SELECT DISTINCT person_id FROM harklight.messages WHERE kind='ordinary') AS applicable")" || migrate_failed "preparation account coverage" "$work_dir"
    migration_save "$work_dir/preparation-accounts.json" "$accounts"
  fi
  python3 -I - "$work_dir" "$1" <<'PY_STAGE' || migrate_failed "migration stage identity or preparation report" "$work_dir"
import json, re, sys
work, stage = sys.argv[1:]
def read(name):
    with open(work + "/" + name) as f: return json.load(f)
def require(ok):
    if not ok: raise ValueError("migration stage mismatch")
try:
    receipt, validated, status = read("receipt.json"), read("validate.json"), read("status.json")
    require(receipt.get("contract_version") == 1)
    for field in ("import_id", "source_sha256", "schema_sha256"):
        require(isinstance(receipt.get(field), str) and bool(receipt[field]))
        require(validated.get(field) == status.get(field) == receipt[field])
    for field in ("source_sha256", "schema_sha256", "validation_sha256"):
        require(isinstance(validated.get(field), str) and re.fullmatch("[0-9a-f]{64}", validated[field]))
    for doc, command in ((validated, "validate"), (status, "status")):
        require(doc.get("contract_version") == 1 and doc.get("command") == command)
        require(doc.get("phase") == "validated")
    require(status.get("validation_sha256") == validated["validation_sha256"])
    if stage == "prepared":
        prepared = read("prepare-bulk-seen.json")
        require(prepared.get("contract_version") == 1 and prepared.get("command") == "prepare-bulk-seen")
        require(prepared.get("phase") == "validated")
        for field in ("import_id", "source_sha256", "schema_sha256", "validation_sha256"):
            require(prepared.get(field) == validated[field])
        accounts = prepared.get("report", {}).get("bulk_seen_preparation")
        require(isinstance(accounts, list))
        seen = set()
        for row in accounts:
            account = row.get("account")
            require(isinstance(account, str) and account and account not in seen)
            seen.add(account)
            require(row.get("outcome") in ("verified", "reconciled"))
            require(type(row.get("order_changed")) is bool)
            require(row["outcome"] != "verified" or not row["order_changed"])
        applicable = read("preparation-accounts.json")
        require(isinstance(applicable, list) and all(isinstance(a, str) for a in applicable))
        require(len(applicable) == len(set(applicable)) and seen == set(applicable))
except (OSError, ValueError, TypeError, KeyError, AttributeError):
    sys.stderr.write("harklight-postgres: saved validation, destination or preparation report is inconsistent or incomplete\n")
    sys.exit(1)
PY_STAGE
}

# Verify the importer's staged identity material against its COMPLETE.json and
# install only the listed files at their mapped locations. Fail closed.
install_material() {
  python3 -I - "$work_dir/validate.json" "$work_dir/material-map.json" "$work_dir" "${1:-install}" <<'PY' || return 1
import hashlib, json, os, shutil, sys
vpath, mpath, work = sys.argv[1:4]
verify_only = sys.argv[4] == "verify-only"
def die(msg):
    sys.stderr.write("harklight-postgres: material check failed: " + msg + "\n"); sys.exit(1)
def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
v = json.load(open(vpath)); mapping = json.load(open(mpath))
mat = v.get("material")
if not isinstance(mat, dict) or not all(k in mat for k in ("root", "manifest_sha256", "files")):
    die("validate output has no complete material section")
root = os.path.realpath(mat["root"]); parent = os.path.dirname(root)
if os.path.commonpath([os.path.realpath(work), root]) != os.path.realpath(work):
    die("staging root is outside the migration work directory")
def private(path, what):
    if os.stat(path).st_mode & 0o077:
        die(what + " is not private (mode " + oct(os.stat(path).st_mode & 0o777) + "): " + path)
d = root
while True:
    private(d, "a staging directory")
    if d == os.path.realpath(work):
        break
    d = os.path.dirname(d)
for dirpath, dirnames, filenames in os.walk(root, onerror=lambda e: die("cannot read the staging tree: " + str(e))):
    private(dirpath, "a staging directory")
    for n in dirnames:
        private(os.path.join(dirpath, n), "a staging directory")
complete = os.path.join(parent, "COMPLETE.json")
if os.path.isfile(complete):
    private(complete, "COMPLETE.json")
if not os.path.isfile(complete) or sha(complete) != mat["manifest_sha256"]:
    die("COMPLETE.json is missing or does not match its recorded digest")
c = json.load(open(complete))
if c.get("files") != mat["files"]:
    die("COMPLETE.json inventory differs from the saved report")
for k in ("import_id", "source_sha256", "schema_sha256"):
    if c.get(k) != v.get(k):
        die("COMPLETE.json identity differs from the validated import (" + k + ")")
listed = {}
for f in mat["files"]:
    rel = f.get("path", "")
    if not rel or rel.startswith("/") or "//" in rel or ".." in rel.split("/"):
        die("unsafe staged path " + repr(rel))
    src = os.path.realpath(os.path.join(root, rel))
    if os.path.commonpath([root, src]) != root or not os.path.isfile(src):
        die("staged file missing or outside the staging root: " + rel)
    private(src, "a staged file")
    if os.path.getsize(src) != f.get("size") or sha(src) != f.get("sha256"):
        die("staged file length or hash differs: " + rel)
    listed[rel] = src
if len(listed) != len(mat["files"]):
    die("duplicate material path")
actual = {os.path.relpath(os.path.join(d, f), root) for d, _, files in os.walk(root) for f in files}
if actual != set(listed):
    die("staged tree differs from the complete material inventory")
missing = sorted(set(mapping) - set(listed))
if missing:
    die("required material was not staged: " + ", ".join(missing))
extra = sorted(set(listed) - set(mapping))
if extra:
    die("staged files outside the export map: " + ", ".join(extra))
if verify_only:
    sys.exit(0)
plan = []
for rel, src in sorted(listed.items()):
    dest = mapping[rel]
    if os.path.exists(dest):
        if sha(dest) != sha(src):
            die("the existing file differs from the verified staged copy and was not overwritten: " + dest)
        if os.stat(dest).st_mode & 0o077:
            die("the existing identity file is identical but not private (mode " + oct(os.stat(dest).st_mode & 0o777) + "); fix its mode and resume: " + dest)
        continue
    plan.append((src, dest))
for src, dest in plan:
    os.makedirs(os.path.dirname(dest), mode=0o700, exist_ok=True)
    tmp = dest + ".hk-install"
    shutil.copyfile(src, tmp); os.chmod(tmp, 0o600); os.replace(tmp, dest)
print("installed %d file(s); %d already identical" % (len(plan), len(listed) - len(plan)))
PY
}

# Persist only entries created here, including the existing parent receiving the
# first new directory. Unchanged ancestors need only be traversable, not readable.
migration_create_work_directory() {
  python3 -I - "$root/migration" "$1" "$2" "$3" "$4" <<'PY_SYNC'
import json, os, sys, uuid
from pathlib import Path

def sync(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try: os.fsync(fd)
    finally: os.close(fd)

def save(path, value):
    with open(str(path) + '.partial', 'w') as f:
        os.chmod(f.name, 0o600)
        json.dump(value, f, sort_keys=True); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.replace(str(path) + '.partial', path)
    sync(path.parent)

parent, work = Path(sys.argv[1]), Path(sys.argv[2])
assert work.parent == parent
expected = dict(contract_version=2, backup=json.loads(sys.argv[3]),
                source_fingerprint=sys.argv[4], setup_options=json.loads(sys.argv[5]))
missing = []
path = parent
while not path.is_dir():
    missing.append(path); path = path.parent
for path in reversed(missing):
    path.mkdir(mode=0o700); sync(path); sync(path.parent)
intent = work.with_name(work.name + '.intent.json')
if intent.exists():
    binding = json.load(open(intent))
    assert all(binding.get(k) == v for k, v in expected.items()), 'migration binding or setup options differ'
    uuid.UUID(binding['setup_operation_id'])
else:
    assert not work.exists(), 'migration directory has no published intent'
    binding = dict(expected, setup_operation_id=str(uuid.uuid4()))
    save(intent, binding)
if not work.exists():
    work.mkdir(mode=0o700); sync(work); sync(parent)
record = work / 'migration.json'
if record.exists():
    assert json.load(open(record)) == binding, 'migration journal differs from intent'
else:
    assert not work.is_symlink() and work.stat().st_uid == os.getuid()
    assert not work.stat().st_mode & 0o077
    assert {p.name for p in work.iterdir()} <= {'migration.json.partial'}, 'unattributed migration contents'
    save(record, binding)
print(json.dumps(binding, sort_keys=True))
PY_SYNC
}

# Prove the old Server is stopped on every invocation, resume included:
# the unit must be inactive or failed with no main process.
require_stopped() {
  command -v systemctl >/dev/null 2>&1 || fail "cannot prove Harklight Server is stopped (no systemctl); stop it by hand and use a systemd user session for the migration"
  local active pid load
  load="$(systemctl_user show --property=LoadState --value "$SERVER_UNIT" 2>/dev/null)" ||
    fail "cannot read the load state of $SERVER_UNIT; refusing to migrate"
  [[ "$load" == loaded || "$load" == masked ]] || fail "$SERVER_UNIT is not a loaded unit (load state: $load), so its stopped state proves nothing; refusing to migrate"
  active="$(systemctl_user show --property=ActiveState --value "$SERVER_UNIT" 2>/dev/null)" ||
    fail "cannot read the state of $SERVER_UNIT; refusing to migrate"
  pid="$(systemctl_user show --property=MainPID --value "$SERVER_UNIT" 2>/dev/null)" ||
    fail "cannot read the process of $SERVER_UNIT; refusing to migrate"
  [[ "$pid" == 0 && ( "$active" == inactive || "$active" == failed ) ]] ||
    fail "Harklight Server is not proven stopped ($SERVER_UNIT is $active, main process $pid); stop it and keep it stopped"
}

# The importer must declare itself ready through its read-only capabilities
# command before any side effect. A status that merely answers for a missing
# receipt does not authorize anything. Unknown or failing probes refuse.
require_importer() {
  [[ -x "$migration_bin" ]] || fail "the packaged importer ($migration_bin) is not available, so the store cannot be migrated. Nothing was changed."
  local out
  out="$("$migration_bin" capabilities 2>/dev/null)" || out=""
  if ! python3 -I - "$out" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
    need = {"export", "verify", "import", "status", "validate", "prepare-bulk-seen"}
    ok = (d.get("contract_version") == 1 and d.get("command") == "capabilities"
          and d.get("migration_ready") is True and need <= set(d.get("commands", [])))
except Exception:
    ok = False
sys.exit(0 if ok else 1)
PY
  then
    fail "this release's importer does not report that the migration pipeline is ready (capabilities), so the store cannot be migrated. Nothing was changed."
  fi
}

# Fingerprint of the stopped source: main file digest and size, WAL and SHM
# presence, size and digest. Also refuses while any process has one of them open.
source_fingerprint() {
  python3 -I - "$state/relay.sqlite3" <<'PY'
import hashlib, os, sys
main = sys.argv[1]
names = [main, main + "-wal", main + "-shm", main + "-journal"]
real = {os.path.realpath(n) for n in names}
me = os.getpid()
for pid in filter(str.isdigit, os.listdir("/proc")):
    if int(pid) == me:
        continue
    try:
        fds = os.listdir("/proc/%s/fd" % pid)
    except OSError:
        continue
    for fd in fds:
        try:
            if os.path.realpath(os.readlink("/proc/%s/fd/%s" % (pid, fd))) in real:
                sys.stderr.write("a running process (pid %s) has the source store open; refusing\n" % pid); sys.exit(3)
        except OSError:
            continue
def digest(path):
    if not os.path.exists(path):
        return "absent"
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return "%s:%d" % (h.hexdigest(), os.path.getsize(path))
for label, n in zip(("main", "wal", "shm", "journal"), names):
    print("%s=%s" % (label, digest(n)))
PY
}

# On every run, including a resume, the source must still be the stopped,
# unopened store that was backed up and exported.
confirm_source() {
  local now
  now="$(source_fingerprint)" || fail "the source store could not be confirmed unchanged and unopened"
  if [[ -f "$work_dir/source.manifest" ]]; then
    [[ "$now" == "$(< "$work_dir/source.manifest")" ]] ||
      fail "the source store changed since this migration was backed up and exported (main, WAL or SHM differ); it must be unchanged. Restore the original or start a new migration from a fresh backup"
  elif [[ -f "$work_dir/done.backup" ]]; then
    fail "$work_dir has a backup but no source fingerprint; start a new migration"
  fi
  printf '%s' "$now"
}

migrate_setup() {
  local self_dir
  self_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
  migration_bin="${migration_bin:-$self_dir/harklight-migration}"
  require_importer
  [[ -f "$state/relay.sqlite3" ]] || fail "no FORMAT32 store at $state/relay.sqlite3"
  require_stopped
}

migrate_connect() {
  find_pg_bin
  load_config
  [[ "$rt_name" == "$ROLE" && "$mg_name" == "$MIGRATOR" ]] || fail "migration destination roles differ from the owned local setup"
  [[ "$(psql_admin postgres -c 'show data_directory')" == "$data_dir" ]] || fail "migration destination is not the owned local cluster"
  check_roles
  export HARKLIGHT_MIGRATOR_URL="$mg_url" HARKLIGHT_MIGRATOR_PASSWORD_FILE="$mg_pwfile"
  if [[ -n "${pg_ca:-}" ]]; then export HARKLIGHT_MIGRATOR_CA_FILE="$pg_ca"; fi
}

material_failed() {
  cat >&2 <<EOF
harklight-postgres: the importer's identity material could not be verified and installed.
The destination has NOT been activated by this command. Do not start Harklight Server.
Fix the cause and run: harklight-postgres migrate --resume $work_dir
EOF
  exit 2
}

do_migrate() {
  migrate_setup
  if [[ -s "$state/relay.sqlite3-wal" || -s "$state/relay.sqlite3-journal" ]]; then
    fail "the stopped store is not checkpointed; start the current release once and stop it cleanly, then retry"
  fi
  local admission prior setup_out fp binding options
  local backup_args=()
  if [[ -n "$resume_dir" ]]; then
    work_dir="$resume_dir"
    local binding_file="$work_dir/migration.json"
    [[ -f "$binding_file" ]] || binding_file="$work_dir.intent.json"
    [[ -f "$binding_file" ]] || fail "this work directory lacks a backup-before-setup identity; do not adopt an older or unrelated destination"
    binding="$(cat "$binding_file")"
    prior="$(json_field "$binding" backup)"
    [[ -z "$original_backup" || "$original_backup" == "$(json_field "$prior" archive)" ]] || fail "--backup differs from the archive pinned by this migration"
    original_backup="$(json_field "$prior" archive)"
    [[ -f "$work_dir/done.export" ]] || backup_args+=(--pre-export)
  else
    [[ -n "$original_backup" && "$original_backup" = /* ]] || fail "migrate requires --backup with the absolute path of the original stopped FORMAT32 archive; run backup before setup"
    [[ ! -e "$pgroot" && ! -e "$env_file" && ! -e "$setup_journal" ]] || fail "migration requires an empty, unpublished destination with no existing setup; preserve this destination"
    backup_args+=(--pristine)
  fi
  admission="$(format32_recovery verify-backup "$original_backup" "${backup_args[@]}")" || fail "the original backup, stopped source, package or persistent hold could not be verified"
  find_pg_bin
  options="$(python3 -I -c 'import json,sys
print(json.dumps(dict(zip(("pg_bin","port","service","min_free_mb"),sys.argv[1:]))))' "$pg_bin" "$port" "$use_service" "$min_free_mb")"
  fp="$(source_fingerprint)" || fail "cannot fingerprint stopped source"
  if [[ -z "$resume_dir" ]]; then
    work_dir="$root/migration/convert-$(json_field "$admission" operation_id)"
  else
    [[ "$work_dir" == "$root/migration/convert-$(json_field "$admission" operation_id)" ]] || fail "migration work directory differs from the original backup binding"
  fi
  binding="$(migration_create_work_directory "$work_dir" "$admission" "$fp" "$options")" || fail "migration binding or setup options differ; preserve the original operation"
  if [[ ! -f "$work_dir/source.manifest" ]]; then migration_save "$work_dir/source.manifest" "$fp"; fi
  confirm_source >/dev/null
  note "migration work directory: $work_dir"
  local bundle="$work_dir/bundle" receipt="$work_dir/receipt.json" out validation_sha externals
  migration_setup_operation="$(json_field "$binding" setup_operation_id)"
  if [[ ! -f "$setup_journal" ]]; then
    [[ ! -e "$pgroot" && ! -e "$env_file" && ! -e "$work_dir/setup.json" && ! -e "$work_dir/done.setup" ]] || fail "migration setup journal missing; preserve this destination"
    setup_record "planned"
  fi
  python3 -I - "$work_dir/setup.json" "$setup_journal" "$migration_setup_operation" "$pgroot/.setup-owner.json" <<'PY_SETUP_BOUND' || fail "destination setup identity differs from this migration; preserve it"
import json, os, sys
receipt, journal, expected, marker = sys.argv[1:]
current = json.load(open(journal))
assert current['operation_id'] == expected and current.get('migration_operation_id') == expected
if os.path.exists(marker):
    owner = json.load(open(marker))
    assert owner['operation_id'] == expected and owner.get('attempt_id') == current.get('attempt_id')
if os.path.exists(receipt):
    assert json.load(open(receipt)) == current, 'existing setup receipt differs'
PY_SETUP_BOUND
  # Completed setup performs the same pinned local endpoint checks on every
  # migration invocation, including when the local done marker already exists.
  local setup_args=(setup --root "$root" --state "$state" --pg-bin "$pg_bin" --port "$port" --resume "$setup_journal")
  ((use_service)) || setup_args+=(--no-service)
  [[ -z "$min_free_mb" ]] || setup_args+=(--min-free-mb "$min_free_mb")
  "$0" "${setup_args[@]}" >/dev/null || migrate_failed "local setup (original backup remains held)" "$work_dir"
  setup_out="$(cat "$setup_journal")"
  if [[ ! -f "$work_dir/setup.json" ]]; then migration_save "$work_dir/setup.json" "$setup_out"; fi
  python3 -I - "$work_dir/setup.json" "$setup_journal" "$pgroot/.setup-owner.json" "$migration_setup_operation" <<'PY_SETUP_ID' || fail "destination setup identity differs from this migration; preserve it"
import json,sys
saved,current,marker=[json.load(open(p)) for p in sys.argv[1:4]]
assert saved == current and current["phase"] == "complete"
assert marker["operation_id"] == current["operation_id"] == sys.argv[4]
PY_SETUP_ID
  migration_save "$work_dir/done.setup" setup
  migrate_connect
  confirm_source >/dev/null

  if [[ ! -f "$work_dir/done.export" ]]; then
    format32_recovery verify-backup "$original_backup" --pre-export >/dev/null || migrate_failed "backup-bound export inputs" "$work_dir"
    externals="$(external_refs)" || migrate_failed "material map (an external path cannot be captured)" "$work_dir"
    # The applied-score record is Server output, not migration material: it is
    # left untouched and stays covered by the single backup/restore command.
    externals="$(printf '%s\n' "$externals" | grep -v '^ATTENTION_SERVER_JEV_SCORE_RECORD_PATH	' || true)"
    python3 -I - "$state" "$work_dir/material-map.json" "$externals" <<'PY' || migrate_failed "material map" "$work_dir"
import json, os, sys
state, out, externals = sys.argv[1:4]
def walk_error(err):
    raise err
m = {}
for name in ("server.env", "person-id"):
    path = os.path.join(state, name)
    if os.path.isfile(path):
        m[name] = path
for sub in ("tls", "owner"):
    base = os.path.join(state, sub)
    if not os.path.isdir(base):
        continue
    for dirpath, _, files in os.walk(base, onerror=walk_error):
        for f in files:
            p = os.path.join(dirpath, f)
            if os.path.isfile(p):
                m[os.path.relpath(p, state)] = p
for line in externals.splitlines():
    if "\t" in line:
        _, p = line.split("\t", 1)
        m["external" + p] = p
with open(out, "w") as fh:
    json.dump(m, fh, indent=1, sort_keys=True)
os.chmod(out, 0o600)
PY
    format32_recovery verify-backup "$original_backup" --pre-export --material-map "$work_dir/material-map.json" >/dev/null || migrate_failed "backup-bound selected material" "$work_dir"
    rm -rf -- "$bundle"
    migration_step export export --source "$state/relay.sqlite3" --output "$bundle" --unit "$SERVER_UNIT" --material-map "$work_dir/material-map.json" >/dev/null
    migration_step verify verify "$bundle" >/dev/null
    : > "$work_dir/done.export"
    note "export and verify passed"
  fi

  if [[ ! -f "$work_dir/done.validate" ]]; then
    migration_step import import --bundle "$bundle" --receipt "$receipt" >/dev/null
    note "import completed"
    out="$(migration_step validate validate --bundle "$bundle" --receipt "$receipt")"
    validation_sha="$(json_field "$out" validation_sha256)"
    [[ "$validation_sha" =~ ^[0-9a-f]{64}$ ]] || migrate_failed "validate (no validation digest)" "$work_dir"
    migration_step status status --receipt "$receipt" >/dev/null
    verify_migration_stage validated
    migration_save "$work_dir/done.validate" '{}'
    note "validation passed ($validation_sha)"
  fi
  # Always use status on resume: after preparation starts, import/validate
  # intentionally refuse. Repeat preparation to recover a lost response or a
  # partially prepared account set; never treat a local marker as proof.
  migration_step status status --receipt "$receipt" >/dev/null
  verify_migration_stage validated
  migration_step prepare-bulk-seen prepare-bulk-seen --bundle "$bundle" --receipt "$receipt" >/dev/null
  verify_migration_stage prepared
  confirm_source >/dev/null
  note "Bulk Seen preparation passed; account outcomes: $work_dir/prepare-bulk-seen.json"
  "$0" apply-grants --root "$root" --state "$state" --pg-bin "$pg_bin" >/dev/null || migrate_failed "apply-grants" "$work_dir"
  "$0" verify-roles --root "$root" --state "$state" --pg-bin "$pg_bin" >/dev/null || migrate_failed "verify-roles" "$work_dir"
  if ! out="$(install_material)"; then material_failed; fi
  note "identity material verified: $out"
  note "The destination is imported, validated and prepared. It has NOT been activated; server.env was not changed and Harklight Server was not started."
  note "Activation is not part of this command and is not available yet."
}

# ------------------------------------------------------- backup / restore

format32_recovery() {
  local helper here
  here="$(cd -- "$(dirname -- "$0")" && pwd)"
  if [[ -f "$here/../libexec/format32-recovery.py" ]]; then
    helper="$here/../libexec/format32-recovery.py"
  else
    helper="$here/postgres/format32-recovery.py"
  fi
  [[ -f "$helper" ]] || fail "the FORMAT32 backup component is missing from this package"
  python3 -I "$helper" "$@" --root "$root" --state "$state" --unit-dir "$unit_dir"
}

do_format32_backup() {
  local out=$1 refs
  ((!online)) || fail "a FORMAT32 backup requires the Server stopped; --online is not supported"
  refs="$(external_refs format32)" || exit 1
  printf '%s' "$refs" | python3 -I -c 'import json,sys
print(json.dumps([line.split("\t",1)[1] for line in sys.stdin.read().splitlines() if "\t" in line]))' |
    format32_recovery backup "$out" || fail "FORMAT32 backup incomplete; keep the Server stopped and retry the same archive path"
  note "FORMAT32 backup verified: $out. The Server remains stopped with a persistent migration hold."
  note "Keep the recovery journal in ROOT/migration. The archive contains the original recovery metadata; no PostgreSQL setup is needed."
}

guard_server_stopped() {
  if ((!online)) && server_running; then
    fail "Harklight Server is running; stop it first so the database and state files match (or pass --online to accept an inconsistent copy)"
  fi
}

sha() { sha256sum -- "$1" | cut -d' ' -f1; }

# Files and directories server.env points at outside the state directory.
# Regular files are captured into the archive; anything else is refused so a
# backup never silently lacks bytes the Server needs. Prints NAME<TAB>path.
external_refs() {
  [[ -f "$state/server.env" ]] || return 0
  python3 -I - "$state" "$root" "$state/server.env" "${1:-postgres}" <<'PY'
import os, subprocess, sys
state, root, envfile, mode = sys.argv[1:5]
def dump(cmd):
    out = subprocess.run(["env", "-i", "HOME=" + os.environ["HOME"], "PATH=" + os.environ["PATH"],
                          "bash", "-c", cmd, "x", envfile], capture_output=True).stdout
    return dict(kv.split(b"=", 1) for kv in out.split(b"\0") if b"=" in kv)
base = dump("env -0")
new = dump('set -a; source "$1" >/dev/null 2>&1; env -0')
inside = [os.path.realpath(p) for p in
          (state, root + "/releases", root + "/current", root + "/bin", root + "/postgres", root + "/backups")]
refused, found = [], []
for name, value in sorted(new.items()):
    if base.get(name) == value or name in (b"PWD", b"SHLVL", b"_", b"OLDPWD"):
        continue
    name, value = name.decode(), value.decode(errors="replace")
    if not value.startswith("/") or name.endswith(("POSTGRES_PASSWORD_FILE", "POSTGRES_CA_FILE")):
        continue
    if "\t" in value or "\n" in value or "/../" in value + "/":
        refused.append(name + "=" + value + " (unsupported characters)"); continue
    real = os.path.realpath(value)
    if mode != "format32" and any(real == d or real.startswith(d + "/") for d in inside):
        continue
    try:
        st = os.stat(real)
    except FileNotFoundError:
        continue
    except OSError as err:
        refused.append(name + "=" + value + " (cannot be inspected: " + err.strerror + ")"); continue
    import stat as statmod
    if mode == "format32" and statmod.S_ISDIR(st.st_mode):
        # The explicit state/package captures handle directory settings. File
        # settings are never excluded here by location: the recovery planner
        # checks both their spelling and bytes against its actual inventory.
        directories = [os.path.realpath(state), os.path.realpath(root + "/current")]
        if any(real == d or real.startswith(d + "/") for d in directories):
            continue
    if statmod.S_ISREG(st.st_mode) and os.access(real, os.R_OK):
        found.append((name, value))
    else:
        refused.append(name + "=" + value + " (not a readable regular file)")
if refused:
    sys.stderr.write("harklight-postgres: server.env refers to paths outside the state directory that a backup cannot capture:\n  "
                     + "\n  ".join(refused) + "\nMove them into the state directory or make them regular files; refusing to write an incomplete backup.\n")
    sys.exit(3)
for name, value in found:
    print(name + "\t" + value)
PY
}

do_backup() {
  local out=${positional[0]:-}
  [[ -n "$out" ]] || fail "usage: harklight-postgres backup ARCHIVE"
  [[ "$out" = /* ]] || out="$PWD/$out"
  if [[ ! -f "$env_file" ]]; then
    do_format32_backup "$out"
    return
  fi
  [[ ! -e "$out" ]] || fail "$out already exists; a backup is never overwritten"
  find_pg_bin
  require_tools pg_dump psql
  load_config
  [[ -d "$state" ]] || fail "state directory $state does not exist"
  guard_server_stopped
  psql_mg -c 'select 1' >/dev/null || fail "cannot connect to the database"

  local dbmb statemb need have
  dbmb="$(psql_mg -c 'select (pg_database_size(current_database()) / 1048576) + 1')"
  statemb="$(tree_mb "$state")"
  need=$(((dbmb + statemb) * 2 + 16))
  have="$(free_mb "$(dirname -- "$out")")"
  ((have >= need)) || fail "not enough free disk space for the backup: ${have} MB free, about ${need} MB required"

  work="$(mktemp -d "$(dirname -- "$out")/.harklight-backup.XXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  mg_run pg_dump --format=custom --no-owner --no-privileges --file "$work/database.dump" "$mg_url"
  tar -C "$state" --exclude=./postgres.env -cf "$work/state.tar" .
  local refs ext_n=0 name path
  refs="$(external_refs)" || exit 1
  mkdir -m 700 "$work/external"
  : > "$work/external/MAP"
  while IFS=$'\t' read -r name path; do
    [[ -n "$name" ]] || continue
    cp -p -- "$path" "$work/external/f$ext_n"
    printf 'f%s\t%s\t%s\t%s\n' "$ext_n" "$path" "$(sha "$work/external/f$ext_n")" "$(stat -c %a -- "$path")" >> "$work/external/MAP"
    ext_n=$((ext_n + 1))
  done <<< "$refs"
  tar -C "$work/external" -cf "$work/external.tar" .
  {
    printf 'format=%s\n' "$BACKUP_FORMAT"
    printf 'created=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'postgres_server=%s\n' "$(psql_mg -c 'show server_version')"
    printf 'database_sha256=%s\n' "$(sha "$work/database.dump")"
    printf 'state_sha256=%s\n' "$(sha "$work/state.tar")"
    printf 'external_sha256=%s\n' "$(sha "$work/external.tar")"
    printf 'external_files=%s\n' "$ext_n"
    printf 'tables=%s\n' "$(user_table_count)"
  } > "$work/MANIFEST"
  tar -C "$work" -cf "$work/archive.tar" MANIFEST database.dump state.tar external.tar
  chmod 600 "$work/archive.tar"
  mv -- "$work/archive.tar" "$out"
  note "backup written: $out ($(du -h -- "$out" | cut -f1)); it contains private keys: keep it protected"
}

do_restore() {
  local archive=${positional[0]:-}
  [[ -n "$archive" && -f "$archive" ]] || fail "usage: harklight-postgres restore ARCHIVE"
  if tar -tf "$archive" | grep -Fx 'MANIFEST.json' >/dev/null; then
    ((!online)) || fail "a FORMAT32 restore requires the Server stopped; --online is not supported"
    local restore_options=()
    if ((replace)); then restore_options+=(--replace); fi
    format32_recovery restore "$archive" "${restore_options[@]}" ||
      fail "FORMAT32 restore incomplete or refused; keep the Server stopped and preserve the journal"
    note "FORMAT32 installation restored and verified. The Server is still stopped; its migration hold was removed."
    return
  fi
  find_pg_bin
  require_tools pg_restore psql
  load_config
  guard_server_stopped

  work="$(mktemp -d "$root/.harklight-restore.XXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  local listing
  listing="$(tar -tf "$archive")" || fail "the archive cannot be read"
  [[ "$(printf '%s\n' "$listing" | sort | tr '\n' ' ')" == "MANIFEST database.dump external.tar state.tar " ]] ||
    fail "the archive does not have the expected contents"
  tar -C "$work" -xf "$archive" MANIFEST database.dump state.tar external.tar
  grep -Fqx "format=$BACKUP_FORMAT" "$work/MANIFEST" || fail "unsupported backup format"
  grep -Fqx "database_sha256=$(sha "$work/database.dump")" "$work/MANIFEST" || fail "database dump checksum differs; the archive is damaged"
  grep -Fqx "state_sha256=$(sha "$work/state.tar")" "$work/MANIFEST" || fail "state checksum differs; the archive is damaged"
  grep -Fqx "external_sha256=$(sha "$work/external.tar")" "$work/MANIFEST" || fail "external files checksum differs; the archive is damaged"
  mkdir -m 700 "$work/external"
  tar --no-same-owner -C "$work/external" -xf "$work/external.tar"
  local ext_conflicts="" eid edest esha emode
  while IFS=$'\t' read -r eid edest esha emode; do
    [[ -n "$eid" ]] || continue
    [[ "$eid" =~ ^f[0-9]+$ && "$edest" = /* && "/$edest/" != *"/../"* ]] || fail "the archive's external file map is unsafe"
    [[ "$(sha "$work/external/$eid")" == "$esha" ]] || fail "an external file in the archive is damaged"
    if [[ -e "$edest" && "$(sha "$edest" 2>/dev/null || true)" != "$esha" ]]; then ext_conflicts+=" $edest"; fi
  done < "$work/external/MAP"
  if [[ -n "$ext_conflicts" ]] && ((!replace)); then
    fail "these files outside the state directory already exist with different content (pass --replace to keep them aside as .pre-restore and restore the archived ones):$ext_conflicts"
  fi
  if tar -tf "$work/state.tar" | grep -Eq '(^|/)\.\.(/|$)|^/'; then fail "the state archive has unsafe paths"; fi

  psql_mg -c 'select 1' >/dev/null || fail "cannot connect to the database"
  local existing
  existing="$(user_table_count)"
  if [[ "$existing" != 0 ]] && ((!replace)); then
    fail "the database already holds $existing objects; pass --replace to overwrite it (take a backup first)"
  fi

  if [[ "$existing" != 0 ]]; then
    if [[ -f "$pgroot/cluster.port" && -d "$data_dir" ]]; then
      psql_admin postgres >/dev/null <<EOF
DROP DATABASE $DBNAME WITH (FORCE);
CREATE DATABASE $DBNAME OWNER $MIGRATOR ENCODING 'UTF8' TEMPLATE template0;
REVOKE ALL ON DATABASE $DBNAME FROM PUBLIC;
GRANT CONNECT ON DATABASE $DBNAME TO $ROLE;
EOF
      psql_mg -c 'revoke create on schema public from public' >/dev/null
    else
      psql_mg -c 'drop owned by current_user cascade' >/dev/null
      psql_mg -c 'create schema if not exists public' >/dev/null
    fi
  fi
  mg_run pg_restore --no-owner --no-privileges --exit-on-error --single-transaction \
    --dbname "$mg_url" "$work/database.dump"

  local expected got
  expected="$(sed -n 's/^tables=//p' "$work/MANIFEST")"
  got="$(user_table_count)"
  [[ "$expected" == "$got" ]] || fail "restored $got tables but the backup recorded $expected"
  # Grants are not part of the dump; give the runtime role its privileges back.
  if [[ "$(psql_mg -c "select count(*) from pg_namespace where nspname = '$schema'")" == 1 ]]; then
    grants_sql "$schema" | psql_mg >/dev/null
  fi
  check_roles

  # Swap the state directory only after the database restored cleanly.
  local staged="$work/state" previous=""
  mkdir -m 700 -- "$staged"
  tar --no-same-owner -C "$staged" -xf "$work/state.tar"
  if [[ -e "$state" ]]; then
    previous="$state.pre-restore-$(date -u +%Y%m%dT%H%M%SZ)"
    mv -- "$state" "$previous"
    [[ ! -f "$previous/postgres.env" ]] || cp -p -- "$previous/postgres.env" "$staged/postgres.env"
  fi
  mv -- "$staged" "$state"
  chmod 700 "$state"
  while IFS=$'\t' read -r eid edest esha emode; do
    [[ -n "$eid" ]] || continue
    if [[ -e "$edest" ]]; then
      [[ "$(sha "$edest")" != "$esha" ]] || continue
      mv -- "$edest" "$edest.pre-restore-$(date -u +%Y%m%dT%H%M%SZ)"
    fi
    mkdir -p -m 700 -- "$(dirname -- "$edest")"
    install -m "$emode" -- "$work/external/$eid" "$edest"
  done < "$work/external/MAP"
  note "restored $got tables and the state directory to $state"
  [[ -z "$previous" ]] || note "the previous state directory was kept at $previous"
}

case "$cmd" in
  preflight) do_preflight local ;;
  setup)
    [[ -z "$remote_url" || -z "$resume_dir" ]] || fail "--resume applies only to the recorded local setup; remote options cannot change it"
    if [[ -n "$remote_url" ]]; then do_setup_remote; else do_setup_local; fi ;;
  print-tls-mode) pg_ca=${ca_file:-}; ssl_default "${positional[0]:?}" ;;
  status) do_status ;;
  apply-grants) do_apply_grants ;;
  verify-roles) do_verify_roles ;;
  migrate) do_migrate ;;
  backup) do_backup ;;
  restore) do_restore ;;
  *) usage ;;
esac
