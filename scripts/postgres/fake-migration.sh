#!/usr/bin/env bash
# Test double for bin/harklight-migration that follows installer-command-contract v1
# against a real private PostgreSQL and the real schema files. It carries no
# FORMAT32 logic: it exists so the installer's orchestration can be tested.
# Env: FAKE_DIR (scratch), FAKE_PSQL (psql path), FAKE_FAIL_AT (command to fail once).
set -euo pipefail
cmd=${1:?}; shift
echo "$cmd" >> "$FAKE_DIR/calls.log"
fail() { printf '%s\n' "$1" >&2; exit 2; }
if [[ "${FAKE_RETRY_AT:-}" == "$cmd" && ! -e "$FAKE_DIR/retried.$cmd" ]]; then : > "$FAKE_DIR/retried.$cmd"; echo "Migration retryable: validation_retry_required; retry the same command with the same bundle and receipt." >&2; exit 75; fi
if [[ "${FAKE_FAIL_AT:-}" == "$cmd" && ! -e "$FAKE_DIR/failed.$cmd" ]]; then : > "$FAKE_DIR/failed.$cmd"; fail "fake_injected_failure"; fi
m() { PGPASSWORD="$(< "$HARKLIGHT_MIGRATOR_PASSWORD_FILE")" "$FAKE_PSQL" --no-psqlrc -qtA -v ON_ERROR_STOP=1 "$HARKLIGHT_MIGRATOR_URL" "$@"; }
json() { printf '{"contract_version":1,"command":"%s","phase":"%s","import_id":"imp-1","source_sha256":"%s","schema_sha256":"%s","validation_sha256":%s}\n' "$cmd" "$1" "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" "$2"; }
summary() { printf '{"result":"verified_export","bundle_version":1,"manifest_sha256":"%s","record_count":0,"table_count":0,"file_count":0,"material_count":0}\n' "$(printf 'd%.0s' {1..64})"; }   # preserved export/verify shape
vsha=$(printf 'c%.0s' {1..64})
[[ ! -f "$FAKE_DIR/validation-sha" ]] || vsha="$(cat "$FAKE_DIR/validation-sha")"
arg() { local k=$1; shift; while (($#)); do if [[ "$1" == "$k" ]]; then printf '%s' "$2"; return; fi; shift; done; }
case "$cmd" in
  capabilities)
    case "${FAKE_CAPABILITIES:-}" in
      refused) fail invalid_arguments ;;
      partial) echo '{"contract_version":1,"command":"capabilities","commands":["export","verify","status"],"migration_ready":true}'; exit 0 ;;
      no-preparation) echo '{"contract_version":1,"command":"capabilities","commands":["export","verify","import","status","validate"],"migration_ready":true}'; exit 0 ;;
    esac
    printf '{"contract_version":1,"command":"capabilities","commands":["export","verify","import","status","validate","prepare-bulk-seen","activate"],"migration_ready":%s}\n' "${FAKE_READY:-true}" ;;
  export)
    out="$(arg --output "$@")"; [[ ! -e "$out" ]] || fail "output_exists"
    [[ -f "$(arg --source "$@")" && -f "$(arg --material-map "$@")" && -n "$(arg --unit "$@")" ]] || fail "bad_args"
    mkdir -m 700 "$out"; echo manifest > "$out/MANIFEST"; cp "$(arg --material-map "$@")" "$out/material-map.json"
    python3 -I - "$out" <<'PY'
import json, os, shutil, sys
out = sys.argv[1]
for rel, src in json.load(open(out + "/material-map.json")).items():
    dst = os.path.join(out, "material", rel); os.makedirs(os.path.dirname(dst), exist_ok=True); shutil.copyfile(src, dst)
PY
    summary ;;
  verify) [[ -f "$1/MANIFEST" ]] || fail "no_bundle"; summary ;;
  import)
    [[ ! -e "$FAKE_DIR/prepared" ]] || fail "import_rank_preparation_started"
    [[ -f "$(arg --bundle "$@")/MANIFEST" && -d "$(dirname -- "$(arg --receipt "$@")")" ]] || fail "bad_args"
    if [[ "$(m -c "select count(*) from pg_namespace where nspname = 'harklight'")" == 0 ]]; then
      for f in "${FAKE_SCHEMA_DIR:-$(dirname -- "$0")/../../priv/postgres}"/*.sql; do m -f "$f" >/dev/null; done
    fi
    if [[ "$(m -c "select count(*) from harklight.import_state")" == 0 ]]; then
      m -c "insert into harklight.import_state(import_id, source_sha256, schema_sha256, phase) values ('imp-1', decode(repeat('aa',32),'hex'), decode(repeat('bb',32),'hex'), 'loading')" >/dev/null
    fi
    m -c "insert into harklight.people(id) values ('person'),('other') on conflict do nothing;
      insert into harklight.principals(key,person_id,kind,revision) values ('p-person','person','owner',1),('p-other','other','owner',1) on conflict do nothing;
      insert into harklight.messages(id,person_id,origin_key,sender_id,message_id,revision,accepted_at_ms) values
        ('m-person','person','p-person','sender','message',1,0),('m-other','other','p-other','sender','message',1,0) on conflict do nothing" >/dev/null
    (umask 077; json loading null > "$(arg --receipt "$@")")
    json loading null ;;
  status)
    [[ -f "$(arg --receipt "$@")" ]] || fail "no_receipt"
    phase="$(m -c "select phase from harklight.import_state")"
    digest="$(m -c "select encode(manifest_sha256, 'hex') from harklight.import_state")"
    case "${FAKE_BAD_STATUS:-}" in
      phase) phase=loading ;;
      digest) digest=$(printf 'd%.0s' {1..64}) ;;
    esac
    if [[ -n "$digest" ]]; then json "$phase" "\"$digest\""; else json "$phase" null; fi ;;
  validate)
    [[ ! -e "$FAKE_DIR/prepared" ]] || fail "import_rank_preparation_started"
    stage="$(dirname -- "$(arg --receipt "$@")")/staging"; rm -rf "$stage"; mkdir -p "$stage/root"
    material="$(python3 -I - "$(arg --bundle "$@")" "$stage" "${FAKE_BAD_MATERIAL:-}" <<'PY'
import hashlib, json, os, shutil, sys
bundle, stage, bad = sys.argv[1:4]
files = []
for rel in sorted(json.load(open(bundle + "/material-map.json"))):
    src = os.path.join(bundle, "material", rel)
    dst = os.path.join(stage, "root", rel); os.makedirs(os.path.dirname(dst), exist_ok=True); shutil.copyfile(src, dst)
    d = open(dst, "rb").read()
    files.append({"path": rel, "size": len(d), "sha256": hashlib.sha256(d).hexdigest()})
if bad == "omit" and files:
    files.pop()
complete = {"import_id": "imp-1", "source_sha256": "a" * 64, "schema_sha256": "b" * 64, "files": files}
cp = os.path.join(stage, "COMPLETE.json"); json.dump(complete, open(cp, "w"))
# Keep the saved comparison and immutable validation digest unchanged.
# Remove actual staged bytes so the installer reaches its inventory check.
if bad == "drop" and files:
    os.unlink(os.path.join(stage, "root", files[0]["path"]))
print(json.dumps({"root": os.path.join(stage, "root"), "manifest_sha256": hashlib.sha256(open(cp, "rb").read()).hexdigest(), "files": files}))
PY
)"
    report_helper="${FAKE_REPORT_HELPER:-$(dirname -- "$0")/validation-report.py}"
    output="$(printf '%s' "$material" | python3 -I -c '
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("report", sys.argv[1]); report = importlib.util.module_from_spec(spec); spec.loader.exec_module(report)
material = json.load(sys.stdin)
identity = {"contract_version": 1, "import_id": "imp-1", "source_sha256": "a" * 64, "schema_sha256": "b" * 64}
body = {"report_version": 1, "scope": "staged_import_comparisons", "identity": identity, "schema_version": 6,
        "comparisons": {k: {"count": 0} for k in report.CHECKS},
        "material": {k: material[k] for k in ("manifest_sha256", "files")}}
sha = report.digest(body)
with open(os.path.join(os.environ["FAKE_DIR"], "validation-sha"), "w") as f: f.write(sha)
out = dict(identity, command="validate", phase="validated", validation_sha256=sha, report=body, material=material)
bad = os.environ.get("FAKE_BAD_VALIDATION")
if bad == "material": del out["material"]
if bad == "report": del out["report"]
if bad == "comparison": del body["comparisons"]["uploads"]
if bad == "changed": body["comparisons"]["uploads"]["count"] = 1
print(json.dumps(out))' "$report_helper")"
    vsha="$(cat "$FAKE_DIR/validation-sha")"
    # An omitted-inventory response is deliberately invalid output after an
    # already committed validation. Preserve the database validation identity.
    if [[ "${FAKE_BAD_MATERIAL:-}" != omit ]]; then
    m -c "update harklight.import_state set phase = 'validated', manifest_sha256 = decode('$vsha','hex')" >/dev/null
    fi
    printf '%s\n' "$output" ;;
  prepare-bulk-seen)
    [[ "$(m -c "select phase from harklight.import_state")" == validated ]] || fail "not_validated"
    : > "$FAKE_DIR/prepared"
    # Model preparation committing before the response is lost. Further
    # import/validate calls refuse, while status and preparation remain usable.
    if [[ "${FAKE_LOST_PREPARATION:-}" == 1 && ! -e "$FAKE_DIR/lost-preparation" ]]; then
      : > "$FAKE_DIR/lost-preparation"; fail "response_lost"
    fi
    json validated "\"$vsha\"" | python3 -I -c '
import json, os, sys
out = json.load(sys.stdin)
rows = [{"account": "person", "outcome": "reconciled", "order_changed": True},
        {"account": "other", "outcome": "verified", "order_changed": False}]
bad = os.environ.get("FAKE_BAD_PREPARATION")
if bad == "omitted": rows.pop()
if bad == "empty" or os.environ.get("FAKE_EMPTY_ACCOUNTS"): rows = []
if bad == "unavailable": rows[0].update(outcome="unavailable", order_changed=None)
if bad == "duplicate": rows.append(rows[0])
if bad == "malformed": rows[0]["order_changed"] = "false"
if bad == "verified_changed": rows[1]["order_changed"] = True
if bad == "identity": out["import_id"] = "other-import"
if bad == "digest": out["validation_sha256"] = "d" * 64
out["report"] = {"bulk_seen_preparation": rows}
print(json.dumps(out))' ;;
  activate)
    [[ "$(arg --validation-sha256 "$@")" == "$vsha" ]] || fail "digest_mismatch"
    [[ "$(m -c "select has_schema_privilege('harklight', 'harklight', 'USAGE')")" == t ]] || fail "grants_not_applied_before_activation"
    m -c "update harklight.import_state set phase = 'active' where phase = 'validated' and manifest_sha256 = decode('$vsha','hex')" >/dev/null
    json active "\"$vsha\"" ;;
  *) fail "unknown_command" ;;
esac
