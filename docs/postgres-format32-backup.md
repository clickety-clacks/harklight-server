# Stopped FORMAT32 backup archive implementation

The packaged `libexec/format32-backup.py` is an internal installer component.
It is not a migration or live restore command. `format32-recovery.py` calls it
from `harklight-postgres backup` and `restore` for pre-PostgreSQL installations.
That wrapper observes the stopped service and source, holds service startup
persistently, records the original installation, and journals restored paths.
It never starts a service or makes the PostgreSQL migration ready. Recovery of
an existing PostgreSQL destination and the full migration driver remain separate.

The pre-PostgreSQL wrapper checks the effective persistent service inhibition
after reloading the user manager. A later override that clears or ignores the
hold, runtime-only configuration, an unobservable service, or changed original
enablement refuses recovery. An original persistent mask is preserved. Restore
does not silently enable or disable a service to resolve a mismatch: restore its
recorded service state while keeping it stopped, then retry the same command.
Unknown service configuration and retargeted destination parents are checked
before replacing any captured destination. Recovery-owned previous drop-in
copies remain preserved and are not active `.conf` files.

Source-open observation covers the service owner's processes, including the
installer process, by device and inode identity. The store and sidecars must be
private regular files owned by that user. An inaccessible process status or
descriptor in that observation scope refuses the backup/restore; stop the other
opener or resolve observation access and retry. Administrative tools must also
be stopped by the operator. This is a user-service recovery path, not a claim
that an unprivileged installer can observe privileged administrative activity.

The operation's intent is synced before its work directory is created. A failed
first journal write can resume from that intent at the same archive path; an
unattributed directory or unrelated contents are preserved and refused. A
configured file under an otherwise excluded backup or release directory is
captured explicitly. Each configured symbolic-link name is preserved even when
multiple links share bytes already covered by the state capture.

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

The canonical Linux recovery component suite is
`sudo bash scripts/postgres/format32-recovery-test.sh` on a disposable test runner.
It creates a temporary service user and private copied test source, bounds the
suite with a hard timeout, and verifies process/user/scratch teardown. This keeps
unrelated runner processes out of the service-owner observation scope without
disabling source-open checks. It includes a real same-owner non-dumpable opener
that must refuse observation, as well as the controlled service observations.

The persistent hold verifies the effective `SuccessExitStatus` as well as the
loaded condition: a unit that accepts the condition's exit code 1 is refused.
Configured external aliases retain their intermediate links, not only the first
name and final bytes. A directory alias selecting a configured file captures
the link and that file without copying unrelated siblings. The selected leaf
has a pinned physical destination so the directory alias can itself be repaired;
the configured spelling is also retained in the plan. Other link dependencies
outside the captured set still refuse backup. Restore can recreate a missing
drop-in directory and verify its hold
before copying captured data; an unreadable directory is not treated as empty.


### External object bytes

This local archive primitive does not capture remote object storage. A
FORMAT32 SQLite database that uses named object backends also needs matching
object copies, their exact keys, the backend registry and SDK credentials for
a complete restore. Preserve those external recovery points independently;
opening an older database must not delete newer remote objects. The migration
exporter includes verified object bytes in a migration bundle, which is distinct
from this mutable-root archive. Details are in
[file storage backup boundaries](file-storage.md#export-and-backup-boundaries).
