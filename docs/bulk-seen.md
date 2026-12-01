# Bulk Mark All Seen

A device can use bulk Seen when its authenticated `GET /v2/me` returns
`features.bulk_seen: true`. If discovery returns 404 or the capability is
missing or false, keep the existing explicit single-item Seen behavior. An
enabled Relay-backed listener advertises the capability. Native PostgreSQL
does not serve the operation or advertise it.

On an explicit Mark All Seen tap, capture the displayed FYIs and their
`request_revision` values. Send that snapshot in one request:

```http
POST /v2/items/seen
Content-Type: application/json

{"items":[{"item_id":"i123","request_revision":4}]}
```

Use the same `Harklight-Features` header as the inbox when the snapshot
contains shared or group items. The server chooses the existing typed Seen
answer for an ordinary FYI with the Seen descriptor, or the existing flag
for legacy FYIs, progress and shared FYIs.

A valid request returns 200 with one result for each input row, in order:

```json
{"results":[{"item_id":"i123","request_revision":4,"outcome":"marked"}]}
```

- `marked` means the Seen write committed.
- `already_seen` means the submitted revision already has a Seen marker or
  Seen answer.
- `stale` means the eligible item has a different current request revision.
  Refresh the view. A later explicit tap can capture a new snapshot.
- `ineligible` covers requests, retracted or otherwise closed items, and
  items the device cannot access. It also covers a shared item outside the
  requested shared capability.
- `retryable` means the write could not be confirmed. Retry the original
  row and revision.

A malformed snapshot returns 400 before any row is written. An empty
snapshot returns an empty results array. Writes commit independently and a
transport failure can leave some rows applied. Repeating the same snapshot
does not duplicate Seen writes. No idempotency key is needed because the
revision and current Seen state govern each row. A retry never substitutes a
newer revision, even when the substantive Seen marker carries forward across
progress updates. Existing single-item Seen and answer requests retain their
existing bodies and headers. Never send these writes on open or scroll.
