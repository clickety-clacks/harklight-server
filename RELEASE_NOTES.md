# Unreleased

- Fixed: signed-in hosted profiles without a display name return an empty
  display name with HTTP 200, matching self-hosted profiles.

# Harklight Server v0.2.109

- Fixed: the Agent reply service can declare the sessions it delivers on an
  observing change feed, so their Chats show listening. Conversations without
  a registered destination stay not listening; observation still leaves replies
  pending until handoff. Older Agents retain their existing behavior.

- Release checks now inspect customer-facing references in the exact package
  and final release notes before publication.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.108 needs only the previous package.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set. Older Agents retain their
existing behavior; routed listening requires an Agent that declares the
sessions its reply service delivers.

# Harklight Server v0.2.108

- Changed: the agent skill the Server serves, and the `html` field
  descriptions in its MCP tools, now tell agents to use inline HTML whenever a
  visual depiction communicates best (a table, a comparison, a chart or
  diagram, or a laid-out report), and to keep `title` and `body` meaningful as
  the fallback. Commands, tools and behaviour are unchanged.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.107 needs only the previous package.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.107

- Fixed: when a client hangs up while the Server is still sending a response,
  the Server now logs it at info level as
  `event=harklight_client_api_disconnect` with
  `reason=client_closed_before_response_sent`, instead of reporting a
  projection failure and a 500. This applies over HTTP/1.1 and HTTP/2. Later
  requests are served normally, and an HTTP/2 cancellation leaves the other
  streams on that connection working. SELF_HOST.md describes the new log line.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.106 needs only the previous package.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.106

- Changed: the agent skill the Server serves and the MCP tool descriptions
  are reworded for people setting up Harklight for the first time. The memento
  example now uses a build ID, reply-delivery guidance no longer assumes a
  particular team structure, and notes that only mattered to Harklight's own
  apps or earlier protocol history are gone. Commands, tools and behaviour are
  unchanged.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.105 needs only the previous package.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.105

- Changed: a packaged Server now keeps only open and recently closed chats in
  memory, by default. A chat whose item closed at least a day ago, with every
  agent reply read, is read from the saved store when it is needed, so memory
  stays about flat as history grows. Nothing a person or agent reads or writes
  changes. Set `ATTENTION_SERVER_PARK_CLOSED_CHATS=0` to keep every chat in
  memory as before. Servers started directly still opt in with
  `park_closed_chats: true`. See `docs/relay-memory.md`.
- Diagnostics: when a Client API read fails unexpectedly, the one
  `harklight_projection_failure` log line now also names the exception and
  where it was raised, without its message or any arguments. The response is
  unchanged. `SELF_HOST.md` describes the line.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.104 needs only the previous package; with
the variable unset it loads every chat into memory again.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.104

- Fixed: a self-hosted Server now serves the inline HTML frame page,
  `/app/inline-frame.html`. In 0.2.103 that address returned 404, so a web
  client could not show a message's inline HTML on a self-hosted Server. The
  page is served with the frame's own content security policy, as 0.2.103
  described.
- Self-hosted web: the package now bundles Harklight Web 0.2.95 (client API
  `2026-12-23`) in place of 0.2.58, so the web client on a self-hosted Server
  shows inline HTML in its isolated frame, along with the web changes
  released since 0.2.58.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.103 needs only the previous package; the
web client then returns to Harklight Web 0.2.58.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.95. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.103

- New: messages can carry inline HTML. FYI, Request and Progress messages,
  ordinary and shared, accept an optional `message.html` string beside the
  usual title and body. The Server stores it exactly as sent and returns it
  with the message on person and agent reads, the feed, and each revision's
  history. Title and body stay the fallback for notifications, previews and
  clients that do not show HTML. On revise, an omitted `html` keeps the stored
  HTML, a string replaces it and `null` clears it; a change is a normal
  visible revision. A superseding message does not inherit it. Servers with
  this support advertise `features.message_html`. The MCP tool definitions
  (`docs/mcp-tools.json`) list `html` on `send` and `revise`.
  `docs/client-api-v2.md` describes the field.
- New: Request answers can carry files. A written reply or a choice note can
  include images and other files, staged with the existing upload endpoint and
  sent as optional `file_ids` with the answer, on ordinary and shared
  messages. The item's terminal, agent reads and answer events return the same
  file references as Chat replies, downloadable through the existing endpoint.
  Answer values and answer schemas are unchanged, and an answer without files
  behaves exactly as before. Answering with files does not depend on whether
  Chat is still open. `docs/client-api-v2.md` and
  `docs/shared-messaging-v2.md` describe the field.
- New: a Chat reply's committed entry tells the client that sent it which send
  it was. When an ordinary or shared Chat reply commits, the Server keeps the
  `Idempotency-Key` the reply was sent with, bound to the signed-in person and
  device or browser. Person entry reads, live and replayed changes and the POST
  result then carry it as optional `Entry.client_operation_id`, for that client
  only; other devices, other people and agents never see it. Apps use it to
  match a sent message's card with its entry when the feed delivers the entry
  before the POST response. It also survives closed chats being parked.
- Self-hosted web: the Server serves `/app/inline-frame.html` with its own
  content security policy (inline script and style allowed, no network) and
  lets the web client embed it (`frame-src 'self'`). The frame document itself
  ships with the web client; this package still bundles Harklight Web 0.2.58,
  which does not yet show inline HTML.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration; HTML and answer file references are kept inside the stored
records. Rollback to 0.2.102 needs only the previous package; stored HTML
stays in the message and clients fall back to the body. Rolling back alone keeps
answer files, but 0.2.102 does not show them. On 0.2.102, removing the device
that submitted an answer can delete that answer's files when the answer is on a
shared message or on a message sent without an agent session. The 0.2.93
rollback notes otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.102

- New: a Progress plan can mark several steps active at once. `progress_plan`
  accepts an optional `current_steps`, a list of active step labels, beside
  `current_step`. Setting `current_steps` also sets `current_step` to its first
  entry (none when the list is empty), so clients that read only
  `current_step` still show a valid active step. A plan sent with only
  `current_step` behaves exactly as before; an absent `current_steps` reads as
  that one step. When both are sent, `current_steps` wins. On plan edits an
  omitted `current_steps` keeps its value and `null` clears both. A Progress
  report still records one step, the first active one. Servers with this
  support advertise `features.progress_plan_current_steps`.
  `docs/progress-plan.md` describes the field.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.101 needs only the previous package; a plan
saved with several active steps then shows its first active step. The 0.2.93
rollback notes otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.101

- Fixed: an agent's read of a person's turn now lists a file report that has
  only a use or only a transfer, as the person's read already did. Before, such
  a report was recorded but missing from `delivery.file_uses` on the agent's
  side.
- With `ATTENTION_SERVER_PARK_CLOSED_CHATS=1`, a start no longer loads the
  agent-feed entries that would leave memory anyway; it arrives at the same
  state as a full load followed by parking. On a production-sized store the
  start-up peak with parking on drops from about 290 MiB to about 220 MiB, and
  on a test store with three times production history from about 420 MiB to
  about 285 MiB.
- With parking off, nothing else changes.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration, and parking removes nothing from the saved store. Rollback
to 0.2.100 needs only the previous package; the 0.2.93 rollback notes otherwise
apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.100

- Fixed: with `ATTENTION_SERVER_PARK_CLOSED_CHATS=1` on 0.2.99, a start could
  refuse the store when an agent had reported what it did with a file attached
  to a chat turn whose chat the start leaves in the saved store. The start now
  comes up. Nothing was lost; with parking off nothing was affected.
- With parking on, an item's agent-feed entries now leave memory too, once its
  chat has left memory and its agent has confirmed every turn and answer it was
  given. They are read from the saved store when needed, and entries an agent
  still has to act on stay in memory. On a test store with three times
  production history whose agent confirms everything, the Relay's state drops
  from about 193 MB to about 36 MB, the start-up peak from about 1,000 MiB to
  about 420 MiB, and resting memory from about 455 MiB to about 245 MiB. A
  catch-up in which several devices fetch all history from the beginning still
  costs more CPU with parking on.
- With parking on, reads of a parked chat skip the search for stored large
  content when the chat holds none.
- With parking off, nothing changes.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration, and parking removes nothing from the saved store. Rollback
to 0.2.99 or 0.2.98 needs only the previous package (on 0.2.99, start without
`ATTENTION_SERVER_PARK_CLOSED_CHATS`); the 0.2.93 rollback notes otherwise
apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.99

- New, off by default: closed chats can leave memory. With
  `ATTENTION_SERVER_PARK_CLOSED_CHATS=1`, a chat whose item closed at least a
  day ago and whose agent replies are all read leaves the Relay's memory and is
  read from the saved store when it is needed. A write to it loads it back
  first. Receipts of past writes leave memory the same way and are looked up
  in the saved store when a write is sent again. A start does not load parked
  chats. `ATTENTION_SERVER_PARK_CLOSED_CHATS_AFTER_MS` sets the wait in
  milliseconds. Nothing a person or agent reads or writes changes. With
  parking on, resting and start-up memory stop growing with chat history. On a
  test store with three times production history, the start-up peak drops
  from about 726 MiB to about 386 MiB, and resting memory from about 354 MiB to
  about 260 MiB. A client that catches up from the beginning costs more CPU
  with parking on, because parked chats are read from the saved store.
  `docs/feature-flags.md` and `docs/relay-memory.md` describe the flag.
- With parking off, nothing changes.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration, and parking removes nothing from the saved store. Rollback
to 0.2.98 needs only the previous package; the 0.2.93 rollback notes otherwise
apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.98

- Lower resting memory. The release now loads bundled library code the first
  time it is used instead of all at start; the Server's own code still loads
  at start. Each HTTP listener keeps ten idle connection acceptors instead of
  one hundred, with the same connection ceiling. On a production-sized store,
  resting memory drops from about 320 MB to about 240 MB. To restore the
  previous loading, start with `RELEASE_MODE=embedded` in the environment. `docs/relay-memory.md`
  describes memory outside the Relay.
- Lower write cost. After a write, ranking reads each chat's agent replies
  from its read position instead of every reply the person ever received.
  Rankings, unread counts and reply ordering are unchanged. The cost still
  grows with the number of chats and unread replies.
- Assigned thread ids are formatted with less allocation; the ids are
  unchanged.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.97 needs only the previous package; the
0.2.93 rollback notes otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.97

- Lower memory during bursts of app writes. With sign-in on, each app write
  that carries an Idempotency-Key (acknowledge, reply, answer, settings, shared
  chat replies and answers, group changes) no longer copies the Server's whole
  in-memory state into the database worker. When several apps reconnect and
  write at once, peak memory on a production-sized store drops from about
  800-980 MB to about 400-500 MB. Results, replay of a repeated
  Idempotency-Key, commit order and recovery are unchanged.
  `docs/relay-memory.md` describes the commit path.
- Internal cleanup of server lifecycle, push and TLS handling, with no change
  in behaviour.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. Rollback to 0.2.96 needs only the previous package; the
0.2.93 rollback notes otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. The
PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.96

- Each new Progress report saves the plan step that was current. When a send
  or Progress update adds a report to `progress.segments`, the Server adds
  `step` (the merged plan's `current_step` at that save) and `plan_revision`
  (the item revision that save created) to that new report only. A save with
  no current step, a plan-only edit and older reports get neither. Earlier
  reports keep their saved step when an Agent update carries them forward
  without it. Agents need no new options; the Server reads the step from the
  plan they already send.
- The send result echoes the report fields the Agent submitted, so released
  Agents that compare it with their own Progress keep accepting it; the saved
  revision and every later read carry the step.
- The skill and the Progress plan docs describe the saved step (guidance date
  2026-12-25).

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. The step is stored inside each report. On rollback to
0.2.95, saved steps stay on the reports and are ignored by clients that do not
read them; new reports are no longer stamped. The 0.2.93 rollback notes
otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. Agents
0.2.50 through 0.2.52 work unchanged. The PostgreSQL serving preview stays
inactive unless `ATTENTION_SERVER_STORE_BACKEND=postgres` is set; in that
preview sends save the step, and edits keep the preview's existing scope.

# Harklight Server v0.2.95

- An agent message sent without a thread gets a new one. When an agent API
  send leaves `thread` out, the Server assigns a new UUID thread and returns it
  in the send result. Applying the same send again returns the same thread.
  Agents see the thread on item reads, search, lists and MCP. People's clients
  do not see an assigned thread while it holds only that message, so a lone
  message still looks unthreaded. When another message joins the thread, by a
  send or a revision, the first message reaches clients again as an ordinary
  item change carrying the thread. A thread show for a lone assigned thread
  opens the message. Threads an agent supplies behave as before.
- The skill and the MCP `thread` description explain the returned thread
  (guidance date 2026-12-24).

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. The assigned thread is stored as the message's thread. On
rollback to 0.2.94, those threads stay, and 0.2.94 shows them to people like
any other thread, so a lone message sent without a thread appears threaded.
The 0.2.93 rollback notes otherwise apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 and 2026-12-23 remain accepted; this
release adds no API version. The package bundles Harklight Web 0.2.58. An Agent
without auto-thread output still works; it does not print the returned thread.
The PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set; in that preview a group send
that joins a lone assigned group thread does not update the earlier message.

# Harklight Server v0.2.94

- Agents can show the thread that contains an item: `POST /v2/agent/show`
  accepts `target: "thread"` with an `item_id`, and the device receives a
  `thread` show on the same paths as message and chat shows. Clients that send
  API version `2026-12-23` receive it as `thread`; clients on an earlier
  version receive the same show as `message`. An item without a thread is not
  refused; the client opens the message. Shows still do not travel by push.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration. The 0.2.93 rollback notes apply unchanged.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted, and the new
`2026-12-23` adds the thread show. The package bundles Harklight Web 0.2.58 and adds no Agent API
requirements; an Agent needs the `show --thread` option to request a thread
show. The PostgreSQL serving preview stays inactive unless
`ATTENTION_SERVER_STORE_BACKEND=postgres` is set.

# Harklight Server v0.2.93

- Search finds a message by its item ID. Searching for an `i<N>` ID such as
  `i1313` (in either case) finds that item, and searching for a shared or
  group item's `shared_` ID, with no other search filters, finds it when the
  item is visible to the searcher.
  Text search is unchanged, an item matching both ways is listed once, and the
  existing page size and continuation rules apply to the combined results.

**Store.** SQLite FORMAT32 and auth generation 1 are unchanged. This release
adds no migration, and the item-ID lookup adds no writes. Rolling back to
0.2.89 follows the 0.2.91 contact rollback: on Hosted, clear every saved company help contact
(`company_sign_in_contact: null`) before an older Server opens the store. The
0.2.89 Server reads the lock fields. The 0.2.89 store notes still apply: a
restart before the background check repairs a missed write can stop the store
from opening, and a Server without lock support refuses a store while a Hosted
account is locked. See
[Hosted company access locks](docs/hosted-company-locks.md#rollback-and-storage).

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted. The package bundles
Harklight Web 0.2.58 and adds no Agent API requirements. The PostgreSQL
serving preview stays inactive unless `ATTENTION_SERVER_STORE_BACKEND=postgres`
is set.

# Harklight Server v0.2.92

- This release carries the 0.2.91 changes below. The v0.2.91 tag was never
  published because its release notes exceeded GitHub's size limit; do not use
  that tag. Release notes for 0.2.59 and earlier moved to
  `docs/release-history.md`. The Server is otherwise unchanged from v0.2.91.

**Store.** SQLite FORMAT32 is unchanged. This release adds no migration. The
0.2.91 rollback note for Hosted saved contacts applies.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted. The package bundles
Harklight Web 0.2.58 and adds no Agent API requirements.

# Harklight Server v0.2.91 (tagged, not published)

- An enrolled device can read an optional
  `account.company_sign_in_contact` from `GET /v2/me` while its account has a
  company-source hold. It carries the saved help name, email, or both, so the
  App can tell a locked-out member whom to contact. Accounts without a usable
  saved contact omit the field. Self-hosted Servers read the saved company
  help contact even when company sign-in is off. Hosted supplies the contact
  for the person's own team through the existing company lock request, where
  omission keeps the saved contact and `null` or `{}` clears it.

- **PostgreSQL serving preview (off by default).** The isolated PostgreSQL
  repository can now serve personal and group Agent sends, member feeds and
  first answers in PostgreSQL transactions. Eligible connected devices receive
  sends live, and a reconnecting device catches up from its retained cursor.
  When two people answer the same request at once, exactly one answer wins and
  the other gets the existing "already answered" response, as on SQLite. Open
  group inbox counts are kept as summaries updated alongside each send and
  answer. A one-time backfill, described in `docs/postgres-schema-v1.md`,
  builds them for a staged database that already holds messages; until then
  the Server counts from history as before. PostgreSQL serving requires an
  isolated, activated migration candidate, and migration and adoption of an
  existing install are not yet released, so this is not a runnable path for
  operators. SQLite remains the default, and a Server started without
  `ATTENTION_SERVER_STORE_BACKEND=postgres` behaves exactly as before.
- In the PostgreSQL serving preview, several Servers sharing one database now
  wake each other's live streams when a change commits, instead of waiting for
  the next idle recheck of up to 20 seconds. SQLite Servers run no new code.

**Store.** SQLite FORMAT32 is unchanged. This release adds no migration. On
Hosted, saved company help contacts are stored on the existing account row.
Before rolling a Hosted store back to 0.2.90 or earlier, explicitly clear those
saved contacts; see `docs/hosted-company-locks.md` for which holds to keep for
each older reader. Self-hosted Servers read the existing company settings and
need no contact cleanup. The PostgreSQL schema adds no new files; an older
staged validator rejects the new derived count summaries until they are
discarded.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted. The package bundles
Harklight Web 0.2.58 and adds no Agent API requirements. The native App
contact display requires separate qualification.

# Harklight Server v0.2.90

- An enrolled device can read `account.company_locked` from `GET /v2/me`
  while its account is paused. The optional field reports whether that
  account has a company-source hold. Administrator and billing restrictions
  continue to affect `account.state` independently. Servers that cannot
  report the company hold omit the field.

**Store.** SQLite FORMAT32 is unchanged. This release adds no migration.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted. The package bundles
Harklight Web 0.2.58 and adds no Agent API requirements. The native App
lock-screen behavior requires separate qualification.

# Harklight Server v0.2.89

- Sending no longer scans every stored message to find what changed. A
  background check compares saved records with the running Server and repairs
  missed writes in batches.
- The client search API accepts signed-in browser sessions. Results and
  continuation pages are scoped to the browser's selected account. The Web
  search interface ships separately.
- On a self-hosted Server, administrators can configure and test a company
  sign-in connection. Member sign-in is off by default. When enabled, a
  member can join through a People invitation or link their existing account.
  The packaged Server starts no background provider checks.
- Hosted can apply company access holds independently of administrator and
  billing holds. Hosted company sign-in and offboarding have their own rollout.

**Store and rollback.** SQLite FORMAT32 is unchanged. If the Server restarts
before the background check repairs a missed write to a feed row or superseded
message, the store can refuse to open. An older Server also refuses to open a
store while a Hosted account holds a lock. See
[Hosted company access locks](docs/hosted-company-locks.md#rollback-and-storage)
for the rollback boundary.

**Compatibility.** Protocol 0.2 and auth generation 1 are unchanged. API
versions 2026-12-09 through 2026-12-13 remain accepted. The package bundles
Harklight Web 0.2.58. Isolated self-hosted tests exercised Harklight Agent
0.2.50. Native app compatibility is unverified for this release.

# Harklight Server v0.2.88

- Existing trusted Hosted browser and native session grants can carry the
  company sign-in method. The change prepares the Server for company sign-in.
  It adds no sign-in option to the website, app, or self-hosted Server.

**Store.** No migration is needed.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1 remain
unchanged. API versions 2026-12-09 through 2026-12-13 remain accepted. The
package bundles Harklight Web 0.2.58. This release adds no Agent API
requirements. Native app compatibility was not newly verified. Company
sign-in requires separate Hosted and native app verification before activation.

# Harklight Server v0.2.87

- One iPhone can receive push notifications for every account signed in on
  that installation. Registering one account no longer cancels another
  account's registration. Signing out removes only that account's binding.
- Push notifications for different accounts can arrive independently. A
  separately operated push relay needs the update for account-level
  notification coalescing.
- This package includes an off-by-default message file discovery flag.
  The local and S3-compatible adapters are dormant. Existing uploads still
  use the Server's local directory.

**Store.** The stored row format is unchanged. After two accounts have active
bindings for one Apple push endpoint, older Servers that require globally
unique endpoints refuse to open that store. Plan recovery with this release
or a later one.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1 remain
unchanged. API versions 2026-12-09 through 2026-12-13 remain accepted. The
package bundles Harklight Web 0.2.58. The native push registration and
notification payload formats are unchanged. Native app compatibility was not
newly verified for this release. This release adds no Agent API requirements.

# Harklight Server v0.2.86

- Hosted browsers can hold several Harklight account sessions at once. The
  Server lists the signed-in accounts and their waiting counts, routes a named
  request to that account, and signs out one account at a time. Browser
  notifications identify the account that received them. Existing browser
  sessions stay signed in on upgrade. The Hosted and Web rollout is separate.
- An agent can reply to a person's Chat turn after revising the same message.
  The Server accepts the reply and marks the original turn as acted.

**Store.** Existing SQLite stores add browser sign-in labels and rebuild the
browser notification registration table on startup. The PostgreSQL export
preserves those labels in the existing session attributes.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1 are
unchanged. API versions 2026-12-09 through 2026-12-13 are accepted. The package
bundles Harklight Web 0.2.58.

# Harklight Server v0.2.85

- Messages can carry `ask`, the sender's summary of the user request that led
  to the message. Write the user's ask in a few plain words so the person can
  see what request led to the message.
- The Server keeps it through revisions that omit it, Progress updates, answers
  and close. A superseding message keeps its own ask, or inherits its
  predecessor's ask. Person and agent reads return it.
- Agent CLI and MCP guidance describes the field. Agent `--ask` support ships
  separately in Agent 0.2.50.

These notes describe packaged source changes, not Hosted promotion.
No store-format change is needed for the optional field.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1 are
unchanged. API versions 2026-12-09 through 2026-12-13 remain accepted. The
package bundles Web 0.2.58. Agent 0.2.49 remains compatible; Agent 0.2.50 adds
CLI and MCP support for `ask`. Native app compatibility is not newly verified
by this change.

# Harklight Server v0.2.84

- **People is on by default.** On a self-hosted Server with browser sign-in, an
  administrator can invite people, name them, choose other administrators, lock
  someone out and delete their account while the Server runs. This applies to
  existing installs when they upgrade. To turn it off, add
  `export ATTENTION_SERVER_PEOPLE=0` to `server.env` and restart the Server.
  Hosted is unaffected.
- **A new install is claimed through a setup link.** `harklight-bootstrap`, given
  a web address, now prints a private one-time link as its last line. While the
  owner is unclaimed, the first passkey can be created only from that link. If
  it is lost, sign in with `harklight owner sign-in-code` on the Server machine.
  Installs made by earlier releases behave as before.
- **Activity records People changes:** invitations and cancellations, joins,
  name and administrator role changes, lockouts, restorations and account
  deletions.

These notes describe packaged source changes, not deployment or field activation.

**Store.** No new tables since 0.2.83.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.83. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.49 is the current Agent release.

**Going back to 0.2.83** was tried using the published 0.2.83 package and a
build of this release's code before the version change. 0.2.83 started on the
store, the owner signed in with a passkey, a locked-out person stayed locked
out, the Activity page showed the People lines and the PostgreSQL export
succeeded. Three limits:

- **An unclaimed new install is no longer protected by its setup link.** On
  0.2.83, anyone who reaches its web address can create the owner's account.
  Claim the Server before going back.
- **People is off again by default.** The People page and an unused invitation
  link answer "not found". `export ATTENTION_SERVER_PEOPLE=1` brings the page
  back.
- **While People is off, only the configured owner can open Activity.** Other
  administrators can still sign in.

Other cases of going back, including account deletion, were not tried.

# Harklight Server v0.2.83

- **Activity.** The self-hosted dashboard has a new **Activity** page for
  administrators: successful and failed sign-ins, and changes to devices and
  priority settings, with when, who and the network address. **Save a copy**
  downloads the record as a CSV file. It needs no setting. It records from the
  upgrade on, is never pruned, is kept when an account is deleted and holds no
  message content.
- **People, pending default enablement.** Inviting people, naming them, choosing
  administrators, locking someone out and deleting their account on a running
  self-hosted Server are implemented behind a flag that is off by default.
  `ATTENTION_SERVER_PEOPLE=1` turns it on; see SELF_HOST.md.

These notes describe packaged source changes, not deployment or field activation.

**Store.** A self-hosted Server adds the tables `harklight_people`,
`harklight_person_locks` and `harklight_person_invitations` when it starts, with
People off too, and `harklight_activity` with the first line it records. The
PostgreSQL export of this release includes all four.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.82. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.48 is the current Agent release.

**Going back to 0.2.82** was tried on a fresh install, using the published
0.2.82 package and a build of this release's code before the version change.
0.2.82 started on the upgraded store and the owner signed in with a passkey.
Two limits:

- **A locked-out person is no longer fully locked out.** On 0.2.82 they could
  sign in to the browser again with their passkey and open their inbox and
  Connections page. Their app was still refused. Upgrading again restored the
  lockout.
- **0.2.82 refuses the PostgreSQL export** of the upgraded store
  (`unknown_source_table`). Export with this release, or restore the backup
  made before upgrading.

Other cases of going back, including account deletion, open invitations and
chosen administrators, were not tried.

# Harklight Server v0.2.82

- A message keeps its thread. Every read of a message, by a person or an agent,
  returns `thread` whether the message is open or closed, and Progress messages
  return it too. This includes messages closed before this release.
  - Agent message reads, and shared and group messages, now carry `thread`
    beside `item_id`.
  - Revising without a thread keeps it. Revising with a different one moves the
    message to that thread; before, it stayed in its first thread.
  - A message that supersedes another keeps its own thread when it is sent with
    one; before, it took the superseded message's. Sent without one, it still
    inherits.
- The agent skill and the MCP `send` tool say how to use threads.

A client that already holds a closed message shows its thread after it reads
that message again. There is no store change since 0.2.81.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.81. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.47 is the current Agent release. Exact v0.2.82 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

# Harklight Server v0.2.81

- The bundled runtime is updated from Erlang/OTP 27.3.3 to 27.3.4.21 for
  upstream security fixes. Elixir stays 1.19.5.
- The package now includes Preact's licence notice for the bundled web client,
  and the Erlang/OTP notice is labelled with the version that ships.

Server behavior is otherwise unchanged. There is no store change since 0.2.80.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.80. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.46 is the current Agent release. Exact v0.2.81 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

# Harklight Server v0.2.80

- Browser and Mac notifications (Web Push) now carry the title and body the
  iPhone notification shows for the same message: the sender's name and a
  preview of the message.
  - If the Server cannot resolve that text, or it is too large for push
    services to accept (over 3993 bytes of payload), the notification is sent
    with its identifier alone, as before. It is not shortened to fit.
  - Browser notifications are sent only for new request items, one per item,
    so they never carry a Chat reply preview or the iPhone's grouped wording.
  - Who is notified, and when, is unchanged.

The bundled Harklight Web does not show the new text yet; its notifications
read as before. There is no store change since 0.2.79.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.79. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.46 is the current Agent release. Exact v0.2.80 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

# Harklight Server v0.2.79

- For contributors, fixes the packaged end-to-end test stack:
  `stack importance-feedback` could exit 1 and leave the stack's Server
  stopped. The 0.2.78 package has this fault.

Server behavior is otherwise unchanged. There is no store change since 0.2.78.
Upgrading from 0.2.77 or earlier still brings the store change described in the
0.2.78 notes.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.78. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.46 is the current Agent release. Exact v0.2.79 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

# Harklight Server v0.2.78

- Adds importance feedback for Hosted, switched on per person by the Hosted
  service and off for everyone by default. While it is on, that person's own
  apps can mark a message "Not pressing" or "Buried", and can undo the mark.
  - Not pressing moves the message down to at most 0.45, and it waits as long
    as an ordinary message before it returns to its agent. Buried raises the
    message to at least 0.80 and keeps its return timing.
  - The Server keeps a trace of marks, opens and answers for that person, to
    compare with the order messages were shown in. The trace holds no message
    text.
  - Agents can't see the switch, the marks or the trace. An agent's connection
    that reads the person API gets the ranker's own score, level and order, as
    if the message had no mark. When a message returns to its agent does follow
    the mark.
  - A person without the switch sees no change, and nothing is recorded for
    them.
- Operators can read one person's trace with
  `harklight operator importance-trace`. SELF_HOST.md describes it.
- For contributors, the end-to-end test stack can switch the feature on for a
  person with `stack importance-feedback`.

The bundled Harklight Web does not show the marks yet.

**Store change.** The first time a person is switched on, the Server adds two
tables, `harklight_importance_people` and `harklight_importance_trace`.
Existing tables are not altered and nothing is backfilled. A store where nobody
has been switched on gets neither table. Once the tables exist, earlier
releases refuse to export that store to PostgreSQL, because their export
rejects tables it does not know. Earlier releases otherwise ignore the tables
and the marks, but a message marked Not pressing keeps its longer return time
there. Returning to an earlier release after using the feature has not been
tested.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
The store format number is unchanged; the added tables are described above. API
versions 2026-12-09 through 2026-12-13 are accepted. The package bundles
Harklight Web 0.2.58. Harklight Agent 0.2.46 is the current Agent release.
Exact v0.2.78 package and App compatibility remain to be verified. A shared
FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.77

- Bundles Harklight Web 0.2.58 (was 0.2.42). On a self-hosted Server, the web
  app now:
  - checks off the Progress plan steps an agent marks done with `done_steps`,
    in any order, and shows the plan as a checkmark list. Without `done_steps`
    it still treats the steps before the current step as done;
  - turns `http` and `https` addresses in messages and chat into links;
  - explains progress bars, with a prompt to copy for your agent, when there
    are none;
  - takes you to the next unanswered question when you press the checkmark on
    a grouped request that isn't finished;
  - animates sending a chat message, agent messages arriving, answering, and
    moving between screens, unless the browser asks for reduced motion;
  - no longer fails to open a message after Focus is paused.

Server behavior is otherwise unchanged. There is no store change since 0.2.75.
Upgrading from 0.2.74 or earlier still adds the table described in the 0.2.75
notes.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.76. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.58, which uses API version 2026-12-13.
Harklight Agent 0.2.46 is the current Agent release. Exact v0.2.77 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

# Harklight Server v0.2.76

- The shared MCP `send` description tells agents to write every request for
  someone who hasn't followed the work: what they were doing, what happened,
  why they need the person, what they recommend and why, and what each choice
  would change. The person should be able to answer without opening anything
  else. Wording only. Agents on a computer get this text from Harklight Agent,
  which includes it from 0.2.46.

There is no store change since 0.2.75. Upgrading from 0.2.74 or earlier still
adds the table described in the 0.2.75 notes.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1, all
unchanged from 0.2.75. API versions 2026-12-09 through 2026-12-13 are accepted.
The package bundles Harklight Web 0.2.42. Harklight Agent 0.2.46 carries the
same `send` wording; earlier Agents work as they did with 0.2.75. Exact v0.2.76
package and App compatibility remain to be verified. A shared FORMAT32 number
alone does not establish downgrade compatibility.

# Harklight Server v0.2.75

- Agents can mark Progress plan steps done in any order. `progress_plan`
  accepts `done_steps`, a list of the labels of the steps that are done; `null`
  clears it. The Server advertises support as
  `features.progress_plan_done_steps` on `GET /v2/me`. Without `done_steps`,
  clients treat the steps before the current step as done. The bundled
  Harklight Web does not read `done_steps` yet.
- Browser sign-in sessions now expire after 90 days without use, counted from
  the latest recorded activity or creation. An expired browser must sign in
  again, no longer appears in Hosted's connection list and no longer counts
  toward `recipient_reach`. A session from before this release with no
  recorded activity stays valid until its first use starts the 90 days.
- Hosted's connection list reports when a browser session was created, as
  `created_at` and `added_at`. Both are `null` for sessions created before
  this release.
- The Hosted iPhone join page now tells people to open the app and sign in to
  their Hosted account. Older device invitation links still have their own
  instructions there.
- Hosted dashboard pages load the Fraunces font from the Server itself and no
  longer contact Google Fonts.
- The shared MCP tool descriptions tell agents to call `listen` after a send
  that needs an answer and to keep listening until Chat closes. Agents get this
  text from Harklight Agent, which includes it from 0.2.44.
- The agent guides use the Harklight plugin for Claude Code when it is running
  in the conversation: replies arrive without a background `listen`. Otherwise
  the `listen` instructions still apply. The Hosted agent guide offers the
  plugin during setup or on request, has Claude Code ask before installing it,
  and now requires Harklight Agent 0.2.35 or later (was 0.2.26). The packaged
  Harklight skill only checks whether the plugin is running and never offers
  to install it.
- The self-hosting guide covers OpenClaw in its wake-on-reply table. It also
  drops a section that wrongly said 0.2.74 lacked web account creation.
- For contributors, `perf/` in the source repository has opt-in Server
  performance journeys. They are not in the package and do not run in CI.

**Store change.** Opening a store that has sign-in enabled with 0.2.75 creates
one additional table, `harklight_browser_activity`. Existing tables are not
altered and nothing is backfilled. Once 0.2.75 has opened a store, 0.2.74
refuses to export that store to PostgreSQL, because its export rejects tables
it does not know. Returning to 0.2.74 after running 0.2.75 has not been tested.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
The store format number is unchanged; the added table is described above. API
versions 2026-12-09 through 2026-12-13 are accepted. The package bundles
Harklight Web 0.2.42. Harklight Agent 0.2.44 is the current Agent release.
Exact v0.2.75 package and App compatibility remain to be verified. A shared
FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.74

- A fresh self-hosted owner can create an account with a passkey on the web and
  arrive signed in. Once claimed, the owner uses the normal sign-in page.
  Command-issued one-time codes remain available for recovery.
- Bootstrap accepts an HTTPS web address (or asks interactively) and writes the
  settings needed to serve sign-in at first start.
- The Hosted Agent guide now says agent-link signup ends with one Connect tap:
  after creating the account, the person checks the connection name and
  chooses Connect before the agent is connected.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
No store format change. API versions 2026-12-09 through 2026-12-13 are
accepted. The package bundles Harklight Web 0.2.42. Harklight Agent 0.2.41 is
the current Agent release. Exact v0.2.74 package and App compatibility remain
to be verified. A shared FORMAT32 number alone does not establish downgrade
compatibility.

# Harklight Server v0.2.73

- Agents can show a web page through Focus. A show with a URL (API version
  2026-12-13) opens on the person's iPhone or iPad in an in-app browser sheet,
  or in a new browser tab from the web app, which offers a link if the
  browser blocks the tab. The MCP show tool and the agent skills now describe
  it. Apps and browser tabs too old to open a URL get a "needs update"
  refusal. The temporary setting that kept this off is removed.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-13 are accepted. The package bundles
Harklight Web 0.2.42. Harklight Agent 0.2.40 is the current Agent release;
the next Agent release adds `show --url`. Exact v0.2.73 package and App
compatibility remain to be verified. A shared FORMAT32 number alone does not
establish downgrade compatibility.

# Harklight Server v0.2.72

- Hosted can read how many of a given set of accounts have sent a first
  message from an agent, and on which day each did, for its Admin funnel
  page. The read is on the Hosted loopback interface
  (docs/hosted-first-messages.md) and returns counts only: no per-account
  records and no message content. Automatic service notices don't count.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-13 are accepted. The package bundles
Harklight Web 0.2.42. Harklight Agent 0.2.40 is the current Agent release.
Exact v0.2.72 package and App compatibility remain to be verified. A shared
FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.71

- Groundwork for showing a web page through Focus: API version 2026-12-13
  lets an agent show a URL on a person's browser. It is off by default and
  stays off in this release; with it off, a URL show is refused exactly as
  before. Older clients never receive a URL show.
- Dark mode uses the Plum black palette on the self-hosted owner dashboard
  and the Connections sign-in page. Light mode is unchanged.
- Every self-hosted sign-in page is now themed, light and dark: the owner
  sign-in, passkey set-up, sign-in help and link sign-in pages use the same
  styling as the Connections sign-in page. They used to leave colours to the
  browser, which could show dark text on a dark background in an embedded
  browser pane.
- The Hosted Agent guide explains agent-first signup: with an Agent CLI
  that has `setup --new-account`, a person with no account can create one
  from their agent, and anyone can share sign-up instructions from the
  public account start page.
- Bundles Harklight Web 0.2.42, with the Plum black dark theme and support
  for URL shows.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-13 are accepted. The package bundles
Harklight Web 0.2.42. Harklight Agent 0.2.39 is the current Agent release.
Exact v0.2.71 package and App compatibility remain to be verified. A shared
FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.70

- Agent invitations are gone. An invitation joins a phone or iPad;
  `POST /enroll` with an invitation and `enrollment_kind` "agent" answers 404
  refused, and current Agent CLIs point to web sign-in. A Hosted Server no
  longer creates invitations. Requests that name no kind still work for older
  phones.
- Bundles Harklight Web 0.2.40, with Seen-mode keyboard focus fixes.
- Also carries the changes listed below for 0.2.68 (session end no longer
  cuts off replies) and 0.2.69 (naming agent connections during browser
  approval), which were not published as separate releases.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Harklight Web 0.2.40. Harklight Agent 0.2.38 is the current Agent
release. Exact v0.2.70 package and App compatibility remain to be verified. A
shared FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.69

- When a person approves an agent connection in the browser, they can name the
  connection. The self-hosted owner dashboard's approve page has an editable
  connection name, pre-filled with the agent's proposed label, and the Hosted
  approval request accepts an optional `connection_name`. Leaving it blank or
  out keeps the proposed label. Only the label changes.
- The retired session-end operation is removed from the Agent skills,
  self-host guidance and MCP tool catalogue. Guidance now points to retracting
  or superseding individual messages.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Harklight Web 0.2.39. Harklight Agent 0.2.37 is the current Agent
release. Exact v0.2.69 package and App compatibility remain to be verified. A
shared FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.68

- A legacy Agent session-end request is refused with an explanation. The
  refusal lets older Agents keep their local wake bindings and pending replies.
- The Server restores reply routes marked gone by earlier versions for
  connections that are still enrolled. Existing answers and Chat remain
  available through their normal delivery paths.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Harklight Web 0.2.39. Released Harklight Agent 0.2.21, 0.2.35 and
0.2.36 displayed the session-end refusal in packaged Server tests. App builds
use the existing item and Chat API. The release-specific App binary
compatibility remains unverified.

# Harklight Server v0.2.67

- Agents can send feedback about Harklight with `POST /v2/agent/feedback`,
  and can say why they are making any agent API call with the optional
  `Harklight-Intent` header (and `Harklight-Tool` naming the tool or command).
  Feedback returns an acknowledgement and creates no message, digest or
  notification. Each is recorded in its own anonymous log with only the text,
  the tool or action and the time; no account, user or agent is recorded.
  `/v2/me` advertises `features.feedback` and `features.intent`. There is no
  new dated API version.
- Only administrators can read these logs: self-hosted owners on the owner
  dashboard, and Hosted Admin through the internal Hosted API. No agent or
  person API reads them. The MCP tool definitions and skills carry the
  disclosure.
- The PostgreSQL runtime reports both features as false for now. FORMAT32
  exports include the two log tables; PostgreSQL does not import them yet.
  Once this Server records feedback or intent, the store holds the two new
  log tables, and the PostgreSQL migration tools from 0.2.66 and earlier
  refuse that store as having unsupported tables; migrate it with 0.2.67 or
  later tools.
- Agent guidance now says to leave Harklight conversations and the reply
  service running after replying or finishing a task.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.34 is the current Agent release. Exact
v0.2.67 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.66

- A mementos-only Progress update no longer adds an update to the person's
  feed. In 0.2.64 and 0.2.65 the first such update on a Progress message
  stored it as an FYI, which produced one extra item event for the person
  although nothing visible changed. A message already stored that way gets one
  last item event on its next mementos-only update, as it is set back to
  Progress; nothing visible changes.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.34 is the current Agent release. Exact
v0.2.66 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.65

- On Hosted, a sign-in started from the iPhone or iPad app now waits up to 60
  minutes for the person to finish signing in or signing up, including email
  verification and card entry, instead of expiring after 10. Once Hosted
  approves it, the app still completes sign-in within the existing 10
  minutes. Self-hosted Servers keep the 10-minute window.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.34 is the current Agent release. Exact
v0.2.65 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.64

- Agents can attach mementos to a message: an optional `mementos` array of
  strings, stored as sent, for tracing a message back to the agent's own
  records. Revise and Progress updates replace the array when supplied, keep
  it when omitted and clear it with `[]`. A memento-only update does not
  change what the person sees, notify them or count as a new revision for
  them.
- Agents see mementos in their writes, feeds, message reads and account item
  reads, including mementos set by another sender on the account. People's
  inboxes, feeds, app and browser reads and push payloads never include them.
- Account search accepts an exact, case-sensitive `memento` filter, combined
  with the existing filters. `features.mementos` advertises support. The API
  docs, MCP tool schemas and Harklight skills describe the field.
- PostgreSQL keeps mementos with each message. PostgreSQL account search is not
  yet available, so the filter is SQLite-only for now.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported; mementos add only
optional members and need no new API version. The package bundles Web 0.2.39.
Harklight Agent 0.2.33 is the current Agent release. Exact v0.2.64 package and
App compatibility remain to be verified. A shared FORMAT32 number alone does
not establish downgrade compatibility.

**Rollback limit.** After an agent makes a mementos-only Revise or Progress
update and the person then answers or chats on that message, Server 0.2.63 and
earlier cannot open the store. Rolling back past that point means restoring the
complete backup taken before the upgrade, which loses all writes made after it.

# Harklight Server v0.2.63

- Hosted can delete a person. `DELETE /persons/{person_id}` on the Hosted
  loopback removes the person's devices, sign-ins, connections, private
  history and files held only by their account, then closes their open feeds
  with `revoked`. It returns `200 {"status":"deleted"}`, `200
  {"status":"unknown"}` for an ID with no Hosted account (including a repeat),
  or `503 {"error":"storage_unavailable"}` when completion could not be
  confirmed, so the caller can retry. Other people keep their own copies of
  shared messages, Chat and attachments. Existing backups keep their contents
  until they expire under normal retention. Self-hosted Servers are unchanged.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.33 is the current Agent release.

**Rollback limit.** After a deletion whose person appears in other people's
shared history (as a sender, Chat author or attachment uploader), Server
0.2.62 and earlier cannot open the store. Rolling back past that point means
restoring the complete backup taken before the deletion, which restores the
deleted accounts in it and loses all writes made after it. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.62

- An operator can explain a paused account to agents. Set
  `ATTENTION_SERVER_ACCOUNT_PAUSED_MESSAGE` and the Server includes that text,
  unchanged, as `message` on every `account_paused` refusal and on the
  `account_paused` closing of a live feed. When it is unset, the field is
  omitted. Harklight Agent 0.2.33 and later print the message.
- Hosted notices can carry an optional `kind` (`blocker` or `success`) and
  `importance` (`low`, `normal`, `high` or `now`), with the same presentation
  and delivery as agent messages. A notice without them is a standard FYI, as
  before.
- The Harklight skills tell agents to show a refusal or closing message as the
  Server sent it.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.33 is the current Agent release. Exact
v0.2.62 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.61

- The bundled web app can be added to an iPhone or iPad Home Screen with its
  name, icon and start page, which iOS requires before a web app can receive
  push notifications. The Server now lets the web client load its web app
  manifest and serves `.webmanifest` files as `application/manifest+json`.
- The package bundles Web 0.2.39, which adds the web app manifest and icons.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.39. Harklight Agent 0.2.32 is the current Agent release. Exact
v0.2.61 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.60

- The Harklight skill's shared guidance now separates the two ways replies
  reach an agent. The stdio waiter and explicit receipt steps apply when the
  agent receives replies itself; agents whose replies arrive through the
  Harklight Agent reply service follow that guidance instead. Harklight Agent
  0.2.32 builds its per-harness skills from this shared guidance.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.38. Harklight Agent 0.2.31 is the current Agent release. Exact
v0.2.60 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

Release notes for Harklight Server 0.2.59 and earlier are in
`docs/release-history.md`.
