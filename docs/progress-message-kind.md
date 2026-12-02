# Harklight Progress message kind contract

Work item: wi_e95a06f3-3cde-4bae-8c2e-65e00c98e8d4. Implementation target: Harklight Server `main`. This contract specifies the implementation to follow; it is not a claim of deployed behavior.

## Kind and admission

Progress is its own semantic message kind, independent of FYI and Request. The actual v2 field is `Item.message.message_type` (not `message.type`): its values become `fyi`, `request`, and `progress`. Progress retains the existing `progress` member and Seen descriptor, including the existing percent/completion representation. Explicit `progress` requires the Progress member and the Seen descriptor. No new answer controls or payload shape are introduced.

The Server accepts existing typed FYI Progress sends and revisions as a compatibility input and normalizes them to stored `message_type: "progress"`. Seen-only agent inputs that acquire their type at admission also normalize when they contain Progress. Requests with a coincidentally named field do not become Progress. Existing admission validation, duplicate receipts, revision identity and idempotency remain authoritative. Normalization must not make same-key retries conflict.

Shared Message helpers own classification and normalization. Callers must not determine semantic FYI status solely by a raw stored type string. Both native Progress and legacy typed FYI Progress are Progress.

## Client negotiation and compatibility

`GET /v2/me` advertises `features.progress_kind: true` on supported device and browser person routes. This advertises kind support only; dismissal, shared messages and groups retain their separate capability gates.

An updated client first discovers that feature, then includes `progress_kind` in the existing comma-separated `Harklight-Features` request header. Browser EventSource may use `features=progress_kind` on the person SSE route, following the existing feature query convention. It composes with `shared_messages` and `groups`; existing group dependencies still apply. Do not send the new feature token to an older Server, whose parser may reject unknown tokens.

Negotiated clients receive `message_type: "progress"` in current items, inboxes, history/revisions, write results, change batches and SSE, including snapshots originally recorded with the legacy FYI representation. Shared/group surfaces follow the same rule where those surfaces are supported. The canonical shared projection is Progress; per-client encoding performs compatibility projection, without changing stored change-log events or item revisions. Negotiation must not expose otherwise unauthorized items. Representation changes must be reflected in representation-dependent response caching.

Clients without the token receive the prior `message_type: "fyi"` plus the unchanged `progress` member and descriptor. This includes old iOS and Web builds. They can continue their existing Progress display and actions; an old client may still label or count it as FYI locally. The Server excludes it from FYI operations regardless of negotiated representation. In particular, an old client's bulk Seen snapshot containing Progress receives an ineligible result for that entry and proceeds independently for other entries.

Updated clients talking to older Servers recognize the legacy typed FYI plus Progress member and apply Progress presentation locally, use the prior wire representation, and honor feature absence. No new endpoint is required for explicit Seen or Chat. Agent CLI and Tightbeam sends need no change: the legacy send format remains accepted. Legacy agent read surfaces must preserve their existing representation unless they explicitly negotiate the new kind.

## Agent-facing creation and updates

Agents choose Progress as its own kind. The CLI owner is adding `send --type progress --progress PERCENT --progress-stage STAGE` as the primary form, with `--kind progress` retained as an alias; the existing `progress --session UUID --request ITEM --percent PERCENT --stage STAGE` revises that item (optional `--note`). Existing `send --progress` syntax remains accepted. Guidance published before the new CLI option uses that existing creation syntax without `--type`. The primary form can also carry the existing `--kind blocker|success` metadata.

For compatibility the CLI deliberately sends the existing wire shape on both older and newer Servers, with no Progress capability discovery dependency: `message.message_type: "fyi"`, `message.progress` containing the existing percent/stage payload, and the unchanged Seen descriptor. This is an internal transport representation, not the agent-facing kind. New Servers normalize that input to stored Progress. New native API senders may submit the same message with `message_type: "progress"` to a Server advertising support; its body, timestamps, sender envelope, files and session fields follow the existing send API. Tightbeam sends continue unchanged.

`harklight-agent capabilities --local` reports `{"cli_features":{"progress_kind":true},"progress_wire":"legacy"}` without identity, network access or journal writes. Integrations such as Tightbeam can select supported argv before preparing a send. This describes local CLI syntax support, not Server discovery.

`GET /v2/me` is available to the enrolled device identity used for CLI sends; separately registered agent principals currently cannot use that route or send new messages. This work does not expand those principals' permissions. The CLI need not call it, send a new feature token, retry a rejected native send, or expose an FYI fallback to the agent. Old Servers therefore receive precisely the already supported Progress representation.

## FYI semantics and preserved lifecycle

Progress never belongs to an FYI digest, FYI count, FYI attention/sort class, or bulk Seen eligibility set, whether running or finished, native or legacy-stored. `POST /v2/items/seen` is verified present in the source router; it returns ineligible for Progress. General counts and ordering keep their existing meaning; this does not invent a new count or change Request attention behavior.

Explicit Seen remains available on Progress using its existing actions: while running, the existing single-item Seen operation records a nonterminal Seen flag; when finished, the Seen descriptor can be answered using the existing answer route. This is Progress-native behavior, not an exception that makes Progress an FYI. Do not add a new completion signal or change what counts as finished. Retain existing direct endpoint semantics and terminal validation.

Revisions update the same item. Progress-only updates retain the existing Seen carry rules. Dismissal remains `POST /v2/items/{item_id}/dismiss` at the displayed request revision, gated by `features.progress_dismissal`. Preserve stale handling, idempotent replay, per-recipient state, same-progress dismissal retention, changed-progress reappearance and `progress_dismissed` projection from contract art_bc4d484d. The kind change itself is not substantive progress and must not reappear or clear Seen. Chat availability stays determined by existing capabilities, including reply-capable and explicitly one-way messages. Preserve existing bounce, retraction, answer and frozen-history rules. Do not widen Progress bounce eligibility merely because it now has a recognized distinct type.

## Existing stores and PostgreSQL

No eager FORMAT32 migration and no live store access or rewrite are part of this work. Existing FYI Progress records and old change-log payloads are interpreted through shared semantic classification and projected as Progress for negotiated clients. Newly accepted or revised Progress uses the canonical stored kind. Old records keep original IDs, revisions, timestamps, receipts and dismissal/Seen state until an ordinary authorized write changes them. This is read compatibility, not a promise that an older executable can safely resume writing a store containing new-kind records. Release rollback must use its established backup/restore limits.

PostgreSQL must use the same Message classification and Resources projection as the file-backed implementation. Its parallel bulk Seen implementation must reject both representations, and its dismissal implementation must accept both. Audit raw JSON/type comparisons, shared revision reads, native feed projections and any SQL predicate for parity. No new PostgreSQL column is required for a kind inside the existing message JSON. Backend write capabilities remain separately advertised only when implemented. Any backend paths missing parity are implementation follow-ups to resolve before advertising Progress kind there, not permission to treat legacy Progress as FYI.

## Required verification

Cover native and legacy Progress admission, same-key retries, revisions and existing-store restart; request/FYI validation unchanged; negotiated and unnegotiated device/browser item, history, write and feed representations; old client bulk Seen receiving ineligible without affecting other entries; running and finished explicit Seen; dismissal replay and reappearance; Chat, bounce and retraction; shared recipient isolation and PostgreSQL shared helper parity. Exercise production-relevant tests on an isolated non-production test host, and report exact PR head and CI outcome. No live store is touched.
