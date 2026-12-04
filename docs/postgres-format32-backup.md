# Stopped FORMAT32 backup archive implementation

The packaged `libexec/format32-backup.py` is an internal installer component.
It is not a migration or live restore command. `format32-recovery.py` calls it
from `harklight-postgres backup` and `restore` for pre-PostgreSQL installations.
That wrapper observes the stopped service and source, holds service startup
persistently, records the original installation, and journals restored paths.
It never starts a service or makes the PostgreSQL migration ready. Recovery of
an existing PostgreSQL destination and the full migration driver remain separate.

The caller must first establish the durable Server hold and prove the source
is stopped. The helper accepts an explicit private JSON plan, with
`contract_version: 1`, an `operation_id`, and a `captures` list of distinct
`name`/absolute `path` pairs. The required `state` and `package` captures are
directories. Additional captures include service configuration and configured
external files, including append-only score output. State may be outside the
installation root. The caller records the original package selection, service
enabled/masked state, root and state paths in `metadata`; the archive preserves
this metadata but does not independently establish service state or package
provenance. The caller must verify those against the stopped installation.

Each configured path must be present. Trees may not overlap and the archive
may not be created inside a captured tree. Symbolic links are preserved without
following them. The caller must include any required external link target as
another capture; a link alone does not back up its target. Hard-linked regular
files are captured as independent byte copies. Special files such as sockets
and device nodes are refused.

The `create` operation produces one private tar archive containing numbered
payload roots and `MANIFEST.json`. The manifest includes the complete plan and
an inventory of regular-file hashes and lengths, directory and file modes,
ownership and symbolic-link targets. The helper compares the source inventory
before and after archiving, verifies the archive, syncs its bytes, then publishes
it without replacing an existing archive and syncs the parent directory. Its
JSON result contains the archive SHA-256, operation identity and entry count.
The installer must durably record this result before setup or other mutations.

The `verify` operation takes that recorded SHA-256 and checks both the complete
archive and every inventory entry. `stage` performs the same verification before
extracting into a new private sibling directory, restores modes and ownership,
rechecks the extracted inventory, syncs the tree and publishes the staging
directory. It never replaces source, package, service or external paths. The
returned operation identity and archive digest must match the installer's
recovery journal. Publication to the original paths, verification of the whole
restore, and permission to restart the old service belong to that journaled
installer sequence, not this helper.

A failed archive write leaves no completed archive. A process kill may leave a
private temporary file or staging directory; the future installer recovery
sequence must identify that operation's incomplete work before removing it.
An existing completed archive or staging directory is never overwritten. This
primitive does not authorize rollback after the possibly-served cutoff.

`scripts/postgres/format32-backup-test.py` exercises actual temporary filesystem
bytes, including state outside the root, external output, executable modes,
links, missing files, corruption, source changes and write failure/retry. It
does not prove installer recovery, service isolation or client compatibility.
