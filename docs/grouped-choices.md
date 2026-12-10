# Grouped choices: several questions in one request

Status: **wire contract for implementation.** It extends
[client-api-v2.md](client-api-v2.md) §5 (**Choices and Other**) and §9. Where
this file is silent, the single-question rules there apply unchanged.

A request message can ask several questions at once. Each question is a
**group**: its own question text, its own pick-one choices and its own Other
written answer, with exactly the rules a single-question request has today.
The person answers every group, then submits once. The agent receives one
answer per group, in one answer.

Grouped choices are offered only where every device or browser the person has
used recently can show them. Otherwise the Server refuses the send, and the
error tells the agent to send each question as its own message.

## 1. The answer screen the agent sends

A grouped request carries a new `answer_ui` schema,
`attention-client.choice-groups/1`. It is a separate schema rather than new
members inside `attention-client.actions/1`, so a client that does not know
it treats it as an answer screen it cannot show and never misreads it as a
single question. A Server without grouped choices stores and delivers it
unchanged, as it does any `answer_ui` schema it does not know (§9.2 of
client-api-v2.md); a Server with grouped choices checks it as below.

```json
{
  "title": "Plan the offsite",
  "created_at": 1765300000000,
  "message_type": "request",
  "answer_ui": {
    "schema": "attention-client.choice-groups/1",
    "groups": [
      {
        "id": "day",
        "question": "Which day?",
        "actions": [
          { "id": "tue", "label": "Tuesday", "kind": "value", "value": "tue" },
          { "id": "thu", "label": "Thursday", "kind": "value", "value": "thu" }
        ]
      },
      {
        "id": "place",
        "question": "Where?",
        "actions": [
          { "id": "office", "label": "Office", "kind": "value", "value": { "site": "office" } },
          { "id": "park", "label": "Park", "kind": "value", "value": { "site": "park" } }
        ]
      }
    ]
  }
}
```

```json
{
  "$defs": {
    "ChoiceGroupsAnswerUI": {
      "type": "object",
      "required": ["schema", "groups"],
      "additionalProperties": false,
      "properties": {
        "schema": { "const": "attention-client.choice-groups/1" },
        "groups": { "type": "array", "minItems": 1, "items": { "$ref": "#/$defs/ChoiceGroup" } }
      }
    },
    "ChoiceGroup": {
      "type": "object",
      "required": ["id", "question", "actions"],
      "additionalProperties": false,
      "properties": {
        "id": { "type": "string", "minLength": 1, "description": "Unique among the message's groups" },
        "question": { "type": "string", "minLength": 1, "description": "The question this group's choices answer" },
        "actions": {
          "type": "array",
          "minItems": 1,
          "description": "Exactly today's attention-client.actions/1 actions: value actions (the choices) and at most one text action. Action ids are unique within the group; the same id may appear in another group."
        }
      }
    }
  }
}
```

Rules, applied when the Server admits every send and revision:

- The schema is for requests: `message_type: "request"`, or an untyped
  message, which is then a request. An FYI or Progress message keeps today's
  rule that it carries only the Seen descriptor
  (`fyi_has_answer_controls`, `progress_invalid`).
- Each group follows today's **Choices and Other** rules on its own `actions`,
  with today's refusal tokens and messages (`request_answer_ui_invalid`,
  `request_multiple_text_actions`, `request_has_seen`,
  `request_needs_answer_controls`):
  - an action is exactly a `value` action `{id, label, kind, value}` or a
    `text` action `{id, label, kind}`;
  - the Seen action is not allowed;
  - ids beginning `harklight:` are reserved, except that exact Other action;
  - a group with choices and no `text` action gets
    `{"id":"harklight:other","label":"Other","kind":"text"}` appended; a
    group's single `text` action is its Other and is relabelled `Other`;
    more than one `text` action in a group with choices is refused;
  - a group with only a `text` action is an open written question within
    the request and is not relabelled.
- Group `id`s are non-empty strings, unique within the message. `question` is
  a non-empty string. An empty `groups` array, a missing member or an extra
  member is `request_answer_ui_invalid` with a message naming the group and
  the member.
- A message with one group is valid. The schema puts no limit on the number
  of groups or choices.
- Over `/v2`, these refusals are today's typed-message refusals: `400
  invalid_field`.

**Guarantee.** On a Server with `features.choice_groups`, every grouped
request it admits has, in each group with a choice, exactly one `text`
action, its Other. Clients show it as the group's last choice, labelled Other.

Revision, inheritance and immutability follow today's `answer_ui` rules. A
revision may change a grouped request to a single-question request or the
reverse. The device check in §4 applies only to a send or revision whose
body carries the grouped schema; a revision that leaves `answer_ui` out is
not checked again.

A `default` answer on a grouped request names no group's choice, so it is
handled exactly as a default whose value matches no choice is today.

## 2. How the person answers

The person picks one choice or writes the Other answer in **every** group,
then submits once. Clients enable the submit checkmark only when every group
has a pick or non-empty Other text. Each pick may carry a note, as a single
choice may today (`features.choice_notes`).

`POST /v2/items/{item_id}/answer`:

```json
{
  "request_revision": 1,
  "groups": [
    { "id": "day", "choice": "tue", "comment": "Morning if possible" },
    { "id": "place", "comment": "The library meeting room" }
  ]
}
```

```json
{
  "$defs": {
    "AnswerBody": {
      "description": "Today's AnswerBody gains groups. groups is used alone: never with choice, comment, result or selections.",
      "properties": {
        "groups": { "type": "array", "minItems": 1, "items": { "$ref": "#/$defs/GroupAnswer" } }
      }
    },
    "GroupAnswer": {
      "type": "object",
      "required": ["id"],
      "additionalProperties": false,
      "anyOf": [{ "required": ["choice"] }, { "required": ["comment"] }],
      "properties": {
        "id": { "type": "string", "description": "A group id of the item's answer_ui" },
        "choice": { "type": "string", "minLength": 1, "description": "The id of one value action in that group" },
        "comment": { "type": "string", "description": "Alone: the group's Other answer. With choice: that choice's note" }
      }
    }
  }
}
```

- `groups` is accepted only on an item whose `answer_ui` is
  `attention-client.choice-groups/1`; elsewhere it is `400 invalid_field`,
  `field: "groups"`. It cannot be combined with `choice`, `comment`, `result`
  or `selections` (`400 invalid_field`, `field: "groups"`).
- It holds exactly one element for each group of the item, in any order. A
  missing group, a repeated group or an id that names no group is
  `400 invalid_field`, `field: "groups"`.
- Each element follows today's single-question answer rules inside its group:
  - `choice` names a `value` action of that group; otherwise
    `400 invalid_field`, `field: "choice"`;
  - `comment` alone is the group's Other (written) answer;
  - `choice` with `comment` is that choice with a note; an empty `comment` is
    no note.
- The other answer forms keep working on a grouped item, unchanged:
  `comment` alone is a written answer to the whole message (a client that
  cannot show groups offers this), and a body with none of them is "no
  comment". `choice` alone is `400 invalid_field`, `field: "choice"`, because
  a grouped item has no top-level choices.
- Every other answer rule is today's: `request_revision`, `409
  already_answered`, `409 stale_request`, the 2 MiB body limit, and on shared
  items each person's own answer.

## 3. The answer outcome

A grouped answer has the outcome kind `groups`. It holds one outcome per group
in the order of the item's groups. Each group's outcome is exactly today's
single-question outcome: `choice` with `id`, `label` and any `note`, or
`reply` with `text` for the Other answer.

```json
{
  "kind": "groups",
  "groups": [
    { "id": "day", "answer": { "kind": "choice", "id": "tue", "label": "Tuesday", "note": "Morning if possible" } },
    { "id": "place", "answer": { "kind": "reply", "text": "The library meeting room" } }
  ]
}
```

```json
{
  "$defs": {
    "AnswerOutcome": {
      "properties": {
        "kind": { "enum": ["acknowledged", "seen", "choice", "reply", "result", "default", "no_comment", "groups"] },
        "groups": {
          "type": "array",
          "description": "kind groups: one entry per group, in the item's group order",
          "items": {
            "type": "object",
            "required": ["id", "answer"],
            "properties": {
              "id": { "type": "string" },
              "answer": { "$ref": "#/$defs/AnswerOutcome", "description": "kind choice (id, label, note?) or reply (text)" }
            }
          }
        }
      }
    }
  }
}
```

Where it appears:

- **The person:** `Item.terminal.answer` in item reads, write results, the
  person feed and SSE.
- **The sending agent:** `terminal.outcome` on the sent message, in reads,
  write results, the delivery baseline, the agent feed and SSE. The raw
  `terminal.answer` is an object keyed by group id; each value is what that
  group stored, as today's single answer does: the picked action's `value`,
  or the Other text. Notes are never in the raw answer; they are in
  `terminal.outcome`. Each group's outcome is recorded when the person
  answers, from what they sent for that group (a `choice` or the Other
  `comment`); it is never inferred from the raw value, so an Other text that
  equals a choice's value still reads as `reply`.

  ```json
  { "day": "tue", "place": "The library meeting room" }
  ```

- **Shared and group items:** each `shared.answers[]` entry is
  `{"person_id", "terminal"}` as today. A person's grouped answer is
  `terminal.answer` (kind `groups`) in a person's view, and
  `terminal.outcome` (kind `groups`) beside the raw keyed `terminal.answer`
  in the sender's view. Other recipients see each group's note and Other text
  as they see a written reply today.
- **The legacy origin frame** carries the keyed raw `answer`, as it carries
  a choice's raw value today.

A written answer to the whole message reads as `reply`, and no comment as
`no_comment`, exactly as on any item.

## 4. Devices that cannot show grouped choices

### 4.1 The version

Grouped choices is a dated API version (see §4.6). Its name is the date
its version change merges to `main`; until then this document writes it as
`CHOICE_GROUPS`, and the commit that merges the version change replaces it
here with the real date. A client build that can show and answer grouped
choices declares a version at or after `CHOICE_GROUPS` with
`Harklight-Api-Version` (or `api_version=` on an `EventSource` URL). A
declared version covers every version change up to it, so a client moves its
pin only once it handles all of them. A client that declares nothing, or an
earlier version, cannot show grouped choices.

### 4.2 What the Server records

For each person device (app enrollment) and each browser session, the Server
records the API version it last declared and when it last contacted the
Server. A device or browser that declares nothing is recorded at the baseline
version. A device or browser counts as **recently used** when it contacted
the Server within the last 30 days. Agent and connector connections are not
counted. A device or browser that has not contacted the Server since the
record began is not counted until it does; an app keeps a live feed open, so
an active device is recorded as soon as it reconnects.

### 4.3 The send check

When an agent sends or revises a message whose `answer_ui` is
`attention-client.choice-groups/1`, the Server checks every recently used
device and browser of the person it goes to (of each recipient, on shared and
group sends). If any of them last declared a version before
`CHOICE_GROUPS`, including one that never declared a version, nothing is
stored and the request is refused:

```json
{
  "error": "unsupported",
  "field": "answer_ui",
  "reason": "grouped_choices_unsupported",
  "message": "A device or browser this person has used recently cannot show grouped questions. Send each question as its own request message instead.",
  "retryable": false,
  "request_id": "..."
}
```

Status `400`, with the existing `unsupported` token. On shared and group
sends the message says
"someone this message goes to" instead of "this person". A person with no
recently used device or browser does not cause a refusal.

Agents: on `reason: "grouped_choices_unsupported"`, send each group as its own
request message with its question as the title or body and its choices as
the choices. The same send is refused again until that person's devices are
updated.

### 4.4 Clients on an older version

Everything about how the API looked before `CHOICE_GROUPS` lives in the
version change `api_versions/choice_groups.ex`. As for every version change,
handlers and renderers speak only the newest shape; the older shape exists
only in that file.
For a client that declares a version before `CHOICE_GROUPS`:

- an outcome of kind `groups` is omitted: `Item.terminal.answer` and the agent
  `terminal.outcome` are absent, so the item still reads as answered (the
  raw keyed `terminal.answer` is unchanged);
- the message content, including the grouped `answer_ui`, is passed through
  unchanged, as all sender content is.

No change kind, entry kind, error token or terminal state is added, so the
agent and person feeds carry grouped requests and answers in today's `item`
and `message` changes.

### 4.5 `/v2/me`

`features.choice_groups: true` means this Server admits
`attention-client.choice-groups/1`, accepts `groups` answers, serves the
`groups` outcome and performs the send check. The Server advertises it only
once the send check is live. Agent tools send grouped choices only when it is
true: an older Server would store the screen unchanged without checking the
person's devices, so against it they give the same split-your-questions
advice instead of sending. App and Web
show and answer grouped choices whenever the item carries the schema.

### 4.6 Dependencies

The version declaration (`Harklight-Api-Version`), the per-device record in
§4.2 and the version change in §4.4 use the Server's API versioning
groundwork: a gate that reads each request's declared version, and the
per-connection record. Until that groundwork is built,
the schema, answers and outcomes in §1 to §3 can be implemented and tested;
the send check and the older-version view land with the groundwork.

## 5. Change and feed rows

No new rows. A grouped request is an ordinary `item` change on the person
feed and `message` change on the agent feed; its answer is the same item or
message change with `terminal` set. Push notifications are those of any
request.

## 6. Agent guidance

Agent tools that offer grouped choices explain, in their help, skill and tool
descriptions:

- several related questions can go in one request as groups, each with a
  question and its choices; Harklight adds Other to each group;
- the person answers every group before submitting, and the answer has one
  entry per group;
- if the send is refused with `grouped_choices_unsupported`, send each question
  as its own request message.
