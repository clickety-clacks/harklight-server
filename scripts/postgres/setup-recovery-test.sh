#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
pg_bin="${1:-/usr/lib/postgresql/16/bin}"
scratch="$(mktemp -d)"
chmod 700 "$scratch"
cleanup() {
  local status=$? version rc failed=0
  trap - EXIT HUP INT TERM
  while IFS= read -r -d '' version; do
    "$pg_bin/pg_ctl" -D "${version%/PG_VERSION}" -m immediate -w stop >/dev/null 2>&1 || true
    rc=0
    "$pg_bin/pg_ctl" -D "${version%/PG_VERSION}" status >/dev/null 2>&1 || rc=$?
    ((rc == 3)) || failed=1
  done < <(find "$scratch" -name PG_VERSION -print0)
  if ((failed)); then echo "setup test cluster stop unverified; scratch preserved: $scratch" >&2; exit 1; fi
  rm -rf -- "$scratch"
  [[ ! -e "$scratch" ]] || exit 1
  echo 'cleanup verified: setup fixture clusters stopped and scratch absent'
  exit "$status"
}
trap cleanup EXIT
trap 'exit 143' HUP INT TERM
TMPDIR="$scratch" timeout --signal=TERM --kill-after=10s 2m \
  python3 -I "$here/setup-recovery-test.py" "$here/../harklight-postgres.sh" "$pg_bin"
