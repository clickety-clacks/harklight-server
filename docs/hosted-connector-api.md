# Hosted connector loopback API

These routes run on the existing SaaS-only HostedHTTP listener bound to
loopback. Hosted validates the token, audience and live consent on every call.
It supplies the grant ID from its persisted consent record and supplies the
account reference from the authenticated Hosted account at provisioning.
The listener does not accept OAuth tokens or customer cookies as authority.
Do not forward these routes through public ingress.

The Server resolves the Hosted account to a person and assigns a sender and
origin dedicated to the grant. The connector identity is separate from device
enrollment and conveys no device authority. Authorization and ownership checks
run in the serialized Server step before operation replay. A call accepted
before Server revocation commits may finish.

## Requests and responses

POST bodies are JSON objects up to 4,096 bytes, with the keys listed below.
Grant IDs are lowercase UUIDv4. Operation IDs are UUID strings. Use a new
operation ID for each new send or reply and keep it for retries.

| Route | Request | Success |
| --- | --- | --- |
| `POST /connector-grants` | `{account_ref, grant_id, label?}` | `200 {"grant_id": "..."}` |
| `POST /connector-grants/{grant_id}/send` | `{op_id, message}` | `200 {"conversation": "...", "item_id": "..."}` |
| `POST /connector-grants/{grant_id}/updates` | `{conversation, after?, limit?}` | `200 {"events": [], "next_cursor": null, "has_more": false}` |
| `POST /connector-grants/{grant_id}/reply` | `{conversation, item_id, in_reply_to, text, op_id}` | `200 {"entry_id": "..."}` |
| `DELETE /connector-grants/{grant_id}` | No body | `204` with no body |

Provision replays return the same grant. A grant ID bound to another account
cannot be reused.

`label` is optional: the connector's friendly name, normally the MCP client's
registered name. The Server trims it and collapses whitespace runs; an empty
result is the same as absent. It keeps up to 200 characters and cuts longer
values. A replay with the same `grant_id` and another label is not a conflict:
the stored label becomes the latest one. Label never takes part in the binding
comparison. Items and replies the connector sends carry
`via: {kind: "connector", label, id}`, with `label` defaulting to `Connector`.

Send creates one ordinary item in a new conversation. Message content requires
a nonempty string `title` and integer `created_at` in milliseconds. It accepts
the ordinary optional fields `body`, `alarm`, `message_type`, `answer_ui`,
`callback`, `open`, `progress`, `urgency`, `kind`, `thread`, `default`,
`expires_at` and `display_name`. The Server applies ordinary message
validation and optional-field normalization. Native `message_type: "progress"`
is accepted; legacy FYI messages with progress normalize to the native kind.
Caller routing fields, file staging and supersession are outside this interface. The same operation ID
and content replay the original references.

Updates read the exact grant-owned conversation in ascending event order.
The first read omits `after`. Later reads use `next_cursor` from that
conversation. An empty page returns the same cursor, or null before the first
matching event. The default limit is 50 and the allowed integer range is
1–100. `has_more` indicates another matching event in the accepted snapshot.
Events have these shapes:

- Answer has `{kind: "answer", event_id, item_id, answer}`. The raw answer may
  be JSON null.
- Person Chat has `{kind: "chat", event_id, entry_id, item_id, text}`. Use
  `entry_id` for `in_reply_to`. The connector projection returns text only.

The conversation, item, entry and cursor strings are opaque. The Server
requires the exact active grant and checks that cursors name visible events
in that conversation. Same-account grants have independent scope.

Reply requires nonblank `text` and the exact Chat entry, item and conversation.
An answer event cannot be used as a Chat target. The ordinary correlated
reply path records the reply and marks the first action on that Chat turn.
Matching retries return the original reply entry ID.

Revoke succeeds again for the same revoked binding. A revoked ID cannot
reactivate. Server retains customer-visible conversation history and denies
further connector reads, writes and replays. Hosted commits local denial
first, then retries the Server revoke durably. Use a fresh grant ID for new
consent.

## Errors

Errors use `{"error":"..."}`, except a body transport read failure returns an
empty 400. The response is marked `Cache-Control: no-store`.

| Status | Error | Meaning |
| --- | --- | --- |
| 400 | `invalid_json`, `invalid_request`, `invalid_message` | Body is malformed, inputs are invalid, or ordinary message validation refused the content. `invalid_message` may include a string `field`. |
| 403 | `account_paused` | The existing account delivery pause prevents updates and new sends or replies. |
| 404 | `not_found` | Account, active grant or exact owned target is absent. A foreign or nonexistent cursor also returns 404. DELETE returns 404 for an unknown binding. |
| 409 | `grant_conflict`, `operation_conflict`, `already_closed`, `stale_request` | Binding or operation mismatch or ordinary reply state conflict. |
| 410 | `grant_revoked` | Provision attempted to reactivate the same revoked grant. |
| 413 | `too_large` | JSON body exceeds the loopback request limit. |
| 503 | `storage_unavailable` | The Server could not commit the operation. Retry with the same operation ID. |

This pilot uses the current FORMAT32 Relay store. PostgreSQL conversion
preflight refuses sources containing a connector grant with
`unsupported_source_record_address`. Both active and revoked grants are
unsupported source rows.

Once connector grants or connector-origin history have been stored, executables
from before this feature cannot open the store. Rolling back past this change
requires restoring a pre-change backup; switching executables alone is not a
downgrade. Restore loses later writes and cannot undo external deliveries.
