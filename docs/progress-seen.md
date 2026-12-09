# Seen, Acknowledged and Progress reminders: wire contract

Status: implemented on harklight-server main behind the flag; revised as the work lands. Clients wire to this document; the
Server implements it behind the `ATTENTION_SERVER_PROGRESS_SEEN` flag
([feature-flags.md](feature-flags.md)) until the flag defaults on. A Server
advertises each part in `GET /v2/me` `features` only when that part is
available, so a client never needs to guess.

The product change has two parts:

- **Seen vs Acknowledged.** Today's Seen action (the checkmark) is renamed
  Acknowledged. A new state, Seen, records that the person actually viewed an
  item. Seen syncs across the person's clients and drives badges. Agents are
  never told about Seen.
- **Progress.** Each Progress bar has a next-update due time. When it passes
  with no update and the bar is below 100%, the Server reminds the sending
  agent. Progress is never bounced. Bars can be cleared (visual only).

## Names on the wire

The wire keeps today's names so that no existing field changes meaning:

| Product name | Wire name | Notes |
|---|---|---|
| Acknowledged (checkmark) | `Item.seen`, `POST /v2/items/{id}/seen`, `POST /v2/items/seen`, answer `choice: "seen"`, `AnswerOutcome.kind: "seen"` | Unchanged. Agents learn of it exactly as today (`SentMessage.seen`, agent terminal outcome `seen`). |
| Seen (eye) | `Item.viewed`, `POST /v2/items/{id}/viewed`, `POST /v2/items/viewed` | New. Person clients only. |
| Cleared (Progress) | `Item.progress_dismissed`, `POST /v2/items/{id}/dismiss`, `POST /v2/items/dismiss` | Single dismiss is today's; bulk is new. |

Clients label `viewed` as Seen and `seen` as Acknowledged. Whether the agent API
also renames `seen` to an acknowledged name is decided by the Harklight API
versioning design (see [Agent-facing rename](#agent-facing-rename)); until then
the agent wire is unchanged and agent tools rename only their own text.

## Discovery

`GET /v2/me` `features`:

- `viewed: true`: the Seen (viewed) state, its writes, `Item.viewed`, and
  push binding `badge: "unviewed"`. Device and browser person routes.
- `progress_reminders: true`: `next_update_due_at_ms` on agent sends and
  revisions, on `Item` and `SentMessage`, and the `progress_update_due`
  advisory. Device, browser and agent connection routes.
- `bulk_progress_dismissal: true`: `POST /v2/items/dismiss`. Device and browser
  person routes. Requires `progress_dismissal`.

Absent or false means an older Server or the flag is off: keep today's behavior
and send none of the new members or routes. An older Server refuses unknown
body members and routes.

These features are not sent in the `Harklight-Features` request header; no
representation depends on them.

## Seen (viewed)

### State

Seen is per person, per item, per request revision. The Server stores the
newest request revision the person viewed. `Item.viewed` is true when that is
the item's current `request_revision`. A new revision of the item (including a
Progress update) makes it unseen again until viewed. Seen never changes
Acknowledged, terminal state, ranking, bounce or anything an agent can read.

```json
"viewed": { "type": "boolean", "description": "The person viewed the current request revision (product name: Seen). Present when features.viewed; missing means false." }
```

`Item.viewed` is carried on every Item rendering: inbox pages, item reads,
write results, the change feed and SSE. A change to it is an item change at a
new `rev`, so every client of the person converges through the feed.

Shared (`shared_…`) items are outside this version: they render no `viewed`
and their writes return `ineligible` / `400 unsupported`.

### Writes

| Request | Body | Result |
|---|---|---|
| `POST /v2/items/{item_id}/viewed` | `{"request_revision": int}` | `WriteResult.item` |
| `POST /v2/items/viewed` | `{"items": [{"item_id": OpaqueId, "request_revision": int}]}` | `{"results": [...]}` |

Both work for device and browser sessions, with the usual browser write Origin
check. No `Idempotency-Key`: a repeat converges.

Single write:

- `request_revision` must be the item's current one; otherwise
  `409 stale_request` with `field: "request_revision"`. Refetch and write again
  only if the person is still looking at it.
- Already viewed at that revision: `200` with the current item and no new
  change.
- Any ordinary item the person can read is eligible: requests, FYIs and
  Progress, open or settled.

Bulk write (Mark all seen; the FYI digest's Mark all seen; the Progress page):
send the displayed snapshot, in one request. A valid request returns 200 with
one result per row, in order:

```json
{"results":[{"item_id":"i123","request_revision":4,"outcome":"viewed"}]}
```

- `viewed`: committed.
- `already_viewed`: that revision was already viewed.
- `stale`: the item has a different current revision; nothing written.
- `ineligible`: not an ordinary item this person can read (including shared
  items).
- `retryable`: not confirmed; retry that row unchanged.

A malformed snapshot is `400` before anything is written; an empty one returns
an empty results array.

When to write: opening a normal message or an FYI's detail marks it Seen;
swipe right marks Seen; Progress bars become Seen only through the Progress
page's Mark all seen (opening the page marks nothing). Those are client choices; the Server records what it is
sent.

### Badges

The push badge counts open, unseen items for bindings that ask for it:

```http
PUT /v2/devices/me/push
{"token": "...", "environment": "production", "revision": 7, "badge": "unviewed"}
```

- `badge` is optional: `"unviewed"` or `"unresolved"` (today's, the default).
  Send it only when `features.viewed` is true. The binding keeps it until the
  next `PUT`.
- `unviewed` counts the person's items that are open (not terminal, not
  bounced), not Progress, and not viewed at their current revision. Today's
  basis (`unresolved`) counts the same items without the viewed test. Shared
  items count as today on both bases.
- When an item's viewed state changes the count of an `unviewed` binding, the
  Server sends that binding a badge-only push with the new number, so the app
  icon follows Seen on other clients.
- `Settings.push.badge` echoes the binding's basis.

In-app badges are drawn by clients from the items they hold (`viewed`,
`message_type`, `progress_dismissed`).

## Acknowledged

Unchanged on the wire: `POST /v2/items/{id}/seen`, bulk `POST /v2/items/seen`,
answer `choice: "seen"`, `Item.seen`, `AnswerOutcome.kind: "seen"`. Agents are
told as today. New clients present it as Acknowledged with a checkmark.

For Progress, new clients offer Clear instead of Acknowledge; the Server keeps
accepting today's Seen/Acknowledge on Progress so earlier clients keep working.

### Agent-facing rename

Pending the Harklight API versioning design (owned separately, reviewed by the
product owner before it is built). Until it lands, agents keep `seen` names on
the wire and agent tools rename "Seen" to "Acknowledged" in their own output,
help and guidance. This section will state the negotiated names once decided.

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
  "text": "Your Progress message “Index rebuild” is at 40% and was due for an update at 2026-12-10T09:33:20Z. Send a progress update, or finish or retract it.",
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

Mark all seen on the Progress page uses `POST /v2/items/viewed` with the
displayed bars.

### Segments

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

- Earlier apps, Web bundles, agent CLIs and Tightbeam releases see no changed
  field, route or meaning. New members are additive and unadvertised features
  are never required.
- Earlier person clients keep the `unresolved` badge basis.
- The PostgreSQL backend does not advertise these features in this version.
