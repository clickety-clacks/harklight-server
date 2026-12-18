# Frozen setup journal writer from add37b6fddbd5c6f286daa65eaf7b40587a10731.
# Exercises upgrade compatibility; do not update with the current writer.
setup_record() {
  python3 -I - "$setup_journal" "$1" "$root" "$state" "$pg_bin" "$port" "$use_service" "$unit_dir" "$verified_setup_operation" <<'PY_SETUP'
import json, os, sys, uuid
path, phase, root, state, pg_bin, port, service, unit_dir, verified_operation = sys.argv[1:]
if phase == 'planned':
    expected = dict(version=1, root=root, state=state, pg_bin=os.path.realpath(pg_bin),
                    port=int(port), service=int(service), unit_dir=unit_dir,
                    uid=os.getuid(), gid=os.getgid())
    if os.path.exists(path):
        previous = json.load(open(path))
        if (previous.get('phase') != 'recreating' or not verified_operation
                or previous.get('operation_id') != verified_operation
                or any(previous.get(key) != value for key, value in expected.items())):
            raise SystemExit('setup journal already exists; use setup --resume')
    value = dict(expected, operation_id=str(uuid.uuid4()))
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
