#!/usr/bin/env python3
"""Restore verified staged material and persist the reviewed serve input receipt.

The receipt grants no readiness; prepare-serve verifies its mapping against the
sealed bundle. Resume checks existing material and never silently reinstalls it.
"""
import hashlib, json, os, shutil, stat, sys, tempfile

def main():
    vpath, mpath, work = sys.argv[1:4]
    mode = sys.argv[4]
    if mode not in ("install", "verify-only", "verify-installed"):
        sys.exit("harklight-postgres: unknown material operation")
    verify_only = mode == "verify-only"
    receipt_path = os.path.join(work, "installed-material.json")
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
    def private(path, what, directory=False):
        metadata = os.lstat(path)
        mode = 0o700 if directory else 0o600
        kind = stat.S_ISDIR if directory else stat.S_ISREG
        if not kind(metadata.st_mode):
            die(what + " is not the required regular file or directory")
        if (metadata.st_uid, metadata.st_gid) != (os.geteuid(), os.getegid()):
            die(what + " has a different service owner")
        if stat.S_IMODE(metadata.st_mode) != mode:
            die(what + " is not private (mode " + oct(stat.S_IMODE(metadata.st_mode)) + ")")
        return metadata
    d = root
    while True:
        private(d, "a staging directory", directory=True)
        if d == os.path.realpath(work):
            break
        d = os.path.dirname(d)
    for dirpath, dirnames, filenames in os.walk(root, onerror=lambda e: die("cannot read the staging tree: " + str(e))):
        private(dirpath, "a staging directory", directory=True)
        for n in dirnames:
            private(os.path.join(dirpath, n), "a staging directory", directory=True)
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
        src = os.path.join(root, rel)
        if os.path.commonpath([root, os.path.realpath(src)]) != root or not os.path.isfile(src):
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
        return

    # This receipt is an input to prepare-serve, never proof of publication. Core
    # re-verifies each destination against the sealed bundle material_provenance.
    receipt = {k: v[k] for k in ("contract_version", "import_id", "source_sha256", "schema_sha256", "validation_sha256")}
    receipt["material_manifest_sha256"] = mat["manifest_sha256"]
    receipt["files"] = [{"path": rel, "destination": mapping[rel]} for rel in sorted(listed)]
    resolved = set()
    inodes = set()
    for row in receipt["files"]:
        dest = row["destination"]
        if not isinstance(dest, str) or not os.path.isabs(dest) or os.path.normpath(dest) != dest:
            die("destination is not an absolute normalized path")
        real = os.path.realpath(dest)
        if real in resolved:
            die("material destinations alias each other")
        resolved.add(real)
        if os.path.lexists(dest):
            metadata = private(dest, "an installed file")
            inode = (metadata.st_dev, metadata.st_ino)
            if inode in inodes:
                die("material destinations alias the same file")
            inodes.add(inode)
            if sha(dest) != sha(listed[row["path"]]):
                die("the existing file differs from the verified staged copy and was not overwritten")

    saved = os.path.lexists(receipt_path)
    if saved:
        private(receipt_path, "installed-material.json")
        if json.load(open(receipt_path)) != receipt:
            die("installed material receipt differs from the pinned validation or mapping")
        if any(not os.path.isfile(row["destination"]) for row in receipt["files"]):
            die("an already installed material file is missing; preserve the receipt and repair forward")
    if os.path.exists(os.path.join(work, "serve-identity.json")) and not saved:
        die("possible admission has no installed material receipt; preserve it for repair")
    if mode == "verify-installed":
        if not saved:
            die("installed material receipt is missing; publication cannot restore it")
        return


    def sync_directory(path):
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


    def parents(path):
        missing = []
        parent = path
        while not os.path.exists(parent):
            missing.append(parent)
            parent = os.path.dirname(parent)
        for directory in reversed(missing):
            os.mkdir(directory, 0o700)
            sync_directory(directory)
            sync_directory(os.path.dirname(directory))


    installed = 0
    for row in receipt["files"]:
        dest = row["destination"]
        if os.path.exists(dest):
            # Also sync existing originals before the durable receipt promises them.
            with open(dest, "rb") as stream:
                os.fsync(stream.fileno())
            sync_directory(os.path.dirname(dest))
            continue
        parent = os.path.dirname(dest)
        parents(parent)
        fd, temp = tempfile.mkstemp(prefix=".hk-material-", dir=parent)
        try:
            with os.fdopen(fd, "wb") as target, open(listed[row["path"]], "rb") as source:
                shutil.copyfileobj(source, target, 1 << 20)
                target.flush()
                os.fchmod(target.fileno(), 0o600)
                os.fsync(target.fileno())
            os.replace(temp, dest)
            sync_directory(parent)
            private(dest, "an installed file")
            if sha(dest) != sha(listed[row["path"]]):
                die("installed bytes differ from verified material")
            installed += 1
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
    if not saved:
        fd, temp = tempfile.mkstemp(prefix=".installed-material-", dir=work)
        try:
            with os.fdopen(fd, "w") as target:
                json.dump(receipt, target, sort_keys=True, separators=(",", ":"))
                target.write("\n")
                target.flush(); os.fchmod(target.fileno(), 0o600); os.fsync(target.fileno())
            os.replace(temp, receipt_path)
            sync_directory(work)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
    print("installed %d file(s); receipt verified and durable" % installed)

if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit("harklight-postgres: material restoration or receipt verification failed")
