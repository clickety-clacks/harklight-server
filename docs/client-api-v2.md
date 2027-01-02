# Harklight client API v2: field-level contract

Status: **accepted field contract.** It includes the delivery owner's rulings
1 to 10, the contract rulings of rounds 2 to 4, and the product owner's chat
and answer rules. It turns the client API r2 specification (r2.5) into
exact JSON shapes and is the binding field-level contract. The behavior rules
are the specification's: authentication, the version rule, gap-freedom,
retention and retries. This file fixes names, types and the closed token list.

It is the only client protocol in Server 0.2.x.

## 1. Conventions

- Every body is a UTF-8 JSON object. Unknown members must be ignored by
  clients. Servers refuse unknown members in request bodies with
  `400 invalid_field`.
- **Two kinds of number.**
  - A resource `rev` (on Item, Entry, Settings and each Change) is an integer
    of at least 1: the change that last wrote that resource.
  - A **position** is the `rev` member of a read, write or batch response
    (`InboxPage`, `EntriesPage`, `ItemResponse`, `SettingsResponse`,
    `WriteResult`, `ChangeBatch`). It is an integer of at least 0 and means
    "reflects every change up to and including this one". An account with no
    changes reports position 0, so its first change, rev 1, is not skipped.
- **Cut-over seed.**
  - For a person who already has data when the server moves to this API,
    every existing resource is stamped `rev` 1 and the person's position
    starts at 1. Their log starts at rev 2, and the seed is never a change
    row.
  - A person with no data starts at position 0.
- `item_id`, `entry_id`, `file_id`, `page` and `Request-Id` are opaque strings
  of at most 128 characters. Clients compare them only for equality and never
  parse them.
- Times the server generates are integer milliseconds since the Unix epoch and
  are named `*_at_ms`.
- Message content from a sender (`Item.message`) is passed through unchanged, as
  today. Every other member is defined here.
- Absent and `null` mean the same thing unless a member says otherwise.
  `"result": null` selects a structured answer (§5), and
  `"reply_group": null` identifies a reply row with no group (§4).

## 2. Headers

| Header | Direction | Rule |
|---|---|---|
| `Request-Id` | response | Every response, including errors and feeds. Opaque, safe to log. |
| `Idempotency-Key` | request | Required on every `POST`, accepted on `PUT` and `DELETE`. A UUIDv4. |
| `Idempotent-Replayed: true` | response | The stored response of an earlier request with the same key and digest. Nothing was applied. |
| `ETag` | response | On `GET` resources and on `GET /v2/settings`. On files, it is the quoted sha256. |
| `If-None-Match` | request | On `GET`. A match answers `304` with no body. |
| `If-Match` | request | Required on `PUT /v2/settings/priority-levels` and `PUT /v2/settings/alerts`. A mismatch answers `412 precondition_failed`. |
| `Retry-After` | response | Seconds. On every `503`. |
| `Last-Event-ID` | request | On the feed. Takes precedence over `?after`. |
| `Harklight-Api-Version` | request | Optional. The dated API version this client build speaks, `YYYY-MM-DD` (§2.1). Where a header cannot be set, `?api_version=` carries the same value; the header wins. |
| `Harklight-Api-Version` | response | Every response. The version applied to the request (§2.1). |
| `Harklight-Account` | request | Optional, on the web origin. The `person_id` of the signed-in account this request is for (§4 Several accounts in one browser). Where a header cannot be set, `?account=` carries the same value; the header wins. |

## 2.1 Versions

The API has dated versions (docs/api-versions.md has the rules, the naming
rule and the changelog).

- A client build sends one version, fixed when the build is made, on every
  request: `Harklight-Api-Version: 2026-12-10`, or `?api_version=2026-12-10` on
  an `EventSource` URL. A stream keeps the version of the request that opened
  it.
- The Server applies the newest version it has that is not later than the
  date sent. No value, an unreadable value or a date before the baseline
  `2026-12-09` means the baseline; a date later than every version means the
  newest. A version is never refused.
- Every response carries `Harklight-Api-Version` with the version applied, and
  `GET /v2/me` carries `api` (§3 `Me`). A response without the header came
  from a Server that predates versioning: read it as the baseline.
- Replies, feed batches and events, and pushes are shaped for the version
  applied. A push is shaped for the version declared on the request that
  registered the device (`PUT /v2/devices/me/push`).
- This document describes the newest version. Where a member, path or token
  differs in an earlier version, the change that introduced it says so.
- `Harklight-Features` tokens keep working in every version.

| Version | Change |
|---|---|
| `2026-12-09` | Baseline. |
| `2026-12-10` | Unknown content is shown as a placeholder. Clients at or after it show a message type, answer format or entry kind they do not recognise as "Can't show this message. Please update Harklight." Nothing on the wire changes. |
| `2026-12-12` | Seen is split ([progress-seen.md](progress-seen.md), "Versions"). The checkmark is Acknowledged: `Item.acknowledged` and `SentMessage.acknowledged` (earlier: `seen`), answer outcome kind `acknowledged` (earlier: `seen`), the shared items' Agent change kind `acknowledged` (earlier: `seen`), `POST /v2/items/{item_id}/acknowledge` and `POST /v2/items/acknowledge` (earlier: `POST /v2/items/{item_id}/seen` and `POST /v2/items/seen`), bulk outcome `already_acknowledged` (earlier: `already_seen`) and `features.bulk_acknowledge` (earlier: `bulk_seen`). Seen now means the person viewed the item: `Item.seen`, `POST /v2/items/{item_id}/seen`, `POST /v2/items/seen` and `features.seen`, none of which exist earlier, and the push badge counts unseen items (earlier: open items). `Counts.unseen` is in every version. |
| `2026-12-13` | The SSE `show` event and the focus write's `show` member can carry `target: "url"` with a `url` instead of an `item_id`. Earlier client versions omit URL shows. |
| `2026-12-23` | The SSE `show` event and the focus write's `show` member can carry `target: "thread"` with an `item_id`: open the thread that contains the item. Earlier client versions receive the same show with `target: "message"`. |

## 3. Resources

Schemas use JSON Schema 2020-12. `$ref`s point into the `$defs` below.

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "harklight-client-api-v2",
  "$defs": {
    "Rev": { "type": "integer", "minimum": 1, "description": "Version of one resource or change" },
    "Position": { "type": "integer", "minimum": 0, "description": "Reflects every change <= this rev" },
    "OpaqueId": { "type": "string", "minLength": 1, "maxLength": 128 },
    "TimeMs": { "type": "integer", "minimum": 0 },

    "FileRef": {
      "type": "object",
      "required": ["file_id", "name", "size", "sha256"],
      "properties": {
        "file_id": { "$ref": "#/$defs/OpaqueId" },
        "name": { "type": "string" },
        "size": { "type": "integer", "minimum": 0 },
        "sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "content_type": { "type": "string", "description": "The file's stored type, so a browser can build a typed blob to preview it" }
      }
    },

    "Item": {
      "type": "object",
      "required": ["item_id", "rev", "sender", "request_revision", "message", "files",
                   "chat", "rank"],
      "if": { "required": ["acknowledged"] },
      "else": { "required": ["seen"] },
      "properties": {
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "rev": { "$ref": "#/$defs/Rev" },
        "sender": { "type": "string", "description": "The friendly label the sending agent picked (sender_id on agent sends). Free text; never checked against the connection" },
        "via": { "$ref": "#/$defs/Via" },
        "request_revision": { "type": "integer", "minimum": 1 },
        "message": { "type": "object", "description": "Current message content, passed through unchanged" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" }, "description": "Every file the item offers: the current revision's files plus any earlier revision's files that the current answer_ui references by name. Answer forms validate against this list alone." },
        "acknowledged": { "type": "boolean", "description": "Acknowledged for the current substantive revision (today's opened). Always present from 2026-12-12; earlier versions carry it as seen." },
        "seen": { "type": "boolean", "description": "From 2026-12-12: the person has seen (viewed) the current request revision (docs/progress-seen.md). Present when features.seen; missing means false. Never on shared items. Before 2026-12-12: always present, meaning what acknowledged means." },
        "importance_mark": { "enum": ["not_pressing", "buried"], "description": "The person's own mark on this open message (features.importance_feedback, §5 Importance feedback). Present only on a marked item. rank already reflects it." },
        "progress_dismissed": { "type": "boolean", "description": "The recipient dismissed this Progress item. Missing means false." },
        "next_update_due_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Progress only, when features.progress_reminders: when the sender expects its next update, given or defaulted. See progress-seen.md" },
        "progress_updated_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Progress only, when features.progress_reminders: when the Server accepted the latest update (the send or latest revision)" },
        "created_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Display only: the record's stored acceptance time. Absent when the record has none; every item accepted by 0.2 has it." },
        "arrival": { "type": "integer", "minimum": 1, "description": "Today's per-person free-order arrival counter; orders the new-messages area. Absent on items from before free order, which sit in Rank.group earlier_messages." },
        "thread": { "type": "string", "description": "The item's thread, on every read and in every state, open or closed: the one its sender last gave, else the thread of the message it superseded. Revising without a thread keeps it. Group key is (sender, thread); open members are adjacent in Rank.key order. Absent when the item has no thread." },
        "ask": { "type": "string", "description": "The user request that led to this message, in a few plain words. Kept through revise, Progress updates, answers and close unless replaced. A superseding message keeps its own ask, else inherits it." },
        "as": { "enum": ["message", "knock"], "description": "Present only when this client is a recipient, not the item's origin" },
        "chat": { "$ref": "#/$defs/Chat" },
        "availability": { "$ref": "#/$defs/Availability" },
        "terminal": { "oneOf": [{ "type": "null" }, { "$ref": "#/$defs/Terminal" }] },
        "result": { "$ref": "#/$defs/OriginResult" },
        "rank": { "$ref": "#/$defs/Rank" }
      }
    },

    "Via": {
      "type": "object",
      "description": "The proven connection the item or entry came through, derived from its recorded origin. Absent on person-authored entries and from older Servers.",
      "required": ["kind", "label", "id"],
      "properties": {
        "kind": { "enum": ["device", "connector", "harklight"], "description": "device: an approved device or agent connection; connector: a Hosted connector; harklight: the Server's own notices and entries, produced only by the Server" },
        "label": { "type": "string", "description": "device: the connection's current Connections label; connector: the label given at provision, or Connector; harklight: Harklight" },
        "id": { "type": "string", "description": "Opaque, for grouping and debugging; not for display" }
      }
    },

    "Chat": {
      "type": "object",
      "required": ["started"],
      "properties": {
        "available": { "type": "boolean", "description": "The item has an agent conversation. Clients hide the composer when false; /replies then answers 400 unsupported. Not a listening indicator. It stays true after Chat closes; open versus closed comes only from closes_at_ms and closed." },
        "closes_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Present once the item is terminal: terminal.at_ms + 600000. Chat closes at this time. No change is emitted when it passes; clients switch to closed on their own clock." },
        "closed": { "const": true, "description": "Present once closes_at_ms has passed or the agent closed Chat. Replies and agent Chat entries then answer 409 already_closed." },
        "started": { "type": "boolean" },
        "read_position": { "oneOf": [{ "type": "null" }, { "$ref": "#/$defs/OpaqueId" }], "description": "entry_id read through" },
        "last_origin_reply": { "oneOf": [{ "type": "null" }, { "$ref": "#/$defs/OpaqueId" }], "description": "entry_id of the newest origin reply" },
        "unread_replies": { "type": "integer", "minimum": 0, "description": "Agent replies after the person's read position, computed by the server" },
        "reply_group": { "oneOf": [{ "type": "null" }, { "enum": ["earlier_chat_replies", "earlier_chat_replies_unknown"] }], "description": "Present whenever the item has at least one agent chat reply, even when unread_replies is 0: today's verified or unknown reply row, or null where today's reply row has no group (ranked order, or free order's common group)" },
        "reply_rank_key": { "type": "string", "description": "Present whenever reply_group is: where the reply row sorts, in Rank.key's space" },
        "reply_priority": { "$ref": "#/$defs/ReplyPriority" }
      }
    },

    "PriorityLevel4": { "enum": ["now", "high", "normal", "low"] },

    "ReplyPriority": {
      "type": "object",
      "description": "Present with reply_group: the reply row's level (the highest among its unseen replies; with none unseen, today's row level), score and due time, as today",
      "required": ["level"],
      "properties": {
        "level": { "$ref": "#/$defs/PriorityLevel4" },
        "score": { "type": "number" },
        "due_at_ms": { "$ref": "#/$defs/TimeMs" }
      }
    },

    "Availability": {
      "type": "object",
      "required": ["state"],
      "properties": {
        "state": { "enum": ["listening", "not_listening", "gone", "unsupported"] },
        "last_detached_at_ms": { "$ref": "#/$defs/TimeMs" }
      }
    },

    "Terminal": {
      "type": "object",
      "required": ["state", "at_ms"],
      "properties": {
        "state": { "enum": ["answered", "cleared", "expired", "superseded", "retracted"] },
        "at_ms": { "$ref": "#/$defs/TimeMs" },
        "answer_author": { "enum": ["person", "agent", "unknown"], "description": "Present on answered terminals on supporting Servers. Older stored answers and answers with no identifiable author read as unknown." },
        "answer_input": { "enum": ["selection", "written"], "description": "How the answer was given: `selection` when the person picked (a choice, with or without a note, every group of a grouped request, or only UI/1 selection controls), `written` when it was free text (a plain comment, every group answered with Other text, or only UI/1 text inputs). Absent when picks and text are mixed or the input cannot be told. Present on answered terminals on supporting Servers, in every API version. Absent on answers recorded before it existed and on answers with no recorded input, such as automatic defaults." },
        "answer": { "$ref": "#/$defs/AnswerOutcome" },
        "selections": { "$ref": "#/$defs/UI1Selections" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" }, "description": "Optional answer attachments, using the same file references as Chat replies; absent when none." },
        "by_this_person": { "type": "boolean", "description": "Settled by any client of this person, not only this device" },
        "retracted_by": { "type": "string", "description": "Opaque account-local identifier of the authenticated retracting principal, when known" }
      }
    },

    "UI1Selections": {
      "type": "array",
      "description": "What the person chose on an attention-client.ui/1 answer, as the answering client sent it with its result (features.ui1_selections). Stored and served unchanged; the Server does not check the ids. Absent when the client sent none.",
      "items": {
        "type": "object",
        "required": ["input"],
        "properties": {
          "input": { "type": "string", "description": "The UI/1 input id" },
          "action": { "type": "string", "description": "Response input: the chosen action id" },
          "text": { "type": "string", "description": "Text input: the text. Response input: the text when the chosen action takes text" },
          "note": { "type": "string", "description": "Response input: the person's optional note on that pick, like a choice note" },
          "point": {
            "type": "object",
            "description": "Point input: the point in the input's illustration coordinates, as in the result",
            "required": ["x", "y"],
            "properties": { "x": { "type": "number" }, "y": { "type": "number" } }
          }
        }
      }
    },

    "AnswerOutcome": {
      "type": "object",
      "description": "Today's person-facing answer_outcome, unchanged in shape. Never the origin-only raw answer. Seen by every principal that can see the item.",
      "required": ["kind"],
      "properties": {
        "kind": { "enum": ["acknowledged", "seen", "choice", "reply", "result", "default", "no_comment", "groups"], "description": "acknowledged: answered with the Seen action (the stored value is unchanged). Before 2026-12-12 that kind is seen, and acknowledged does not occur." },
        "id": { "type": "string", "description": "kind choice: the matched answer_ui action's id" },
        "label": { "type": "string", "description": "kind choice: that action's label" },
        "note": { "type": "string", "minLength": 1, "description": "kind choice: the person's optional note on that choice (features.choice_notes)" },
        "text": { "type": "string", "description": "kind reply: the plain-text answer" },
        "value": { "description": "kind result: the structured answer, any JSON value including null; kind default: the default answer's value" },
        "groups": { "type": "array", "items": { "type": "object" }, "description": "kind groups: one {id, answer} per group of a grouped request, answer being that group's choice or reply outcome (features.choice_groups, grouped-choices.md)" }
      }
    },

    "OriginResult": {
      "type": "object",
      "description": "An origin result. Item.result is the latest; each result fact is also a result Entry.",
      "required": ["status", "revision"],
      "properties": {
        "status": { "enum": ["received", "applied", "refused"] },
        "result_ref": { "type": "string" },
        "revision": { "type": "integer", "minimum": 1 }
      }
    },

    "Rank": {
      "type": "object",
      "required": ["key", "section"],
      "properties": {
        "key": { "type": "string", "description": "Sort ascending, byte-wise, to get the server's attention list order across and within sections" },
        "section": { "enum": ["current", "resolved"], "description": "Draw a heading where it changes; resolved takes today's History heading (closed list, §4)" },
        "group": { "enum": ["common", "earlier_messages"], "description": "Only for current items while the attention list is in free order; common has no heading" },
        "level": { "$ref": "#/$defs/PriorityLevel4", "description": "Present only when the attention list entry carries priority, in baseline and fallback views. Omitted under a selected JEV ranking and for Progress messages." },
        "score": { "type": "number", "description": "Present for current items wherever today's priority view has it" },
        "due_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Present wherever today's priority view has it" }
      }
    },

    "Entry": {
      "type": "object",
      "required": ["entry_id", "item_id", "rev", "position", "kind", "author", "request_revision"],
      "properties": {
        "entry_id": { "$ref": "#/$defs/OpaqueId" },
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "rev": { "$ref": "#/$defs/Rev" },
        "position": { "type": "integer", "minimum": 1, "description": "Creation order, unique per person, compared only within an item; not dense (gaps are normal). Never changes." },
        "kind": { "enum": ["reply", "lifecycle", "revision", "availability", "result"], "description": "lifecycle is a retraction fact labeled origin for subscription compatibility, including a retraction by another account principal; a revision entry (request revision 2 and later) marks that a revision happened; a result entry is one origin result fact. The answer outcome is Item.terminal, not an entry." },
        "author": { "enum": ["person", "origin", "server"] },
        "via": { "$ref": "#/$defs/Via", "description": "On origin- and server-authored entries" },
        "at_ms": { "$ref": "#/$defs/TimeMs", "description": "Absent on entries from before the cut-over; every entry created by 0.2 carries it" },
        "request_revision": { "type": "integer", "minimum": 1 },
        "text": { "type": "string" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" } },
        "client_operation_id": { "type": "string", "description": "Original Idempotency-Key on an ordinary or shared person Chat reply, visible only to the authenticated client that committed it." },
        "in_reply_to": { "$ref": "#/$defs/OpaqueId" },
        "state": { "enum": ["active", "withdrawn", "retracted"], "description": "A withdrawal or retraction is an upsert of this member; entries are never removed" },
        "availability": { "$ref": "#/$defs/Availability" },
        "result": { "$ref": "#/$defs/OriginResult", "description": "On result entries, nested like availability" },
        "priority": {
          "type": "object",
          "description": "On agent reply entries: the reply's level and score from today's view",
          "required": ["level"],
          "properties": {
            "level": { "$ref": "#/$defs/PriorityLevel4" },
            "score": { "type": "number" }
          }
        },
        "delivery": {
          "type": "object",
          "description": "Delivery evidence for a person-authored Chat entry",
          "properties": {
            "delivered": { "type": "boolean" },
            "acted": { "type": "boolean" },
            "outcome": { "enum": ["handed", "not_handed"] },
            "reason": { "type": "string" },
            "agent": { "type": "string" },
            "rerouted": { "type": "boolean" },
            "ack2_expected": { "type": "boolean" },
            "listener_received": { "const": true },
            "receipt_expected": { "const": false },
            "agent_seen": { "const": true },
            "agent_acted": { "const": true },
            "file_uses": {
              "type": "array",
              "items": { "$ref": "#/$defs/AgentFileUse" },
              "description": "The agent's transfer and use reports on this entry's files, one per reported file, as on the agent's read of the same turn. Absent when there are none."
            }
          }
        }
      }
    },

    "PriorityLevel": {
      "type": "object",
      "required": ["name", "lower_bound", "bounce_after_days"],
      "properties": {
        "name": { "type": "string", "minLength": 1 },
        "lower_bound": { "type": "number", "minimum": 0, "maximum": 1 },
        "bounce_after_days": { "oneOf": [{ "type": "null" }, { "type": "number", "exclusiveMinimum": 0 }] }
      }
    },

    "Settings": {
      "type": "object",
      "required": ["rev", "priority_levels", "push", "alerts"],
      "properties": {
        "rev": { "$ref": "#/$defs/Rev" },
        "priority_levels": { "type": "array", "items": { "$ref": "#/$defs/PriorityLevel" } },
        "alerts": { "enum": ["important", "all"] },
        "push": {
          "type": "object",
          "description": "This device's push binding. Browsers get state unconfigured.",
          "required": ["state", "revision"],
          "properties": {
            "state": { "enum": ["unconfigured", "ready", "queued", "sending", "waiting_retry", "endpoint_invalid", "blocked_configuration", "canceled", "expired"] },
            "revision": { "type": "integer", "minimum": 0 },
            "binding_id": { "$ref": "#/$defs/OpaqueId", "description": "Current push binding ID, as carried in a push. Omitted after removal or endpoint invalidation." },
            "environment": { "enum": ["production", "sandbox"] },
            "last_attempt_at_ms": { "$ref": "#/$defs/TimeMs" },
            "next_attempt_at_ms": { "$ref": "#/$defs/TimeMs" }
          }
        }
      }
    },

    "Counts": {
      "type": "object",
      "required": ["unresolved"],
      "properties": {
        "unresolved": { "type": "integer", "minimum": 0 },
        "unseen": { "type": "integer", "minimum": 0, "description": "Open (not settled, not bounced) items that are not Progress and whose current request revision the person has not seen; shared items count as in unresolved. Present when features.seen, in every version (docs/progress-seen.md \"Badges and counts\")" }
      }
    },

    "Me": {
      "type": "object",
      "required": ["server", "principal", "account", "features", "limits", "min_ios_app_build"],
      "properties": {
        "min_ios_app_build": { "oneOf": [{ "type": "integer", "minimum": 1 }, { "type": "null" }], "description": "The minimum supported iOS CFBundleVersion, or null when no minimum is set." },
        "server": {
          "type": "object",
          "required": ["id"],
          "properties": {
            "id": { "$ref": "#/$defs/OpaqueId", "description": "The server value carried in a push." }
          }
        },
        "principal": {
          "type": "object",
          "required": ["person_id"],
          "properties": {
            "person_id": { "$ref": "#/$defs/OpaqueId", "description": "The enrolled person's ID carried in a push." },
            "device_id": { "$ref": "#/$defs/OpaqueId", "description": "The enrolled device's ID carried in a push. Present only for device principals." },
            "connection_name": { "type": "string", "description": "The connection's own name: its current Connections label, which is also the via.label on what it sends. Present only for an enrolled device or agent connection that has a label. A client may use it as its default sender label." }
          }
        },
        "api": {
          "type": "object",
          "description": "The client API versions (§2.1). Absent from Servers that predate versioning.",
          "required": ["version", "oldest", "newest"],
          "properties": {
            "version": { "type": "string", "description": "The version applied to this request, YYYY-MM-DD" },
            "oldest": { "type": "string", "description": "The oldest version this Server serves" },
            "newest": { "type": "string", "description": "The newest version this Server serves" }
          }
        },
        "sender_names": { "type": "array", "items": { "type": "string" }, "description": "Retired, kept only for Agent CLI setup up to 0.2.14: an agent connection's stored grants, otherwise [\"app:agent/\"]; empty for other connections. The Server attaches no meaning to it; new clients do not read it." },
        "account": {
          "type": "object",
          "required": ["state"],
          "properties": {
            "state": { "enum": ["active", "paused"] },
            "company_locked": { "type": "boolean", "description": "Device requests only. true: this account currently holds a company-source lock; false: it holds none. Left out when the Server cannot say (for example on the PostgreSQL store). Billing and administrator locks are never reported as company. Answerable while the account is paused." },
            "company_sign_in_contact": {
              "type": "object", "minProperties": 1, "additionalProperties": false,
              "properties": { "name": { "type": "string", "minLength": 1 }, "email": { "type": "string", "minLength": 1 } },
              "description": "Optional help display metadata on enrolled-device requests only, while this exact person has a company-source hold. Name and email are independently optional; no usable saved value means omission. Self-hosted SQLite reads existing saved contact even when company sign-in is off. Hosted uses its trusted exact-person company contact projection. Not lock or recovery authority; absence uses the client's company sign-in administrator fallback. No provider, client credential, team settings or another person's contact is included."
            }
          }
        },
        "features": {
          "type": "object",
          "description": "Server-controlled client features and optional capabilities (§4)",
          "additionalProperties": { "type": "boolean" }
        },
        "limits": {
          "type": "object",
          "required": ["upload_cap_bytes_per_file", "inline_decoded_bytes_per_entry", "answer_ui_limits", "retention_days"],
          "properties": {
            "upload_cap_bytes_per_file": { "oneOf": [{ "type": "integer", "minimum": 0 }, { "const": "none" }] },
            "inline_decoded_bytes_per_entry": { "type": "integer", "minimum": 0 },
            "answer_ui_limits": {
              "type": "object",
              "description": "Exactly the Server's published UI/1 limits (UI1.published_limits). Every 0.2 client renders up to them.",
              "required": ["document_bytes", "requires", "illustrations", "primitives_per_illustration", "primitives_total", "inputs", "actions", "scene_nodes", "scene_depth", "result_nodes", "result_depth", "result_point_path", "array_items", "object_members", "identifier_bytes"],
              "properties": {
                "document_bytes": { "type": "integer", "minimum": 0 },
                "requires": { "type": "integer", "minimum": 0 },
                "illustrations": { "type": "integer", "minimum": 0 },
                "primitives_per_illustration": { "type": "integer", "minimum": 0 },
                "primitives_total": { "type": "integer", "minimum": 0 },
                "inputs": { "type": "integer", "minimum": 0 },
                "actions": { "type": "integer", "minimum": 0 },
                "scene_nodes": { "type": "integer", "minimum": 0 },
                "scene_depth": { "type": "integer", "minimum": 0 },
                "result_nodes": { "type": "integer", "minimum": 0 },
                "result_depth": { "type": "integer", "minimum": 0 },
                "result_point_path": { "type": "integer", "minimum": 0 },
                "array_items": { "type": "integer", "minimum": 0 },
                "object_members": { "type": "integer", "minimum": 0 },
                "identifier_bytes": { "type": "integer", "minimum": 0 }
              }
            },
            "retention_days": { "const": 30 }
          }
        }
      }
    }
  }
}
```

`Settings.alerts` is per person and defaults to `"important"`. A message
alerts its recipient if it is a request (including a legacy untyped message
with reply controls), the sender's urgency at delivery is `high` or `now`,
or the recipient's setting is `"all"`.

`Item.sender` is the friendly label the sending agent picked. It proves
nothing. `Item.via` is the proven connection the item came through, derived
from its recorded origin, so it is present on every agent-, connector- and
Harklight-authored item and entry, including ones stored before `via`
existed. Only the item's origin connection can revise an item, so the
item-level `via` holds for every revision. Origin- and server-authored
entries carry `entry.via`; person-authored entries have none.

- `kind: "device"`: an approved device or agent connection. `label` is its
  current Connections label (the connection name chosen at approval). A removed
  connection keeps its last label.
- `kind: "connector"`: a Hosted connector. `label` is the label given at
  provision, or `Connector`.
- `kind: "harklight"`: the Server's own notices and entries. Only the Server
  produces this kind; use it, never the sender label, to recognize genuine
  Harklight notices.
- `id` is opaque, for grouping and debugging. Do not display it.

Show `<sender label> · via <via.label>`. When the two are equal after
trimming and ignoring case, show the label once. Show older `app:x/y`
labels verbatim, without parsing. When `via` is absent (an older Server),
show the label alone. Push payloads carry the sender label only.

## 4. Reads

| Request | Response body |
|---|---|
| `GET /v2/inbox?limit=&page=` | `InboxPage` |
| `GET /v2/items/{item_id}` | `ItemResponse` |
| `GET /v2/items/{item_id}/entries?before=&limit=` | `EntriesPage` |
| `GET /v2/items/{item_id}/revisions/{n}` | `RevisionResponse`, for any request revision `n` from 1 to the current one |
| `GET /v2/settings` | `SettingsResponse` |
| `GET /v2/files/{file_id}` | The file bytes, with `Content-Length` and `ETag`; its type as described under Files below |
| `GET /v2/me` | `Me`. Answerable while the account is paused. |
| `GET /v2/browser-accounts` | On Hosted's web origin: the accounts signed in in this browser (Several accounts in one browser, below) |

```json
{
  "$defs": {
    "InboxPage": {
      "type": "object",
      "required": ["rev", "items", "counts"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "items": { "type": "array", "items": { "$ref": "#/$defs/Item" } },
        "counts": { "$ref": "#/$defs/Counts" },
        "next_page": { "$ref": "#/$defs/OpaqueId" }
      }
    },
    "EntriesPage": {
      "type": "object",
      "required": ["rev", "entries", "older"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "entries": { "type": "array", "items": { "$ref": "#/$defs/Entry" } },
        "older": { "type": "boolean" }
      }
    },
    "ItemResponse": {
      "type": "object",
      "required": ["rev", "item"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "item": { "$ref": "#/$defs/Item" }
      }
    },
    "RevisionResponse": {
      "type": "object",
      "required": ["rev", "revision"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "revision": {
          "type": "object",
          "required": ["request_revision", "message", "files"],
          "properties": {
            "request_revision": { "type": "integer", "minimum": 1 },
            "message": { "type": "object", "description": "Passed through unchanged" },
            "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" } }
          }
        }
      }
    },
    "SettingsResponse": {
      "type": "object",
      "required": ["rev", "settings"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "settings": { "$ref": "#/$defs/Settings" }
      }
    }
  }
}
```

- `limit` on `GET /v2/inbox` defaults to 50, with a maximum of 200. On entries it
  defaults to 50, with a maximum of 200. A larger value is served as the
  maximum. A non-positive or non-integer value is `400 invalid_field` with
  `field: "limit"`.
- Entries are ordered by `position`, ascending: the newest page when `before`
  is absent, otherwise the entries whose `position` is below that of the
  `before` entry. `before` is an `entry_id`. An upsert raises an entry's `rev`
  but never changes its `position`. Clients sort entries by `position` and
  version-gate them by `rev`.
- `GET /v2/inbox` pages through every item the person can see, including
  settled items, in rank order. `next_page` is absent on the last page.
- **Sections** are a closed list taken from the attention list order
  (`Placement.list_items`):
  - `current`: items still waiting on the person, in today's ranked or free
    order;
  - `resolved`: settled items, newest first. Clients draw today's History
    heading here.

  A full bounce removes the unopened item and its Chat from person reads,
  including the attention list, History and search, and reduces the unresolved count.
  Direct item, revision and entries reads and answer submissions return
  `404 not_found`. A pending default answer is cancelled. A soft bounce leaves
  the item where it is.

  `rank.key` orders items across and within sections. While the attention list is in
  free order, `current` items also carry `Rank.group` (`common`, which has no
  heading, or `earlier_messages`). Clients use `Rank.level` for the priority
  mark when present, otherwise compare `Rank.score` with the settings levels
  when present. If neither field is present, draw no mark.

  A Hosted Server with a configured Jev connection uses model-assisted order
  for each account. The Server computes scores asynchronously and can
  use baseline order while waiting or when no usable scores are available.
  Clients continue to order by `rank.key` as it changes.

  The Hosted component's authenticated `POST /algorithm` endpoint accepts
  the algorithm selected by Server startup settings. A request for a
  different algorithm returns HTTP 409 with
  `{"error":"algorithm_managed_by_server"}`.

  An item with an agent chat reply carries `Chat.reply_group` and
  `Chat.reply_rank_key` even when all replies are read. The key places the
  reply row among item rows in `Rank.key`'s space. Its presence identifies a
  reply row even when the group is null. Clients keep their own row rules,
  and the Replied tab draws all reply rows.
- **Results.** `Item.result` is the latest origin result. Each result fact is
  also an Entry of kind `result`, with its own `position`, so the thread keeps
  its status turns. `status` is today's closed list: `received`, `applied`,
  `refused`.
- **Files.**
  - Use the download ID from `FileRef.file_id` on the Item or Entry for
    `GET /v2/files/{file_id}`. Only that ID is served by GET. Using the upload
    handle returned by `POST /v2/files` for GET returns `404 not_found`.
    Treat the two identifiers as independent.
  - **To a device**, a file is served with its stored `Content-Type`:
    - a file uploaded through `POST /v2/files` keeps the type it was sent
      with;
    - a file attached inline before the cut-over is
      `application/octet-stream`.
  - **To a browser**, `GET /v2/files/{file_id}` is served exactly as today's
    browser download:
    - `Content-Type: application/octet-stream`;
    - `Content-Disposition: attachment; filename*=UTF-8''<percent-encoded name>`;
    - `Content-Length` and the sha256 `ETag`.

    It is never inline on the web origin. `FileRef.content_type` carries the
    stored type, so the web client can build a typed blob to preview the file.
- **`GET /v2/me` features.** `handoff_captions: true` advertises the
  person Chat delivery evidence and historical projection in §5. Absent
  or false uses the older App mapping. Refresh it with the current
  Server/account's normal `/v2/me` lifecycle. Web uses a paired Server and
  bundle. The Server-controlled app flags are classified as follows:
  - `progress_inbox`: on for everyone, so it is retired and not carried;
  - `server_matched_push_routing`: carried; off unless the operator turns it
    on;
  - `priority_level_editing`: carried; off unless the operator turns it on;
  - `message_files`: carried; off unless the operator turns it on; see the
    inline image and document placement contract below.
- **`GET /v2/me` features: `choice_notes`.** `choice_notes: true` advertises
  the choices-plus-Other contract in §5 (**Choices and Other**): the Server
  adds Other to every request with choices, and accepts and serves a note on
  any listed choice. A client offers the note field only when it is true;
  against a Server without it, `choice` plus `comment` is refused.

- **`GET /v2/me` features: `choice_groups`.** `choice_groups: true`
  advertises grouped choices ([grouped-choices.md](grouped-choices.md)): the
  Server admits `attention-client.choice-groups/1` requests, adds Other to
  each group, accepts a `groups` answer, serves the `groups` outcome and
  refuses a grouped send when a recently used device of the person cannot
  show it. It is true only once that check is live. Agent tools send grouped
  choices only when it is true.

- **`GET /v2/me` features: `ui1_selections`.** `ui1_selections: true`
  means the Server accepts `selections` with a UI/1 `result` answer and
  serves it on the terminal. A client sends `selections` only when it is
  true; an older Server refuses the unknown member with `400 invalid_field`.
  Each element names the UI/1 `input` and what that input produced: for a
  response input, `action` (and `text` when the chosen action takes text,
  and an optional `note`, the person's note on that pick);
  for a text input, `text`; for a point input, `point` `{x, y}` in the
  input's illustration coordinates, the same values the result holds. The
  Server stores the array unchanged and doesn't check the ids. It is served
  as `selections` on `Item.terminal` and the Agent terminal (beside `answer`
  and `outcome`), on shared items' terminal and each `answers[]` terminal,
  in item reads, the change feed and SSE, and the Agent feed. It is absent
  when the client sent none, including answers stored before this.

- **`GET /v2/me` features: `progress_reminders`, `bulk_progress_dismissal`.**
  Behind the temporary `progress_seen` flag on the Relay-backed API
  ([progress-seen.md](progress-seen.md), "Discovery"). `progress_reminders:
  true` (device, browser and agent connections) advertises
  `next_update_due_at_ms` on agent sends and revisions, the Item and
  SentMessage due and update times, and the `progress_update_due` advisory.
  `bulk_progress_dismissal: true` (with `progress_dismissal`) advertises
  `POST /v2/items/dismiss`. Absent or false: send none of them. The
  PostgreSQL API does not advertise them.

- **`GET /v2/me` features: `importance_feedback`.** `importance_feedback:
  true` means this person has Not pressing, Buried and the opened report (§5,
  **Importance feedback**). Hosted switches it per person; it is absent for
  everyone else, for every self-hosted Server, for agent connections and on
  the PostgreSQL API. Without it, send none of them. It can change during a
  session, so refresh it with the normal `/v2/me` lifecycle.

### Several accounts in one browser

A browser on Hosted can be signed in to several accounts at once. Each has its
own session cookie beside the newest sign-in's.

- **Naming an account.** A browser request carries `Harklight-Account:
  <person_id>`, or `?account=<person_id>` where a header is impossible: the
  feed, file links, and the Server's pages and `POST /sign-out`. Any `/v2`
  route, `GET /api/profile` and the Server's pages accept either. If that
  account is not signed in in this browser the answer is `401`, never another
  account's data, and no cookie is removed. An empty value is refused the same
  way. A request that names no account is for the newest sign-in, as before.
- **`GET /v2/browser-accounts`** returns the accounts with a live session in
  this browser, oldest sign-in first. Signing in to an account again moves it to
  the end. Nobody signed in is an empty list, not `401`. Self-hosted Servers
  answer `404`.

  ```json
  {"accounts": [
    {"person_id": "<person>", "display_name": "Sample person",
     "signed_in_as": "sample@example.com", "waiting": 3}
  ]}
  ```

  `signed_in_as` is what Hosted sent with the sign-in: the email, or a label.
  It is `null` for a sign-in made before the Server kept it. `waiting` is
  `counts.unseen` as `GET /v2/inbox` gives it for the same `Harklight-Features`
  header, and `null` while the Server does not count Seen. With
  `Harklight-Features: shared_messages`, the list includes shared messages in
  the count for accounts with shared access and uses the ordinary inbox count
  for all other accounts. The read ignores
  `Harklight-Account` and extends no session. It can set a cookie: it keeps the
  newest sign-in signed in when another account signs in later. When the newest
  sign-in is to an account already listed, the read ends the session it
  replaced and moves its notification registration to the new one.
- **Sign-out.** `POST /sign-out` ends the named account's session in this
  browser, or the newest sign-in when none is named, and leaves the others
  signed in. It redirects to Hosted's sign-out with `?account=` naming the
  account it ended.
- **Notifications.** Each account registers separately at
  `/v2/browser-push/subscription`, with its own `subscription_id` and
  `session_guard`, for the browser's one push address. Registering also removes
  that address's registrations for accounts no longer signed in there. A
  notification carries its `person_id` beside `intent_id`; name that account when
  reading `GET /v2/browser-push/intents/{intent_id}`.

## 5. Writes

The opt-in device [bulk acknowledge operation](bulk-seen.md) acknowledges an
explicit snapshot of displayed FYIs. Discover support through
`features.bulk_acknowledge` (before `2026-12-12`: `features.bulk_seen`, at
`POST /v2/items/seen`).

Discover Progress dismissal with `GET /v2/me` and
`features.progress_dismissal: true` on the Relay-backed device or browser
API. Older servers and the native PostgreSQL read-only API omit this
capability. Clients offer dismissal only when it is advertised.

With `features.bulk_progress_dismissal: true` (requires
`progress_dismissal`; behind the temporary `progress_seen` flag), Clear
completed dismisses a displayed snapshot in one request:
`POST /v2/items/dismiss` with `{"items": [{"item_id", "request_revision"}]}`
and no `Idempotency-Key`. It answers `200 {"results": [...]}`, one row per
input row in order, each with `outcome` `dismissed`, `already_dismissed`,
`stale`, `ineligible` or `retryable`. A malformed snapshot is `400` before
any write; an empty one returns empty results. Without the feature the route
is unknown (`404`). See [progress-seen.md](progress-seen.md).

Dismiss takes the displayed Progress item's positive `request_revision`
and a required `Idempotency-Key`. Use the usual browser write Origin and
shared/group capability checks where applicable. Only Progress messages are
eligible, including finished and Seen Progress. Dismiss leaves Seen,
Chat, detail and history access intact. A mismatched revision returns
`409 stale_request` with field `request_revision`. An eligible revision
of a non-Progress item returns `400 unsupported`. Shared frozen history
retains its usual write refusal.

Seen (the person viewed the item; version `2026-12-12`) is specified in
[progress-seen.md](progress-seen.md). Discover it with `features.seen: true`
on the Relay-backed device or browser API; the PostgreSQL API does not
advertise it. Without it `POST /v2/items/{item_id}/seen` and
`POST /v2/items/seen` answer `404 not_found` as unknown routes do, and Items
carry no `seen` and Counts no `unseen`. Clients before `2026-12-12` never see
it: those paths acknowledge for them (below). Neither Seen write takes an
`Idempotency-Key`. The single write answers `WriteResult.item`; a revision
other than the current one is `409 stale_request` with field
`request_revision`; a shared item is `400 unsupported`. The bulk write
answers one result per row, in order, with outcome `seen`, `already_seen`,
`stale`, `ineligible` or `retryable`. Seen never changes Acknowledged,
ranking or anything an agent reads. Acknowledging an item (the write below,
bulk acknowledge, or answering with the Seen action) also marks it Seen at
its current request revision.

Capable SQLite builds additionally advertise `features.unseen: true` on the
same person surfaces, only for API `2026-12-12` and later. With that feature,
`POST /v2/items/{item_id}/unseen` takes `{"request_revision": int}` without an
`Idempotency-Key` and returns `WriteResult.item`. It clears only this person's
Seen state for the current revision. Repeats return the current item without
new changes; stale revisions return `409 stale_request` with field
`request_revision`. Shared items remain `400 unsupported`. Without the Seen
feature or on older API versions, the route returns `404 not_found`.
Unseen syncs through the existing item/count feeds and badge changes. It does
not undo Acknowledged or terminal state, affect ranking or bounce, or change
anything the sender sees. A later acknowledgment still marks Seen as usual.
PostgreSQL does not advertise this feature.

Acknowledge (`POST /v2/items/{item_id}/acknowledge`, and bulk
`POST /v2/items/acknowledge`) is today's Seen checkmark under its
`2026-12-12` names. Clients before `2026-12-12` send it as
`POST /v2/items/{item_id}/seen` and `POST /v2/items/seen`, and read it as
`Item.seen`.

A successful dismiss returns `WriteResult.item` with
`progress_dismissed: true`. Device and browser snapshots and the person
feed carry the same field. A shared item's dismissal belongs to that
recipient. Clients keep the item in their cache and hide it from their
list while the field is true. A newer revision with changed Progress
content clears dismissal with an item change on the same ID. Repeated
Progress content, Seen and Chat changes preserve dismissal. Same-key
successful replay returns the current item and confirms the original
write without changing the current dismissal. A duplicate intent while
already dismissed creates no second item change.

#### Importance feedback

With `features.importance_feedback: true`, a person can say that a message is
not pressing or was buried, and clients report each opening of a message. It is
additive, in every API version. Without the feature both routes answer `404
not_found` as unknown routes do, and Items carry no `importance_mark`. Neither
write takes an `Idempotency-Key`.

`POST /v2/items/{item_id}/importance-mark` takes exactly
`{"mark": "not_pressing" | "buried" | "none", "request_revision": int,
"context": Context}` and answers `WriteResult.item`. `"none"` is Undo. One mark
can replace the other. A repeat of the mark the item has, or Undo on an
unmarked item, answers the current item and changes nothing. A revision other
than the current one is `409 stale_request` with field `request_revision`; a
closed item is `409 already_closed`; a shared or Progress item is `400
unsupported`.

`POST /v2/items/{item_id}/opened` takes exactly `{"request_revision": int,
"context": Context}` and answers `WriteResult` with `rev` alone. Send it every
time the person opens a message's own view, including a reopen. It takes any
item the person can read, open or closed, including Progress and shared items
(with the usual shared capability). It only records: it does not mark the item
Seen and changes no resource. A stale revision answers as above.

`Context` says how the person got there:

| Member | Value |
|---|---|
| `via` | Required. `"list"` (from its row, or stepping through that list), `"notification"`, `"agent"` (an agent's Show opened it) or `"other"` |
| `order` | With `via: "list"` only: `"priority"` or `"posted"` |
| `position` | With `via: "list"` only: the 1-based place among the messages of that list as shown |
| `waiting_above` | With `via: "list"` only: how many other waiting messages were placed before it in that list |

Any other member or value is `400 invalid_field` with field `context`.

What a mark does, for every app and web client of the person, on any API
version:

- **Not pressing** orders and serves the message as an ordinary one: its
  `rank.score` is the lower of the ranker's score and 0.45. It also waits as
  long as an ordinary message does before it returns to its agent.
- **Buried** orders and serves it as a High one: its `rank.score` is the higher
  of the ranker's score and 0.80. Its return timing does not change.
- Where `rank.level` is served instead of a score, Not pressing lowers `now`
  and `high` to `normal`, and Buried raises `low` and `normal` to `high`. In
  free order (`Rank.group`) the order is by arrival and does not change.
- The mark lasts until Undo or until the message closes, through new revisions
  and new rankings. Undo returns the message to where the ranker has it and
  restores its return timing. A mark is an item change in the person feed.
- A chat-reply row keeps its own priority.

Nothing in the agent API shows a mark: no member, change, notice or return
reason. An agent's connection reading this person API never gets
`importance_mark` either, and its `rank` (score, level and place) is what the
ranker gave, as if the message had no mark. Two traces of a mark remain for
such a connection:

- A mark or Undo is still an item change in the person feed. The connection
  gets a row for that message with no mark and the same score, but its
  `rank.key` can differ.
- Another message in the same thread can change place with the marked one
  without a change row of its own, so a place the connection has kept can be
  out of date until it reads the inbox again.

A person switched off keeps their marks stored but not applied.

**The trace.** For a person with the feature, the Server keeps one row for each
opening, mark, Undo, and each of the person's own answers and acknowledgements.
Clients send nothing for an answer; an automatic default and an expiry are not
recorded. A row holds `at_ms`, `event` (`opened`, `answered`, `not_pressing`,
`buried`, `undo`), `sender_id`, `message_id`, `request_revision`, the ranker's
own `score` before any mark, `rank_place` (the 1-based place in the person's
Priority order among their open ranked messages just before the event),
`context` as sent, `undone` (the mark an Undo cleared) and `answer_kind` (the
`AnswerOutcome.kind`, or `acknowledged`). `score` and `rank_place` are null when
the message has no ranker's score. A row never holds message text. No API serves
the trace: the Server's operator reads one person's at a time
([SELF_HOST.md](../SELF_HOST.md), "Hosted importance feedback"), and it is
deleted with the account.

Every write that succeeds answers `200`, or `201` for `POST /v2/files`, with a
`WriteResult` holding the resources it changed at their new `rev`.

| Request | Body |
|---|---|
| `POST /v2/items/{item_id}/acknowledge` | `{}` (`2026-12-12`; earlier versions: `POST /v2/items/{item_id}/seen`) |
| `POST /v2/items/acknowledge` | `{"items": [{"item_id": OpaqueId, "request_revision": int}]}` (features.bulk_acknowledge, bulk-seen.md; `2026-12-12`; earlier versions: `POST /v2/items/seen`); answers `{"results": [...]}` |
| `POST /v2/items/{item_id}/dismiss` | `{"request_revision": int}` |
| `POST /v2/items/{item_id}/seen` | `{"request_revision": int}` (`2026-12-12`, features.seen) |
| `POST /v2/items/{item_id}/unseen` | `{"request_revision": int}` (`2026-12-12`, features.unseen); answers `WriteResult.item` |
| `POST /v2/items/seen` | `{"items": [{"item_id": OpaqueId, "request_revision": int}]}` (`2026-12-12`, features.seen); answers `{"results": [...]}` |
| `POST /v2/items/{item_id}/importance-mark` | `{"mark": "not_pressing" \| "buried" \| "none", "request_revision": int, "context": Context}` (features.importance_feedback); answers `WriteResult.item` |
| `POST /v2/items/{item_id}/opened` | `{"request_revision": int, "context": Context}` (features.importance_feedback); answers `{"rev"}` |
| `POST /v2/items/dismiss` | `{"items": [{"item_id": OpaqueId, "request_revision": int}]}` (features.bulk_progress_dismissal; answers `{"results": [...]}`) |
| `PUT /v2/items/{item_id}/read-position` | `{"entry_id": OpaqueId}` |
| `POST /v2/items/{item_id}/replies` | `{"text": string, "file_ids"?: [OpaqueId]}` |
| `POST /v2/items/{item_id}/answer` | Optional `"file_ids": [string]` as on Chat replies, plus `{"request_revision": int}` plus at most one of `"choice": string`, `"comment": string`, `"result": any JSON value`; or `"choice"` with `"comment"` as its note. With `result`, an optional `"selections"` array (features.ui1_selections). On a grouped request, `"groups"` alone (features.choice_groups) |
| `PUT /v2/settings/priority-levels` | `{"levels": [PriorityLevel]}` with `If-Match` |
| `PUT /v2/settings/alerts` | `{"alerts": "important" \| "all"}` with `If-Match` |
| `PUT /v2/devices/me/push` | `{"token": string, "environment": "production" \| "sandbox", "revision": int}`. Pushes to the device are shaped for the version this request declared: from `2026-12-12` the badge counts unseen items (progress-seen.md "Badges and counts") |
| `DELETE /v2/devices/me/push` | none |
| `PUT /v2/devices/me/focus` | `{"screen": "inbox" \| "fyi" \| "message" \| "chat" \| "settings" \| "signed_out" \| "not_in_front", "item_id"?: OpaqueId, "visible_entry_id"?: OpaqueId, "device_name"?: string, "ttl_s": int 1..3600}` (§5.1) |
| `POST /v2/files` | Raw bytes with `Content-Type`, `Content-Length` and `Content-Disposition: attachment; filename*=UTF-8''<percent-encoded name>` |

```json
{
  "$defs": {
    "WriteResult": {
      "type": "object",
      "required": ["rev"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "item": { "$ref": "#/$defs/Item" },
        "entry": { "$ref": "#/$defs/Entry" },
        "settings": { "$ref": "#/$defs/Settings" },
        "show": { "$ref": "#/$defs/Show", "description": "Only on a focus write, when this device has a pending show" }
      }
    },
    "Show": {
      "type": "object",
      "required": ["show_id", "device_id", "target", "held_ms"],
      "properties": {
        "show_id": { "$ref": "#/$defs/OpaqueId" },
        "device_id": { "$ref": "#/$defs/OpaqueId" },
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "target": { "enum": ["message", "chat", "thread", "url"] },
        "url": { "type": "string", "format": "uri" },
        "held_ms": { "type": "integer", "minimum": 0 }
      },
      "oneOf": [
        {
          "properties": { "target": { "enum": ["message", "chat", "thread"] }, "url": false },
          "required": ["item_id"]
        },
        {
          "properties": { "target": { "const": "url" }, "item_id": false },
          "required": ["url"]
        }
      ]
    },
    "AnswerBody": {
      "type": "object",
      "required": ["request_revision"],
      "properties": {
        "request_revision": { "type": "integer", "minimum": 1 },
        "file_ids": { "type": "array", "items": { "type": "string" }, "description": "Optional staged uploads accompanying the answer or note, as on Chat replies" },
        "choice": { "type": "string", "minLength": 1 },
        "comment": { "type": "string", "description": "Alone: the plain-text answer. With choice: that choice's optional note (features.choice_notes)" },
        "result": { "description": "Any JSON value, null included; presence selects a structured answer" },
        "selections": { "type": "array", "items": { "type": "object" }, "description": "Only with result on a UI/1 item: what the person chose (UI1Selections), stored unchanged and served on the terminal (features.ui1_selections)" },
        "groups": { "type": "array", "items": { "type": "object" }, "description": "Only on a grouped request, alone: one {id, choice?, comment?} per group (features.choice_groups, grouped-choices.md)" }
      },
      "additionalProperties": false,
      "not": { "anyOf": [
        { "required": ["choice", "result"] },
        { "required": ["comment", "result"] },
        { "required": ["selections"], "not": { "required": ["result"] } },
        { "required": ["groups", "choice"] },
        { "required": ["groups", "comment"] },
        { "required": ["groups", "result"] }
      ] }
    },
    "FileCreated": {
      "type": "object",
      "description": "Staged upload. Its file_id is an upload handle for attachment or discard.",
      "required": ["file_id", "name", "sha256", "size"],
      "properties": {
        "file_id": { "$ref": "#/$defs/OpaqueId" },
        "name": { "type": "string", "minLength": 1 },
        "sha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },
        "size": { "type": "integer", "minimum": 0 }
      }
    }
  }
}
```

- **Answer.** An item is answerable while its `terminal` is null, including
  FYIs. Clients offer only Seen for FYIs and send `choice: "seen"`. Once
  `terminal` is set, an answer is `409 already_answered`, or
  `already_retracted` for a retraction. The body carries at most one of
  `choice`, `comment` and `result`, which keeps today's single stored answer
  value. The one combination is `choice` with `comment` as that choice's
  note (below).
  - `choice` is the `id` of one `value` action in the item's
    `attention-client.actions/1` `answer_ui`. The server stores that action's
    `value`. An `id` that names no such action is `400 invalid_field`, with
    `field: "choice"`.
  - `comment` is a plain-text answer. The server accepts it on any answerable
    item, with or without an `answer_ui`, including one with an answer screen.
  - `result` is the structured result of an `attention-client.ui/1`
    `answer_ui`: **any JSON value**, null included, stored unchanged.
    **Presence selects it**: `"result": null` is a structured answer whose
    value is null. On an item with any other `answer_ui`, a present `result`
    is `400 invalid_field`, with `field: "result"`.
  - With none of them, the answer is "no comment", today's
    `answer_no_comment`.
  - `choice` with `comment` answers that choice with a note. It is accepted
    only for a listed choice: a `value` action of an
    `attention-client.actions/1` item other than Seen. Anywhere else it is
    `400 invalid_field` with `field: "comment"`. An empty `comment` is no
    note. The stored answer is still the action's `value`; the note is kept
    beside it.
  - Any other combination is `400 invalid_field`.
  - The answer outcome then reads as `Terminal.answer`: `choice` with the
    action's `id`, `label` and any `note`, `reply` with `text` for a plain-text answer
    (including on a UI/1 item), `result` with `value` for a structured
    answer, `acknowledged`, `default` or `no_comment`. An FYI answered with
    `choice: "seen"` yields `{"kind":"acknowledged"}` (before `2026-12-12`:
    `{"kind":"seen"}`). An answer with no matching
    outcome leaves `Terminal.answer` absent. Answers stored before 0.2 on
    UI/1 items keep today's shape-based outcomes.
- **Choices and Other** (`features.choice_notes`). A request
  (`message_type: "request"`) whose `attention-client.actions/1` descriptor
  has at least one choice (a `value` action other than Seen) always offers
  Other, one written-answer `text` action, labelled `Other`. The Server
  applies this when it admits every send and revision:
  - with no `text` action it appends
    `{"id":"harklight:other","label":"Other","kind":"text"}`;
  - with exactly one, that action is the Other and its label becomes
    `Other`;
  - more than one `text` action alongside choices is refused
    (`request_multiple_text_actions`);
  - action ids beginning `harklight:` are reserved; only that exact Other
    action may be sent back (for example in a revision), and any other use is
    refused (`request_answer_ui_invalid`).

  **Guarantee.** On a Server with `features.choice_notes`, every request it
  admits whose descriptor has a choice has **exactly one** `text` action.
  Clients treat that single `text` action as Other whatever its `id` or
  `label` (`harklight:other`, or an older sender's `reply`), and show it as
  the last choice labelled Other. A request stored before the Server had the
  feature may have no `text` action; a client offers Other there anyway and
  answers it with `comment`, which every Server accepts.

  **Notes.** A note follows the plain-text answer rules. It travels in the
  answer body, which is limited to 2 MiB, so a note is always inline text;
  a larger body is `413 payload_too_large`. Clients trim a note and send an
  empty one as plain `{"request_revision", "choice"}`; the Server also treats
  `"comment": ""` with a `choice` as no note. A Server without
  `choice_notes` answers `choice` plus `comment` with `400 invalid_field`
  and no `field` member; a client that sees this for a note should refresh
  `/v2/me` and offer the choice without a note.

  **Where the note appears.** Always as `note` on the choice outcome
  `{"kind":"choice","id","label","note"?}`, never in the raw answer:
  - `Item.terminal.answer.note` for the person, and `terminal.outcome.note`
    on the sending agent's message, whose `terminal.answer` stays the
    choice's raw `value`;
  - on a shared or group item, each `shared.answers[]` entry is
    `{"person_id", "terminal"}`; the note is `terminal.answer.note` in a
    person's view and `terminal.outcome.note` in the sender's view (beside
    the raw `terminal.answer`). Other recipients see a person's note exactly
    as they see a written reply;
  - the legacy origin frame carries `answer_note` beside the origin-only
    `answer`.

  Senders list only their choices. A request with only a `text` action stays
  an open text question and is not relabelled. FYIs (Seen), untyped messages
  and `attention-client.ui/1` screens are unchanged: a UI/1 screen is the
  sender's own layout with its own `result`, and keeps its plain written
  reply. Other is answered with `comment`, so it reads as `reply`, exactly as
  a Reply has. Every listed choice may carry a note (`choice` plus
  `comment`). Clients show the text action as the last choice, labelled
  Other, rather than as a separate Reply. On a shared item each person's
  answer carries its own note, and the sender reads each in `answers[]`.
- **Grouped choices** (`features.choice_groups`). A request can ask several
  questions, each a group with its own question, choices and Other, under the
  `attention-client.choice-groups/1` schema. Each group follows the Choices
  and Other rules above. The person answers every group with one `groups`
  answer; the outcome is kind `groups`, one choice or reply outcome per
  group. The Server refuses a grouped send (`400 unsupported`,
  `field: "answer_ui"`, `reason: "grouped_choices_unsupported"`) when a device
  or browser the person used in the last 30 days cannot show grouped
  choices, and the message tells the agent to send each question as its own
  request. The full contract is [grouped-choices.md](grouped-choices.md).
- **Upload handle.** `POST /v2/files` returns `FileCreated.file_id`. Use this
  handle only in a write's `file_ids` (replies, agent sends and revisions) or
  in `DELETE /v2/files/{id}` to discard an unattached upload (204, no body).
  Discarding an attached upload returns `409 already_closed`. To fetch the
  attached bytes, use the download ID from the resource's `FileRef`.
  For uploads attached before the server recorded the handle association,
  discarding the old staging handle can return 204 and existing downloads
  remain available.
- **File name.** `POST /v2/files` requires the name in
  `Content-Disposition: attachment; filename*=UTF-8''<percent-encoded name>`
  (RFC 6266, RFC 5987). A missing or empty name is `400 invalid_field`, with
  `field: "name"`. Replies keep `file_ids`, because the name belongs to the
  file.
- **Replies** are accepted on an item with an agent conversation
  (`Chat.available`) while its Chat is open: while the item is open, for
  10 minutes after it becomes terminal (answered, Seen on an FYI, Progress
  done or retracted but still visible), and while the agent is not
  listening. A reply to an agent that is not listening is stored and served
  on its next covering delivery read, including a first read or
  expired-cursor recovery (§9.3).
- **Chat closes** 10 minutes after the item becomes terminal, at
  `Chat.closes_at_ms` (`terminal.at_ms + 600000`), or earlier when the agent
  closes it. After that, `Chat.closed` is `true`, and person replies and
  agent Chat entries answer `409 already_closed`. The Server emits no change
  when the deadline passes; clients show Chat as closed on their own clock
  at `closes_at_ms`. Items that were terminal before this rule are closed
  once their 10 minutes have passed. `Chat.available` does not change when
  Chat closes. The agent's `SentMessage.chat` carries the same
  `closes_at_ms` and a `closed` boolean. A person Chat entry written after the item became terminal
  carries `chat_window` on agent reads (feed batch and SSE, and entry
  reads), so the agent knows how long Chat stays open. Its `minutes_left`
  counts from the entry's own `at_ms`, so a replay carries the same value.
  On an item sent without a conversation (`Chat.available: false`), a reply
  is `400 unsupported`. `404` is only for items the person cannot see.
- **Person Chat delivery.** `delivered` records Server service under §9.3.
  Keep `acted` for existing readers. Neither proves a handoff. `outcome`
  is absent until a handoff receipt reports `handed` or `not_handed`.
  Include `reason`, `agent` and `rerouted` when backed by that receipt.
  `reason` is agent-supplied text. Render it as plain text.
  `not_handed` can advance to `handed`. Repeating an outcome or trying to
  revert `handed` records no change. Project `agent_seen: true` only from a
  persisted Seen receipt for that turn and `agent_acted: true` only from
  independent persisted action for that turn. Leave either absent when no
  such fact exists. A handoff receipt or a result on another turn supplies
  neither. Answers and No comment retain their existing presentation.
  `file_uses` lists the agent's file transfer and use reports for the
  entry's files, in the agent's `AgentFileUse` shape: `file_id`, with
  `transfer`, `transfer_reason`, `use` and `use_reason` only when reported.
  It is absent until the agent reports on a file. A report advances the
  Entry revision like other delivery evidence.
- **Chat reply correlation.** A successful person Chat reply can carry
  `client_operation_id` in its POST result, entry history, JSON changes, and
  live or replayed SSE. It equals the original `Idempotency-Key`. Only the
  authenticated person and originating enrolled device or browser session
  receive it, including after reconnecting with that same identity. Other
  clients, shared participants and agent reads omit it, as do older entries
  without the association. When present, reconcile pending replies by this
  exact key. Otherwise, use the entry from the successful POST or replay the
  same POST with its original key and unchanged request. If replay returns
  `202 accepted_reconcile`, keep the operation unresolved. Text, files and
  entry IDs cannot establish the operation's identity.
- **Caption evidence.** Before service use the existing availability
  captions. After service use Sending until an explicit failure or
  qualifying evidence. Preserve the genuine failure caption for gone or
  unsupported conversations. Handed, same-turn Seen or independent
  action, or a current agent reply correlated by `in_reply_to` qualifies for Delivered. Same-turn
  evidence or the correlated reply takes precedence over `not_handed`
  without changing it. Use the explicit reroute caption only for a handed
  receipt with `rerouted: true` and an agent name. With
  `ack2_expected: false`, `listener_received: true` also qualifies.
  Time and wire `delivered` alone leave Sending. A retained turn with
  `receipt_expected: false` had old service evidence with no authoritative
  receipt expectation or outcome. Hide its delivery caption until qualifying
  evidence, a correlated reply, or an explicit outcome supplies one.
- **Lifecycle** is not part of the client API. Terminal actions stay on the
  origin API. Their results are readable as `Item.terminal`, and a retraction
  also as a `lifecycle` entry.
- **Read position** takes an `entry_id`, and the server compares entries by
  `position`, max-wins. Sending an entry at or below the current position
  answers `200` with the unchanged item.
- **Idempotency** is keyed by person and `Idempotency-Key`, and it stores
  **successes only**, as today's receipts do. It holds for at least the
  30-day change-log retention window.
  - A repeat with the same key and digest returns the stored success with
    `Idempotent-Replayed: true`.
  - A refused request is not stored, so a retry with the same key is
    evaluated again.
  - A different digest under a stored key is `409 idempotency_conflict`.
  - Two clients sending the same key at the same moment may both apply. Keys
    are UUIDv4 values minted once per intent by one client, so this is not a
    production pattern, and nothing defends against it.
- **`PUT /v2/devices/me/push`** is supported when the Server has Apple push
  keys or a [push relay URL](push-relay.md) configured. Both transports use
  the same registration request and response. Without either configuration,
  registration answers `400 unsupported`. The binding keeps the
  `Harklight-Api-Version` declared on the registering request, and pushes to
  the device are shaped for it (§2.1). A build whose version changes registers
  again at the next `revision`. One installation can register the same Apple
  push endpoint for each signed-in account. Within one account, the newest
  device registration of that endpoint replaces the preceding binding.
- **`DELETE /v2/devices/me/push`** answers `200` with `WriteResult` carrying
  `settings`. It removes only the requesting device's binding for its account.
- A keyed push PUT or DELETE replays its original response for that device,
  even if the binding has changed since the original request. Read
  `GET /v2/settings` for the current binding. A key from a legacy compact
  push receipt returns `409 idempotency_conflict` because the receipt has
  no original response. The current binding is unchanged.
- **`/v2/devices/me/*`** paths other than the Focus report answer `403` to a browser principal.

## 5.1 Focus and held shows

Enrolled devices and signed-in browsers can report focus. Enrolled devices
can read their account's focus and send a Show to an enrolled viewer or one
explicitly addressed browser session on that account.

- **`PUT /v2/devices/me/focus`** takes today's report fields:
  - `screen`: `inbox`, `fyi`, `message`, `chat`, `settings`, `signed_out` or
    `not_in_front`. The FYI list (`fyi`) counts as in front, like the attention list;
  - `item_id`: required for `message` and `chat`, absent for other screens;
  - `visible_entry_id`: optional for `chat`, absent for other screens;
  - `ttl_s`: an integer from 1 to 3600. Clients send 120 and refresh every
    60 s while in front;
  - `device_name`: required for browser reports except `signed_out`. Use a
    non-blank display name of at most 128 UTF-8 bytes. Device reports omit it.

  Each browser sign-in session has one focus reporter. Multiple tabs on the
  same sign-in update that reporter. Its opaque focus ID is stable for the
  session. Signing out, an ended session or a lapse of the report removes it.
  A browser focus write can carry a Show addressed to that session.

  Report screen changes and send `not_in_front` on backgrounding. Debounce
  changes within a screen by one second and renew within `ttl_s` while in
  front. Send IDs only, keep network and disk work off the main thread, and
  avoid reporting per scroll frame. Clients serialize focus writes per
  device. With one `PUT` in flight, the latest report replaces any report waiting to be sent.

  Its `reported_at` rule is today's: the first report, or a change to an
  in-front screen. An unchanged refresh maintains liveness without changing
  rank or default-target order. A lapsed `ttl_s` ends focus, listing and
  targetability immediately. A fresh accepted report restores listing and
  targetability.
  An accepted report makes the device available to receive a show.
  A `signed_out` report ends that availability.
- **Held shows** are memory-only. They are **never change-log rows**, and
  nothing about focus or shows is stored. A show is
  `{show_id, device_id, item_id, target: "message" | "chat", held_ms}`,
  from `2026-12-13` `{show_id, device_id, target: "url", url, held_ms}`, or,
  from `2026-12-23`, `{show_id, device_id, item_id, target: "thread", held_ms}`.
  A thread show opens the thread that contains the item: the items that share
  its sender and `thread`. When the item has no thread, the client opens the
  message. Clients that declared an earlier version receive a thread show as
  `target: "message"`.
  `held_ms` is its age when the Server writes it. Each show addresses exactly
  one device or browser session. An accepted show survives a `ttl_s` lapse
  without expiring.
  The server holds the latest show until consumption, replacement, device
  removal or revocation, browser session end, or server restart. If the item becomes unavailable
  after acceptance, the device still receives the standard Show envelope
  with the original `item_id`. The envelope carries no item details. The
  client can use the item lookup result to present an unavailable view.

  The recipient receives it in `WriteResult.show` on its next focus write, or
  while it holds an open SSE feed, as an id-less `event: show` with a `Show`
  payload. Earlier API versions omit URL shows on both paths. For browsers,
  both paths are scoped to the same sign-in session. The server uses the same `show_id` on both paths, and the client
  applies it once. SSE shows never appear in a JSON batch or replay.

  The server recomputes `held_ms` on every delivery. The client subtracts it
  from its local receipt time and compares that time with the person's own
  open time. Check latest-show and own-open order both on receipt and before
  applying the show. Preserve typing deferral and the draft. The first touch
  restores normal open and read behavior. A show itself never causes Seen, an
  answer, a reply, an open, a read, APNs, sound, haptics, or a device wake.

## 5.2 Device removal and sign-out

In-app sign-out that removes this device uses the existing
`POST /device/remove` on the enrollment listener, authenticated with the
device certificate. This route is outside `/v2`. Before calling it, the
client makes a best-effort `PUT /v2/devices/me/focus` with
`screen: "signed_out"` so focus readers see the sign-out immediately.

Removing the device removes its push binding and ends its open feeds with
`event: closing` and `reason: "revoked"`. New connections with the removed
certificate fail at TLS. An already-open connection can return
`401 unauthorized` on a subsequent request (§7).

Removal by the owner or through account removal has the same revocation
signals. The app offers re-enrolment when it learns that the device was
revoked elsewhere.

## 5.3 Hosted first-agent onboarding

On Hosted deployments configured for native onboarding, only a current native
app bearer session can use `/v2/onboarding/first-agent`. The Server derives
the Hosted account and person from that session. The requests take no query
parameters or account, person, or device selectors.

- `GET /v2/onboarding/first-agent` returns `200 {"eligible": boolean}` with
  `Cache-Control: no-store`. Unknown history returns `eligible: false`.
- `POST /v2/onboarding/first-agent` takes exactly `{"action":"opened"}` or
  `{"action":"dismissed"}` and returns an empty `204`. Retrying the same
  action preserves its first timestamp, including after eligibility changes.

The ordinary v2 error envelope applies. Missing or invalid authentication is
`401`. A signed-in browser, Agent, connector, certificate-only client, or
invalid Hosted binding cannot use the native operation. Unsupported or
disabled deployments return `404` and an unavailable authoritative service
returns `503`. Existing manual setup remains available from Settings.

## 6. The change feed

`GET /v2/changes?after=<rev>&limit=<n>`

```json
{
  "$defs": {
    "Change": {
      "type": "object",
      "required": ["rev", "kind", "data"],
      "properties": {
        "rev": { "$ref": "#/$defs/Rev" },
        "kind": { "enum": ["item", "item_removed", "entry", "counts", "settings"] },
        "data": {}
      },
      "allOf": [
        { "if": { "properties": { "kind": { "const": "item" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/Item" } } } },
        { "if": { "properties": { "kind": { "const": "item_removed" } } },
          "then": { "properties": { "data": {
            "type": "object", "required": ["item_id"],
            "properties": { "item_id": { "$ref": "#/$defs/OpaqueId" } } } } } },
        { "if": { "properties": { "kind": { "const": "entry" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/Entry" } } } },
        { "if": { "properties": { "kind": { "const": "counts" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/Counts" } } } },
        { "if": { "properties": { "kind": { "const": "settings" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/Settings" } } } }
      ]
    },
    "ChangeBatch": {
      "type": "object",
      "required": ["changes", "rev", "more"],
      "properties": {
        "changes": { "type": "array", "items": { "$ref": "#/$defs/Change" } },
        "rev": { "$ref": "#/$defs/Position", "description": "The position the batch is complete through: its last change's rev, or later if trailing log rows have no client form, or the request's after when nothing was read (round 12)" },
        "more": { "type": "boolean" }
      }
    },
    "Closing": {
      "type": "object",
      "required": ["reason"],
      "properties": {
        "reason": { "enum": ["revoked", "account_paused", "server_shutdown", "cursor_expired", "storage_unavailable", "internal_error"] },
        "message": { "type": "string" }
      }
    }
  }
}
```

- **JSON batch** (`Accept: application/json`):
  - The body is a `ChangeBatch`.
  - `limit` defaults to 500, with a maximum of 500.
  - `changes` are in increasing `rev` order and gap-free.
  - `rev` is the position the batch is complete through: its last change's
    `rev`, later if trailing log rows have no client form, or `after` when
    nothing was read. Clients move their cursor to it even when it is past
    the last change.
  - `after=0`, or no `after`, means "from the start". It is served only if
    the person's log is retained from rev 1. Otherwise, including every person
    seeded at cut-over, it is `410 cursor_expired`, and the client reads a
    snapshot first.
- **SSE** (`Accept: text/event-stream`):
  - Each change is one event: `id: <rev>`, `event: <kind>`, and
    `data: <data as one line of JSON>`.
  - The server writes `event: heartbeat` with `data: {}` and **no `id:`
    line** at least every 25 s, and never ends a feed for idleness. A heartbeat
    never moves the cursor and never appears in a JSON batch. Clients use it
    only for the 60 s liveness rule.
  - Before every server-initiated end, it sends `event: closing` with
    `data: Closing`. That event has **no `id:` line**, because it is not a log
    change and must not move `Last-Event-ID`. The reasons are:
    - `revoked` and `account_paused`: stop, and re-enrol or show "paused".
      Show the Server's optional `message` as supplied;
    - `server_shutdown` and `storage_unavailable`: reconnect with
      `Last-Event-ID` after backoff;
    - `internal_error`: show “live updates paused” with the error details
      and keep the last applied cursor. Resume only on user action or a
      return to the foreground.
    - `cursor_expired`: the position fell out of retention mid-stream, so
      rebaseline as for `410`.
  - A held show for this device may arrive as an id-less `event: show`
    (§5.1).
  - A feed that drops with no `closing` is recorded with initiator
    `os_network` or `unknown`, and reconnected with `Last-Event-ID`.
- On a feed-level HTTP 500 with error internal_error, the native App and Web stop automatic feed recovery, report that updates are paused, and resume on user action. Background Agent and Tightbeam followers use the retry policy in §9.3.
- **`after` older than retention:** `410` with an `Error` body whose `error` is
  `cursor_expired`, in both forms. After either a 410 or an SSE closing with
  this reason, read every page of `GET /v2/inbox`, set the cursor to the first
  page's `rev`, and reopen the feed using that cursor.
- **Feed ID:** the feed's `Request-Id` is its ID. The server logs it at open,
  and at close with its `closing` reason, or `client_closed`.
- A failed projection ends the feed step without skipping a change or
  advancing past it. A JSON batch returns `500 internal_error` with no
  cursor. SSE sends an id-less `closing` with `internal_error` and ends.

## 6.1 The log is compacted

The change log holds only each resource's latest row. A row is rendered from
current state, in the same serialized step as reads and commits. Every change
to a resource's client-visible inputs writes a new row for that resource,
which removes the older one. So the state rendered at row rev N is that
resource's state as of N.

What clients see:

- A catch-up page coalesces backlog rows for the same resource to its latest
  eligible revision at that page's read boundary. If the resource changes
  after that boundary, the new revision may appear on a later page or in
  the live stream, in JSON or SSE. Revisions increase and the latest state
  is eventually delivered. Unchanged state is not repeated because several
  old log rows point at it.
- Chat turns are their own Entry resources, so no turn is ever skipped.
- `item_removed` rows are kept as tombstones for the retention window.
- Full bounce uses the existing `item_removed` change with
  `data: {"item_id": "<id>"}` in JSON and SSE. Clients remove the item and
  its Chat from their local projection. An updated `counts` change carries
  the reduced unresolved count. A soft bounce only notifies the sending agent.
- A log row may have no client form (for example a read-position fact), but
  every client-visible effect of the fact it records also writes the
  affected resource's row. A read position writes the item's row, so another
  device sees `Chat.read_position`, `unread_replies` and `reply_priority`
  change.
- A person Chat delivery evidence change advances the Entry revision on
  device and browser. Entry reads, write results, live changes and catch-up
  use the same projection. Catch-up keeps the latest Entry revision across
  the originating turn and its folded delivery facts. The first upgrade
  to this projection can add historical evidence at an existing Entry
  revision. When the App first sees `features.handoff_captions: true` for
  the Server/account, refresh cached entries from the entries route and
  replace the cached projection even at the same revision.

The Server tests completeness by replaying the log, from empty and from a
mid-log cursor, and comparing the result with a fresh snapshot.

## 6.2 Push payload

A 0.2 push keeps the APNs alert, badge and background form. The `attention`
member uses the following form. A Server sending directly to Apple always
includes the `locator`. Pushes delivered through the [push relay](push-relay.md)
omit it and may carry the fixed alert body “New message in Harklight”.

```json
{
  "attention": {
    "v": 2,
    "type": "sync",
    "server": "<32 hex characters, today's server identity>",
    "locator": {
      "v": 2,
      "binding_id": "<uuid>",
      "person_id": "<person>",
      "device_id": "<device>",
      "item_id": "<item_id>",
      "rev": 42,
      "target": "chat"
    }
  }
}
```

- `server` is unchanged, because a device can be enrolled with several
  Servers.
- When present, the locator's `item_id` and `rev` name the change that caused
  the push.
- `sender_id`, `message_id` and `acceptance_seq` are dropped.
- `target` is present only for a chat push, as today.
- With a locator, the app matches the push `server`, `person_id`, and `device_id` to
  `/v2/me` and the push `binding_id` to `Settings.push.binding_id`.
  A mismatch is ignored and recorded in the Error Log. After all four IDs
  match, the app does nothing if its durable cursor is at or past `rev`.
  Otherwise it fetches a JSON batch from its cursor.
- Without a locator, the app matches `attention.server` to the active
  enrollment's Server identity from `GET /v2/me`. A matching v2 `sync` push
  triggers the usual v2 catch-up from the app's saved cursor (§6). Tapping
  a locator-less alert opens the attention list without navigating to an item.

A push that gathers one or more messages carries `aps.interruption-level`
set to `"passive"` and omits `aps.sound` when none of them alerts the
recipient. Every other alert push, including a Chat-reply push, carries
`aps.sound` set to `"default"` and omits `aps.interruption-level`.
Silent sync pushes omit both members.

## 7. Errors

```json
{
  "$defs": {
    "Error": {
      "type": "object",
      "required": ["error", "retryable", "request_id"],
      "properties": {
        "error": { "enum": ["not_found", "invalid_field", "stale_request", "already_answered",
                            "already_retracted", "already_closed", "not_answered", "idempotency_conflict", "precondition_failed",
                            "cursor_expired", "unauthorized", "forbidden", "retry_later",
                            "storage_unavailable", "internal_error", "payload_too_large", "unsupported",
                            "account_paused", "grant_revoked", "app_update_required", "conflict"] },
        "min_ios_app_build": { "type": "integer", "minimum": 1, "description": "Present on app_update_required." },
        "field": { "type": "string" },
        "retryable": { "type": "boolean" },
        "request_id": { "$ref": "#/$defs/OpaqueId" },
        "reason": { "type": "string", "description": "A specific cause for some refusals. sender_not_granted is retired and no longer produced." },
        "message": { "type": "string", "description": "A plain explanation of what failed and how to fix it. Present with reason." },
        "sender_id": { "type": "string", "description": "Retired with sender_not_granted; no longer produced." },
        "granted_senders": { "type": "array", "items": { "type": "string" }, "description": "Retired with sender_not_granted; no longer produced." }
      }
    }
  }
}
```

Clients must accept and may ignore the optional `reason`, `message`, `sender_id`
and `granted_senders` members; the `error` token and status are unchanged.

| `error` | Status | `retryable` | When (today's engine reason, where one exists) |
|---|---|---|---|
| `invalid_field` | 400 | false | Malformed body, unknown member or bad value (`invalid_field`, `bad_frame`) |
| `unauthorized` | 401 | false | Browser session missing or expired. A device revoked while its connection is open (each request re-checks enrollment; HTTP/1.1 also gets `Connection: close`). New device connections fail at TLS instead. |
| `forbidden` | 403 | false | The principal may not do this (`forbidden`, `not_person`, `not_origin`). The sender name never causes a refusal: `reason: "sender_not_granted"` (0.2.42) is no longer produced and stays listed only for older clients. |
| `account_paused` | 403 | false | The account is paused (`inactive_account`). Every `/v2` request except `GET /v2/me` gets it. Open feeds get `closing` with `account_paused`. Both include the operator's configured `message` when set. |
| `not_found` | 404 | false | Unknown or invisible item, entry or file (`unknown_message`, `not_found`) |
| `stale_request` | 409 | false | `request_revision` is behind the item (`stale_revision`) |
| `already_answered` | 409 | false | Only on `/answer`: the item's `terminal` is already set (`closed`) |
| `already_retracted` | 409 | false | The item was retracted (`retracted`); also an agent revise or retract on that item |
| `already_closed` | 409 | false | An upload discard targets an attached handle. Lifecycle targets a terminal item. Revise or retract targets a terminal item whose state is other than retracted. A correlated revise targets an already-acted turn. A person reply or agent Chat entry targets a closed Chat. A result conflicts or attempts a transition after a final result, or a file-use report conflicts (§5, §9.2). |
| `not_answered` | 409 | false | The agent tried to record a result before an answer |
| `idempotency_conflict` | 409 | false | Same key, different request (`operation_conflict`) |
| `conflict` | 409 | false | A Hosted Agent Connect request changes the saved attempt or conflicts with its enrollment. |
| `precondition_failed` | 412 | false | `If-Match` does not match. Also a superseded push `revision` (`stale_push_binding`). |
| `cursor_expired` | 410 | false | `after` is older than retention |
| `grant_revoked` | 410 | false | Hosted loopback only: the `Harklight-Connector-Grant` named a revoked connector grant |
| `payload_too_large` | 413 | false | Body or file over the limit (`too_large`, `upload_cap_exceeded`) |
| `unsupported` | 400 | false | The server does not serve this here: a grouped request when a recipient's recently used device or browser cannot show grouped choices (`reason: "grouped_choices_unsupported"`), push with push disabled, or a reply, answer receipt or agent result on an item with no agent conversation, or an answer receipt or agent result after a non-person answer (such as a default or historical agent answer) |
| `app_update_required` | 426 | false | The declared iOS build is below `min_ios_app_build`. Applies to every client API request including live feed connections, except `GET /v2/me`. |
| `internal_error` | 500 | false | An unexpected server fault during request handling, projection, or rendering. Includes `Request-Id` and has no `Retry-After`. |
| `retry_later` | 503 | true | Load shedding, with `Retry-After` |
| `storage_unavailable` | 503 | true | The store could not commit, with `Retry-After` |

The iOS app sends `Harklight-iOS-App-Build` with its positive integer
`CFBundleVersion` on every client API request. Missing or invalid headers are
treated as absent. `GET /v2/me` reports `min_ios_app_build` even when the
client build is below it. Push delivery continues for registered devices.

No other token is sent. Error bodies never contain free-form text, message
content, tokens or identities.

The server logs the failing resource key with the `Request-Id`. A committed
write stays committed when its response fails to render, and its effect is
visible on the next read. Replaying the same keyed request uses the committed
outcome without repeating the mutation. If it still cannot be rendered, the
replay returns `internal_error`. If a committed push write failed before its
original response could be captured, replay still returns `internal_error`.
Read `GET /v2/settings` for the current binding.

internal_error (500, retryable: false): Server failed to complete the request. Keep the existing error body and report its request_id. For a feed-level error, recovery is consumer-specific (§6, §9.3). The background follower policy does not change the wire retryable member or authorize replay of writes.

## 8. Carried over from today, and dropped

- **Carried:**
  - attention list row content, renamed: `opened` becomes `seen`,
    `chat_started`/`chat_read_position` become `chat`, `origin_result` becomes
    `result`, and `priority_view` becomes `rank`;
  - terminal state, availability, files and `as`;
  - conversation entries for replies, retractions, request revisions and
    availability changes, with delivery receipts folded into
    `Entry.delivery`;
  - the answer outcome, as `Terminal.answer`;
  - the attention list sections and unread-reply counts, as `Rank.section` and
    `Chat.unread_replies`;
  - priority levels and push status.
- **Dropped from client resources:**
  - `seq`, `conversation_seq`, `accepted_seq`, `latest_origin_reply_seq`,
    `view_rev`;
  - the origin device key and `session_handle`, which are replaced by
    `Chat.available` and the absence of `as`;
  - the `cleared` mapping of retractions for old clients (`retracted` is now a
    terminal state of its own);
  - `unsupported_reason` text, push `profile_id` and
    `attempt_count`, and `op_id`s;
  - entry kinds that only agents act on (`file_use`, `file_transfer`, `acted`,
    `seen`, `delivery_ack` as separate entries; their effect shows up as
    `Entry.delivery`).

## 9. Agent API

An enrolled key may send as an agent and receive as a device. Requests under
`/v2/agent` use mutual TLS on the device listener. Browser sessions and
grant-scoped client principals cannot use these routes. A principal sees its
own sent messages and their entries, scoped to the account and enrolled key.
An unknown or out-of-scope item or entry answers `404 not_found`.

The headers in §2 and the closed error and retry rules in §7 apply. An
agent's idempotency scope is its account and enrolled key. Every `POST`
requires a UUIDv4 `Idempotency-Key`. `PUT` and `DELETE` accept one. A replay
matches the original method, target, parameters and request contents and
returns the stored success with `Idempotent-Replayed: true`. Refusals are
evaluated again. A different request under a stored key answers
`409 idempotency_conflict`. The retention and simultaneous-request rules in
§5 apply. Show receipts live in relay memory alongside held shows. The
server evaluates a show replay after a restart as a new request.

`GET /v2/me` keeps `Me` and, for an enrolled key, the retired
`sender_names`. It stays only because Agent CLI `setup` up to 0.2.14 stops
when the list is empty and picks its connection-test sender from it. For a
connection approved as an agent, it lists the connection's stored grants, or
`["app:agent/"]` when there are none. For other connections it is empty. The
Server attaches no meaning to it and accepts any sender label. New clients,
including Agent CLI 0.2.15 and later, do not read it. It is removed once
supported Agent CLIs no longer read it. The client's existing `Me.limits` provides the file caps and
retention window.

The sender name (`sender` here, `sender_id` on older sends) is a friendly
label the agent picks, such as `Claude Code`. Any non-blank text without
control characters is accepted, including older `namespace:name` values,
which are plain labels. It is never checked against, derived from or
defaulted to the connection. The connection a message actually came through
is `via` on the message and its entries.

### 9.1 Resources and reads

| Request | Response body |
|---|---|
| `GET /v2/agent/messages?page=&session=&sender=&legacy_message_id=` | `SentMessagesPage` |
| `GET /v2/agent/messages/{item_id}` | `SentMessageResponse` |
| `GET /v2/agent/messages/{item_id}/entries?before=&limit=` | `AgentEntriesPage` |
| `GET /v2/agent/messages/{item_id}/revisions/{n}` | `AgentRevisionResponse` |
| `GET /v2/agent/focus` | `AgentFocus` |

The following definitions extend the shared `$defs`. Read positions and
resource versions use the agent's own log, independent of the person's log.
An empty log is at position 0. Rollout seeds retained resources at 1 for
agents with existing data. Clients apply newer versions of each resource.

```json
{
  "$defs": {
    "AgentSession": { "type": "string", "pattern": "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$" },
    "AgentTerminal": {
      "type": "object",
      "required": ["state", "at_ms"],
      "properties": {
        "state": { "enum": ["answered", "cleared", "expired", "superseded", "retracted"] },
        "at_ms": { "$ref": "#/$defs/TimeMs" },
        "answer_author": { "enum": ["person", "agent", "unknown"], "description": "Present on answered terminals on supporting Servers. Older stored answers and answers with no identifiable author read as unknown." },
        "answer_input": { "enum": ["selection", "written"], "description": "How the answer was given: `selection` when the person picked (a choice, with or without a note, every group of a grouped request, or only UI/1 selection controls), `written` when it was free text (a plain comment, every group answered with Other text, or only UI/1 text inputs). Absent when picks and text are mixed or the input cannot be told. Present on answered terminals on supporting Servers, in every API version. Absent on answers recorded before it existed and on answers with no recorded input, such as automatic defaults." },
        "answer": { "description": "The raw stored answer, including an explicit null. Present exactly when an answer value was stored." },
        "outcome": { "$ref": "#/$defs/AnswerOutcome" },
        "selections": { "$ref": "#/$defs/UI1Selections" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" }, "description": "Optional answer attachments, using the same file references as Chat replies; absent when none." },
        "delivery": { "$ref": "#/$defs/AgentDelivery" },
        "retracted_by": { "type": "string", "description": "Opaque account-local identifier of the authenticated retracting principal, when known" }
      }
    },
    "SentMessage": {
      "type": "object",
      "required": ["item_id", "rev", "sender", "revision", "message", "files"],
      "if": { "required": ["acknowledged"] },
      "else": { "required": ["seen"] },
      "properties": {
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "rev": { "$ref": "#/$defs/Rev" },
        "sender": { "type": "string" },
        "thread": { "type": "string", "description": "The message's thread, with the same meaning as Item.thread" },
        "ask": { "type": "string", "description": "The user request that led to this message, in a few plain words. Kept through revise, Progress updates, answers and close unless replaced. A superseding message keeps its own ask, else inherits it." },
        "via": { "$ref": "#/$defs/Via" },
        "session": { "$ref": "#/$defs/AgentSession" },
        "legacy_message_id": { "type": "string", "description": "Stored message ID for pre-cutover Agent messages" },
        "revision": { "type": "integer", "minimum": 1 },
        "message": { "type": "object", "description": "Current admitted sender content" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" } },
        "created_at_ms": { "$ref": "#/$defs/TimeMs" },
        "terminal": { "$ref": "#/$defs/AgentTerminal" },
        "acknowledged": { "type": "boolean", "description": "Acknowledged recorded for the current substantive revision. Always present from 2026-12-12; earlier versions carry it as seen" },
        "seen": { "type": "boolean", "description": "Before 2026-12-12: what acknowledged means. The person's viewed state is never sent to agents" },
        "result": { "$ref": "#/$defs/OriginResult" },
        "availability": { "$ref": "#/$defs/Availability" },
        "advisories": { "type": "array", "items": { "$ref": "#/$defs/AgentAdvisory" } },
        "next_update_due_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Progress only, when features.progress_reminders: the current due time, given or defaulted" },
        "progress_updated_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Progress only, when features.progress_reminders: when the Server accepted the latest update" },
        "recipient_reach": { "enum": ["reachable", "none"] },
        "chat": {
          "type": "object",
          "description": "When Chat on this message closes, with the same meaning as Item.chat. On every Agent read of the message: feed batch and SSE, delivery baseline, message list and single reads.",
          "required": ["closed"],
          "properties": {
            "closes_at_ms": { "$ref": "#/$defs/TimeMs", "description": "Present once the message is terminal: terminal.at_ms + the Server's Chat window (600000 by default). No change is emitted when it passes." },
            "closed": { "type": "boolean", "description": "true once closes_at_ms has passed or Chat was closed (chat-close on shared and group messages); false otherwise. Agent Chat entries and person replies then answer 409 already_closed." }
          }
        }
      }
    },
    "AgentEntry": {
      "type": "object",
      "required": ["entry_id", "item_id", "rev", "position", "kind", "author", "request_revision"],
      "properties": {
        "entry_id": { "$ref": "#/$defs/OpaqueId" },
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "rev": { "$ref": "#/$defs/Rev" },
        "position": { "type": "integer", "minimum": 1 },
        "kind": { "enum": ["reply", "lifecycle", "revision", "availability", "result"] },
        "author": { "enum": ["person", "origin", "server"] },
        "via": { "$ref": "#/$defs/Via" },
        "request_revision": { "type": "integer", "minimum": 1 },
        "at_ms": { "$ref": "#/$defs/TimeMs" },
        "text": { "type": "string" },
        "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" } },
        "in_reply_to": { "$ref": "#/$defs/OpaqueId" },
        "state": { "enum": ["active", "withdrawn", "retracted"] },
        "availability": { "$ref": "#/$defs/Availability" },
        "result": { "$ref": "#/$defs/OriginResult" },
        "priority": {
          "type": "object",
          "required": ["level"],
          "properties": {
            "level": { "$ref": "#/$defs/PriorityLevel4" },
            "score": { "type": "number" }
          }
        },
        "delivery": { "$ref": "#/$defs/AgentDelivery" },
        "chat_window": {
          "type": "object",
          "description": "On a person Chat entry written after the item became terminal: closes_at_ms is when Chat closes; minutes_left is the whole minutes from the entry's own at_ms to closes_at_ms, rounded up and at least 0, so every delivery and replay carries the same value; live consumers count down from closes_at_ms. On the Agent feed (batch and SSE) and entry reads.",
          "required": ["closes_at_ms", "minutes_left"],
          "properties": {
            "closes_at_ms": { "$ref": "#/$defs/TimeMs" },
            "minutes_left": { "type": "integer", "minimum": 0 }
          }
        }
      }
    },
    "AgentDelivery": {
      "type": "object",
      "properties": {
        "delivered": { "type": "boolean" },
        "acted": { "type": "boolean" },
        "outcome": { "enum": ["handed", "not_handed"] },
        "reason": { "type": "string" },
        "agent": { "type": "string" },
        "rerouted": { "type": "boolean" },
        "file_uses": { "type": "array", "items": { "$ref": "#/$defs/AgentFileUse" } }
      }
    },
    "AgentRevisionResponse": {
      "type": "object",
      "required": ["rev", "revision"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "revision": {
          "type": "object",
          "required": ["request_revision", "message", "files"],
          "properties": {
            "request_revision": { "type": "integer", "minimum": 1 },
            "message": { "type": "object" },
            "files": { "type": "array", "items": { "$ref": "#/$defs/FileRef" } }
          }
        }
      }
    },
    "SentMessagesPage": {
      "type": "object",
      "required": ["rev", "messages"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "messages": { "type": "array", "items": { "$ref": "#/$defs/SentMessage" } },
        "next_page": { "$ref": "#/$defs/OpaqueId" }
      }
    },
    "SentMessageResponse": {
      "type": "object",
      "required": ["rev", "message"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "message": { "$ref": "#/$defs/SentMessage" }
      }
    },
    "AgentEntriesPage": {
      "type": "object",
      "required": ["rev", "entries", "older"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "entries": { "type": "array", "items": { "$ref": "#/$defs/AgentEntry" } },
        "older": { "type": "boolean" }
      }
    },
    "AgentFocus": {
      "type": "object",
      "required": ["clients"],
      "properties": {
        "clients": { "type": "array", "items": { "$ref": "#/$defs/FocusDevice" } }
      }
    },
    "FocusDevice": {
      "type": "object",
      "required": ["device_id", "device_name", "screen", "reported_at_ms", "in_front", "connected"],
      "properties": {
        "device_id": { "$ref": "#/$defs/OpaqueId" },
        "device_name": { "type": "string" },
        "kind": { "const": "browser", "description": "Present for a signed-in browser focus reporter." },
        "screen": { "type": "string", "description": "Screen name, including `inbox`, `fyi`, `message`, `chat`, `settings`, `signed_out` and `not_in_front`." },
        "reported_at_ms": { "$ref": "#/$defs/TimeMs" },
        "in_front": { "type": "boolean" },
        "connected": { "type": "boolean" },
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "visible_entry_id": { "$ref": "#/$defs/OpaqueId" }
      }
    }
  }
}
```

- The message list includes retained terminal messages. It sorts by original
  acceptance, newest first, with a stable tie-breaker. Pass back the opaque
  `next_page` as `page` with the same filters. The last page omits `next_page`.
  The `sender` and `session` filters match exactly, and `session` is a UUIDv4.
  The `legacy_message_id` filter matches the stored ID on pre-cutover Agent
  messages. Use the opaque `item_id` from each message for subsequent requests.
  Malformed filters answer `400 invalid_field`
  with the field. Message pages contain up to 50 messages.
  A token binds the account, key and filters. Pages report their observed
  position, and may see edits made after page one.
- Historical revision reads follow §4 and return `404 not_found` for
  unavailable revisions.
- `PUT` compares against the message's integer `revision`. The message
  read's quoted `ETag` covers the entire resource version for conditional
  `GET`, including changes to terminal state and receipts.
- Entry ordering and `before` follow §4, including the default limit of
  50 and maximum of 200. `older` is true when another page
  precedes the returned one. Agent entries keep the common Entry fields and
  add the agent’s receipt details. Retraction retains its lifecycle entry.
  Answers and other terminal actions are read from `SentMessage.terminal`.
  A message without a session has no agent conversation and returns an
  empty entry page.
- **`GET /v2/agent/focus`** lists current focus for the enrolled device's
  account (§5.1), ordered by last focus activity and then by device ID.
  A lapsed report ends listing and targetability immediately. The v2
  projection maps `client_id` to `device_id`, `reported_at` to
  `reported_at_ms`, `sender_id` plus `message_id` to `item_id`, and
  `visible_event_id` to `visible_entry_id`. Clients should ignore screen
  values they do not recognize. Browser records carry `kind: "browser"`,
  a session-scoped opaque `device_id`, and the browser's reported name.
  Pass that exact opaque ID as the Show request’s explicit `device_id`.

An authenticated device `GET /v2/me` advertises Alarm support with
`features.alarm: true`. Agents verify this capability before writing an
explicit Alarm marker. An absent capability means Alarm is unsupported.

### 9.2 Writes

On normal message sends, optional `message.alarm: true` selects the Alarm
inbox partition. Omission defaults to ordinary order. On revision, omission
preserves the marker and `false` clears it. Message reads carry `alarm: true`
when marked. Current Alarms sort before ordinary rows by existing `rank.key`.
Urgency, scores, sender authorization, notifications and bounce rules retain
their usual meaning. An explicit marker in a shared or group write receives
HTTP 400 `unsupported`.

| Request | Body | Success body |
|---|---|---|
| `POST /v2/agent/messages` | `SendMessageBody` | `AgentSendResult` |
| `PUT /v2/agent/messages/{item_id}` | `ReviseMessageBody`, with `If-Match: <revision>` | `AgentReviseResult` |
| `POST /v2/agent/messages/{item_id}/retract` | `RetractMessageBody` | `AgentRetractResult` |
| `POST /v2/agent/messages/{item_id}/lifecycle` | `AgentLifecycleBody` | `AgentMessageResult` |
| `POST /v2/agent/messages/{item_id}/replies` | `AgentReplyBody` | `AgentReplyResult` |
| `POST /v2/agent/messages/{item_id}/result` | `AgentResultBody` | `AgentResultWriteResult` |
| `POST /v2/agent/messages/{item_id}/receipt` | `AgentReceiptBody` | `AgentAnswerReceiptResult` |
| `POST /v2/agent/messages/{item_id}/entries/{entry_id}/receipt` | `AgentReceiptBody` | `AgentEntryReceiptResult` |
| `POST /v2/agent/messages/{item_id}/entries/{entry_id}/file-use` | `AgentFileUseBody` | `AgentFileUseResult` |
| `POST /v2/agent/messages/{item_id}/advisories/ack` | `AgentAdvisoryAckBody` | `AgentAdvisoryAckResult` |
| `POST /v2/agent/sessions/{session}/end` | `EmptyBody` | `Error` (403 for a known session) |
| `POST /v2/agent/show` | `AgentShowBody` | `AgentShowResult` |
| `POST /v2/files` | The §5 upload headers and raw bytes | `FileCreated` (201) |
| `DELETE /v2/files/{file_id}` | None | No body (204) |

A memento is a string an agent attaches to a message so it can track the
message back to any internal data structure of its own. Example: a Progress message tracking a build carries the build's ID as a memento, so the agent can later find that Progress message by searching for the build ID.
Harklight stores mementos exactly as given and never interprets them. Only
agents see them; people never do.

Every message type accepts optional `message.mementos`, an array of strings.
Send preserves order and duplicates; absence means no mementos (the member may
be omitted on reads). Revise, including Progress updates, replaces the array
when present, keeps it when absent, and clears it with `[]`.
An update changing only mementos advances the agent revision and retains agent
history and operation semantics. It leaves the person's `request_revision`,
reads, feed, Seen state and push hints unchanged, including identical arrays
and clearing an already-empty array. An update that also changes
visible content follows the normal revision behavior. A call that also supplies
`next_update_due_at_ms` follows the normal Progress update path and applies
that deadline; it is not a mementos-only update.
Agent-facing entries, answers and Seen events use the agent revision numbering,
so their `request_revision` addresses the corresponding agent history read.
A non-array or non-string element refuses with `invalid_field`, field `mementos`.
There are no separate memento limits; existing request-body budgets include it.
Agent write results, feeds, message reads, account item reads and search results
include it. Person feeds, pushes, app and browser reads never include it.
Any agent connection on the account can read and search other senders' mementos.
`features.mementos: true` advertises support. This optional member and filter
need no new dated API version. Older Servers may silently drop the member and
ignore or refuse the filter; clients must check support before memento search.

## Inline HTML

Every message type, ordinary or shared, accepts optional `message.html`, a
string holding a self-contained HTML/CSS/JS rendering of the message. `title`
and `body` stay as the fallback for pushes, previews, search and clients that
ignore it. The Server stores the string verbatim and never parses or sanitizes
it, and adds no size limit beyond the existing request limits. Clients render
it in a sandboxed container.

Revise, including Progress updates: omit `html` to keep it, send a string to
replace it, send `null` to clear it. Changing it is a visible-content change
and follows the normal revision behavior. A superseding message does not
inherit it. A value that is neither a string nor (on revise) `null` refuses with
`invalid_field`, field `message.html`.

`Item.message`, `RevisionResponse.revision.message` (that revision's HTML) and
`SentMessage.message` include `html` when set and omit it otherwise. Chat
entries do not carry it. `features.message_html: true` advertises support;
older Servers drop the member. No schema change or API version is needed.

On a self-hosted Server the bundled web client renders `html` in a sandboxed
iframe loaded from `/app/inline-frame.html`. That one response carries its own
Content-Security-Policy that allows inline scripts and styles (and `data:` and
`blob:` images, `data:` fonts, `data:` and `blob:` media) and nothing else
(`connect-src`, `frame-src`, `object-src`, `base-uri` and `form-action` are
`'none'`), so message scripts cannot reach the network or Harklight. The web
client's own policy gains `frame-src 'self'` and keeps `script-src 'self'`.

Writes return 200 unless the table says otherwise. Each response schema requires the resources listed for its route.

With shared sign-in active, the successful send and single-message read may
include `message.recipient_reach`. `reachable` means the account has an eligible
person device or valid browser session. `none` means it has neither. Offline
devices with eligible credentials and unexpired browser sessions count. Sender
credentials and Agent feed activity do not count. An absent or unknown value
provides no determination. Reach describes current eligibility, including on
send replay. It leaves the acceptance of the write and the Agent reply
`availability` field independent.

```json
{
  "$defs": {
    "EmptyBody": { "type": "object", "additionalProperties": false },
    "AgentFileIds": { "type": "array", "items": { "$ref": "#/$defs/OpaqueId" } },
    "AgentMessageContent": {
      "type": "object",
      "required": ["title", "created_at"],
      "properties": {
        "title": { "type": "string", "minLength": 1 },
        "created_at": { "type": "integer" },
        "body": { "type": "string" },
        "mementos": { "type": "array", "items": { "type": "string" } },
        "html": { "type": ["string", "null"], "description": "Optional inline HTML/CSS/JS rendering of the message. Revising without it keeps it; null clears it (revise only)." },
        "thread": { "type": "string", "minLength": 1, "description": "Marks the messages about one idea or piece of work. Reads return it as Item.thread and SentMessage.thread. Revising without it keeps it" },
        "ask": { "type": "string", "description": "The user request that led to this message, in a few plain words. Kept through revise, Progress updates, answers and close unless replaced. A superseding message keeps its own ask, else inherits it." },
        "alarm": { "type": "boolean" },
        "message_type": { "enum": ["fyi", "request", "progress"] },
        "answer_ui": { "type": "object" },
        "callback": { "type": "object" },
        "open": {},
        "progress": {}
      },
      "not": { "anyOf": [{ "required": ["sender_id"] }, { "required": ["message_id"] }] }
    },
    "SendMessageBody": {
      "type": "object",
      "required": ["sender", "message"],
      "additionalProperties": false,
      "properties": {
        "sender": { "type": "string" },
        "session": { "$ref": "#/$defs/AgentSession" },
        "supersedes": { "type": "array", "items": { "$ref": "#/$defs/OpaqueId" } },
        "message": { "$ref": "#/$defs/AgentMessageContent" },
        "file_ids": { "$ref": "#/$defs/AgentFileIds" },
        "next_update_due_at_ms": { "type": "integer", "minimum": 0, "description": "Only when features.progress_reminders. Progress only: when the sender expects its next update. Omitted: one day after acceptance" }
      }
    },
    "RetractMessageBody": {
      "type": "object",
      "additionalProperties": false,
      "properties": { "in_reply_to": { "$ref": "#/$defs/OpaqueId" } }
    },
    "ReviseMessageBody": {
      "type": "object",
      "required": ["message"],
      "additionalProperties": false,
      "properties": {
        "message": { "$ref": "#/$defs/AgentMessageContent" },
        "file_ids": { "$ref": "#/$defs/AgentFileIds" },
        "in_reply_to": { "$ref": "#/$defs/OpaqueId" },
        "next_update_due_at_ms": { "type": "integer", "minimum": 0, "description": "Only when features.progress_reminders. Progress only: when the sender expects its next update. Omitted: one day after this revision is accepted" }
      }
    },
    "AgentLifecycleBody": {
      "type": "object",
      "required": ["action"],
      "additionalProperties": false,
      "properties": { "action": { "enum": ["answered", "cleared", "expired", "superseded"] } }
    },
    "AgentReplyBody": {
      "type": "object",
      "additionalProperties": false,
      "anyOf": [
        { "required": ["text"], "properties": { "text": { "minLength": 1 } } },
        { "required": ["file_ids"], "properties": { "file_ids": { "minItems": 1 } } }
      ],
      "properties": {
        "text": { "type": "string" },
        "file_ids": { "$ref": "#/$defs/AgentFileIds" },
        "in_reply_to": { "$ref": "#/$defs/OpaqueId" }
      }
    },
    "AgentResultBody": {
      "type": "object",
      "required": ["status"],
      "additionalProperties": false,
      "properties": { "status": { "enum": ["received", "applied", "refused"] } }
    },
    "AgentReceiptBody": {
      "type": "object",
      "required": ["outcome"],
      "additionalProperties": false,
      "properties": {
        "outcome": { "enum": ["handed", "not_handed"] },
        "reason": { "type": "string", "minLength": 1 },
        "agent": { "type": "string", "minLength": 1 },
        "rerouted": { "type": "boolean" }
      },
      "if": { "properties": { "outcome": { "const": "not_handed" } } },
      "then": { "required": ["reason"], "not": { "required": ["rerouted"] } },
      "else": { "not": { "required": ["reason"] } }
    },
    "AgentReceiptResult": {
      "type": "object",
      "required": ["rev", "status", "stage_outcome"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "status": { "enum": ["recorded", "already_recorded", "superseded"] },
        "stage_outcome": { "enum": ["handed", "not_handed"] },
        "message": { "$ref": "#/$defs/SentMessage" },
        "entry": { "$ref": "#/$defs/AgentEntry" }
      }
    },
    "AgentFileUseBody": {
      "type": "object",
      "required": ["file_id"],
      "additionalProperties": false,
      "properties": {
        "file_id": { "$ref": "#/$defs/OpaqueId" },
        "transfer": { "enum": ["transferred", "not_transferred"] },
        "use": { "enum": ["used", "unusable"] },
        "reason": { "type": "string", "minLength": 1 }
      },
      "anyOf": [{ "required": ["transfer"] }, { "required": ["use"] }],
      "if": { "anyOf": [
        { "required": ["transfer"], "properties": { "transfer": { "const": "not_transferred" } } },
        { "required": ["use"], "properties": { "use": { "const": "unusable" } } }
      ] },
      "then": { "required": ["reason"] },
      "else": { "not": { "required": ["reason"] } }
    },
    "AgentFileUse": {
      "type": "object",
      "required": ["file_id"],
      "properties": {
        "file_id": { "$ref": "#/$defs/OpaqueId" },
        "transfer": { "enum": ["transferred", "not_transferred"] },
        "transfer_reason": { "type": "string" },
        "use": { "enum": ["used", "unusable"] },
        "use_reason": { "type": "string" }
      }
    },
    "AgentFileUseResult": {
      "type": "object",
      "required": ["rev", "entry", "file_id"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "entry": { "$ref": "#/$defs/AgentEntry" },
        "file_id": { "$ref": "#/$defs/OpaqueId" },
        "transfer": { "enum": ["transferred", "not_transferred"] },
        "use": { "enum": ["used", "unusable"] },
        "duplicate": { "type": "boolean" }
      },
      "anyOf": [{ "required": ["transfer"] }, { "required": ["use"] }]
    },
    "AgentAdvisoryAckBody": {
      "type": "object",
      "required": ["advisory_id"],
      "additionalProperties": false,
      "properties": { "advisory_id": { "$ref": "#/$defs/OpaqueId" } }
    },
    "AgentAdvisoryAckResult": {
      "type": "object",
      "required": ["rev", "advisory_id", "delivered", "already_delivered"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "advisory_id": { "$ref": "#/$defs/OpaqueId" },
        "delivered": { "type": "boolean" },
        "already_delivered": { "type": "boolean" },
        "moot": { "type": "boolean" }
      }
    },
    "AgentShowBody": {
      "type": "object",
      "required": ["target"],
      "additionalProperties": false,
      "not": { "required": ["device_id", "device_name"] },
      "properties": {
        "item_id": { "$ref": "#/$defs/OpaqueId" },
        "target": { "enum": ["message", "chat", "thread", "url"] },
        "url": { "type": "string", "format": "uri" },
        "device_id": { "$ref": "#/$defs/OpaqueId" },
        "device_name": { "type": "string", "minLength": 1 }
      },
      "oneOf": [
        {
          "properties": { "target": { "enum": ["message", "chat", "thread"] }, "url": false },
          "required": ["item_id"]
        },
        {
          "properties": { "target": { "const": "url" }, "item_id": false },
          "required": ["url"]
        }
      ]
    },
    "AgentShowResult": {
      "type": "object",
      "required": ["show_id", "device_id", "device_name", "state"],
      "properties": {
        "show_id": { "$ref": "#/$defs/OpaqueId" },
        "device_id": { "$ref": "#/$defs/OpaqueId" },
        "device_name": { "type": "string" },
        "state": { "enum": ["sent", "held"] }
      }
    },
    "AgentSendResult": {"$ref": "#/$defs/AgentWriteResult", "type": "object", "required": ["rev", "message"], "properties": {"rev": {}, "message": {}, "supersedes_warnings": {}}, "additionalProperties": false},
    "AgentMessageResult": {"$ref": "#/$defs/AgentWriteResult", "type": "object", "required": ["rev", "message"], "properties": {"rev": {}, "message": {}}, "additionalProperties": false},
    "AgentReviseResult": {
      "$ref": "#/$defs/AgentWriteResult",
      "required": ["rev", "message"],
      "properties": { "rev": {}, "message": {}, "entry": {} },
      "additionalProperties": false
    },
    "AgentRetractResult": {"$ref": "#/$defs/AgentWriteResult", "type": "object", "required": ["rev", "message"], "properties": {"rev": {}, "message": {}, "entry": {}}, "additionalProperties": false},
    "AgentReplyResult": {"$ref": "#/$defs/AgentWriteResult", "type": "object", "required": ["rev", "entry"], "properties": {"rev": {}, "entry": {}}, "additionalProperties": false},
    "AgentResultWriteResult": {"$ref": "#/$defs/AgentWriteResult", "type": "object", "required": ["rev", "message", "entry"], "properties": {"rev": {}, "message": {}, "entry": {}}, "additionalProperties": false},
    "AgentAnswerReceiptResult": {"$ref": "#/$defs/AgentReceiptResult", "type": "object", "required": ["rev", "message"], "properties": {"rev": {}, "status": {}, "stage_outcome": {}, "message": {}}, "additionalProperties": false},
    "AgentEntryReceiptResult": {"$ref": "#/$defs/AgentReceiptResult", "type": "object", "required": ["rev", "entry"], "properties": {"rev": {}, "status": {}, "stage_outcome": {}, "entry": {}}, "additionalProperties": false},
    "AgentWriteResult": {
      "type": "object",
      "required": ["rev"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "message": { "$ref": "#/$defs/SentMessage" },
        "entry": { "$ref": "#/$defs/AgentEntry" },
        "supersedes_warnings": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["item_id", "reason"],
            "properties": {
              "item_id": { "$ref": "#/$defs/OpaqueId" },
              "reason": { "enum": ["invalid", "unknown", "closed"] }
            }
          }
        }
      }
    }
  }
}
```

- **Send and revise.** The server issues `item_id`. A sender needing a local
  reference maps it to that ID. The message has today's required `title`
  and integer `created_at`. Its `body`, `answer_ui`, `callback`, `open`,
  `progress` and other content follow today's message validation. The
  request's top-level `sender` supplies the friendly sender label on send.
  Neither `sender_id` nor `message_id` is a content input. Existing
  immutability and inheritance rules for message content, answer UI and
  progress apply on revise. Files are supplied by `file_ids`. An
  `attention-client.ui/1` `answer_ui` that cannot be shown (over a published
  limit, malformed, naming a file the message does not carry, or a request
  screen with no input) is refused on send and revise, including shared
  sends and revisions: `400 invalid_field` with `field: "answer_ui"`,
  `reason: "answer_ui_invalid"` and `message` naming the exact problem and
  where it is in the screen. Nothing is stored; fix the screen and send
  again. In a UI/1 screen, `illustrations` is optional and defaults to `[]`:
  a screen without it is stored and delivered with `"illustrations": []`.
  An `answer_ui` with a schema this Server does not know is stored and
  delivered unchanged. A grouped request
  (`attention-client.choice-groups/1`) is refused on send and revise, with
  nothing stored, when a device or browser of a recipient used in the last 30
  days cannot show grouped choices: `400 unsupported`, `field: "answer_ui"`,
  `reason: "grouped_choices_unsupported"`, and a `message` telling the agent to
  send each question as its own request message
  ([grouped-choices.md](grouped-choices.md) §4). The sender label never causes a refusal. Revise requires `If-Match` with the current
  integer `revision`; a missing or mismatched precondition answers
  `412 precondition_failed`. A retracted message refuses revision with
  `409 already_retracted`. Progress updates are revisions of a Progress message using
  its `progress` member. See [Progress kind compatibility](progress-message-kind.md)
  for native kind negotiation and legacy wire representations. A session-backed
  Progress message has the existing
  recipient Chat route. An explicitly declared process sender has no writable
  Chat. A changed Progress payload can make a dismissed recipient item
  reappear with the same ID. Dismissal has no Agent write or feed event.
- **Progress due time.** With `features.progress_reminders: true` (temporary
  `progress_seen` flag), send and revise accept an optional top-level
  `next_update_due_at_ms`. It applies to Progress messages; other kinds
  ignore it. Each send or revision sets it afresh: omitted, it is one day
  after acceptance. It is not part of `message`, so it is not a progress
  change, does not clear a dismissal and is not in the revision history.
  `SentMessage` and `Item` then carry `next_update_due_at_ms` and
  `progress_updated_at_ms`. When the due time passes with the bar below 100%
  and the item open, the sender gets `progress_update_due` advisories (§9.3).
  Without the feature the member is refused as unknown. See
  [progress-seen.md](progress-seen.md).
  On send, `supersedes` closes earlier messages of
  the same agent and sender under today's transition rules. Duplicates
  are considered once in input order. Invalid, missing or inaccessible,
  and already-terminal targets produce `invalid`, `unknown` and `closed`
  warnings respectively (`Engine.supersede_listed_targets`). The response carries
  `supersedes_warnings` for any targets that cannot be superseded.
- **Correlated revise.** Optional `in_reply_to` names a person chat turn
  on this item at its current revision. A different item or kind is
  `404 not_found`, and an earlier revision is `409 stale_request`.
  The successful write marks the turn acted and returns it as `entry`.
  A turn already acted on returns `409 already_closed` and applies no
  revision (`Conversation.act`).
- **Revise attachments.** Omit `file_ids` to keep the current revision's
  attachments, including migrated inline files, under the same
  `If-Match`. An empty array clears the attachments. A nonempty array is
  the complete replacement set. Its members may be upload handles or
  `FileRef.file_id` download IDs of files currently on this item's
  revision. The latter carry existing files without re-upload. Other IDs
  return `400 invalid_field` with `field: "file_ids"`. For all three
  forms, the server validates retained IDs and applies the new revision
  and its complete attachment set atomically with the `If-Match` check.
  Other write routes accept upload handles only.
- **Lifecycle and retract.** Lifecycle requires the item's originating key.
  Any enrolled device may retract an eligible
  message in its authenticated account. Both routes stamp the time on the
  server. Lifecycle
  follows the existing transition rules. A repeat retraction under a new
  key answers `409 already_retracted`. A closed message that refuses the
  transition answers `409 already_closed`. A malformed lifecycle action
  answers `400 invalid_field` with `field: "action"`. When retract names a
  person entry in `in_reply_to`, only the originating key may perform the
  correlated retraction and mark that entry acted. An unauthorized
  correlation refuses the entire write. Handoff still uses the receipt
  endpoint. Retraction records the authenticated actor while the terminal
  and lifecycle updates continue to reach the item's origin and the person.
  For a foreign retract, `AgentRetractResult.rev` is the origin's agent-log
  position. `retracted_by` identifies an actor within the account only. It
  cannot be looked up through another route or used to identify that actor
  in another account.
- **Replies.** Either side may reply any number of times in every item
  state, including after answer or retraction. If supplied, `in_reply_to`
  identifies a person-authored chat turn of this item. The server derives
  the current request revision. A missing target or one of the wrong item
  or kind returns `404 not_found`. A turn from an earlier revision of the same
  item is accepted. The first correlated reply marks that turn acted,
  and further correlated replies are legal (`Engine.commit_conversation_reply`).
  A turn needs nonempty text or at least one file. Leave text absent for a
  file-only reply (`Engine.conversation_text`). A send without a session has
  no conversation (§5), and replies to it answer `400 unsupported`. Feed
  activity is informational.
- **Result.** Applies to the current answer of a message with a session.
  A sessionless message answers `400 unsupported` before the answer-state
  check. Before an answer a session-bound item returns
  `409 not_answered`. A result follows a person's answer, including No
  comment; after a non-person answer (default or historical agent answer) it answers
  `400 unsupported` (addendum 8). `received` can advance to `applied` or
  `refused`.
  The first successful result marks the person's answer acted
  (`Engine.commit_conversation_result`). A conflicting result or a
  transition after a final result returns
  `409 already_closed`. A malformed status answers `400 invalid_field`
  with `field: "status"`. The server derives `result_ref` from the
  operation, as today. `already_answered` is reserved for the person's
  `/answer`.
- **Receipt.** A message receipt targets that item's answer. An entry
  receipt targets a person-authored chat turn of that item. A sessionless
  message answers `400 unsupported` before the answer-state check.
  An item with a session but without an answer gets `409 not_answered`
  on its message receipt; after a non-person answer (default or historical agent answer) the message
  receipt answers `400 unsupported`, as a receipt follows a person's answer
  (addendum 8). Recording a handoff ensures Delivered first
  (`Engine.origin_ack2`). `not_handed`
  requires a non-blank reason and may advance to `handed`. A handoff
  already recorded as `handed` stays handed. The optional `agent` is
  non-blank. `rerouted` is valid only for `handed`. The response reports
  whether the request recorded a new handoff, found that outcome already
  recorded, or was superseded by the existing handoff. It also carries the
  effective `stage_outcome` and affected message or entry.
- **File use.** The file must belong to the referenced delivered turn.
  Send at least one of `transfer` (`transferred` or `not_transferred`) or
  `use` (`used` or `unusable`). Supply a nonempty reason for an unsuccessful
  report. If both reports are unsuccessful, the reason applies to both.
  Transfer and use have independent histories. A later use may follow a
  failed transfer. A value or reason that disagrees with the prior report
  in the same dimension answers `409 already_closed`, and the request
  applies neither report. If every supplied report repeats its existing value and
  reason, the response carries `duplicate: true`. The updated entry
  carries the recorded transfer and use, with each report's reason when
  present.
- **Advisory acknowledgment.** Supply the advisory's ID from the item.
  The response reports whether it was already marked delivered.
- **End session (legacy compatibility).** A known session of this enrolled
  key returns `403 forbidden` with `reason: "session_end_disabled"`. This
  includes retries that received a success from an earlier Server. The call
  leaves availability, answers, Chat, and pending delivery intact. An
  unknown session of this key returns `404 not_found`. A malformed session
  ID returns `400 invalid_field`.
- **Show.** An enrolled device can show an item from its account, the
  item's chat or the thread that contains it (`target` `message`, `chat` or
  `thread`, with `item_id`), or open an
  absolute URL on one viewer device or browser session in that account. A
  thread show to a client that last declared a version earlier than
  `2026-12-23` reaches it as `target: "message"`. A URL
  request uses `target: "url"` and `url`. Any scheme is accepted. If the selected
  client last declared a version earlier than `2026-12-13`, the Server refuses
  the URL show with `400 unsupported`, `field: "target"` and
  `reason: "url_show_unsupported"`.
  Supply at most one of
  `device_id` and `device_name`. A browser requires the exact opaque
  `device_id` from Focus. Name matching and default selection use enrolled
  native devices. Name matching is case-insensitive and maps curly apostrophes
  to straight apostrophes (`Relay.normalized_device_name`). With neither
  selector, the server chooses the most
  recently active listed device when the request is made. An unknown item
  or missing target device answers `404 not_found`. The response returns
  the resolved device name and delivery state. The state is `sent` when
  the resolved target device is listed, its feed writer hands
  the ephemeral `show` frame to the device's open SSE stream, and
  `Plug.Conn.chunk` returns success. This does not confirm navigation. The handler waits for the writer's
  result up to the shared request timeout. Otherwise the state is `held`,
  including when the write fails or is skipped, the show has already been
  consumed, or the wait times out. A single transport send failure can
  still yield `sent` if the connection stays open and Bandit returns chunk
  success. For either state, the device's next focus-write response carries
  the show only while it is still pending (§5.1). Both delivery paths use
  the same `show_id`, which the client applies once.
- **Files.** An agent uses the §4 device download response for
  `GET /v2/files/{file_id}`, including its stored type and quoted sha256
  ETag. `FileCreated.file_id` is the upload handle, accepted by a write's
  `file_ids` and by DELETE. The `FileRef.file_id` attached to a message or
  entry is the download ID. Downloading by upload handle returns
  `404 not_found`. An agent can download files it is authorized to read
  through its messages and their conversations. It may discard only its own
  upload while it is unattached. An unknown or inaccessible file answers
  `404 not_found`. An attached upload answers
  `409 already_closed`.
- Durable changes use the same transaction as the corresponding per-agent
  change rows. Focus and held shows use relay memory as in §5.1.

- **Show lifetime and replay.** An unchanged focus refresh preserves the
  device's activity position. A lapse or sign-out ends its eligibility for
  new requests. An accepted show remains held for that device through a
  lapse or a change to the sender's grants. The server keeps at most the
  latest show per device and recomputes `held_ms` from acceptance at each
  delivery. A successful retry returns the original result without replacing
  the pending show or resetting its age. The receipt shares the enrolled
  agent's idempotency scope with other agent writes, so a different request
  under its key answers `409 idempotency_conflict`. Revocation or removal
  of the destination discards its pending show. A restart clears held shows
  and show receipts.

### 9.3 Agent change feed

`GET /v2/agent/changes?after=<rev>&session=<session>&limit=<n>`

The JSON and SSE transports follow §6, including batch limits,
`Last-Event-ID` precedence, heartbeat at least every 25 seconds, and the
closed `Closing.reason` list. The feed applies §6.1 compaction. On ordinary
reconnect, send `Last-Event-ID`. A filtered feed can skip agent-wide revisions.

The §7 projection error and client retry rules also apply to every agent
request. A projection fault returns `500 internal_error` for an agent
batch or an id-less `closing` with reason `internal_error` for SSE.
Agent listen --follow and the Tightbeam Harklight background follower retry feed-level HTTP 500 internal_error automatically with capped backoff, reporting the failure and resuming from the last applied checkpoint. A failed attempt does not advance that checkpoint. Single-shot read and listen --next return the error to the caller. This exception does not change typed authentication, authorization, revocation, account-paused, or cursor-expiry handling.

```json
{
  "$defs": {
    "AgentChange": {
      "type": "object",
      "required": ["rev", "kind", "data"],
      "properties": {
        "rev": { "$ref": "#/$defs/Rev" },
        "kind": { "enum": ["message", "entry", "advisory"] },
        "data": {}
      },
      "allOf": [
        { "if": { "properties": { "kind": { "const": "message" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/SentMessage" } } } },
        { "if": { "properties": { "kind": { "const": "entry" } } },
          "then": { "properties": { "data": { "$ref": "#/$defs/AgentEntry" } } } },
        { "if": { "properties": { "kind": { "const": "advisory" } } },
          "then": { "properties": { "data": {
            "type": "object", "required": ["item_id", "advisory"],
            "properties": {
              "item_id": { "$ref": "#/$defs/OpaqueId" },
              "advisory": { "$ref": "#/$defs/AgentAdvisory" }
            }
          } } } }
      ]
    },
    "AgentAdvisory": {
      "type": "object",
      "required": ["advisory_id", "advisory_type", "request_revision"],
      "properties": {
        "advisory_id": { "$ref": "#/$defs/OpaqueId" },
        "author": { "const": "server" },
        "advisory_type": { "enum": ["unseen_interval_elapsed", "soft_bounce", "possible_contradictions", "progress_update_due"] },
        "delivered": { "type": "boolean" },
        "moot": { "type": "boolean" },
        "request_revision": { "type": "integer", "minimum": 1 },
        "text": { "type": "string" },
        "accepted_at_ms": { "$ref": "#/$defs/TimeMs" },
        "due_at_ms": { "$ref": "#/$defs/TimeMs" },
        "evaluated_at_ms": { "$ref": "#/$defs/TimeMs" },
        "level_name": { "type": "string" },
        "bounce_after_days": { "type": "number", "exclusiveMinimum": 0 },
        "reminder": { "enum": [1, 2], "description": "progress_update_due: the reminder's place in the current update cycle" },
        "updated_at_ms": { "$ref": "#/$defs/TimeMs", "description": "progress_update_due: when the revision whose due time passed was accepted" },
        "percent": { "type": "number", "description": "progress_update_due: message.progress.percent of that revision, when it has one" },
        "decided_at_rev": { "$ref": "#/$defs/Position" },
        "status": { "enum": ["checked", "incomplete"] },
        "reason": { "enum": ["timeout", "unavailable"] },
        "unchecked": { "type": "integer", "minimum": 1 },
        "warning": { "type": "string" },
        "messages": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["sender_id", "message_id", "title"],
            "properties": {
              "sender_id": { "type": "string" },
              "message_id": { "type": "string" },
              "title": { "type": "string" },
              "sender_name": { "type": "string" }
            }
          }
        }
      },
      "if": { "properties": { "advisory_type": { "enum": ["unseen_interval_elapsed", "soft_bounce"] } } },
      "then": { "required": ["text", "accepted_at_ms", "due_at_ms", "evaluated_at_ms", "level_name", "bounce_after_days", "decided_at_rev"] },
      "else": {
        "if": { "properties": { "advisory_type": { "const": "progress_update_due" } } },
        "then": { "required": ["text", "reminder", "due_at_ms", "updated_at_ms", "evaluated_at_ms", "decided_at_rev"] },
        "else": { "required": ["status"] }
      }
    },
    "AgentChangeBatch": {
      "type": "object",
      "required": ["rev", "changes", "more"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "changes": { "type": "array", "items": { "$ref": "#/$defs/AgentChange" } },
        "more": { "type": "boolean" }
      }
    },
    "AgentFocusEvent": {
      "type": "object",
      "required": ["focus"],
      "properties": { "focus": { "$ref": "#/$defs/AgentFocus" } }
    }
  }
}
```

| Feed kind | Payload |
|---|---|
| `message` | Full SentMessage |
| `entry` | Full AgentEntry |
| `advisory` / `unseen_interval_elapsed` or `soft_bounce` | Item and advisory ID, substantive request revision, accepted/due/evaluated times, priority level and interval, text, delivered state, optional moot status and `decided_at_rev` |
| `advisory` / `progress_update_due` | Item and advisory ID, the request revision whose due time passed, `reminder` (1 or 2), due, update-accepted and evaluated times, `percent` when the bar has one, text, delivered and moot state (`moot` once a newer revision is accepted or the item is terminal). Behind the temporary `progress_seen` flag; see [progress-seen.md](progress-seen.md) |
| `advisory` / `possible_contradictions` | Item and advisory ID, request revision, check status, reason and unchecked count when incomplete, and warning and matched sender/message identifiers and titles when present (`Contradictions.result`) |
| SSE `focus`, `heartbeat`, `closing` | Ephemeral, without an SSE ID |

An eligible open message or FYI produces at most one bounce advisory per
substantive revision. At acceptance, the server schedules the bounce using
the sender's urgency, with Normal for missing or invalid urgency. The
default intervals are Urgent 12 hours, High 1 day, Normal 3 days, and Low
7 days. The corresponding score thresholds (0.8, 0.6, 0.3, and 0) select a
level from the account's table when configured. A level with a null interval
disables the bounce. When Jev supplies a score before the decision, the
server can change the level and recomputes the deadline from the
substantive revision's acceptance time.

On first startup with this policy, eligible open revisions with no
stored selection are scheduled from their original acceptance time.
Overdue bounces are evaluated on startup. The server logs the number
of selections it backfilled and the number of overdue full bounces.
An optional server cutoff excludes messages accepted strictly before it,
including from startup backfill. The cutoff uses the original message
acceptance time even after revision.

An item that has never been opened can full-bounce with the
`unseen_interval_elapsed` advisory. If the recipient already opened the
item when the server evaluates the bounce, it can only soft-bounce,
including when backfill or a Jev score sets a deadline in the past.
The full bounce removes the item from person reads. The
sending agent can still read the item and advisory with `terminal: null`.
Reply, revise and progress writes to that item return `409 already_closed`.
The agent can retract it or send a new message. A soft bounce leaves the
person's item in place. Progress and qualifying person-authored Chat
suppress the advisory. Upgrade reconsiders opened
revisions accepted strictly after 2026-11-17 14:16:54 UTC that qualified under
their original policy. It preserves the prior decision for a revision that
already had an advisory.

The original enrolled key can page messages and acknowledge their advisories
even if the session is ended or absent. Paging neither reopens a session nor
marks delivery. Consumers explicitly acknowledge the advisory ID after durable
handoff. The same ID remains visible with `moot: true` in message snapshots and
as a versioned feed update after a real outcome, substantive replacement or
qualifying person Chat. A stale acknowledgment of a moot advisory preserves
the current delivered state. Revocation grants no access to another key.

- A filtered feed omits changes for messages outside the named session.
  Every feed still uses the agent-wide `rev`. A batch position can be later
  than the last returned change, including in an empty filtered batch.
  Feed connections are independent, and any number may cover a session.
- Answers and terminal close-outs appear as `message` changes, including
  on sends without a session. The per-agent `rev` orders these changes
  against chat entries in commit order.
- Delivered (`ack1`) means the server has durably committed a
  person-authored Chat entry or answer to a delivery response for this agent.
  The server records it once, before writing a baseline page, JSON batch
  or SSE frame.
  The agent reports the handoff outcome separately with a `handed` or
  `not_handed` receipt. Delivery and receipt changes update the same entry
  or message.
- If the Delivered commit fails, the cursor stays at its position before
  the batch or frame. A JSON batch returns `503 storage_unavailable` with
  `Retry-After`. An SSE stream sends `closing` with reason
  `storage_unavailable` and no `id:` line, then ends before writing the
  affected frame. If the transport drops after a successful commit,
  resuming from the agent's cursor returns the entry or answer again and
  preserves the existing Delivered record.
- Encoding runs after a successful Delivered commit. An encoding fault
  leaves the record committed and the cursor unchanged. Resuming from
  that cursor returns the entry or answer again.
- A person sees the agent or session as listening while there is a covering
  open feed, or a covering batch was fetched in the last 60 seconds. Chat
  is stored and delivered on the next read regardless of feed activity.
- SSE sends `event: focus` with an `AgentFocusEvent` for the enrolled
  device's account only when the feed asks for it with `focus=1`. The first
  focus event carries the current value, then one follows each change. It has
  no `id:` line and is excluded from batches and replay. Without `focus`, the
  feed sends no focus events; any other `focus` value is `invalid_field`
  (`field: "focus"`). Agents can always read focus with `GET /v2/agent/focus`.
- Change-log verification replays the retained agent log from empty and
  compares the resulting sent-message map with a fresh paged read.

#### Delivery baseline

`GET /v2/agent/delivery-baseline?session=<session>&page=<token>&limit=<n>`

Use this route when there is no applied checkpoint or the feed reports
`cursor_expired`. With no `page`, it returns `{rev, next_page, answers}`.
The additive `answers: "all"` marks support for answers from every author.
Older Servers omit the member. Preparing fixes
the ordinary feed position `rev` and the pending enumeration's upper bound
in one serialized step. It serves no work. Persist the returned token
before requesting a delivery page. The token is opaque and scoped to this
attempt, authenticated origin and session filter.

- With `page`, return `{rev, changes, next_page?}` using the same `rev`.
  `changes` contains pending person Chat as AgentEntry changes and pending
  answers as SentMessage changes, whether answered by a person, the default,
  or a historical agent answer. A sender's own close-out is excluded. A Chat turn is identified by its
  `entry_id`. An answer is identified by origin, `item_id` and answer kind.
  An item accepts only one terminal answer. Pending enumeration excludes
  turns arriving above the fixed bound. A covered turn may render current
  state at a resource revision above or below `rev`. Its resource revision
  does not move the checkpoint. Pages follow the pending turns' original
  order within the origin. Use §6 batch limits.
  Continue until `next_page` is absent, including after an empty page.
  Tokens have bounded length and encode only the attempt, scope and fixed
  bounds, plus the scan position. The Server holds no growing per-attempt
  manifest. Retained work no longer visible or no longer present is
  omitted and the page moves forward. When none remains, the page ends
  without `next_page`.
- Include all covered deliverable turns, including
  Chat on answered or other terminal items where Chat is available.
  Existing grants, visibility, withdrawal and file rules apply. Ordinary
  message and entry reads still rebuild historical state and advisories
  without recording Delivered or submitting history as pending work.
- Record Delivered once before writing a page. Retry the same page token
  on failure or partial commit, including across restarts. Retry makes
  the same attempt's still-eligible work available by stable ID, even
  after its first-serve commit. The original page-one token remains usable
  after serving later pages or restarting, while the covered work remains
  retained and the consumer has not acknowledged applying it. If receipt, handoff or action for that
  turn has since been recorded, the page may show the current facts for
  reconciliation and must treat it as an update instead of pending work.
  Person Chat and answers first selected for SSE remain pending until the
  server records a receipt, handoff, or action for that turn. A stream
  write can fail after Delivered is committed, so a fresh attempt can
  recover the same stable turn ID even when the stream's cursor expired.
  Default (and historical agent) answers record service on a baseline page or
  JSON batch without creating person-visible Delivered evidence or adding
  a `delivery` member to their AgentTerminal. Selection for SSE leaves
  these answers pending. A fresh attempt excludes earlier baseline or
  JSON batch service and respects historical delivery records that do not
  distinguish the two feed transports. Losing the saved token by deleting the
  journal or moving without it loses retry access to work already served
  by that attempt. Work never served remains pending.
- Durably apply and deduplicate pending work by stable turn ID before
  advancing a page or the baseline checkpoint, including a crash between
  application and checkpoint. Catch up from `rev` to cover concurrent
  arrivals. Baseline and feed changes use the same resource projection.
  Suppress a replay only when the applied data at that stable identity
  matches after ignoring revision and ACK1's Delivered bookkeeping.
  Keep handoff outcomes, content, attachments and lifecycle changes.
  An older replay never replaces a newer applied projection.
  For Agent-owned checkpoints, save the applied projection and checkpoint
  together. A caller-owned cursor acknowledges only when the same consumer
  returns its covering applied cursor. Output and process exit do not
  acknowledge it. If `rev` expired, finish applying the current attempt,
  then recover still-pending work in the same scope before advancing.
- Agent 0.2.1 `read` and `listen` use pending-only baseline output by default
  on a supporting Server, with the existing boundary markers. Use explicit
  message and entry reads to reconstruct history. Agent 0.2.1 is required
  with the implementing Server for FIRST-2, FIRST-3 and MIG-5. Agent 0.2.0 keeps its previous behavior, including
  the missing Chat and absent Delivered marks in MIG-9/MIG-10. It skips
  terminal-item entry reads on baseline and cannot consume the new
  attempt. Agent 0.2.1 falls back to the earlier snapshot and feed
  behavior only on a typed, authenticated `404 not_found` from the
  tokenless preparation request. Propagate other errors and preserve an
  already-negotiated attempt.
- Ordinary feed resumes recover a failed write within change-log retention.
  Recovery after the ordinary feed cursor expires is tracked separately.

##### Caller-owned pending baseline

A caller that owns the applied checkpoint prepares a scoped attempt with
`read --session S --pending --prepare` on Agent 0.2.4 or later. This prints
`{"kind":"baseline_prepared","session":S,"rev":R,"token":T}` from the
tokenless request, without service, a Delivered mark or an Agent journal
write. A supporting Agent includes the Server's string `answers` member
when present. Store the opaque token and its pinned revision before resuming.

`read --session S --pending --resume T` serves that attempt's pages
between `baseline` and `baseline_complete`. Retained pending person Chat
and answers by a person, the default, or historical agent answers are included,
including retained turns on closed items. Rows have the same `kind`, `rev` and `data` projection as
the feed. An answer is a message row with an answered terminal state.
`pending:false` conveys receipt, action or an updated representation.
Keep and apply any still-unapplied row regardless of that marker.

Repeat the original token after interruption and apply by stable turn ID.
The Agent reports a rejected token as `token_invalid` (exit 2), retaining
the Server error reason. Server 0.2.8 rejects an invalid or out-of-scope
page as `invalid_field` on `page`. A Server without the pending route is
reported as unsupported (exit 5). The caller-owned command tries only the
pending route. Commit R with the applied effects before forgetting T.
Then follow with `--after R --on-expired exit` to receive a
`cursor_expired` result on either transport and choose recovery explicitly.

Use one owner per conversation. A reader that marks a turn Delivered
before the pin excludes it from the attempt, and a later feed change
above R is not guaranteed. Restoring the caller's database to before
T was stored loses replay access for entries served under T. An
unserved turn remains pending.

#### Owner-declared readers

Several systems can share one connection, and one system can send through
several connections. A conversation belongs to its **owner**: the sender name
(`sender`) of the message that started it. The owner never changes. A reader
declares the owners it answers for and hears the whole account.

`POST /v2/agent/changes?after=<rev>&session=<session>&limit=<n>&focus=1`

`POST /v2/agent/delivery-baseline?session=<session>&limit=<n>`

Both take the same query parameters, headers (`Harklight-Ack2`,
`Harklight-Features`, `Harklight-Continuation`, `Last-Event-ID`,
`Accept: text/event-stream`) and response shapes as the `GET` routes above,
and a JSON body:

```json
{ "owner": ["Tightbeam", "Claude Code", "app:example/*"], "filter_owner": [], "page": "<token>" }
```

`page` is the baseline's `next_page` token, sent in the body (never the URL)
on every page after the first. It holds one bound for each current
connection of the account; in the body, its size is never refused.

- `owner` lists the owners this reader answers for. `filter_owner` limits what
  it hears; absent or empty, it hears every owner. Both are optional arrays of
  non-empty strings. An entry ending in `*` matches owners that start with the
  rest; any other entry matches exactly. Names may contain commas or any other
  character, so each name is its own array element. Lists of any length are
  accepted; the body carries what a header or URL would not.
- The reader hears changes from every connection of the account, in one
  account-wide order. `rev`, the SSE `id`, the baseline `rev` and each row's
  `data.rev` are account positions, not the connection positions of the `GET`
  routes. Every baseline row carries the baseline's `rev`, in `rev` and in
  `data.rev`. Item and receipt responses, and the person's own reads, carry the
  conversation's connection revision instead; do not order or deduplicate
  account rows against them. Keep a separate checkpoint for each declaration
  and never mix the two.
- Each change carries `owner`, the conversation's owner, and `owned`: true
  when it matches an `owner` entry. JSON batches and baseline pages carry them
  beside `kind`, `rev` and `data`; an SSE event carries them in its `data`.
- Only an owned change is acknowledged: Delivered, the receiving-capability
  snapshot, first-serve provenance and the baseline attempt are recorded for
  it, under the conversation's own connection, exactly as that connection's
  own reader would record them. The same owner gets the same result from any
  connection. Every other change is an observation: nothing is recorded, and
  the turn stays pending for its owner. A page's acknowledgements across
  connections are recorded together. A conversation whose connection has been
  removed is never owned, and the baseline does not serve its turns.
- The baseline prepares an account position and a bound for every current
  connection of the account. Its pages hold every pending turn the reader hears, owned or
  not, each connection's turns in their original order. A baseline row carries
  `rev` equal to the baseline's `rev`. The token is bound to the session, the
  receiving capability and both lists; send the same body with every page.
- A turn that was only observed, or filtered out, stays pending. A later
  baseline whose declaration owns it serves and acknowledges it. The live feed
  does not serve it again.
- Overlapping declarations each acknowledge what they match.
- Handoff receipts (`.../entries/{entry_id}/receipt`, `.../receipt`) and
  `listener-received` are accepted from any connection of the account, for a
  conversation whose connection is still current, and are recorded for that
  connection.
- The listening indicator follows the owner. A declared reader shows
  listening on the conversations it owns, whichever connection it reads
  through, and sets nothing on conversations it does not own; a reader that
  owns nothing sets no listening state.
- A reader without a declaration keeps using the `GET` routes and behaves as
  before: it hears and acknowledges its own connection's conversations.
- Shared and group conversations join the account feed by the same rule when
  the reader sends the shared capability (`Harklight-Features`): the owner is
  the sender that started the shared message; every declared reader hears
  them; only an owner acknowledges them. A shared baseline returns
  `shared_events` and a `continuation` for the declared feed, as on the `GET`
  routes.
- A Server without these routes answers `404 not_found`. Agent CLI `read` and
  `listen` declare with repeatable `--owner` and `--filter-owner`.
- Upgrading a Server keeps every stored Delivered mark, receipt and pending
  turn. Owners are the senders already recorded with each message. The
  account feed starts at the upgrade; a declared reader with no checkpoint
  starts from the baseline, which covers earlier pending work. If an older
  Server runs on the store in between (a rollback), the next upgraded start
  expires every declared checkpoint, so readers take a new baseline instead
  of missing what the older Server wrote.

#### Receiving capability

Connection-scoped GET requests for `/v2/agent/changes` and
`/v2/agent/delivery-baseline` can send `Harklight-Ack2: observe` to receive
updates without committing delivery marks or snapshotting an ACK2 expectation.
Use a separate checkpoint for this reader. The service uses observation so a
reply with no registered destination stays pending for its owner. Send the
same capability on every baseline page. Older Servers refuse the value
before serving any change. Observation alone does not advertise listening.
A Server advertising `features.reply_session_listening: true` on `/v2/me`
accepts `POST /v2/agent/changes` with `Harklight-Ack2: observe` and a JSON
body `{"listening_sessions":["<uuid>","<uuid>"]}`. This is a connection-scoped
observation, listing only sessions with registered reply destinations on this
connection; it is not an owner-declared account feed. An empty list advertises
none. These sessions use the existing listening activity lifecycle: an open SSE
stream, or a JSON batch within the existing recent-reader window. Reconnect the
stream when destinations change. The declaration does not mark replies Delivered
or change ACK2 expectations. If the capability is absent, use the existing GET
observation feed without a declaration, retaining prior availability behavior.
After a positive handoff for a shared Chat or answer, send
`Harklight-Ack2: observe` with that turn's `outcome: handed` receipt. This
records delivery and handoff for that turn in one commit.

An Agent may send `Harklight-Ack2: true` or `Harklight-Ack2: false` on the
delivery baseline and JSON or SSE change feed. It applies to this
authenticated origin and the receiving sessions covered by the request.
Use the same declaration on retries. A supporting Server echoes the
accepted value on success, including SSE headers. A missing header or
echo leaves capability unknown. Agent 0.2.1 `read/listen --ack2` declares
true for a consumer that issues handoff receipts. False is an explicit
declaration by a known incapable consumer. Standalone receipt commands
declare nothing. Agent 0.2.0 sends no declaration.

Snapshot the explicit value as `delivery.ack2_expected` at first serve of
each person Chat turn, including retained turns first served here.
Preserve authoritative per-turn legacy expectations and existing snapshots
across retries. Record new-service provenance on every first-serve path
even for unknown capability. A missing declaration leaves the member
absent. A legacy false stored by default supplies no declaration.

For a turn served with an explicit false snapshot, an authenticated
consumer can confirm receipt after applying that exact turn with
`PUT /v2/agent/messages/{item_id}/entries/{entry_id}/listener-received`
and an empty JSON object. A successful confirmation returns `204`,
is idempotent, and publishes `delivery.listener_received: true` as a
person Entry update. The authenticated origin and the turn's receiving
session must match the recorded service for that exact Chat turn. A transport write,
elapsed time or a pre-write Delivered record supplies no confirmation.

An answered message carries `terminal.answer_author` on supporting Servers.
It is `person` for an answer entered in the app or browser, `agent` for an
agent-entered answer, or `unknown` for earlier stored answers and answers
without an identifiable author, such as automatic defaults. This field
describes who entered the answer and does not confer approval or permission.
It appears beside the raw answer and outcome on message reads and message
changes, including the Agent feed. Account-view reads expose the same field.

An answered message also carries `terminal.answer_input` on supporting Servers.
It is decided from what the answering client submitted, not from which client
it was:

- `selection`: a tapped choice (a note on it does not change this), a grouped
  request where every group picked a choice, or a UI/1 result whose
  `selections` name only selection controls (a chosen action or a point, with no text).
- `written`: free text, including text that equals a choice's value; a grouped
  request where every group was answered with Other text; or a UI/1 result
  whose `selections` are only text: a text input, or a text-kind action the person typed into (an entry carrying `text` is written).
- Absent when a grouped or UI/1 answer mixes picks and text, when a UI/1
  result carries no `selections` to tell by, on answers recorded before it
  existed, and on answers with no recorded input (automatic defaults, no
  comment). It is never filled in afterwards.

It is recorded when the answer commits. A written answer whose text equals a
choice's value still stores that choice's outcome; `answer_input` is what tells
the two apart. The member is optional, so it appears in every API version.

A message read can carry a present-null raw answer. The matching outcome
below identifies a structured result.

```json
{
  "rev": 8,
  "message": {
    "item_id": "i1",
    "rev": 8,
    "sender": "app:example",
    "revision": 1,
    "message": { "title": "Choose a value", "created_at": 1720000000000 },
    "files": [],
    "acknowledged": false,
    "terminal": {
      "state": "answered",
      "at_ms": 1720000001000,
      "answer_author": "person",
      "answer": null,
      "outcome": { "kind": "result", "value": null }
    }
  }
}
```

For example, an agent reporting a result before the person answers gets
`409` with this body and a matching `Request-Id` response header.

```json
{"error":"not_answered","retryable":false,"request_id":"Lk4nY3_qtbE4R1c9"}
```

## 10. Rulings applied

The delivery owner's rulings on this draft are applied above:

1. **Answer** carries at most one of `choice` (an action `id`, and the server
   stores its `value`), `comment` (the plain-text answer, accepted on every
   answerable item) and `result` (`attention-client.ui/1` only). With none of them, the answer is
   no comment. More than one is `invalid_field`, except `choice` with
   `comment` as that choice's note (`features.choice_notes`). This keeps
   today's answer semantics (rulings 1, 9 and 10).
2. **Lifecycle** is removed from the client API. No person-side clear or
   dismiss frame exists today: the only terminal write a person's device can
   make is `answer`, including its Seen choice and `answer_no_comment`. So
   there is nothing to map instead.
3. **Rank.** `rank.key` is a total-order key, sorted ascending bytewise, and
   the server emits every move:
   - moving one item rewrites only that item's key and emits one `item` event;
   - a full re-rank, such as after a priority-levels change, may rewrite many
     keys;
   - time-driven moves (due dates, bounce) are `item` events at the moment they
     take effect.
4. **Push** is APNs only. `stale_push_binding` answers `412`, and browsers get
   `403` on `/v2/devices/me/*` apart from the Focus report.
5. **`forbidden`** is a 403 and is not retryable.
6. **`closing`** has no `id:` line, never appears in a JSON batch and never
   moves the cursor.
7. **Positions** start at 0, and resource `rev`s at 1 (§1).
8. **Entry `position`** is immutable creation order. Paging, `before` and the
   read position compare by it.
9. **Structured answers:** an optional `result` of any JSON type, accepted only for
   `attention-client.ui/1` items (see ruling 1 above).
10. **Answer members are mutually exclusive** (see ruling 1 above), except a
    choice's note.

Rounds 2 to 4 of the contract rulings, and the chat and answer rules, are
applied as well. Round 4 wins where rounds conflict:

- **Answer outcome:** `Terminal.answer` is today's `answer_outcome`. There are
  no answer entries, and `Terminal.no_comment` is replaced by
  `answer.kind: "no_comment"`.
- **Entries:** a `lifecycle` entry is a retraction only, receipts fold into
  `Entry.delivery`, and `Entry.at_ms` is optional before the cut-over.
- **Earlier revisions** are read through
  `GET /v2/items/{item_id}/revisions/{n}`. Revision entries are markers.
- **Files:** `Item.files` includes earlier files the current screen
  references. Upload names travel in `Content-Disposition`, and content types
  are kept.
- **Answers:** `comment` is accepted on any answerable item.
- **Chat** closes 10 minutes after the item becomes terminal (§5).
- **Feed:**
  - the heartbeat is an id-less `heartbeat` event;
  - paused accounts get `account_paused`;
  - a device revoked while its connection is open gets `401`.
- **Attention list:** `Rank.section`, `Chat.unread_replies`, `Item.created_at_ms` and
  push state `expired`.
- **`GET /v2/me`:** `account`, `features`, and `limits` (upload cap, inline
  budget, the published UI/1 caps and the 30-day retention).
- **Sections:** `Rank.section`, `Rank.group`, `Chat.reply_group` and
  `Chat.reply_rank_key` (rounds 5 and 6).
- **Compacted log:** §6.1.
- **Push payload:** §6.2.
- **Round 7:**
  - reply-row fields are present whenever the item has an agent chat reply;
  - `Item.result` is the latest result, and each result fact is also a
    `result` entry. This supersedes round 4 item 2 for results.
  - Its addendum adds `Entry.priority` on agent replies and
    `Chat.reply_priority`, and nests a result entry's `result`.
- **Rounds 8 to 17:**
  - `Item.created_at_ms` is optional and display-only, and `Item.arrival`
    orders the new-messages area (8);
  - `Item.thread` and adjacent group members (9);
  - answerable means `terminal` is null, FYIs included (10);
  - focus and held shows are transport-only and never log rows (11, §5.1);
  - the batch position, and a row for every client-visible effect (12);
  - idempotency stores successes only, and replies need a conversation (13);
  - `Rank.score` and `due_at_ms` wherever today has them (14);
  - `Terminal.answer` gains `choice`, `Rank.level` follows the view entry's
    priority, and the `Entry.position` wording (15 and its addendum);
  - `result` is any JSON value, with a `result` outcome kind (16);
  - the closing reasons `cursor_expired` and `storage_unavailable` (17).
- `Chat.reply_group` may be null, where today's reply row has no group.

No questions are open.

## Account message reads

Enrolled device certificates, including the ordinary Agent CLI enrollment,
can list and read retained messages in their authenticated account through
the existing search, item, entry, revision and download routes. These reads
record neither Seen nor Delivered and do not advance a subscription cursor.
An exact message ID can be used without the sender. When it matches more
than one item, choose the intended opaque item ID before reading or retracting
a specific item.

Account search can resolve an exact sender and stored message ID to the opaque
`item_id`. Use that ID for item reads and answers. Submit answers with the
current `request_revision` and a UUIDv4 in `Idempotency-Key`.
`WriteResult.item.terminal` carries the settled outcome and `WriteResult.rev`
reports the person's change-log position. A replay is marked by
`Idempotent-Replayed`.

### Search

`GET /v2/search` also accepts the signed-in browser session. It searches
the selected account, using the same account selection as the Inbox.
Browser search uses `q` and `page` and returns person-visible Items,
with the default limit of 20 and the same page size budget described below.

Optional `memento` is an exact, case-sensitive match against any current memento.
It combines with every other filter and is bound into page tokens.

Account-capable search includes the response header `Harklight-Account-Search: 1` for admitted requests.

`q` is an optional case-sensitive literal substring of any string value in
the current message body, including strings nested inside arrays and objects.
Object keys and non-string scalars do not match. A `q` that is an item ID the
person is shown also finds that item, with surrounding whitespace ignored:

- An `i` item ID (`i` or `I` followed by the item's number, such as `i1313`
  or `I1313`) matches that item. An item that matches both by ID and by text
  appears once.
- A `shared_` item ID (a shared or group item, exactly as the person sees it;
  the part after `shared_` is case-sensitive) returns that item first on the
  first page when `q` is the only filter. It follows the same visibility as
  item reads: the request must carry `Harklight-Features: shared_messages`,
  and also `groups` for a group item. Text search does not cover shared items.

The maximum is 1,024 UTF-8 bytes. Omit `q` to skip the text filter. Optional `sender` and `message_id`
are exact matches. `sender` accepts any sender label and
`message_id` must be nonempty. Optional `session` matches a retained session
UUIDv4 exactly. Optional `state` is one of `open`, `answered`, `cleared`,
`expired`, `superseded` or `retracted`. All supplied filters must match.
When both `sender` and `message_id` are supplied, an empty result answers
`404 not_found`.

Results are newest accepted first. The default limit is 20. `limit` must be a positive
integer. Values above 100 are clamped to 100. As in the previous search, the result page has a
4 MiB budget for its items, with at least one matching item returned when
there is one. Each subsequent page resumes before the previous page's last
item and excludes items first accepted after the initial page began. Matches
use the current content. `SearchPage.rev` is the observation position for
that response. A later page can reflect intervening edits. Apply each Item's
`rev` using the shared version rule.

```json
{
  "$defs": {
    "SearchPage": {
      "type": "object",
      "required": ["rev", "items"],
      "properties": {
        "rev": { "$ref": "#/$defs/Position" },
        "items": { "type": "array", "items": { "$ref": "#/$defs/Item" } },
        "next_page": { "type": "string", "maxLength": 4096 }
      }
    }
  }
}
```

Repeat the search filters and send the opaque `next_page` token as `page`.
For a browser, continue with the same account and browser session. For
device and agent search, the token binds the filter values, enrolled key,
agent and person. Device and agent clients can change `limit` between
pages. Grant changes leave the token valid. Search page tokens are ASCII
and have their own 4,096-byte limit.
Invalid filters and invalid tokens answer `400 invalid_field`, naming the
query parameter, such as `page`. An absent `next_page` marks the end.


## Agent feedback and intents

Every authenticated agent API request may carry `Harklight-Intent: <percent-encoded UTF-8 free text>`
and `Harklight-Tool: <MCP tool or CLI command>`. Percent-encode the intent header value (including literal percent signs, newlines
and non-ASCII text); the Server decodes it once. When intent is present (including
an empty string), the Server records it unchanged. Without a tool header the
operation is `METHOD /path`. There is no new dated API version. `/v2/me` advertises
`features.feedback` and `features.intent` as true. Older Servers ignore these headers.

`POST /v2/agent/feedback`, with JSON `{"feedback":"free text"}`, returns
`200 {"acknowledged":true}`. It creates no message, digest, feed entry or
notification. A 404 from an older Server means feedback is unsupported.

Harklight records this text anonymously, with the action and the time. It is kept separate from your messages and is not linked to your account. Only Harklight administrators can read it, and the Harklight team reads it to improve Harklight. If you run your own server, it stays on that server.
Feedback and intents are stored as given in separate anonymous logs, separate
also from request logs. Entries contain only `at_ms` (Unix milliseconds), `tool`
and `text`; no account, user or agent is recorded.

Only administrators can read these logs. Self-hosted owners use
`/admin/agent-logs/feedback` and `/admin/agent-logs/intent` in the owner dashboard.
Hosted Admin uses `GET /admin/agent-logs/feedback` and
`GET /admin/agent-logs/intent` on the existing Hosted internal loopback listener,
returning `{"entries":[...]}` for the Server. Hosted must authorize its Admin
pages before using this internal API, as for other privileged internal calls.
No agent or person API offers log reads.

The isolated PostgreSQL runtime reports these features as false. Feedback/intent
capture, log import and admin reads follow the PostgreSQL rollout when it serves
agents. FORMAT32 exports include the separate log tables.

### Inline image and document placement (default off)

`GET /v2/me` advertises `features.message_files` from the operator's
`message_files` feature flag (false by default). This capability covers placement
using the existing message and Chat file transports. It does not advertise a
new storage backend, task-file endpoint, or Hosted allowance enforcement.

A standalone Markdown image `![description](attachment:N)` or document link
`[description](attachment:N)` between body paragraphs refers to the one-based
position N in that specific revision or Chat entry's ordered file manifest.
Resolve only against that entry, including historical revisions; never against
the latest version, another item or another Chat entry. For a recipient Item's
current body, use `GET /v2/items/{item_id}/revisions/{request_revision}` and its
`files` manifest. `Item.files` also includes earlier revisions' files named by
UI/1 answer forms, so it is not the placement manifest. Keep that combined list
for answer forms and ordinary downloads. A marker beyond the revision's own
manifest is missing even if the same index exists in the combined Item list.
History uses that revision's `files`; Chat uses that entry's `files`. The Agent's
`SentMessage.files` already uses its own revision-specific manifest. The body and file
manifest remain stored unchanged. Supported images may render inline; documents
use an open/download card. HTML uses its existing download path. A missing,
malformed or unsupported placement leaves readable text and the ordinary
attachment list available. Legacy bodies and files remain valid.

Uploads, file commits, authorization, retention, IDs and authenticated downloads
use the existing APIs. Self-hosted upload limits keep their operator setting and
uncapped default; Hosted retains its existing 25 MiB per-file cap. Clients should
keep their normal attachment view when the capability is absent or false.

### Files attached to answers and notes

Stage files with `POST /v2/files` and include the returned handles in optional
top-level `file_ids` on `POST /v2/items/{item_id}/answer`. For example:

```json
{"request_revision":1,"choice":"approve","comment":"See image","file_ids":["<staged file_id>"]}
```

A written Other/Reply answer uses `comment` without `choice`. UI/1 results,
selections and grouped answers retain their existing shapes. Attachments belong
to the whole answer, independent of its schema-defined value. Item and agent
terminals return optional `files`, using the same FileRef shape and
`GET /v2/files/{file_id}` download as Chat replies. Answer events wrapping a
terminal include its files there. Shared answers use the same shared-file IDs
and current/frozen answer visibility as shared Chat. The v1 answer/lifecycle
frames and origin terminal feed retain normalized `files` alongside the raw
answer, as for conversation files.

Omitted or empty `file_ids` preserve the previous behavior and emit no answer
files field. The raw answer value, note, outcome and existing answer schemas
remain unchanged, so older clients including App Store 1.0 continue to submit
and read their existing fields. Existing file validation and replay rules apply.

Files attached to an ordinary answer remain referenced by the answer itself,
including items without a conversation session. Removing the submitting device
does not remove these files while the answer exists; other devices of the person
can still fetch them through the existing file endpoint.
