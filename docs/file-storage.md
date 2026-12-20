# File storage implementation

Local disk remains the default. The default-off retained upload slice
selects a configured backend with `ATTENTION_SERVER_TASK_FILES=1` and an
operator Config file. See [self-host configuration](../SELF_HOST.md#retained-file-storage-unfinished-default-off).
Existing attachment paths, IDs, authority, retention and upload caps are
preserved. Task list/save uses independent `features.task_files` discovery and the existing file transports. Hosted quota
admission is included below; activation is still unfinished.

Retained upload metadata carries only a backend ID and object key. Unmarked old
uploads always resolve at their original local path. A target change does not
migrate old bytes. Keep previous backend IDs and mappings configured. New remote
bytes publish from the connection process before metadata admission; a failed
or uncertain metadata commit can leave an unreachable object for later explicit reconciliation.
Opening a database never deletes remote objects. A database copy can be older
than objects committed later under the same instance ID; absence from that copy
is not deletion evidence. Failed uploads and retention-released remote objects
can remain until an explicit future cleanup process has affirmative evidence.
Local retained-file cleanup keeps its existing behavior.

Authenticated downloads resolve authority first, materialize and verify remote
bytes outside the serialized Relay, send the file, and remove temporary paths.
Internal callers of `Relay.fetch_file` can receive a remote descriptor; use
`FileStorage.Managed.with_file/2` around consumption rather than treating it as
a permanent local path. Missing/corrupt remote objects return storage unavailable
while ordinary reads remain available. Retained metadata is kept for repair.

## Byte adapter

`AttentionServer.FileStorage` accepts an `{adapter, configuration}` pair and an
object key for `put_file/3`, `fetch_file/3` and `delete/2`. A put keeps the source
for retry. A fetch writes a caller-owned temporary file. Deletes are idempotent.
Failures return `{:error, :storage_unavailable}`. The caller verifies bytes using
the existing Store integrity checks before committing metadata or responding.
The adapter grants no file authority, imposes no size or quota policy and
performs no metadata commit. Call it in a connection/worker process, outside the
serialized Relay.

The local adapter receives the existing directory. The S3 adapter uses ExAws S3
with its Req HTTP adapter and SDK multipart upload/download. SDK task trees
run in unlinked monitored workers, so part failures return a storage error to
the connection and remove the partial destination. SDK range operations feed
a writer that checks every positional write and close result, including small
files that would otherwise fail only when delayed output is flushed. Failed multipart writes
attempt an SDK abort using the retained upload ID. If initiation loses its
response, or the service also refuses the abort, incomplete parts may remain;
operators can reconcile these using their provider's multipart inventory or
its incomplete-upload lifecycle policy. No lifecycle policy is created by Server. It accepts a bucket,
optional endpoint (including a path prefix), region and path-style addressing,
plus SDK request options. `upload_options` accepts SDK part `timeout` and
`max_concurrency`; `download_options` accepts the SDK download options. For
slow links, set the task timeout and HTTP receive timeout together, for example
`upload_options: [timeout: 120_000]` and
`options: [http_opts: [receive_timeout: 120_000]]`. No new upload size cap is added.
Omitted credentials use ExAws's normal credential resolution; explicit access
key, secret and session token can be supplied through SDK options. Credential
resolution and request signing belong to the established SDK. Provider-specific
settings need no provider-specific Server code. A provider must implement the
S3 operations used by the SDK, including multipart transfers, HEAD, ranged GET
and DELETE. See [ExAws S3](https://hexdocs.pm/ex_aws_s3/ExAws.S3.html).

Internal fixture example (synthetic credentials only):

```elixir
adapter = AttentionServer.FileStorage.S3.new(
  bucket: "harklight-fixture", endpoint: "http://s3:5000",
  region: "us-east-1", path_style: true,
  options: [access_key_id: "fixture", secret_access_key: "fixture"])
:ok = AttentionServer.FileStorage.put_file(adapter, "object-key", source_path)
```

## Isolated verification

From a checkout with Docker available:

```sh
scripts/file-storage/e2e.sh
```

The script builds a disposable Moto 5.1.20 S3-compatible protocol service, creates
a fresh bucket, and transfers empty, binary and multipart files through both
adapters. Write, fetch and delete each run in a fresh BEAM process, proving that
no client process cache is needed to find the bytes. It compares every fetched
byte, checks a pre-existing local file is untouched and verifies repeated delete
and missing-file failure. A second synthetic HTTP service injects a later-range
refusal, full destination, multipart part/completion failures and part timeouts;
the caller survives, partial downloads disappear, known failed multipart IDs
are aborted, and increasing the configured timeout allows a slow upload. It
also verifies an endpoint path prefix is preserved. The fixture uses generated test content, a private
Docker network and scratch state, and removes its service and client containers
on exit. No external storage account is used. `HARKLIGHT_FILE_TEST_BEAM_IMAGE`
can select an available Elixir 1.19.5/OTP27 build image.

The retained-store leg uses an isolated SQLite store and authenticated HTTP
file routes. It proves legacy local and S3-backed uploads, reader scope denial,
restart, opening an older snapshot without deleting later objects, rollout-off
new local writes with old remote reads,
missing/corrupt object refusal and repair at the same locator. This is not a
packaged release migration rehearsal or AWS/R2 certification. Task files and quota admission remain separate work.


Shared send/revision/Chat file publication uses the connection's staging phase;
the serialized commit installs metadata and references only. Successful remote
objects are never removed by the staging cleanup block. If staging or admission
fails, unreachable objects are retained without deletion evidence. The shared
fixture uses real TLS HTTP uploads, revision and Chat commits/replay, departure
history fences and restart, and asserts that retained bytes are remote.


## Export and backup boundaries

Backend selection currently applies to the FORMAT32 SQLite relay. PostgreSQL
request storage remains its existing database-backed upload implementation.
The stopped FORMAT32 migration exporter resolves local and object-backed upload
locations, downloads and verifies each object, and includes the bytes at
`files/uploads/<upload-id>` in the sealed bundle. It retains original metadata
and IDs. A missing backend/object or byte mismatch leaves no completion seal.
A completed bundle verifies offline and PostgreSQL import consumes its included
bytes; import does not need the source object service. Export starts storage
client libraries only, never a Server listener. Load the same backend registry
and credential providers when running the exporter.

Ordinary mutable-root/installer archives include local files only. They do not
capture object service bytes, external Config files or external credential
providers. Back up remote objects and preserve their exact keys independently,
include the named backend configuration, and retain those copies for the same
recovery points as the database. Restore the matching local archive, registry
and remote object copy together. An older SQLite snapshot may still read its
retained remote keys; opening it never deletes newer objects. Neither copying a
database nor a migration bundle alone is a complete self-hosted SQLite restore.
A migration bundle's included bytes are for the existing migration importer;
it does not rewrite source.sqlite3 locations into local paths.


Shared send, revision and Chat preparation validate their pure transitions
before transferring bytes, then revalidate at admission. Only an explicit pre-commit refusal
carries the refusing Relay PID and asks that exact process for its freshly generated upload IDs: cleanup is
allowed only when its durable generation matches and those IDs were not
committed. Partial staging failures never reach admission and can clean their
fresh objects directly. Deletes run outside Relay and never target a reused
locator. Commit/readback uncertainty retains objects. Delete failures are logged
and may leave unreachable bytes; no inventory-based startup deletion is used.
The fixture covers definite refusal, partial batch failure and uncertain
outcomes, plus TLS initial send with files and carried revision references.

A failed PID confirmation never falls back to a registered name: a replacement
writer cannot authorize cleanup for the refused attempt.


The storage trial runs with `ATTENTION_SERVER_TASK_FILES=1` and
`ATTENTION_SERVER_MESSAGE_FILES` unset or `0`. Task route discovery reflects
configured backend support; PostgreSQL reports `task_files: false` until its
routes are implemented. Ordinary attachments remain available. Inline picture
and document placement work/distribution is paused pending Mike; the packaged
Agent core contains no provisional inline placement instructions.

A future authorized host can use this existing HTTP sequence with its actor's
Agent connection (the same authentication used by Agent CLI/MCP):

```text
GET /v2/me
  -> features.task_files: true
POST /v2/files                  (ordinary authenticated upload and upload key)
  -> file_id: <upload-handle>
POST /v2/agent/messages/i1/files
  Idempotency-Key: <save-operation-key>
  {"file_ids":["<upload-handle>"]}
  -> {"files":[{"file_id":"<retained-file-id>", ...}]}
GET /v2/agent/messages/i1/files
  -> {"files":[...]}
GET /v2/files/<retained-file-id>
```

Keep the save operation key and arguments unchanged for retries. `i1` is an
already authorized task anchor, not an authority token. The centralized resolver
uses its readable sender/thread group, otherwise that one message. Existing
Agent ownership and shared/group headers apply to every candidate and download;
there is no separate widget credential or new permission grant. Saving adds no
Chat entry and remains independent of Chat reply timing. These operations work
with message-body rendering off.


## Hosted storage accounts (unfinished, default off)

`ATTENTION_SERVER_TASK_FILES=1` also serves `PUT` and `GET
/storage-accounts/{account_ref}` on the existing Hosted loopback listener. This
uses the same listener authority as organization projections; no new credential
or public billing endpoint is added. PostgreSQL does not serve this projection
in this slice. Keep the rollout off pending the remaining storage lifecycle and
paired Hosted acceptance work.

PUT replaces `{version, allowance_bytes, person_ids, billing_person_ids?,
billing_url?}`. Version is a positive integer; allowance is nonnegative bytes or
null for unlimited counting. Hosted computes the seat pool and confirms payment
before increasing the allowance. A person belongs to one current account;
billing people are a subset of its people. The first accepted projection
attributes existing local, object-backed and inline retained files, plus live
staging reservations, where the person is known. Attribution stays with the
original payer after a membership change. The next new file uses the new payer.
A person without a projection keeps the existing unrestricted behavior.

Both methods return `{account_ref, version, allowance_bytes, used_bytes,
reserved_bytes}`. Used bytes count retained logical files once across upload
references and historical revisions; reserved bytes count uncommitted staged
files for their existing retention lifetime. Promotion from a staged handle
counts the same file once. Backup copies are excluded. Version replay is
idempotent without reassigning members who have since moved; lower versions
return 409 `stale_version`, same-version changed bodies return 409
`version_conflict`, and an unknown person returns 422 `unknown_person` with
`person_id`, without changing the projection. Unknown account reads return 404
`unknown_storage_account`; disabled routes return empty 404; storage failures
return 503. Lowering an allowance below usage is accepted without deleting files.

Staging reservations commit with the staged-file metadata and receipt. Retained
reference changes and quota checks commit with the SQLite record transaction;
competing requests cannot both consume the last available bytes. Routine writes
inspect only changed records and their affected payer accounts. Raw uploads and
inline attachments also pass the retained accounting check. Reusing a retained
file or promoting already reserved bytes does not increase usage. Text and
reads continue at the allowance. Turning the rollout off disables enforcement
and the loopback routes; an existing ledger continues to follow committed
retention changes so re-enabling does not discard accounting history.

A client refusal is HTTP 409 `storage_quota_exceeded`, `retryable: true`, with
`message`, `allowance_bytes`, `used_bytes` and `reserved_bytes` describing the
accepted state before the refusal. The refusal commits neither new bytes nor
an idempotency receipt. Keep the draft, prepared operation key and any existing
upload handles; the same key can succeed after an upgrade. `billing_url` appears
only when the affected person is in Hosted's `billing_person_ids`; it appends the
URL-encoded `account` query parameter. Non-payers receive contact-admin copy and
no billing link. No plan, price, automatic charge or per-file cap changes here.

The isolated `scripts/file-storage/quota.exs` fixture exercises the actual
loopback HTTP listener and authenticated client routes using synthetic accounts.
It covers legacy attribution, version/unknown-person rollback, payer-only links,
same-key retry after an entitlement increase, task promotion, raw/inline
refusal, competing admission, payer moves, downloads/text and restart.


Quota bookkeeping preserves upload-to-logical-file aliases when account deletion
anonymizes retained shared upload metadata. Deleting a person releases their
unattached staging reservations; shared retained files keep their original
payer charge while authorized recipients still retain them. Admission checks
for newly active bytes, so a smaller new replacement is refused when the result
would still exceed a lowered allowance. Existing bytes and zero-byte files do
not consume new capacity. Catalog initialization is atomic with a SQLite
savepoint; a failed first entitlement push cannot leave half-created accounting
tables in use.

FORMAT32 export carries the account projection, fixed payer objects, retained
references, reservations and upload aliases as durable tables, together with
verified file bytes. The existing importer stages these tables losslessly as
compatibility facts. PostgreSQL does not yet serve their runtime projection or
quota admission; preserving facts is not a claim that PostgreSQL storage is
ready for activation. These facts must not be silently dropped during migration.

The full isolated script also starts a disposable PostgreSQL 16 service, stages
the quota catalog into compatibility facts, verifies every original row and an
idempotent replay, and proves the destination remains unpublished in loading
state. It removes that service with the other fixture containers on exit. This
is lossless migration evidence, separate from PostgreSQL runtime task or quota
availability.


Hosted `version` is a globally increasing roster snapshot sequence, allocated
under Hosted's DB lock before reading current membership. Server persists each
person's last successful claim version. A greater claim can change that person's
current payer/billing mapping; delayed lower claims can update their account's
allowance/body but cannot take the person back. Removing a person clears only
that account's current mapping and does not advance the person's fence. This
allows a destination claim generated before the source removal to arrive later.
The fence survives removal and restart. Retained object payers do not move.

For adoption, Hosted must seed its allocator above every previously issued
account version, including unacknowledged snapshots, and enqueue fresh
authority-read snapshots for all current accounts.
Same-version replay is idempotent and does not repair a later membership move.
After a Server-only restore, Hosted GET/readback must reproject current authority
when an account is missing/behind. An ahead Server version requires a fresh
Hosted authority read before allocating a new sequence; never restamp a cached
roster. Server uses its last accepted projection until reconciliation completes.
The isolated claims fixture covers delayed first-seen source claims, removal
ordering, restart and older-snapshot readback/reprojection.

The upgrade leg builds unmodified predecessor
`c984891ef9767cb03103704642a29732f4cf7fd1` in a separate tree and BEAM. Its
ordinary certificate Chat path already records the explicit staged identity.
The fixture retains that original Chat attachment and live handle across the
upgrade, plus a distinct live file with identical name, size and hash. Backfill
charges the retained file once and separately reserves the independent file;
it never guesses identity from equal contents. Old local IDs remain readable
while new retained task bytes use S3, including after restart. The script fetches
the pinned predecessor commit only when a shallow checkout does not contain it.
Ordinary raw uploads bind publication/admission to the exact preparing Relay
PID. A pre-admission refusal, quota rollback or competing duplicate carries a
non-commit tag from that writer. The connection confirms that writer's durable
generation and the fresh ID's absence before removing the new local/object
location, outside Relay. A failed or mismatched confirmation retains bytes. A
publication failure before metadata admission can clean only the fresh location
owned by that attempt. Reused locators are excluded from cleanup.

An untagged store failure or writer exit leaves publication intact for recovery.
The caller receives storage unavailable; ending an ephemeral lease cannot mask
that result after its writer dies. The fixture kills the persistence worker
just after SQLite COMMIT, restarts the writer, verifies local/S3 bytes and
replays the original upload ID. It also proves known refusal cleanup, dead or
replaced writer retention, and preservation of the winner of a duplicate race.
Failed remote deletes are logged; a durable deletion retry/outbox and affirmative
retention-release lifecycle remain unfinished before activation. No startup
inventory sweep or deletion from a restored snapshot's absence is introduced.
