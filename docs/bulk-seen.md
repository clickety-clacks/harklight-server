# Bulk Mark All Seen

A device opts in when its authenticated `GET /v2/me` returns
`features.bulk_seen: true`. FORMAT32 advertises it to certificate and native
bearer device sessions. PostgreSQL advertises it when the account is ready.
Browser sessions omit it. Before
any bulk write, a successful discovery response with the capability
missing or false, or a definitive older-server 404 on the discovery
route, permits existing explicit single-item behavior. Treat auth,
transport, and other discovery failures as errors.

On an explicit Mark All Seen tap, capture the displayed FYIs for that
account and their recipient-visible `request_revision` values, including
for shared items. Ordinary `i…` and shared `shared_…` item IDs occupy
different namespaces. Send that exact snapshot in one request:

```http
POST /v2/items/seen
Content-Type: application/json

{"items":[{"item_id":"i123","request_revision":4}]}
```

Use the same `Harklight-Features` header as the inbox when the snapshot
contains shared or group items. The server chooses the existing typed Seen
answer for an ordinary FYI with the Seen descriptor, or the existing flag
for legacy FYIs and shared FYIs. Progress is a separate message kind and is
ineligible, whether running or finished, including legacy records or clients
using the compatibility FYI wire representation. Explicit single-item Seen
remains available on Progress.

A valid request returns 200 with one result for each input row, in order:

```json
{"results":[{"item_id":"i123","request_revision":4,"outcome":"marked"}]}
```

- `marked` means the Seen write committed.
- `already_seen` means the submitted revision already has a Seen marker or
  Seen answer.
- `stale` means the eligible item has a different current request revision.
  Reconcile through sync. A later explicit tap can capture a new snapshot.
- `ineligible` covers Progress, requests, retracted or otherwise closed items, and
  items the device cannot access. It also covers a shared item outside the
  requested shared capability.
- `retryable` means the write could not be confirmed. Retry the original
  row and revision.

A malformed snapshot returns 400 before any row is written. An empty
snapshot returns an empty results array. The existing 2 MiB write body limit
applies, with no additional item-count limit. Committed writes have the
same item and feed effects as single-item Seen.

Writes commit independently. If the response is lost or cannot be
validated, retry the same account and exact ordered snapshot. Do not
fall back to serial writes after an ambiguous bulk attempt. After a valid
response, retry only rows marked `retryable`, keeping their original IDs
and revisions. Retries converge without an idempotency key or duplicate
Seen effects. An earlier `marked` may become `already_seen` or `stale`.
A retry never substitutes a newer revision, including across progress
updates that carry a Seen marker forward. Existing single-item Seen and
answer requests retain their current bodies and headers. Never send these
writes on open or scroll.

For a stopped PostgreSQL import, run `prepare-bulk-seen --bundle DIR --receipt FILE`
with the migration CLI after validating the original import and before serving it.
The preparation report lists each account with ordinary messages as verified,
reconciled, or unavailable. A verified account keeps its ranking. Reconciliation
uses deterministic placement, records whether the item order changed, and
commits the rank and reply changes with the preparation record. An unavailable
account omits the capability and its bulk requests return a retryable error.
Rerun preparation to retry unavailable accounts. The original validation digest
identifies the source comparison performed before preparation.
