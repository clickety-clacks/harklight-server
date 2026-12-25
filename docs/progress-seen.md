# Seen, Acknowledged and Progress reminders: wire contract

The Seen/Acknowledged names belong to API version `2026-12-12`.
The Progress parts are additive and version-independent. Packaged SQLite
Servers enable Seen and the Progress features by default. The Server advertises
these features in `GET /v2/me` only when they are available. See
[feature-flags.md](feature-flags.md) for the temporary opt-out.

The product change has two parts:

- **Seen vs Acknowledged.** Today's Seen action (the checkmark) is renamed
  Acknowledged. A new state, Seen, records that the person actually viewed an
  item. Seen syncs across the person's clients and drives badges. Agents are
  never told about Seen, in any version.
- **Progress.** Each Progress bar has a next-update due time. When it passes
  with no update and the bar is below 100%, the Server reminds the sending
  agent. Progress is never bounced. Bars can be cleared (visual only).

## Reversing ordinary person Seen

SQLite builds advertising `features.unseen: true` support
`POST /v2/items/{id}/unseen` with `{"request_revision": int}` for API
`2026-12-12` and later, under the same auth, browser origin and Seen feature
boundaries. The ordinary item must match its current request revision.
The reply is `WriteResult.item`; an already Unseen item returns unchanged,
without a new change. Clearing Seen changes the person's item/count feeds
and applicable badge counts, across their devices. It does not change sender
projections, Acknowledged, terminal state, ranking or bounce. Acknowledgment
continues to mark the current revision Seen. Shared items and PostgreSQL
eligibility are unchanged; older API versions have no Unseen route or feature.

## Versions

A client declares the version it was built against on every request:
`Harklight-Api-Version: 2026-12-12` (query `?api_version=` where a header
cannot be set, such as `EventSource`). Every `/v2` reply carries the version
applied; `GET /v2/me` carries `api.version`. A reply without the header comes
from a Server that predates versioning: use today's (baseline) names and
behavior. Details: the versioning design, sections 3 and 5.

| | Baseline (no version, or before `2026-12-12`) | `2026-12-12` |
|---|---|---|
| **Person API** | | |
| Acknowledge one item | `POST /v2/items/{id}/seen` `{}` | `POST /v2/items/{id}/acknowledge` `{}` |
| Acknowledge many | `POST /v2/items/seen` ([bulk-seen.md](bulk-seen.md)) | `POST /v2/items/acknowledge` (same body and results) |
| Acknowledge an FYI by answering | answer `"choice": "seen"` | The same (`seen` is the action id stored in the message) |
| Mark one item Seen | not available | `POST /v2/items/{id}/seen` `{"request_revision": int}` |
| Mark many Seen | not available | `POST /v2/items/seen` `{"items": [...]}` |
| Item: acknowledged | `"seen": true` | `"acknowledged": true` |
| Item: Seen (viewed) | absent | `"seen": true` |
| Answer outcome | `terminal.answer.kind: "seen"` | `terminal.answer.kind: "acknowledged"` |
| Bulk acknowledge outcome | `already_seen` | `already_acknowledged` |
| `/v2/me` feature | `bulk_seen` | `bulk_acknowledge` |
| Push badge | today's count | open, unseen items (below) |
| `Counts` | `unresolved`, `unseen` | `unresolved`, `unseen` |
| **Agent API** | | |
| Sent message: acknowledged | `"seen": true` | `"acknowledged": true` |
| Answer outcome | `terminal.outcome.kind: "seen"` | `terminal.outcome.kind: "acknowledged"` |
| Raw answer | `{"acknowledgment":"seen"}` | The same (sender-stored value) |
| Shared items: change kind | `seen` | `acknowledged` |
| Seen (viewed) | never sent | never sent |

Product labels: Seen (eye) is `seen` in `2026-12-12`; Acknowledged
(checkmark) is `acknowledged`. Cleared is `progress_dismissed` in every version.

A client supports the range from today's baseline up to its pin and speaks
`min(its pin, the Server's newest)`. Against a Server without `2026-12-12`,
there is no Seen state: keep today's behavior.

## Discovery of the additive Progress parts

`GET /v2/me` `features` (every version):

- `progress_reminders: true`: `next_update_due_at_ms` on agent sends and
  revisions, on `Item` and `SentMessage`, and the `progress_update_due`
  advisory. Device, browser and agent connection routes.
- `bulk_progress_dismissal: true`: `POST /v2/items/dismiss`. Device and browser
  person routes. Requires `progress_dismissal`.

Absent or false: send none of the new members or routes. An older Server
refuses unknown body members and routes.

## Seen (version `2026-12-12`)

### State

Seen is per person, per item, per request revision. The Server stores the
newest request revision the person viewed. `Item.seen` is true when that is
the item's current `request_revision`. A new revision of the item (including a
Progress update) makes it unseen again until viewed. Acknowledging an item also
marks it Seen. Seen never changes Acknowledged, terminal state, ranking, bounce
or anything an agent can read.

`Item.seen` is carried on every Item rendering: inbox pages, item reads, write
results, the change feed and SSE. A change to it is an item change at a new
`rev`, so every client of the person converges through the feed.

Shared (`shared_…`) items are outside this version: their Seen writes return
`ineligible` / `400 unsupported` and they never read as Seen.

Discovery: `GET /v2/me` `features.seen: true` on device and browser
connections. Absent or false (the flag is off, or the PostgreSQL backend):
Items carry no `seen`, `Counts` no `unseen`, and the Seen writes answer
`404 not_found` as unknown routes do. Acknowledged keeps its `2026-12-12`
names either way.

### Writes

| Request | Body | Result |
|---|---|---|
| `POST /v2/items/{item_id}/seen` | `{"request_revision": int}` | `WriteResult.item` |
| `POST /v2/items/seen` | `{"items": [{"item_id": OpaqueId, "request_revision": int}]}` | `{"results": [...]}` |

Both work for device and browser sessions, with the usual browser write Origin
check. No `Idempotency-Key`: a repeat converges.

Single write:

- `request_revision` must be the item's current one; otherwise
  `409 stale_request` with `field: "request_revision"`. Refetch and write again
  only if the person is still looking at it.
- Already Seen at that revision: `200` with the current item and no new change.
- Any ordinary item the person can read is eligible: requests, FYIs and
  Progress, open or settled.

Bulk write (Mark all seen in the message list, the FYI digest and the Progress
page): send the displayed snapshot in one request. A valid request returns 200
with one result per row, in order:

```json
{"results":[{"item_id":"i123","request_revision":4,"outcome":"seen"}]}
```

- `seen`: committed.
- `already_seen`: that revision was already Seen.
- `stale`: the item has a different current revision; nothing written.
- `ineligible`: not an ordinary item this person can read (including shared
  items).
- `retryable`: not confirmed; retry that row unchanged.

A malformed snapshot is `400` before anything is written; an empty one returns
an empty results array.

When to write (client rules from the requirements): opening a normal message or
an FYI's detail marks it Seen; swipe right marks Seen; opening a Progress bar's
own page marks that bar Seen; the Progress page's Mark all seen marks the
displayed bars. Opening the Progress page itself marks nothing. Progress bars
are never acknowledged by new clients.

### Badges and counts

- `Counts.unseen` (every version): the person's open (not terminal, not
  bounced), unseen, non-Progress items. Shared items count as in `unresolved`.
- Push badge: a push binding registered (`PUT /v2/devices/me/push`) with version
  `2026-12-12` gets `Counts.unseen` as its badge; a binding registered without
  it keeps today's number. The binding keeps the version until the next `PUT`.
- When a Seen write changes a `2026-12-12` binding's badge, the Server sends
  that binding a badge-only push with the new number, so the app icon follows
  Seen on other clients.

In-app badges are drawn by clients from the items they hold (`seen`,
`message_type`, `progress_dismissed`).

## Acknowledged

Acknowledged is today's Seen action with today's semantics, under the names in
the table above. Agents are told as today; in version `2026-12-12` agents read
`acknowledged` names, and agents on an earlier version (every Agent CLI and
Tightbeam release so far) receive today's `seen` names byte-for-byte.

Earlier clients keep using `POST /v2/items/{id}/seen` to acknowledge, and the
Server keeps accepting Acknowledge on Progress from them. New clients offer
Clear instead of Acknowledge on Progress.

## Progress

### Due time on agent sends and revisions

`POST /v2/agent/messages` (send) and `PUT /v2/agent/messages/{item_id}`
(revise, including the agent CLI's `progress` command) accept an optional
top-level member:

```json
"next_update_due_at_ms": { "type": "integer", "minimum": 0, "description": "When the sender expects to send its next Progress update. Omitted: one day after this send or revision is accepted." }
```

- Applies to Progress messages; other kinds ignore it.
- Each send or revision sets it afresh: a revision without it resets the due
  time to one day after that revision.
- A time in the past is accepted; reminders still keep the 30-minute rule below.
- It is not part of `message`, so it does not count as a progress change,
  does not clear a dismissal, and is not stored in the revision history.

Reads, on Progress items sent or updated while `features.progress_reminders`
is advertised:

- `Item.next_update_due_at_ms` and `SentMessage.next_update_due_at_ms`: the
  current due time (given or defaulted).
- `Item.progress_updated_at_ms` and `SentMessage.progress_updated_at_ms`: when
  the Server accepted the latest update (the send or latest revision).

Clients fade a bar over the final 25% of the span from
`progress_updated_at_ms` to `next_update_due_at_ms`, grey at and after the due
time; the Server only supplies the two times.

### Reminders

After a Progress update (the send, or any later revision) accepted at `U` with
due time `D`, while the bar is below 100% (`message.progress.percent < 100`) and
the item is not terminal or retracted:

1. First reminder at `max(D, U + 30 minutes)`.
2. Second reminder 24 hours after the first.
3. No more until the next update, which starts the cycle again.

Cleared (dismissed) bars still get reminders. Seen, a nonterminal Acknowledge
(today's Seen flag on a running bar) and Chat do not stop them; an item that
becomes terminal (answered, retracted, expired, superseded) gets no more. A Server that was down sends overdue reminders when it starts,
then continues the 24-hour spacing from then.

A reminder reaches the sending agent as an advisory on the message, through the
same paths as today's bounce advisories: the agent change feed
(`kind: "advisory"`, SSE included), `advisories` on `SentMessage` reads, and
acknowledgment with `POST /v2/agent/messages/{item_id}/advisories/ack`. Person
clients never see it.

```json
{
  "advisory_id": "…",
  "author": "server",
  "advisory_type": "progress_update_due",
  "request_revision": 6,
  "reminder": 1,
  "due_at_ms": 1796900000000,
  "updated_at_ms": 1796813600000,
  "evaluated_at_ms": 1796900001234,
  "percent": 40,
  "text": "Your Progress message “Index rebuild” is at 40% and was due for an update at 2026-12-10T10:53:20Z. Send a progress update, or finish or retract it.",
  "delivered": false,
  "moot": false
}
```

- `reminder` is 1 or 2 within the current update cycle; `request_revision` is
  the revision whose due time passed; `updated_at_ms` is when it was accepted.
- `moot: true` once a newer revision is accepted or the item becomes terminal.
- Agents that do not know the type still receive it with its `text`; the agent
  CLI passes advisories through unchanged.

### Never bounced

Progress messages are never bounced: no `unseen_interval_elapsed` or
`soft_bounce` advisory, full or soft, running or finished. Reminders replace
that. (Already true on current Servers; now part of the contract.)

### Cleared

Cleared is today's Progress dismissal (`progress_dismissed`, single
`POST /v2/items/{id}/dismiss` with `request_revision` and `Idempotency-Key`). It
is per person, synced to all clients, visual only, and it returns (clears) with
the bar's next update that changes its progress. 100% bars stay until cleared.

Bulk, for Clear completed:

```http
POST /v2/items/dismiss
{"items":[{"item_id":"i123","request_revision":9}]}
```

One result per row, in order: `dismissed`, `already_dismissed`, `stale`
(different current revision; nothing written), `ineligible` (not a Progress item
this person can read), `retryable`. No `Idempotency-Key`; rows are pinned to
their revision, so retries converge. Malformed is `400` before any write.

Mark all seen on the Progress page uses `POST /v2/items/seen` (version `2026-12-12`) with the
displayed bars.

### Segments

For the optional `step` and `plan_revision` report snapshots, see
[Step snapshots on reports](progress-plan.md#step-snapshots-on-reports).

Every update keeps its percent: `message.progress.segments[]` carries one
segment per update, in order, each with its `reported_percent` (also `stage`,
`note`, `visit_at`), and `GET /v2/items/{item_id}/revisions/{n}` returns each
revision's message. Draw one segment per update from the sequence of
`reported_percent` values:

- an update at or above the previous percent adds a segment as wide as the
  increase;
- an update below the previous percent scales every existing segment by
  `new / previous` (the whole bar compresses to the new percent; no segment is
  removed) and adds a zero-width segment for itself.

Do not draw from the stored `width` values: Agent CLIs before this change trim
the newest widths on a backwards update instead of compressing.

## Compatibility

- Earlier apps, Web bundles, agent CLIs and Tightbeam releases declare no
  version and receive today's names, routes and meanings byte-for-byte; the
  translation lives in the Server's `api_versions/seen_acknowledged_split.ex`.
  Additive members (`Counts.unseen`, Progress fields) are ignored by them.
- Earlier person clients keep today's badge number.
- The PostgreSQL backend does not advertise the Progress features in this
  version.
