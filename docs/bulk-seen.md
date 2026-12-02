# Bulk Mark All Seen

A device opts in when its authenticated `GET /v2/me` returns
`features.bulk_seen: true`. The Relay-backed device listener advertises
it. Browser sessions and native PostgreSQL do not advertise it. Before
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
for legacy FYIs and shared FYIs. Current Servers also accept Progress
in this snapshot because its compatibility wire representation uses the FYI
type: running Progress uses the flag, and finished Progress uses the Seen
answer if still unseen. This describes legacy compatibility behavior, not
Progress as a product kind: Progress is separate from FYI. Progress outside
the displayed snapshot keeps its existing single-item behavior.

A valid request returns 200 with one result for each input row, in order:

```json
{"results":[{"item_id":"i123","request_revision":4,"outcome":"marked"}]}
```

- `marked` means the Seen write committed.
- `already_seen` means the submitted revision already has a Seen marker or
  Seen answer.
- `stale` means the eligible item has a different current request revision.
  Reconcile through sync. A later explicit tap can capture a new snapshot.
- `ineligible` covers requests, retracted or otherwise closed items, and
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
