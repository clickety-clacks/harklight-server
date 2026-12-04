#!/usr/bin/env bash
# Tests the installer's migrate orchestration against a contract-conforming
# test double, a private loopback PostgreSQL and the real schema files.
# Synthetic data only. Usage: migrate-test.sh [PATH/TO/harklight-postgres]
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
tool="${1:-$here/../harklight-postgres.sh}"
scratch="$(mktemp -d)"; chmod 700 "$scratch"
ancestor="$scratch/traverse-only"
root="$ancestor/root"; state="$root/state"
pass=0
pg_bin="${HARKLIGHT_PG_BIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -t/ -k5 -n | tail -n 1)}"
[[ -x "$pg_bin/postgres" ]] || { echo "PostgreSQL programs not found" >&2; exit 1; }
args=(--root "$root" --pg-bin "$pg_bin" --no-service)
cleanup() {
  local rc=$?
  trap - EXIT
  "$pg_bin/pg_ctl" -D "$root/postgres/data" -m immediate stop >/dev/null 2>&1 || true
  if "$pg_bin/pg_ctl" -D "$root/postgres/data" status >/dev/null 2>&1; then
    echo "FAIL - private PostgreSQL remains running; scratch retained" >&2
    exit 1
  fi
  chmod 700 "$scratch/ext" 2>/dev/null || true
  while IFS= read -r preserved; do
    if "$pg_bin/pg_ctl" -D "$preserved" status >/dev/null 2>&1; then
      echo "FAIL - preserved PostgreSQL remains running; scratch retained" >&2
      exit 1
    fi
  done < <(find "$root/migration" -path '*/destination-0/data' -type d 2>/dev/null)
  sudo -n chown "$(id -u):$(id -g)" "$ancestor"
  chmod 700 "$ancestor"
  rm -rf -- "$scratch"
  echo "cleanup verified: private PostgreSQL stopped and scratch removed"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$1"; }
bad() { printf 'FAIL - %s\n' "$1" >&2; exit 1; }
expect_fail() { local what=$1 text=$2 out; shift 2; if out="$("$@" 2>&1)"; then bad "$what: succeeded"; fi; [[ "$out" == *"$text"* ]] || bad "$what: expected '$text' in: $out"; ok "$what"; }
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

mkdir -p "$state/tls" "$state/owner" "$scratch/ext"; chmod 700 "$root" "$state"
# Model a service-owned install below an administrator-owned 0711 directory.
sudo -n chown 0:0 "$ancestor"; sudo -n chmod 711 "$ancestor"
python3 - "$ancestor" <<'PY_ACCESS' || bad "ancestor does not exercise EACCES"
import os, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
except PermissionError:
    pass
else:
    os.close(fd)
    raise AssertionError("ancestor unexpectedly readable")
PY_ACCESS
printf 'synthetic sqlite bytes\n' > "$state/relay.sqlite3"
printf 'synthetic external key\n' > "$scratch/ext/server.key"
printf 'synthetic score record\n' > "$scratch/ext/scores.jsonl"; chmod 600 "$scratch/ext/scores.jsonl"
printf 'export ATTENTION_SERVER_ENABLE=1\nexport ATTENTION_SERVER_KEYFILE=%q\nexport ATTENTION_SERVER_JEV_SCORE_RECORD_PATH=%q\n' "$scratch/ext/server.key" "$scratch/ext/scores.jsonl" > "$state/server.env"
echo person > "$state/person-id"; echo ca > "$state/tls/ca.pem"; echo id > "$state/owner/identity.key"
chmod 600 "$state/server.env" "$state/person-id" "$state/tls/ca.pem" "$state/owner/identity.key" "$scratch/ext/server.key"; chmod 700 "$state/tls" "$state/owner"
envsha() { sha256sum "$state/server.env" | cut -d' ' -f1; }
before_env="$(envsha)"

args+=(--port "$port")
export XDG_CONFIG_HOME="$scratch/config"
unit_dir="$XDG_CONFIG_HOME/systemd/user"
mkdir -p "$unit_dir" "$root/releases/original"
printf "original unit\n" > "$unit_dir/harklight-server.service"
printf "source_commit=original\nversion=fixture\n" > "$root/releases/original/BUILD_INFO"
ln -s releases/original "$root/current"
backup="$scratch/original.tar"
args+=(--backup "$backup")
fake="$here/fake-migration.sh"
export FAKE_DIR="$scratch/fake" FAKE_PSQL="$pg_bin/psql"; mkdir "$FAKE_DIR"
m() { PGPASSWORD="$(< "$root/postgres/harklight_migrator.password")" "$pg_bin/psql" --no-psqlrc -qtA -v ON_ERROR_STOP=1 "postgres://harklight_migrator@127.0.0.1:$port/harklight?sslmode=disable" "$@"; }
workdirs() { ls -d "$root"/migration/convert-*/ 2>/dev/null; }

# A systemctl shim whose unit state the test controls: "ACTIVESTATE MAINPID".
mkdir "$scratch/shim"
cat > "$scratch/shim/systemctl" <<'SH'
#!/bin/sh
read state pid < "$UNIT_STATE"
case "$*" in
  *harklight-migration-candidate.service*)
    printf 'LoadState=not-found\nActiveState=inactive\nMainPID=0\nFragmentPath=\n' ;;
  *LoadState,ActiveState,MainPID,FragmentPath,UnitFileState*)
    printf 'LoadState=%s\nActiveState=%s\nMainPID=%s\nFragmentPath=%s/systemd/user/harklight-server.service\nUnitFileState=enabled\n' "${LOAD_STATE:-loaded}" "$state" "$pid" "$XDG_CONFIG_HOME" ;;
  *is-active*) [ "$state" = active ] ;;
  *LoadState*) echo "${LOAD_STATE:-loaded}" ;;
  *ActiveState*) echo "$state" ;;
  *MainPID*) echo "$pid" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$scratch/shim/systemctl"
export UNIT_STATE="$scratch/unit.state"; echo "inactive 0" > "$UNIT_STATE"
export PATH="$scratch/shim:$PATH"
calls() { tr '\n' ' ' < "$FAKE_DIR/calls.log"; }
: > "$FAKE_DIR/calls.log"

# Build a synthetic package containing the contract double. The real staging
# and verification path is used, but this is not a real importer rehearsal.
strace -f -yy -s 4096 -e trace=fsync,execve -o "$scratch/backup.trace" \
  "$tool" backup "$backup" "${args[@]}" >/dev/null
export FAKE_REPORT_HELPER="$here/validation-report.py"
export FAKE_SCHEMA_DIR="$(cd "$here/../../priv/postgres" && pwd)"
package="$scratch/harklight-server-0.2.39-linux-x86_64"
mkdir -p "$package/bin"
printf 'product=Harklight Server\nversion=0.2.39\nsource_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nsource_status=\n' > "$package/BUILD_INFO"
printf 'synthetic guide\n' > "$package/SELF_HOST.md"
cp "$fake" "$package/bin/harklight-migration"
for name in attention_server harklight; do
  printf '#!/bin/sh\nexit 97\n' > "$package/bin/$name"; chmod 755 "$package/bin/$name"
done
cp "$tool" "$package/bin/harklight-postgres"
mkdir "$package/libexec"
cp "$here/format32-backup.py" "$here/format32-recovery.py" "$here/stage-package.py" "$here/validation-report.py" "$here/installed-material.py" "$package/libexec/"
candidate_archive="$scratch/candidate.tar.gz"
tar -czf "$candidate_archive" -C "$scratch" "${package##*/}"
"$tool" stage-package "$candidate_archive" "${args[@]}" --sha256 "$(sha256sum "$candidate_archive" | cut -d' ' -f1)" \
  --source-commit aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --version 0.2.39 > "$scratch/stage.json"
candidate_receipt="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["receipt"])' "$scratch/stage.json")"
args+=(--candidate "$candidate_receipt")
staged_package="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["package"])' "$candidate_receipt")"
expect_fail "migration refuses an unstaged command" "run migration with the staged package command" "$tool" migrate "${args[@]}"
tool="$staged_package/bin/harklight-postgres"
[[ -z "$(find "$staged_package" -name __pycache__ -print -quit)" ]] || bad "read-only candidate verification wrote into the package"
expect_fail "migrate refuses a missing candidate receipt" "could not be verified" "$tool" migrate "${args[@]}" --candidate "$scratch/missing"
expect_fail "an importer refusal does not authorize migration" "does not report that the migration pipeline is ready" \
  env FAKE_CAPABILITIES=refused "$tool" migrate "${args[@]}"
expect_fail "migrate refuses an importer that reports migration_ready false" "does not report that the migration pipeline is ready" \
  env FAKE_READY=false "$tool" migrate "${args[@]}"
expect_fail "migrate refuses an importer missing a pipeline command" "does not report that the migration pipeline is ready" \
  env FAKE_CAPABILITIES=partial "$tool" migrate "${args[@]}"
expect_fail "migrate requires preparation capability before creating work" "does not report that the migration pipeline is ready" \
  env FAKE_CAPABILITIES=no-preparation "$tool" migrate "${args[@]}"
[[ -z "$(workdirs)" ]] || bad "an unavailable importer left a work directory"

for st in "active 123" "failed 123" "activating 0"; do
  echo "$st" > "$UNIT_STATE"
  expect_fail "migrate refuses a Server not proven stopped ($st)" "not proven stopped" "$tool" migrate "${args[@]}"
done
echo "inactive 0" > "$UNIT_STATE"
expect_fail "migrate refuses a Server unit that is not loaded, even though it looks inactive" "not a loaded unit" \
  env LOAD_STATE=not-found "$tool" migrate "${args[@]}"
SAVE_PATH="$PATH"; export PATH="/usr/bin:/bin"; command -v systemctl >/dev/null && NOSYS=0 || NOSYS=1
if [[ "$NOSYS" == 1 ]]; then
  expect_fail "migrate refuses when it cannot observe the Server at all" "cannot prove" "$tool" migrate "${args[@]}"
fi
export PATH="$SAVE_PATH"
[[ -z "$(workdirs)" ]] || bad "a refused migration created a work directory"

printf 'wal' > "$state/relay.sqlite3-wal"
expect_fail "migrate refuses an un-checkpointed store" "not checkpointed" "$tool" migrate "${args[@]}"
rm "$state/relay.sqlite3-wal"

# An external path the backup cannot capture stops the migration before export.
cp "$state/server.env" "$scratch/server.env.keep"
printf 'export HK_TEST_DIR=%q\n' "$scratch/ext" >> "$state/server.env"
expect_fail "backup refuses an external configured path it cannot capture" "backup cannot capture" "$tool" backup "$backup" "${args[@]}"
[[ "$(calls)" != *export* ]] || bad "export ran despite an incomplete material map"
cp "$scratch/server.env.keep" "$state/server.env"; : > "$FAKE_DIR/calls.log"
before_env="$(envsha)"

# The genuine archive and hold precede every PostgreSQL setup side effect.
mv "$backup" "$scratch/backup.keep"
expect_fail "migration refuses a missing original archive before setup" "could not be verified" "$tool" migrate "${args[@]}"
[[ ! -e "$root/postgres" && ! -e "$state/postgres.env" && ! -e "$root/postgres-setup.json" ]] || bad "setup ran before backup"
mv "$scratch/backup.keep" "$backup"
[[ -f "$unit_dir/harklight-server.service.d/99-harklight-migration-hold.conf" ]] || bad "source not persistently held"
cp "$backup" "$scratch/backup.keep"
printf damage >> "$backup"
expect_fail "migration refuses damaged backup before setup" "could not be verified" "$tool" migrate "${args[@]}"
[[ ! -e "$root/postgres" ]] || bad "setup ran with corrupt backup"
mv "$scratch/backup.keep" "$backup"
ok "verified original archive and service hold precede setup"

# Drift in staged executable bytes is refused before any importer or setup work.
staged_importer="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["package"])' "$candidate_receipt")/bin/harklight-migration"
cp "$staged_importer" "$scratch/importer.keep"
printf '\n# changed bytes\n' >> "$staged_importer"
: > "$FAKE_DIR/calls.log"
expect_fail "migrate refuses staged importer drift before executing it" "candidate_stage_changed" "$tool" migrate "${args[@]}"
[[ -z "$(calls)" && ! -e "$root/postgres" ]] || bad "unverified candidate executed or setup started"
cp "$scratch/importer.keep" "$staged_importer"

# A failure after import leaves everything recoverable and activates nothing.
export FAKE_FAIL_AT=validate
expect_fail "migrate stops at a failed validation with resume guidance" "migrate --resume" \
  strace -f -yy -s 4096 -e trace=fsync,execve -o "$scratch/create.trace" \
    "$tool" migrate "${args[@]}"
wd="$(workdirs | head -n 1)"; wd="${wd%/}"
[[ "$(m -c 'select phase from harklight.import_state')" == loading ]] || bad "phase moved on after a failed validate"
[[ "$(envsha)" == "$before_env" ]] || bad "failure edited server.env"
[[ "$(stat -c %a "$wd")" == 700 && "$(stat -c %a "$backup")" == 600 ]] || bad "work directory modes"
tar -tf "$backup" | grep -q 'relay.sqlite3' || bad "backup lacks the store"
ok "failed validation leaves the destination loading, server.env unchanged, backup intact"

# A lost setup acknowledgement must reuse the owned cluster, not replace it.
setup_id="$("$pg_bin/pg_controldata" "$root/postgres/data" | sed -n 's/^Database system identifier: *//p')"
rm "$wd/done.setup" "$FAKE_DIR/failed.validate"
expect_fail "resume recovers a lost setup response without replacing the cluster" "migrate --resume" "$tool" migrate "${args[@]}" --resume "$wd"
[[ "$("$pg_bin/pg_controldata" "$root/postgres/data" | sed -n 's/^Database system identifier: *//p')" == "$setup_id" ]] || bad "resume replaced the owned cluster"
cp "$root/postgres/.setup-owner.json" "$scratch/owner.keep"
printf '{}\n' > "$root/postgres/.setup-owner.json"
expect_fail "resume refuses another setup identity" "setup identity differs" "$tool" migrate "${args[@]}" --resume "$wd"
mv "$scratch/owner.keep" "$root/postgres/.setup-owner.json"
cp "$backup" "$scratch/backup.keep"
printf damage >> "$backup"
expect_fail "resume refuses changed original archive" "could not be verified" "$tool" migrate "${args[@]}" --resume "$wd"
mv "$scratch/backup.keep" "$backup"

cp "$candidate_archive" "$scratch/candidate.keep"
printf drift >> "$candidate_archive"
expect_fail "resume refuses candidate archive drift" "candidate_archive_mismatch" "$tool" migrate "${args[@]}" --resume "$wd"
mv "$scratch/candidate.keep" "$candidate_archive"
cp "$staged_importer" "$scratch/importer.keep"
printf '\n# changed after import\n' >> "$staged_importer"
expect_fail "resume refuses staged candidate drift" "candidate_stage_changed" "$tool" migrate "${args[@]}" --resume "$wd"
cp "$scratch/importer.keep" "$staged_importer"

# The importer's retry exit (75) preserves everything and never advances to grants or material.
export FAKE_RETRY_AT=validate; unset FAKE_FAIL_AT
set +e; "$tool" migrate "${args[@]}" --resume "$wd" 2>"$scratch/retry.err"; rc=$?; set -e
[[ "$rc" == 75 ]] || bad "exit 75 from the importer was not preserved (got $rc)"
grep -q 'validation_retry_required' "$scratch/retry.err" && grep -q 'migrate --resume' "$scratch/retry.err" || bad "retry guidance missing"
[[ ! -e "$wd/done.validate" && "$(m -c 'select phase from harklight.import_state')" == loading ]] || bad "retry advanced the migration"
[[ "$(m -c "select has_schema_privilege('harklight', 'harklight', 'USAGE')")" == f ]] || bad "grants were applied on a retry"
[[ -d "$wd/bundle" && -f "$wd/receipt.json" && -f "$backup" && "$(envsha)" == "$before_env" ]] || bad "artifacts were not preserved on a retry"
unset FAKE_RETRY_AT
ok "importer exit 75 is preserved: nothing advances, nothing is lost, same-command retry guidance"

# A changed source, or one held open by a writer, is refused on resume before any importer call.
cp "$state/relay.sqlite3" "$scratch/sqlite.keep"; echo more >> "$state/relay.sqlite3"
: > "$FAKE_DIR/calls.log"
expect_fail "resume refuses a source whose main file changed" "backup_source_changed" "$tool" migrate "${args[@]}" --resume "$wd"
cp "$scratch/sqlite.keep" "$state/relay.sqlite3"
printf 'shm' > "$state/relay.sqlite3-shm"
expect_fail "resume refuses a source that gained a SHM file" "backup_source_changed" "$tool" migrate "${args[@]}" --resume "$wd"
rm "$state/relay.sqlite3-shm"
( exec 7<"$state/relay.sqlite3"; sleep 20 ) & holder=$!
sleep 1
expect_fail "resume refuses a source held open by a running process" "source_store_open" "$tool" migrate "${args[@]}" --resume "$wd"
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
[[ "$(calls)" == "capabilities capabilities capabilities " || "$(calls)" == "capabilities capabilities " ]] || [[ "$(calls)" != *import* ]] || bad "importer ran against a changed source"

# A committed preparation with a lost response cannot resume through validate.
# Save validation before entering preparation; reject invalid output before grants.
for broken in material report comparison changed; do
  : > "$FAKE_DIR/calls.log"
  expect_fail "incomplete validation $broken refuses before preparation" "saved validation comparison report" \
    env FAKE_BAD_VALIDATION="$broken" "$tool" migrate "${args[@]}" --resume "$wd"
  [[ ! -e "$FAKE_DIR/prepared" && ! -e "$wd/done.validate" && "$(calls)" != *prepare-bulk-seen* ]] || bad "incomplete validation crossed preparation boundary"
done
for broken in drop omit; do
  expect_fail "incomplete material $broken refuses before preparation" "could not be verified" \
    env FAKE_BAD_MATERIAL="$broken" "$tool" migrate "${args[@]}" --resume "$wd"
  [[ ! -e "$FAKE_DIR/prepared" && ! -e "$wd/done.validate" ]] || bad "incomplete material crossed preparation boundary"
done
: > "$FAKE_DIR/calls.log"
expect_fail "lost preparation response preserves the validation boundary" "migrate --resume" \
  env FAKE_LOST_PREPARATION=1 strace -f -yy -s 4096 -e trace=fsync,execve -o "$scratch/durable.trace" \
    "$tool" migrate "${args[@]}" --resume "$wd"
python3 - "$scratch/create.trace" "$scratch/durable.trace" "$wd" "$(dirname -- "$tool")/harklight-migration" "$root" "$ancestor" "$scratch/backup.trace" <<'PY_SYNC' || bad "preparation preceded durable directory entries"
import os, sys
backed_up = open(sys.argv[7]).readlines()
created = open(sys.argv[1]).readlines()
resumed = open(sys.argv[2]).readlines()
first_import = next(i for i, line in enumerate(created) if 'execve(' in line and
                    sys.argv[4] in line and '"import"' in line)
prepare = next(i for i, line in enumerate(resumed) if 'execve(' in line and
               sys.argv[4] in line and '"prepare-bulk-seen"' in line)
def synced(lines, path):
    return any('fsync(' in line and '<' + path + '>' in line and '= 0' in line for line in lines)
work = os.path.abspath(sys.argv[3])
for path in (work, os.path.dirname(work), sys.argv[5]):
    assert synced(backed_up + created[:first_import], path), 'unsynced new entry: ' + path
assert synced(resumed[:prepare], work), 'saved validation was not synced before preparation'
assert not any('fsync(' in line and '<' + sys.argv[6] + '>' in line for line in backed_up + created + resumed)
PY_SYNC
ok "new entries sync before import and preparation; unreadable unchanged ancestor permits create and resume"
[[ -e "$FAKE_DIR/prepared" && -e "$wd/done.validate" && -s "$wd/validate.json" ]] || bad "validation evidence was not saved before preparation"
[[ "$(calls)" == "capabilities import validate status status prepare-bulk-seen " ]] || bad "validation/preparation call order: $(calls)"
[[ "$(m -c "select has_schema_privilege('harklight', 'harklight', 'USAGE')")" == f ]] || bad "grants applied after a lost preparation response"
validation_sum="$(sha256sum "$wd/validate.json")"
for broken in phase digest; do
  : > "$FAKE_DIR/calls.log"
  expect_fail "resume refuses changed live validation $broken" "inconsistent or incomplete" \
    env FAKE_BAD_STATUS="$broken" "$tool" migrate "${args[@]}" --resume "$wd"
  [[ "$(calls)" == "capabilities status " ]] || bad "continued past bad status: $(calls)"
done
for broken in unavailable duplicate malformed verified_changed identity digest omitted empty; do
  : > "$FAKE_DIR/calls.log"
  expect_fail "resume refuses preparation $broken" "inconsistent or incomplete" \
    env FAKE_BAD_PREPARATION="$broken" "$tool" migrate "${args[@]}" --resume "$wd"
  [[ "$(calls)" == "capabilities status prepare-bulk-seen " ]] || bad "resume re-entered import or validate: $(calls)"
  [[ "$(m -c "select has_schema_privilege('harklight', 'harklight', 'USAGE')")" == f ]] || bad "grants applied for incomplete preparation"
done
cp "$wd/receipt.json" "$scratch/receipt.keep"
python3 - "$wd/receipt.json" <<'PY_RECEIPT'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["import_id"] = "foreign"
with open(p, "w") as f: json.dump(d, f)
PY_RECEIPT
expect_fail "resume refuses saved validation bound to a different receipt" "inconsistent or incomplete" \
  "$tool" migrate "${args[@]}" --resume "$wd"
cp "$scratch/receipt.keep" "$wd/receipt.json"
[[ "$(sha256sum "$wd/validate.json")" == "$validation_sum" ]] || bad "resume replaced validation evidence"
ok "failed preparation retains pinned validation and applies no grants"

# Resume repeats preparation, applies grants, installs material, and does NOT activate.
sums="$(sha256sum "$backup")"
rm "$scratch/ext/server.key"   # the verified staged copy must put it back
: > "$FAKE_DIR/calls.log"
"$tool" migrate "${args[@]}" --resume "$wd" >"$scratch/resume.out"
[[ "$(calls)" == "capabilities status prepare-bulk-seen " ]] || bad "unexpected resume call order: $(calls)"
[[ "$(m -c 'select phase from harklight.import_state')" == validated ]] || bad "migrate must leave the destination validated, not active"
[[ ! -e "$wd/done.activate" && "$(sha256sum "$backup")" == "$sums" && "$(envsha)" == "$before_env" ]] || bad "backup or server.env changed"
[[ "$(cat "$scratch/ext/server.key")" == "synthetic external key" && "$(stat -c %a "$scratch/ext/server.key")" == 600 ]] || bad "verified material was not installed"
grep -q 'NOT been activated' "$scratch/resume.out" || bad "missing guidance"
"$tool" verify-roles "${args[@]}" >/dev/null
python3 - "$wd" <<'PY_PREP' || bad "preparation report persistence"
import json, os, stat, sys
p = sys.argv[1]
d = json.load(open(p + "/prepare-bulk-seen.json"))
assert d["report"]["bulk_seen_preparation"] == [
    {"account": "person", "outcome": "reconciled", "order_changed": True},
    {"account": "other", "outcome": "verified", "order_changed": False}]
for name in ("validate.json", "status.json", "prepare-bulk-seen.json", "done.validate", "installed-material.json"):
    assert stat.S_IMODE(os.stat(p + "/" + name).st_mode) == 0o600
    assert not os.path.exists(p + "/" + name + ".partial")
PY_PREP
python3 - "$wd" <<'PY_MATERIAL_RECEIPT' || bad "installed material receipt"
import json, os, sys
root=sys.argv[1]
v=json.load(open(root + '/validate.json'))
m=json.load(open(root + '/material-map.json'))
r=json.load(open(root + '/installed-material.json'))
assert r == dict({k:v[k] for k in ('contract_version','import_id','source_sha256','schema_sha256','validation_sha256')},
    material_manifest_sha256=v['material']['manifest_sha256'],
    files=[dict(path=k,destination=m[k]) for k in sorted(m)])
PY_MATERIAL_RECEIPT
ok "resume repeats preparation, preserves reports and installs material without activating"

python3 - "$wd/material-map.json" "$state" "$scratch/ext/server.key" <<'PY' || bad "material map"
import json, sys
m = json.load(open(sys.argv[1])); state, key = sys.argv[2:4]
assert m["server.env"] == state + "/server.env" and m["person-id"] == state + "/person-id"
assert m["tls/ca.pem"] == state + "/tls/ca.pem" and m["owner/identity.key"] == state + "/owner/identity.key"
assert m["external" + key] == key and not any("relay.sqlite3" in k for k in m)
assert not any("scores.jsonl" in k for k in m), "score record must not be migration material"
PY
[[ "$(cat "$scratch/ext/scores.jsonl")" == "synthetic score record" ]] || bad "the score record was touched"
ok "material map names server.env, person-id, tls and owner files and external key files"

# Resume with the Server not proven stopped runs nothing.
echo "failed 123" > "$UNIT_STATE"; : > "$FAKE_DIR/calls.log"
expect_fail "resume refuses a Server not proven stopped" "not proven stopped" "$tool" migrate "${args[@]}" --resume "$wd"
[[ "$(calls)" == "capabilities " ]] || bad "importer commands ran with the Server not proven stopped: $(calls)"
echo "inactive 0" > "$UNIT_STATE"
expect_fail "resume refuses a Server unit that is not loaded" "not a loaded unit" \
  env LOAD_STATE=not-found "$tool" migrate "${args[@]}" --resume "$wd"

# Material that fails verification blocks activation.
staged="$wd/staging/root/server.env"
cp "$staged" "$scratch/staged.keep"; echo tampered >> "$staged"
expect_fail "resume refuses staged material whose hash differs" "could not be verified" "$tool" migrate "${args[@]}" --resume "$wd"
[[ "$(m -c 'select phase from harklight.import_state')" == validated ]] || bad "activated despite bad material"
cp "$scratch/staged.keep" "$staged"
cp "$wd/staging/COMPLETE.json" "$scratch/complete.keep"; echo ' ' >> "$wd/staging/COMPLETE.json"
expect_fail "resume refuses a COMPLETE.json that does not match its digest" "does not match its recorded digest" "$tool" migrate "${args[@]}" --resume "$wd"
cp "$scratch/complete.keep" "$wd/staging/COMPLETE.json"
echo changed > "$scratch/ext/server.key"; chmod 600 "$scratch/ext/server.key"
expect_fail "material install never overwrites a differing file" "was not overwritten" "$tool" migrate "${args[@]}" --resume "$wd"
printf 'synthetic external key\n' > "$scratch/ext/server.key"; chmod 644 "$scratch/ext/server.key"
expect_fail "material install refuses an identical file that is not private" "not private" "$tool" migrate "${args[@]}" --resume "$wd"
chmod 600 "$scratch/ext/server.key"
chmod 644 "$staged"
expect_fail "material install refuses staged files that are not private" "is not private" "$tool" migrate "${args[@]}" --resume "$wd"
chmod 600 "$staged"
chmod 755 "$wd/staging"
expect_fail "material install refuses a staging directory that is not private" "is not private" "$tool" migrate "${args[@]}" --resume "$wd"
chmod 700 "$wd/staging"
nested="$(dirname -- "$(find "$wd/staging/root" -type f | grep external | head -n 1)")"
chmod 755 "$nested"
expect_fail "material install refuses a nested staging directory that is not private" "is not private" "$tool" migrate "${args[@]}" --resume "$wd"
chmod 700 "$nested"
chmod 644 "$wd/staging/COMPLETE.json"
expect_fail "material install refuses a COMPLETE.json that is not private" "is not private" "$tool" migrate "${args[@]}" --resume "$wd"
chmod 600 "$wd/staging/COMPLETE.json"
[[ "$(m -c 'select phase from harklight.import_state')" == validated ]] || bad "activated despite material problems"
ok "material problems are refused and the destination stays validated"

# The exact applicability query must also accept a genuinely empty destination.
m -c 'delete from harklight.messages' >/dev/null
env FAKE_EMPTY_ACCOUNTS=1 "$tool" migrate "${args[@]}" --resume "$wd" >/dev/null
python3 - "$wd/prepare-bulk-seen.json" "$wd/preparation-accounts.json" <<'PY_EMPTY' || bad "empty preparation coverage"
import json, sys
assert json.load(open(sys.argv[1]))["report"]["bulk_seen_preparation"] == []
assert json.load(open(sys.argv[2])) == []
PY_EMPTY
ok "empty preparation report is accepted only with zero applicable destination accounts"

q() { PGPASSWORD="$(< "$root/postgres/harklight.password")" "$pg_bin/psql" --no-psqlrc -qtA "postgres://harklight@127.0.0.1:$port/harklight?sslmode=disable" -c "$1"; }
q "select phase from harklight.import_state" >/dev/null
if q "update harklight.import_state set phase = 'active'" >/dev/null 2>&1; then bad "runtime role could activate the import"; fi
[[ "$(m -c 'select phase from harklight.import_state')" == validated ]] || bad "phase is not validated at the end"
ok "runtime role can read but not change the import state; nothing in this slice activates it"

grep -q activate "$FAKE_DIR/calls.log" && bad "activate was called" || true
expect_fail "migrate refuses a destination that already holds data" "empty, unpublished destination" "$tool" migrate "${args[@]}"

# The same supported restore command owns rollback of this stopped, unpublished
# cluster. These remain contract-double import tests, not the real rehearsal.
printf '{"possibly_served":true}\n' > "$wd/serve-identity.json"
expect_fail "restore refuses the possibly-served cutoff" "possibly_served_restore_refused" \
  "$tool" restore "$backup" "${args[@]}" --replace
[[ -d "$root/postgres/data" ]] || bad "cutoff refusal removed the destination"
rm "$wd/serve-identity.json"
m -c "update harklight.import_state set phase='active'" >/dev/null
expect_fail "active destination without cutoff is preserved" "active_or_foreign_destination_preserve_for_repair" \
  "$tool" restore "$backup" "${args[@]}" --replace
[[ -d "$root/postgres/data" ]] || bad "active refusal removed the destination"
m -c "update harklight.import_state set phase='validated'" >/dev/null
cp "$root/postgres/.setup-owner.json" "$scratch/owner.keep"
python3 - "$root/postgres/.setup-owner.json" <<'PY_OWNER'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["operation_id"]="foreign"
with open(p,"w") as f: json.dump(d,f)
PY_OWNER
expect_fail "restore refuses an unowned cluster" "destination_setup_identity_mismatch" \
  "$tool" restore "$backup" "${args[@]}" --replace
cp "$scratch/owner.keep" "$root/postgres/.setup-owner.json"

# Force a real filesystem failure after PostgreSQL has been stopped and moved.
# Resume must use the saved owned destination without reconnecting or restarting.
printf 'changed external bytes\n' > "$scratch/ext/server.key"
chmod 500 "$scratch/ext"
expect_fail "interrupted restore keeps the old service held and destination bytes" "recovery_io_or_observation_failed" \
  "$tool" restore "$backup" "${args[@]}" --replace
chmod 700 "$scratch/ext"
retired="$(find "$root/migration" -path '*/destination-0/data' -type d)"
[[ -n "$retired" && ! -e "$root/postgres" ]] || bad "owned destination was not quarantined"
set +e; "$pg_bin/pg_ctl" -D "$retired" status >/dev/null 2>&1; stopped_rc=$?; set -e
[[ "$stopped_rc" == 3 && ! -e "$retired/postmaster.pid" ]] || bad "quarantined PostgreSQL remains running"
[[ -f "$XDG_CONFIG_HOME/systemd/user/harklight-server.service.d/99-harklight-migration-hold.conf" ]] || bad "failed restore cleared the source hold"
"$tool" restore "$backup" "${args[@]}" --replace >/dev/null
[[ ! -e "$state/postgres.env" && ! -e "$root/postgres-setup.json" && -d "$retired" ]] || bad "restore lost destination bytes or retained PostgreSQL configuration"
[[ "$(envsha)" == "$before_env" && "$(cat "$scratch/ext/server.key")" == 'synthetic external key' ]] || bad "original configuration or external bytes not restored"
[[ ! -e "$XDG_CONFIG_HOME/systemd/user/harklight-server.service.d/99-harklight-migration-hold.conf" ]] || bad "verified original remains held"
[[ "$(sha256sum "$backup")" == "$sums" ]] || bad "restore modified the single original archive"
ok "single restore resumes after destination quarantine, preserves PG bytes and restores the held original"
# A lost setup reply before export has no import receipt. Restore must use the
# pinned setup and inspect the real private cluster, not infer emptiness from
# the absent receipt. Service observations remain controlled by the shim.
(
  root="$scratch/partial-root"; state="$scratch/partial-state"
  export XDG_CONFIG_HOME="$scratch/partial-config" FAKE_DIR="$scratch/partial-fake"
  unit_dir="$XDG_CONFIG_HOME/systemd/user"
  mkdir -p "$root/releases/original" "$state" "$unit_dir" "$FAKE_DIR"
  chmod 700 "$root" "$state"
  printf 'original unit\n' > "$unit_dir/harklight-server.service"
  printf 'source_commit=original\nversion=fixture\n' > "$root/releases/original/BUILD_INFO"
  ln -s releases/original "$root/current"
  printf 'synthetic stopped source\n' > "$state/relay.sqlite3"
  printf 'export ATTENTION_SERVER_ENABLE=1\n' > "$state/server.env"; chmod 600 "$state/server.env"
  backup="$scratch/partial-original.tar"
  args=(--root "$root" --state "$state" --pg-bin "$pg_bin" --port "$port" --no-service --backup "$backup")
  partial_cleanup() {
    rc=$?
    trap - EXIT
    "$pg_bin/pg_ctl" -D "$root/postgres/data" -m immediate -w -t 10 stop >/dev/null 2>&1 || true
    while IFS= read -r data; do
      if "$pg_bin/pg_ctl" -D "$data" status >/dev/null 2>&1 || [[ -e "$data/postmaster.pid" ]]; then
        echo "FAIL - partial setup inspection remains running" >&2; exit 1
      fi
    done < <(find "$root" -name PG_VERSION -printf '%h\n')
    echo "partial setup teardown verified: all private clusters stopped"
    exit "$rc"
  }
  trap partial_cleanup EXIT
  control="$here/../harklight-postgres.sh"
  "$control" backup "$backup" "${args[@]}" >/dev/null
  "$control" stage-package "$candidate_archive" "${args[@]}" --sha256 "$(sha256sum "$candidate_archive" | cut -d' ' -f1)" \
    --source-commit aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --version 0.2.39 > "$scratch/partial-stage.json"
  receipt="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["receipt"])' "$scratch/partial-stage.json")"
  args+=(--candidate "$receipt")
  tool="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["package"])' "$receipt")/bin/harklight-postgres"
  expect_fail "stop after setup before export" "migrate --resume" env FAKE_FAIL_AT=export "$tool" migrate "${args[@]}"
  wd="$(workdirs | head -n 1)"; wd="${wd%/}"
  [[ ! -e "$wd/receipt.json" ]] || bad "fixture unexpectedly has an import claim"
  rm "$wd/setup.json" "$wd/done.setup" # lost setup result before durable driver acknowledgement
  m -c 'create table public.restore_probe(id integer)' >/dev/null
  expect_fail "partial restore refuses application data even without a receipt" "partial_setup_contains_application_data" \
    "$tool" restore "$backup" "${args[@]}" --replace
  [[ -d "$root/postgres/data" && ! -e "$root/postgres/data/postmaster.pid" ]] || bad "refused inspection did not preserve and stop the cluster"
  [[ -e "$unit_dir/harklight-server.service.d/99-harklight-migration-hold.conf" ]] || bad "refused inspection released source"
  "$pg_bin/pg_ctl" -D "$root/postgres/data" -l "$root/postgres/postgres.log" -w -t 30 start >/dev/null
  [[ "$(m -c 'select count(*) from public.restore_probe')" == 0 ]] || bad "inspection changed the application data"
  m -c 'drop table public.restore_probe' >/dev/null
  "$pg_bin/pg_ctl" -D "$root/postgres/data" -m fast -w -t 30 stop >/dev/null
  "$tool" restore "$backup" "${args[@]}" --replace >/dev/null
  [[ ! -e "$root/postgres" && ! -e "$state/postgres.env" ]] || bad "partial destination was not retired"
  [[ -n "$(find "$root/migration" -path '*/destination-0/data/PG_VERSION' -print -quit)" ]] || bad "partial database bytes were lost"
  [[ ! -e "$unit_dir/harklight-server.service.d/99-harklight-migration-hold.conf" ]] || bad "completed partial restore retained source hold"
)
ok "partial setup restore inspects real PostgreSQL, refuses app data, then preserves the stopped empty cluster"

printf 'all %d checks passed\n' "$pass"
