#!/usr/bin/env bash
# Run orchestration under a dedicated source-owner uid, preserving real /proc checks.
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'run with sudo on a disposable test runner' >&2; exit 2; }
here="$(cd -- "$(dirname -- "$0")" && pwd)"
pg_bin="${1:-/usr/lib/postgresql/16/bin}"
scratch="$(mktemp -d /tmp/harklight-migrate-test.XXXXXXXX)"
fixture_user="hlmig-${scratch##*.}"
fixture_user="${fixture_user,,}"
fixture_uid=""
cleanup() {
  local result=$? failed=0 rc=0
  trap - EXIT HUP INT TERM
  if [[ -n "$fixture_uid" ]]; then
    runuser -u "$fixture_user" -- "$pg_bin/pg_ctl" -D "$scratch/work/traverse-only/root/postgres/data" \
      -m immediate -t 20 -w stop >/dev/null 2>&1 || true
    runuser -u "$fixture_user" -- "$pg_bin/pg_ctl" -D "$scratch/work/traverse-only/root/postgres/data" \
      status >/dev/null 2>&1 || rc=$?
    ((rc == 3)) || failed=1
    if pgrep -u "$fixture_uid" >/dev/null; then
      failed=1
      pkill -KILL -u "$fixture_uid" || true
    fi
    if pgrep -u "$fixture_uid" >/dev/null; then
      echo "fixture process absence unverified; scratch retained: $scratch" >&2
      exit 1
    fi
    timeout --kill-after=2s 5s userdel "$fixture_user" || failed=1
    if getent passwd "$fixture_user" >/dev/null; then failed=1; fi
  fi
  rm -rf -- "$scratch"
  [[ ! -e "$scratch" ]] || failed=1
  ((failed == 0)) || exit 1
  echo 'cleanup verified: migration fixture PostgreSQL, processes, user and scratch absent'
  exit "$result"
}
trap cleanup EXIT
trap 'exit 143' HUP INT TERM
useradd --system --user-group --no-create-home --home-dir "$scratch/home" \
  --shell /usr/sbin/nologin "$fixture_user"
fixture_uid="$(id -u "$fixture_user")"
mkdir -p "$scratch/source/scripts" "$scratch/source/priv" "$scratch/home" "$scratch/tmp" \
  "$scratch/work/traverse-only/root"
cp "$here/../harklight-postgres.sh" "$scratch/source/scripts/"
cp -R "$here" "$scratch/source/scripts/postgres"
cp -R "$here/../../priv/postgres" "$scratch/source/priv/"
chown -R "$fixture_user:$fixture_user" "$scratch"
chmod 700 "$scratch" "$scratch/home" "$scratch/tmp" "$scratch/work"
# Only this unchanged ancestor belongs to root. The service user cannot list it.
chown 0:0 "$scratch/work/traverse-only"
chmod 711 "$scratch/work/traverse-only"
timeout --signal=TERM --kill-after=10s 7m runuser -u "$fixture_user" -- \
  env -i HOME="$scratch/home" PATH=/usr/bin:/bin TMPDIR="$scratch/tmp" \
  HARKLIGHT_PG_BIN="$pg_bin" HARKLIGHT_MIGRATE_TEST_SCRATCH="$scratch/work" \
  bash "$scratch/source/scripts/postgres/migrate-test.sh"
timeout --signal=TERM --kill-after=10s 3m runuser -u "$fixture_user" -- \
  env -i HOME="$scratch/home" PATH=/usr/bin:/bin TMPDIR="$scratch/tmp" \
  python3 -I "$scratch/source/scripts/postgres/migration-binding-test.py" \
    "$scratch/source/scripts/harklight-postgres.sh" "$pg_bin"
