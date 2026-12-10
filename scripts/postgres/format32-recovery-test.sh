#!/usr/bin/env bash
# Canonical recovery component suite on a disposable Linux test runner.
# A fresh uid keeps unrelated runner processes out of the source-owner scope;
# the production observer and its refusal behavior are unchanged.
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'run with sudo on a disposable test runner' >&2; exit 2; }
here="$(cd -- "$(dirname -- "$0")" && pwd)"
scratch="$(mktemp -d /tmp/harklight-recovery-test.XXXXXXXX)"
fixture_user="hlrec-${scratch##*.}"
fixture_user="${fixture_user,,}"
fixture_uid=""

cleanup() {
  local result=$? cleanup_failed=0
  trap - EXIT HUP INT TERM
  if [[ -n "$fixture_uid" ]]; then
    if pgrep -u "$fixture_uid" >/dev/null; then
      echo 'fixture process remained after suite; terminating it' >&2
      cleanup_failed=1
      pkill -KILL -u "$fixture_uid" || true
    fi
    if pgrep -u "$fixture_uid" >/dev/null; then
      echo 'fixture process absence not verified' >&2
      exit 1
    fi
    timeout --kill-after=2s 5s userdel "$fixture_user" || cleanup_failed=1
    if getent passwd "$fixture_user" >/dev/null; then cleanup_failed=1; fi
  fi
  rm -rf -- "$scratch"
  if [[ -e "$scratch" ]]; then cleanup_failed=1; fi
  if ((cleanup_failed)); then exit 1; fi
  echo 'cleanup verified: fixture processes, user and scratch absent'
  exit "$result"
}
trap cleanup EXIT
trap 'exit 143' HUP INT TERM

# useradd refuses an existing name; no existing identity can be adopted.
useradd --system --user-group --no-create-home --home-dir "$scratch/home" \
  --shell /usr/sbin/nologin "$fixture_user"
fixture_uid="$(id -u "$fixture_user")"
mkdir -p "$scratch/source/scripts/postgres" "$scratch/home" "$scratch/tmp"
cp "$here/../harklight-postgres.sh" "$scratch/source/scripts/"
cp "$here/format32-backup.py" "$here/format32-recovery.py" \
  "$here/format32-recovery-test.py" "$scratch/source/scripts/postgres/"
chown -R "$fixture_user:$fixture_user" "$scratch"
chmod 700 "$scratch" "$scratch/home" "$scratch/tmp"
timeout --signal=TERM --kill-after=10s 2m runuser -u "$fixture_user" -- \
  env -i HOME="$scratch/home" PATH=/usr/bin:/bin TMPDIR="$scratch/tmp" \
  python3 -I "$scratch/source/scripts/postgres/format32-recovery-test.py"
