# Planned steps in Progress

An agent can add an ordered list of step labels, a current step and a list of
done steps to Progress. The current step is text and can be set independently
of the list. Changing a list does not change the current step or the done
steps. Clients show these in Progress detail.

## Writes

On `POST /v2/agent/messages` or `PUT /v2/agent/messages/{item_id}`, use the
optional top-level `progress_plan` object on a Progress message:

```json
{
  "progress_plan": {
    "steps": ["Collect data", "Verify the export", "Publish"],
    "current_step": "Verify the export",
    "done_steps": ["Collect data"]
  }
}
```

`steps` is an array of strings. `current_step` is a string. `done_steps` is an
array of strings naming the steps that are done, in any order; steps need not
be done in sequence. A step is done when its label appears in `done_steps`.
Each member is independent. Omit a member to leave it unchanged on update or unset on
creation. Set a member to `null` to clear it. An empty array is an explicitly
empty list. For example, `{"progress_plan":{"current_step":null}}` clears
only the current step. Set every member to null to remove the plan.

On creation, include the ordinary `message` object. On update, omit
`message` to edit only the plan, only the current step, or both. The
Server keeps the current Progress percent, stage, segments, update notes,
and blocked reason in such an edit. If the sender supplies `message`, it
uses the existing replacement semantics while the top-level `progress_plan`
applies to the planned fields. An ordinary Progress update that omits
`progress_plan` carries forward the plan and current step without requiring
an older sender to know about them. All writes use the existing idempotency
and revision preconditions.

`next_update_due_at_ms` remains an independent top-level member. A plan-only
or current-step-only revision that omits the deadline preserves the current
deadline, update timestamp and reminder cycle, including on a blocked bar.
An explicitly supplied deadline follows the existing update rule. A normal
Progress replacement still sets the deadline afresh, defaulting to one day
if omitted, and clears blocked status if it omits `message.progress.blocked`.

## Reads and compatibility

Read `message.progress.plan` on Item and SentMessage, including the existing
change feeds and revision history. It is an object containing the same
`steps`, `current_step` and `done_steps` members. Cleared members are absent in the
stored revision. The entire object is absent when every member is unset. When `done_steps` is
absent, clients treat the steps before the current step as done.
A step whose label is both in `done_steps` and the `current_step` reads as
done. Labels in `done_steps` that are not in `steps` are ignored.
Older revisions without a plan keep their previous shape.

Senders discover write support from `GET /v2/me`
`features.progress_plan: true`, and support for `done_steps` from
`features.progress_plan_done_steps: true`. Older Servers do not support the new write
member. Senders should report unsupported explicit plan edits and continue to
send ordinary Progress. Older readers can ignore the optional plan object, so
there is no dated API version change.

## Step snapshots on reports

When a save appends a linked report to `message.progress.segments`, the Server
adds `step` (the merged plan's `current_step`, verbatim) and `plan_revision`
(the integer item revision created by that save) to the new segment. Both
members are present together or absent. This applies to personal, shared and
group Progress sends and report updates; no extra Agent flags are needed.

Earlier segments retain their snapshots even when a replacement carries them
without those members. A plan-only edit stamps nothing. Older segments, reports
with no current step, and segments the Server cannot link have no snapshot;
absence means unknown. There is no backfill. A saved label can outlive a rename
in `plan.steps`; readers leave labels outside the current list unassigned.
These optional read fields require no API version change or store migration.

For compatibility with released Agents, a send acknowledgment (including an
idempotent retry) echoes the submitted segment shape without adding these two
members. The saved revision already has its snapshot: subsequent Item,
SentMessage, feed and history reads include it. Report-update responses keep
their existing read projection.
