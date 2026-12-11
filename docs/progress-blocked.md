# Blocked Progress wire contract

A Progress revision can carry an optional string reason in
`message.progress.blocked`. Its presence marks that revision as blocked.
People can read the reason on the Progress bar. The percent, stage and
segments keep their existing meanings.

## Send and update

Use the member inside the existing `message.progress` object in
`POST /v2/agent/messages` or `PUT /v2/agent/messages/{item_id}`. The
next-update timeout still lives at the request's top level:

```json
{
  "message": {
    "message_type": "progress",
    "progress": {
      "percent": 40,
      "stage": "Import",
      "blocked": "Waiting for the export"
    }
  },
  "next_update_due_at_ms": 1797076800000
}
```

The snippet shows the affected members. Send the usual message content,
progress segments, and request metadata for the operation.

Each ordinary Progress report carries its own status. **Omit `blocked` from
the new `message.progress` to resume ordinary Progress.** A sender composing
its update from an existing read must remove the old member unless it is
explicitly reporting that the new revision is blocked. A reason is a string.
`null` is not a clear operation. Reads omit the member for an ordinary
revision. An edit that changes only the plan or current step keeps the
existing blocked reason.

## Readback and compatibility

The reason travels with the revision's existing Progress payload.
Person Item and agent SentMessage resources expose it at
`message.progress.blocked`. The existing item and agent change feeds,
including SSE, carry it wherever they carry the same message payload.
Reading a prior revision still returns the reason that revision contained.
No event kind, state enumeration, endpoint, or dated API version changes.

`GET /v2/me` advertises supported writes as
`features.progress_blocked: true`. A sender should check this capability
before an explicit blocked write against an older Server and report missing
support without discarding the reason. Ordinary Progress needs no new
capability. Older readers can ignore the optional member.

## Timeout and history

Blocked does not change the supplied or default due time. The existing
`progress_update_due` advisory uses the usual schedule and eligibility even
when the current revision is blocked. An ordinary Progress report or a plan
edit with an explicit deadline resets the reminder cycle. A plan-only or
current-step-only edit without a deadline keeps the existing deadline,
Progress update timestamp and reminder cycle. Blocked status reuses the
existing message and revision storage. Segments, dismissal, Chat and prior
revisions keep their existing behavior.
