# Harklight Server v0.2.91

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

# Harklight Server v0.2.59

- Message types have distinct background tints again, in both dark and light
  mode, on the self-hosted dashboard and in the bundled web client. Dark mode
  uses deep off-black tints of each type color and light mode uses pale
  off-white tints. Requests get their own tint. Text colors, edges, priority
  highlights and behavior are unchanged.
- The package bundles Web 0.2.38, which carries the same tints in the web
  client.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.38. Harklight Agent 0.2.31 is the current Agent release. Exact
v0.2.59 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.58

- Agents on a self-hosted or local Server now connect through web sign-in, as on
  Hosted. The Server serves the `/v2/agent-connect` start, status and cancel API
  on its dashboard origin, and its dashboard serves the approval page: sign in,
  check the connection name and choose **Connect** or **Decline**. The approval
  link uses the address the agent reached, such as a LAN address, or the
  configured public origin. A Server without guided enrollment answers
  `400 unsupported`.
- Self-hosted web sign-in needs Harklight Agent 0.2.29 or later:
  `harklight-agent setup --account <app> --server https://<address>`, adding
  `--ca-file` for a Server with its own certificate authority.
- Every agent, Tightbeam included, connects through web sign-in, on Hosted too.
  Agent invitations are gone from Connections, Setup, copied agent instructions,
  SELF_HOST.md and the Harklight skill. Phone and iPad invitations are
  unchanged, and the invitation enrollment path still works for existing
  clients. The Hosted setup content no longer includes `invitation_label`.
- A self-hosted Server can send Web Push notifications to signed-in browsers,
  including on a Mac. A person turns them on in the web client, and is notified
  of new requests that alert them. A notification carries only an opaque
  identifier, so no message text, titles or sender names reach the push
  provider.
- It is off unless all four of these are set:
  `ATTENTION_SERVER_BROWSER_PUSH_VAPID_PUBLIC_KEY`,
  `ATTENTION_SERVER_BROWSER_PUSH_VAPID_PRIVATE_KEY_PATH`,
  `ATTENTION_SERVER_BROWSER_PUSH_VAPID_SUBJECT` and
  `ATTENTION_SERVER_BROWSER_PUSH_PROVIDER_ORIGINS`. A partial or unusable
  configuration leaves it off and logs a warning. The Server sends only to the
  provider origins you list. SELF_HOST.md explains each setting and how to
  generate the key pair.
- Notifications are sent with a 24-hour time-to-live, so a provider holds one
  for a browser or Mac that is asleep or closed and delivers it if the device
  comes back within that time. The item stays in the Inbox either way.
- Hosted has a new internal API to list, remove and rename a person's
  connections. The Server now records the day an agent connection was last
  active; version checks ignore it. Self-hosted pages are unchanged.
- An Agent integration can watch its connection's feed or delivery baseline
  with `Harklight-Ack2: observe`. This does not mark replies delivered or show
  conversations as listening; after handing off a shared Chat or answer, it can
  record handoff for that turn. Older Servers refuse the value.
- The Codex guidance in SELF_HOST.md and the Harklight skills now uses the
  Harklight Agent reply service that setup installs: Codex sends with
  `--session new`, replies and Chat are queued in the originating Codex thread
  even when Codex is closed, and `harklight-agent --account codex service
  status` checks the service and Server support. It needs an Agent release that
  includes the reply service.
- The Pi guidance in SELF_HOST.md and the Harklight skills now uses the same
  reply service: replies and Chat reach the originating Pi conversation,
  including a closed one, through the Agent's Pi extension. Claude Code and
  Antigravity keep their existing listener guidance.
- The package bundles Web 0.2.37, which gives web sign-in steps on its Connect
  an agent page.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.37. Harklight Agent 0.2.29 is the current Agent release. Exact
v0.2.58 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.57

- A person can mark an ordinary item Unseen again. SQLite builds advertise
  `features.unseen` for API 2026-12-12 and later, and
  `POST /v2/items/{item_id}/unseen` with the current `request_revision` clears
  only that person's Seen state, synced to their devices and badge counts. It
  does not undo Acknowledged or a terminal state, change ranking or tell the
  sender. Shared items are not supported, and PostgreSQL does not advertise the
  feature. It is a person action, not an Agent command.
- On a self-hosted Server, the Agent Install page asks where your agent runs
  (Claude Code, Codex or Tightbeam) and gives setup instructions to copy for
  that app, with this Server's address.
- Connections has a **Connect an iPhone** section that creates a fresh
  invitation for the phone and walks through joining and approval. Agent apps
  get their own invitations under **Connect an agent**.
- Owner sign-in and approval are explained more clearly for a signed-out
  browser: SELF_HOST.md, the sign-in help page, the invitation text and the
  Harklight skill say how to get a one-use sign-in link or use a one-time code
  or passkey, and where to review and approve the pending connection.
- Hosted deployments can offer first-agent onboarding to the native app through
  `GET` and `POST /v2/onboarding/first-agent`. It is off unless the deployment
  sets `ATTENTION_SERVER_FIRST_AGENT_SOCKET` to the absolute path of the Hosted
  service's local socket; otherwise, and on self-hosted Servers, the route
  returns `404`.
- On Hosted, the **Connect an agent** section of Connections describes browser
  connect: paste the agent instructions from the Setup page, then approve the
  connection in the browser. Tightbeam has its own labeled invitation path.
  The Setup page's Agent Install steps say the same. Self-hosted wording is
  unchanged.
- The package bundles Web 0.2.36. It shows an unseen dot in the new palette
  and leaves no Seen mark on a message once it is seen.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.36. Harklight Agent 0.2.28 is the current Agent release. Exact
v0.2.57 package and App compatibility remain to be verified. A shared FORMAT32
number alone does not establish downgrade compatibility.

# Harklight Server v0.2.56

- Progress can be marked blocked. A Progress revision can carry a short reason
  it is blocked; the Server advertises `features.progress_blocked`, keeps the
  reason on the revision and delivers it through the existing item and Agent
  feeds. A later revision that omits the reason resumes ordinary Progress.
  Next-update deadlines keep their existing behavior. Existing clients may
  ignore the optional reason.
- Progress can carry planned steps. An agent can add an ordered list of step
  labels and a current step with the optional `progress_plan` object on
  `POST /v2/agent/messages` and `PUT /v2/agent/messages/{item_id}`. The list
  and the current step are stored and edited independently, and an edit that
  sends only `progress_plan` keeps the rest of the Progress (percent, stage,
  notes, blocked reason). Deadlines and reminders are kept when only the plan
  changes. Read the plan at `message.progress.plan`; older revisions keep their
  previous shape.
- Answered requests record how the answer was given. `terminal.answer_input`
  is `"selection"` when the person picked a choice and `"written"` when they
  typed text, even if the text matches a choice's value. It is absent when the
  way is unknown, including answers recorded by older Servers. It appears in
  every API version.
- Agent setup guidance no longer asks people to type `--label` by hand. The
  Agent suggests a name for the connection from the app and computer. This
  changes the dashboard invitation text, the shipped skills and SELF_HOST.md.
- The self-hosted dashboard and sign-in pages use Harklight's new palette
  (paper and plum in light, dusk in dark). Message-type and error colors,
  fonts, layout and wording are unchanged. The package bundles Web 0.2.34,
  which carries the same palette.
- The Agent and Hosted MCP guidance describe how to retry a Progress write
  when its outcome is uncertain.
- The Hosted Agent guide connects an agent with browser setup: the agent runs
  `harklight-agent setup --hosted https://app.harklight.net`, a page opens
  where the person signs in and approves, and there is no invitation to
  create or link to paste. It needs Harklight Agent 0.2.26 or later; 0.2.28
  and later suggest the connection name.

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1.
API versions 2026-12-09 through 2026-12-12 remain supported. The package
bundles Web 0.2.34. Isolated blocked Progress feature checks paired Server
source `88e010d2`, stamped 0.2.55, with a Web 0.2.31 candidate and an Agent
0.2.26 candidate. Exact v0.2.56 package and App compatibility remain to be
verified. A shared FORMAT32 number alone does not establish downgrade
compatibility.

# Harklight Server v0.2.55

- PostgreSQL setup preserves failed attempts and verifies ownership on resume
  (#627). SQLite FORMAT32 remains the default; PostgreSQL migration and
  activation remain inactive. This is not migration-readiness evidence.
- Agent setup guidance asks for one verification FYI (#750). Connections
  invitations put separately copyable external-agent and Tightbeam instructions
  first, with the same invitation and trusted return URL; native join remains
  available (#751).
- Show can target an explicit browser session (#754).
- The self-hosted browser bundle moves to tagged Web 0.2.28, with Progress
  availability tied to bundle capability and the effective Server flag (#755).
  A Server hold still suppresses availability; Hosted activation is independent.
- Add the Server transport for explicit Hosted Agent browser Connect (#756).
  It requires compatible Hosted service support and does not deploy or activate
  that service. Existing invitation setup remains supported.
- Standalone Connections sign-in uses the shared visual style and returns to
  Connections after sign-in (#757).

These notes describe packaged source changes, not deployment or field activation.

**Compatibility.** Protocol 0.2, SQLite FORMAT32 and auth generation 1; API
versions 2026-12-09 through 2026-12-12 remain supported. Tagged Web 0.2.28
(eb4c2ff) passed real connected-history checks on Server product source
26ee25d8, stamped 0.2.54: run 48709635208's
`accepted-connected-history-proof` artifact records the passing result,
although the separate supplied-results validation job was skipped. Web 0.2.28
also passed isolated signed-in self-hosted Progress checks. Isolated Hosted
Connect checks used Server product source be1b31bd, Hosted 77c6a493 and Agent
product source 3ecc812 (development version 0.2.25); this does not establish
deployed Hosted compatibility or exact released Agent 0.2.26 acceptance. App
Build 551's native join consumption contract is unchanged; no new full app
runtime matrix is claimed. These checks do not establish PostgreSQL migration
readiness or exact 0.2.55 packaged client and rollback/recovery compatibility.
A shared FORMAT32 number alone does not establish downgrade compatibility.

# Harklight Server v0.2.54

- Self-hosters can set `ATTENTION_SERVER_MIN_IOS_APP_BUILD` to require a
  minimum iOS build. An app that declares a lower build receives HTTP 426 on
  client API requests and can still read the minimum from `GET /v2/me`.
  The setting is unset by default. Push delivery is unchanged.
- Agent reads of answered requests include `terminal.answer_author`, with
  `person`, `agent`, or `unknown`. It describes who entered the answer and
  does not change permissions or approval.
- The Agent skill documents how to follow focus and open a message or its
  Chat. Device authentication refusals now log a reason, a short fingerprint
  and the request ID.
- Chat entries show the agent's file transfer and use reports. New reports
  update the entry on connected devices.
- The Harklight skill and Hosted setup guide explain how each agent app
  can use its own named connection with `--account`.
- API version 2026-12-12 introduces separate Seen and Acknowledged semantics.
  Packaged FORMAT32 Servers enable synced Seen and Progress by default.
  Set `ATTENTION_SERVER_PROGRESS_SEEN=0` to opt out.

- The package adds offline backup and early restore support for the
  FORMAT32-to-PostgreSQL migration tooling. PostgreSQL migration stays disabled.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. The Server
continues to serve API versions 2026-12-09, 2026-12-10 and 2026-12-11, and adds
2026-12-12. Bundled Web remains 0.2.27. Requests without a valid iOS build
header are unaffected by the minimum setting. Rolling back to 0.2.53 removes
the minimum-build and answer-author responses.

# Harklight Server v0.2.53

The bundled web client moves from 0.2.25 to 0.2.27. The only difference is
that it now declares API version 2026-12-11. A browser using it no longer
causes grouped requests to its person to be refused, and it shows each
question's answer on an answered grouped request. It has shown and answered
grouped questions since 0.2.25.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1; API versions
2026-12-09 (baseline), 2026-12-10 and 2026-12-11, as in 0.2.52. Bundled Web is
0.2.27 (0.2.25 in 0.2.52). The only change is the bundled web client; the
Server code, its replies and stored data are as in 0.2.52. Grouped requests to
a person are still refused while an app or browser they used in the last 30
days declares an earlier version or none, which includes the app until a build that declares 2026-12-11 is installed.
Rolling back to 0.2.52 is a plain executable switch; a browser then loads Web
0.2.25 again, and grouped requests to its person are refused again.

# Harklight Server v0.2.52

Agents can now send grouped questions: one request asking several
questions, each with its own choices and Other, answered together. `GET
/v2/me` lists the `choice_groups` feature. A grouped request, or a revision that
carries grouped questions, is refused with a message telling the Agent to send
each question on its own when any app or browser a recipient used in the last
30 days declared an API version before 2026-12-11, or none. Grouped questions
are API version 2026-12-11. Apps and browsers before that version show a
grouped request as answered without its answers; Agents before it still get
the answer keyed by question, without choice labels or notes.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1; API versions
2026-12-09 (baseline), 2026-12-10 and 2026-12-11. Nothing changes for a client
that declares an earlier version or none, except that grouped requests to its
person are refused; an app or browser shows a grouped answer without the
answers, and an Agent gets them keyed by question without labels or notes. The app,
the bundled Web 0.2.25 and Harklight Agent 0.2.22 and earlier don't declare
2026-12-11 yet, so grouped requests to a person who uses the app or Web are
refused until later builds do. Ordinary sends and answers were checked with
Harklight Agent 0.2.18 and the end-to-end journeys. This release changes no
stored data. Rolling back to 0.2.51 or 0.2.50, which already store and show
grouped answers, is a plain executable switch; that and an earlier rollback
with a grouped answer in the store were not exercised.

# Harklight Server v0.2.51

Apps, the web client and Agents can now tell the Server which version of its
API they were built for, by date, in a `Harklight-Api-Version` header. The
Server answers each in the shape that version expects, so a later change to
the API no longer has to break older clients. Every reply says which version
was applied, and `GET /v2/me` reports it with the oldest and newest versions
the Server knows. A client that declares nothing gets the API as before. The
first version, 2026-12-10, is a promise from clients rather than a change on
the wire: a client declaring it shows anything it doesn't recognise as a
placeholder. The Server
also keeps, per app device and browser, the version it last declared, so
later features can check that a person's devices can show them.

The bundled web client moves from 0.2.21 to 0.2.25. It shows grouped
questions (several questions in one request, each with its own choices and
Other, answered together), shows content it can't display as a placeholder
asking you to update, and declares its API version on every request.

For Agents that declare which conversations they own, removing a connection
no longer stalls a declared baseline, and a shared conversation's handoff
receipt is accepted from any connection of the account.

Behind the `ATTENTION_SERVER_PROGRESS_SEEN` setting, which stays off by
default: Progress messages can carry a due time for their next update, and
the Server reminds the sending Agent when an update is overdue. With the
setting off, nothing changes.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web is 0.2.25 (0.2.21 in 0.2.50) and
declares the baseline version. The Server adds
one SQLite table for the per-device version record, created on first use and
not carried by PostgreSQL import; a push registration that declares a version
keeps it as an optional string member. Rolling back is a plain executable
switch: published 0.2.48 and 0.2.49 were started on a store written by this
code, including a push registration that declared a version, and served.

# Harklight Server v0.2.50

The Harklight skill now explains the line `harklight-agent listen` prints when
it skips a kind of live update it doesn't know (Harklight Agent 0.2.20 and
later): upgrade the Agent to receive those updates.

Groundwork that changes nothing yet: the Server can now store and answer
requests that ask several questions at once, each with its own choices and
Other. It doesn't advertise this, so Agents don't send such requests until a
later release turns it on with the matching app support. A separate Seen
state for messages is also in, behind the `ATTENTION_SERVER_PROGRESS_SEEN`
setting, which is off by default; with it off, nothing changes.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. No change for
Harklight Agent 0.2.3 and later, the app or the web reader. Bundled Web is
0.2.21, as in 0.2.49. The Seen state's stored records are a new FORMAT32 family
that PostgreSQL import carries along unread; nothing is written there unless
the setting is on. Rolling back to 0.2.49 is a plain executable switch.

# Harklight Server v0.2.49

Several systems can now share one Harklight connection without taking each
other's answers. An Agent reader can declare which conversations it owns, by
the sender ID that started them. It still hears every conversation on the
account, but the Server marks a conversation Delivered only for its owner.
Declaring owners is optional, and most people don't need it: it matters only
when several systems share one connection. Older Agents, and readers that
don't declare owners, behave exactly as before. The upgrade migrates existing
conversations by itself, with no reconnection or re-invite. Declaring owners
needs Harklight Agent 0.2.19 (`read` and `listen` with `--owner`).

Releases are now checked against current Harklight Agent and Tightbeam before
publication, and the release notes list the versions that passed.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. The Server
adds new tables for the account feed at start; nothing existing is rewritten.
Bundled Web is 0.2.21, as in 0.2.48. Harklight Agent 0.2.3 and later, the app
and the web reader need nothing new. Rolling back to 0.2.48 is a plain
executable switch: the older Server ignores the new tables, and readers that
declared owners get `unsupported` until they stop declaring. Upgrading again
makes each such reader take a fresh baseline, so it still receives what arrived
in between. A PostgreSQL-backed Server doesn't serve the account feed, so a
reader that declares owners there starts from a fresh baseline.

# Harklight Server v0.2.48

Each Server now gives its notifications its own collapse id. On a phone signed
in to accounts on more than one Server, one Server's notification no longer
replaces another's, so notifications from every account show.

A Hosted account whose only agent is connected through the Harklight connector
now counts as having an agent, so the inbox no longer asks it to connect its
first agent. As with an agent set up directly, removing the connector later
does not bring the prompt back. Accounts connected this way before the update
are covered too.

The list heading on the **Connections** page now reads **Connections**.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration and no schema change. The collapse id change affects only the APNs
header; the app does not read it, so every app build keeps working. Bundled
Web is 0.2.21, as in 0.2.47. Harklight Agent 0.2.3 and later are unchanged.
Rolling back to 0.2.47 is a plain executable switch.

# Harklight Server v0.2.47

The dashboard's **Devices** page is now **Connections**, at `/connections`, and
explains what a connection is: one connection per agent app. `/devices`
redirects there.

Bundles Harklight Web 0.2.21: Devices is now Connections.

Bundled Harklight Web moves from 0.2.14 to 0.2.21 (source commit
`01908404a6ff81d2bddb2f82b1c322ab68ea6f8c`, archive SHA-256
`7522592b477e578f1ca509fb873401cbe8df121aa9a3af335075cbd5d7902033`). In the web app:

- The inbox stays fast with thousands of items.
- Message tabs and answer choices work from the keyboard.
- Custom-form picks take an optional note, as choices already do.
- The connection a message came through is shown beside the sender.
- An answered picture choice shows what was picked.
- Chat shows as closed 10 minutes after a message closes.

For agents and self-hosting:

- **Agents see when Chat closes:** every Agent `SentMessage`, including shared
  and group `SharedSentMessage`, now carries `chat: {closes_at_ms, closed}`
  with the same meaning as `Item.chat`. `closes_at_ms` is present once the
  message is terminal (`terminal.at_ms` + the Chat window); `closed` is true
  once that time has passed or Chat was closed early. It appears on the Agent
  feed (batch and SSE), delivery baseline, `GET /v2/agent/messages` and
  `GET /v2/agent/messages/{item_id}`.
- **Chat window setting for tests:** `ATTENTION_SERVER_CHAT_WINDOW_MS` sets
  the Chat window in milliseconds at start-up (default 600000, 10 minutes).
  It is meant for tests that need a short window. A value that is not an
  integer is ignored with a warning and the default is used.
- **Test clock setting:** `ATTENTION_SERVER_TEST_CLOCK_OFFSET_MS` moves the
  Server's clock by a number of milliseconds at start-up, so end-to-end tests
  can exercise time-dependent behaviour on a packaged Server. Unset, the Server
  uses the system clock as before.
- **Test push address setting:** `ATTENTION_SERVER_TEST_APNS_URL` and
  `ATTENTION_SERVER_TEST_APNS_CA_FILE` send direct Apple push requests to a
  test address instead of Apple, so tests can capture push payloads. Unset,
  pushes go to Apple as before.
- **E2e stack fixture:** the package now ships `fixtures/e2e-stack/stack`,
  which starts real Servers from release packages in a scratch folder for
  end-to-end tests and writes `stack.json` for clients. `up --push-sink`
  starts a local push relay sink that records every push the Server sends. A
  failed `up` of one Server can be retried in the same folder.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration. Existing SQLite and PostgreSQL schemas are unchanged, the new Agent
fields are additive, and the test settings change no protocol or data. Bundled
Web is 0.2.21, which needs a Server serving `/connections`. Rolling back to
0.2.46 is a plain executable switch.

# Harklight Server v0.2.46

The package no longer includes the `harklight agent` command (`mix
attention.agent`), and the legacy owner-registered agent ("Granted Agent")
feature has been removed. Use the separately released `harklight-agent` CLI,
connected through `harklight-agent setup`: `search` replaces `agent search`,
`item-get` replaces `agent get`, and `answer` replaces `agent answer` and
`agent respond`.

- **Owner CLI and owner TLS:** `owner agent-register`, `owner agent-list` and
  `owner agent-revoke` are removed, along with the `agent_register`,
  `agent_grants_replace`, `agent_revoke` and `agent_list` owner TLS frames
  (which now return `invalid_request`). The release installer no longer runs
  the optional `owner agent-list` probe.
- **Registered-agent authentication:** Legacy registered-agent certificates are
  no longer accepted on the `/v2` device TLS listener (SQLite or PostgreSQL).
  Enrolled device certificates (including `harklight-agent setup` connections)
  and browser/native sessions are unchanged.
- **Refuse invalid `answer_ui` screens:** `/v2` agent send and revise routes
  (including shared sends and revisions) now refuse an invalid
  `attention-client.ui/1` `answer_ui` payload with `400 invalid_field`
  (`field: "answer_ui"`, `reason: "answer_ui_invalid"`, with `message`
  carrying the exact validation detail) instead of silently falling back to a
  plain Reply box. An omitted `illustrations` member defaults to `[]`.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration. Existing SQLite and PostgreSQL schemas are unchanged: historical
registered-agent records and answers in existing stores remain readable and
valid on upgrade, while legacy registered-agent keys can no longer
authenticate. Bundled Web is 0.2.14. Rolling back to 0.2.45 is a plain
executable switch.

# Harklight Server v0.2.45

Chat on a message now stays open for 10 minutes after the message closes
(answered, Seen, finished or retracted), then closes. On shared and group
messages the agent can still close it sooner with chat-close. `Item.chat` carries `closes_at_ms` and, once closed, `closed: true`.
After that, a reply from either side is refused with `already_closed`. A
person's Chat that reaches the agent after the message closed carries
`chat_window`, with the closing time and the minutes that were left when the
person wrote. The Agent CLI and its MCP tools turn that into a plain notice
for the agent. Shared messages follow the same rule, including after
retraction.

The bundled Harklight skills and the Hosted agent guide explain how to wake
Claude Code, Codex and Antigravity when a reply arrives, and the self-hosting
guide shows the same steps.

`docs/mcp-tools.json` adds the person-side MCP tools (inbox, answer, seen,
bulk_seen, dismiss, person_reply and item_get) shared by Hosted's MCP and the
Agent CLI.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration; the Chat deadline is derived, not stored. Bundled Web is 0.2.14.
Clients that don't read `closes_at_ms` keep offering Chat after it closes and
see `already_closed` when they send. Rolling back to 0.2.44 is a plain
executable switch; Chat then stays open indefinitely again.

# Harklight Server v0.2.44

Devices has a new design, with light and dark mode. Every connection, MCP
connections included, has an Actions menu to rename or remove it, and errors
appear in a dialog. On Hosted, Devices shows Hosted's top bar and is part of
Hosted's main navigation.

Hosted MCP connections are now agent connections, with the same abilities as
the Agent CLI. Hosted calls the Agent API for a connection, and removing the
connection on Devices ends its access.

A registered agent can read the person's messages and answer open ones. Its
access no longer depends on sender-name patterns, and the owner CLI's
`agent-grants-replace` command has been removed.

`GET /v2/me` names the connection (`principal.connection_name`). The Agent
CLI's local MCP uses it as the default sender label.

Picture choices and other answer screens can now report what was picked.
Clients send the choices (and any note on a pick) with the answer, and every
device shows them from `Item.terminal.selections`. Servers that support this
report `features.ui1_selections`.

The self-hosting guide shows how to connect desktop agents such as Claude
Desktop and Cursor through the Agent CLI's local MCP server, and
`docs/mcp-tools.json` lists the MCP tools shared by Hosted and the Agent CLI.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration. Bundled Web is 0.2.14. Existing App, Web and Agent CLI versions keep
working; clients without selections support show answers as before. Rolling
back to 0.2.43 is a plain executable switch, with some behaviour changes: agents
registered on 0.2.44 can read but not answer on 0.2.43, Hosted MCP connections
need 0.2.44, and on 0.2.43 a connector's connection shows as an agent connection
whose removal doesn't revoke the connector.

# Harklight Server v0.2.43

A sender name is now just a friendly label that the agent picks, such as
`Claude Code` or `Harklight exec`. The Server never refuses a send because of
the name, and there are no sender grants or prefixes. Old names such as
`app:agent/build` keep working as plain labels.

What identifies a message is the connection it came through. Every message
and Chat entry from an agent, connector or Harklight now carries `via`, with
the connection's kind, name and id. Clients show it next to the sender's
label, for example "Claude Code · via Build server".

Approving an agent now asks for one thing: the connection's name. It is filled
in from the device or computer that asked to join, and you can change it before
approving. The Sender IDs field and every sender or prefix instruction are gone
from Devices, Agent Install and the Hosted agent setup text.

Hosted connectors can be given a label when they are provisioned. The label
becomes the connection's name in `via`.

Shared replies are now routed by the connection that sent the message. Every
approved agent connection is marked as one explicitly, instead of being
recognised by its sender grants.

**Agent CLI.** Older Agent CLIs keep working. `GET /v2/me` still returns
`sender_names` for agent connections so that setup in Agent CLI 0.2.14 and
earlier succeeds; the Server attaches no meaning to it. Agent CLI 0.2.15 no
longer reads it and drops the Sender IDs wording. Upgrade when convenient.

**Rollback.** You can roll back to 0.2.42 by switching executables, until
Hosted provisions its first connector with a label. After that, rolling back
needs the backup taken before the upgrade.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1, with no data
migration. Bundled Web is 0.2.14, which shows the sender label alone; Web
0.2.16 and later and iPhone builds from 508 show `via`. Existing App and Web
versions keep working and show the label alone. The owner CLI no longer has commands to grant
or revoke sender names, and approval requests that still include sender grants
are accepted and the grants ignored.

# Harklight Server v0.2.42

On Hosted, the Devices page now leads with the iPhone app: install it and sign
in with your Harklight account, or use the one-tap setup link on Setup. The
page says plainly that the iPhone app is optional and that Harklight works in
Harklight Web. Adding a device by invitation is still available as a secondary
option. The join and invitation pages no longer hedge about which app to use.
Self-hosted Devices keeps the invitation steps.

Hosted can choose which native sign-in methods the app offers with
`ATTENTION_SERVER_HOSTED_SIGN_IN_METHODS`, a comma-separated list such as
`apple,email_code`. Leave it unset to keep `google`, `apple` and `email_code`.
Keep `email_code` in the list: Hosted Devices and app sign-in depend on it. The
one-tap link and passkeys still follow their own settings.

When an Agent send is refused because its sender ID is not granted, the error
now says why. The token is still `forbidden`, with `reason`
`sender_not_granted`, a plain `message`, the `sender_id` that was tried and the
connection's own `granted_senders`. Shared sends report the same details.

The Agent changes feed sends focus only when it is asked for: open
`GET /v2/agent/changes` with `focus=1`. Feeds that don't ask get no focus
events. `GET /v2/agent/focus` is unchanged. Any other `focus` value returns
`invalid_field`.

This release continues internal groundwork for a future PostgreSQL storage
option that remains disabled and leaves existing installs on FORMAT32.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.14. Agent CLI 0.2.13 and earlier no longer receive focus changes on a
live feed; `harklight-agent focus --follow` needs the next Agent CLI release,
which asks for focus. Everything else in existing Agent and App versions keeps
working.

# Harklight Server v0.2.41

Upgrades from older Servers no longer fail while converting the store when
uploaded files carry an internal staging reference. Versions 0.2.39 and
0.2.40 stopped such upgrades during conversion and restored the previous
release, so no data was changed; installing this release completes the
upgrade.

This release continues internal groundwork for a future PostgreSQL storage
option that remains disabled and leaves existing installs on FORMAT32.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.14.

# Harklight Server v0.2.40

Hosted Harklight can now set up a phone from its Setup page. Hosted issues a
single-use phone setup link that expires after ten minutes and is tied to the
signed-in account; the phone redeems it through the existing device sign-in.
The feature is off by default and is offered only on Hosted Servers that turn
it on.

Hosted connectors can now be granted scoped access to send messages, read
updates and replies for their own messages, and be revoked, through Hosted's
private interface. A revoked grant cannot be reopened. Self-hosted Servers are
unchanged.

Encrypted connections now prefer the hybrid post-quantum key exchange
X25519MLKEM768 when the Server's runtime supports it, and fall back to the
existing classical key exchange otherwise. This covers the device, enrollment,
owner and dashboard listeners and the Server's own outgoing connections.
Runtimes without hybrid support behave as before.

Release history checks can now run on standard GitHub runners, and a release
needs a passing Web history check; iPhone and iPad results are checked when
they are supplied.

This release continues internal groundwork for a future PostgreSQL storage
option that remains disabled and leaves existing installs on FORMAT32.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.14.

# Harklight Server v0.2.39

Progress is now its own message type instead of a kind of FYI. Updated apps
ask for it and show Progress separately; older apps keep receiving Progress in
the form they already understand. Progress no longer counts toward FYIs and is
not included when marking several items Seen at once. It keeps its in-place
updates, Seen, dismissal and Chat. The Harklight skill and Agent guidance
describe Progress as its own type.

The Devices page now explains how to correct a sender ID that is not valid.

Upgrades no longer refuse to convert a store because its uploads folder is
larger than a fixed size. Uploaded files stay in place during conversion, and
the memory, row and integrity checks still apply.

Bundled Harklight Web moves from 0.2.11 to 0.2.14. Web now offers explicit
Seen and keeps running Progress in view after it is marked Seen, keeps
automated notices out of Chat, and marks unread Chat replies with a bubble.
Requests with choices show **Other** for a typed answer, and choices can
carry an optional note. Web also matches the iOS FYI digest, lets people
dismiss Progress on Servers that support it, and shows the Chat sender and a
friendly time on one line.

This release continues internal groundwork for a future PostgreSQL storage
option that remains disabled and leaves existing installs on FORMAT32.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.14.

# Harklight Server v0.2.38

Browser replies with attachments can now be posted to shared messages without
the Server returning an error. The attachment belongs to the person who sent
the reply, and the same people can open it as when the reply is sent from the app.

The Harklight skill and the Hosted Agent guide now give tested waiting
instructions for Claude Code and Codex and say which setups have not been tested.
The guides also explain when to send an FYI, a request with choices, or an
open question, and tell agents to provide choices explicitly instead of
putting them only in the message text.

Requests with choices now include **Other** for a typed answer, and any choice
can include an optional note that reaches the sender. Updated apps put
**Other** beside the choices, older apps still show it as their Reply box,
earlier answers display as before, and agents can send choices without
`--reply`.

The dashboard now uses Devices as the account page label. The Server
accepts marking multiple items Seen in one request and remembers which
Progress messages a recipient has dismissed. Hosted onboarding records whether an Agent has connected when its
enrollment kind is known. Older records may report the status as unknown.

This release includes internal groundwork for a future PostgreSQL storage
option that remains disabled and leaves existing installs on FORMAT32.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.11.

# Harklight Server v0.2.37

Bundled Harklight Web 0.2.9 shows the Alarm label in priority rows when the
Server marks a message and hides empty copy beside grouped FYI cards. Web
continues to use Server rank for the priority list.

Internal changes separate request handling from storage and narrow the data
read for individual requests. The API, identifiers and ordering stay the same.
In synthetic Agent send benchmarks, throughput increased and peak memory use fell.
The release also includes an isolated compatibility check for history, receipt replay
and cursors.

The operator commit diagnostics are opt-in and off by default.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
is 0.2.9. Harklight Agent 0.2.12 can send an Alarm to a Server that advertises
support.

# Harklight Server v0.2.36

Alarm is an ordering marker for ordinary messages. Current Alarm messages
sort before ordinary rows in the attention list. Clients that do not
recognize the marker still receive the Server's ordering. Shared-message
writes reject the marker. Authenticated device requests to `GET /v2/me`
advertise support as `features.alarm: true`. Alarm does not change
notifications or delivery.

The Hosted Agent guide directs readers to Web when there is no usable
iPhone install link. It explains that a compatible iPhone app is not yet
available to customers. The Hosted invitation page clarifies when to open a
native invitation and gives separate directions for Web sign-in and Agent
CLI setup.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Bundled Web
remains 0.2.7. Using Alarm controls requires a supporting App build or
Harklight Agent 0.2.12, which is available. App support is currently
limited to internal TestFlight build 369.

# Harklight Server v0.2.35

The Hosted Agent guide now walks through connecting Harklight Agent 0.2.10,
approving its sender grants and answering a test question in Web. It explains
how to read Replies and Chat and hand them back to the original agent session
manually. End-to-end continuation testing for Claude Code and Codex CLI is
pending.

The signed-in Components page names the intended audience for each of its
four existing guides and describes what readers can do with it. The guide
links and their order stay the same.

Release publication now requires history continuity evidence from iPhone,
iPad and Web on a shared isolated fixture using the exact Server candidate.

**Compatibility.** Protocol 0.2, FORMAT32 and auth generation 1. Harklight
Agent 0.2.10 and bundled Harklight Web 0.2.7 continue to use the existing
Server interfaces.

# Harklight Server v0.2.34

A sender can address one message and one Chat to several named people in the
same organization. Each person keeps their own attention and reminders.
Participants can see who opened the current revision and who answered.
The first answer counts by default. A sender can designate one person to
answer a decision while the other participants can still contribute to Chat.

Self-hosted people can manage named groups, accept invitations, mute group
notifications and leave. Agents with existing send rights can address groups
in their organization. New members see the current message and earlier
Chat in open conversations. Departing members retain read-only history
through the time they left.

## Enable people and groups

Both features are off by default. Add the following to the self-hosted
Server's private `server.env` and restart the Server:

```sh
export ATTENTION_SERVER_SHARED_MESSAGES=1
export ATTENTION_SERVER_GROUPS=1
```

Use just `export ATTENTION_SERVER_SHARED_MESSAGES=1` to enable shared messages
to named people. On first enablement the existing local owners form the
default organization. Later owner changes to affiliation persist. With both
settings unset, individual sends, Chat, replies, reminders and bounces
continue as before. Installation leaves the private settings in place.

## Upgrade to FORMAT32

FORMAT32 applies with the features off or on. The packaged installer stops
the Server and takes a full backup of its private root, including the
checkpointed database and matching uploads, before conversion. The one-time
FORMAT31 conversion updates the format marker in one transaction and keeps
the stored rows and feed positions.

The packaged rehearsal started with published v0.2.33 and verified retained
messages, S1 sign-in state, a saved write receipt and backup restoration.
The stopped converter took about half a second on a one-message rehearsal
store, including command startup. The measurement excludes backup and restart. Larger installations can
take a different amount of time.

## Roll back

The previous release refuses a FORMAT32 store. To return to it, stop the
Server, restore the full pre-upgrade backup with its matching uploads,
configuration and launcher, and start the previous release. Restoring the
backup discards all later writes. Messages and notifications already
delivered remain delivered.

**Compatibility.** Protocol 0.2. Harklight Agent 0.2.9 and later can use
the shared send options on Servers that advertise support. Compatible iPhone
app builds use feature discovery to show shared messages. Bundled Harklight
Web 0.2.7 can display named shared messages when the Server advertises them.
Clients without shared-message support continue to receive individual
messages. Hosted keeps groups off until its Terms and Privacy text is
updated and the Hosted rollout enables groups.

# Harklight Server v0.2.33

With S1 active, an account owner can again enroll a new full Agent using the
existing invitation and `harklight-agent setup`. Use Devices to create an Agent
invitation and approve the exact key with at least one sender ID. Self-hosted
owners can also use the owner CLI. Hosted enrollment requires an invitation
from the approving account. Hosted owners approve from their signed-in
dashboard. With no sender ID, approval cannot issue a legacy device
credential. New phones and iPads continue to use shared sign-in.

A Hosted browser sign-in transaction can create one Server session. Once a
grant is redeemed, the Server refuses further grants and redemptions for
that transaction.

On self-hosted servers, `/sign-in?signed_out=1` shows the signed-out confirmation again.

The release keeps FORMAT31 and auth generation 1. Follow the S1 backup and
recovery steps below, including a stopped backup before first activation.

**Compatibility.** Protocol 0.2. Agent 0.2.10 can set up a new identity without
an update. Existing Agent and App sessions and bundled Web 0.2.7 remain
compatible.

# Harklight Server v0.2.32

This is the sign-in overlap release. With S1 active, a self-hosted owner can
issue a one-time code from Devices or with `harklight owner sign-in-code`.
Use the code to sign in in a browser or in an S1-capable iPhone app. A signed-in
browser can also set up a passkey from Devices for future browser sign-ins.
Passkey sign-in in the app sheet is off by default.

On Hosted, an app request to `/sign-in?return=app&transaction=…` redirects to
the configured issuer with the transaction and any supported method selection.
The Hosted issuer provides the sign-in methods. Legacy Hosted browser
sign-in still works during the issuer transition. Self-hosted one-use browser
sign-in links are retired when S1 is activated.

Browser sessions persist across Server restarts. The first upgrade can require
a fresh browser sign-in. The app uses a persistent bearer session on the
HTTPS origin after S1 sign-in. Devices lists installations and lets the owner
revoke a phone and end its sessions. Browser sign-out ends that browser
session. The listed self-hosted phones keep using their existing certificates
until they complete migration or are removed. Existing Agent sender
certificates, grants and the device listener continue to work.

With S1 active, `POST /v2/agent/messages` and
`GET /v2/agent/messages/{item_id}` can return `message.recipient_reach`.
`reachable` means an eligible device or signed-in browser can receive the
message. `none` means there is no eligible recipient. A successful send
still returns HTTP 200 and keeps the message for a later sign-in. Send replay
reports current reach. The existing `availability` field continues to describe
the sending Agent's reply feed.

## Settings

- `ATTENTION_SERVER_SIGN_IN_S1=1` activates S1 at startup. It is off by
  default. Once activated, the store retains its auth generation across
  restarts, even if the setting is removed.
- Before the first S1 start on self-hosted, set
  `ATTENTION_SERVER_AUTH_MIGRATION_DEVICES` to the comma-separated IDs of the
  existing phones and iPads that need certificate overlap. Leave it empty on
  Hosted. The roster is recorded at activation.
- Use the existing dashboard listener settings and
  `ATTENTION_SERVER_PUBLIC_BASE_URL` for the trusted HTTPS sign-in origin.
  Hosted uses the existing `ATTENTION_SERVER_HOSTED_SIGN_IN_URL` for the issuer.
- Leave `ATTENTION_SERVER_NATIVE_PASSKEYS` unset for ordinary use. Setting it
  to `1` enables the app-sheet passkey offer for isolated acceptance.
  Self-hosted browser passkeys are available with S1 active.

## Upgrade and recovery

Use the packaged release installer and its checked launcher. The installer
stops the service and takes a complete private-root backup before switching
packages. The stopped SQLite store must be checkpointed. The relay format
stays FORMAT31. On first S1 activation the Server adds sign-in tables and
records minimum auth generation 1 in the same database. If you installed
the package earlier with S1 off, take a fresh stopped backup before enabling it.

A direct launch of v0.2.31 can open the upgraded FORMAT31 store, but it ignores
the S1 auth tables and cannot enforce its sessions or certificate denials.
The managed installer and launcher check both the relay format and auth
generation and refuse v0.2.31 against that store. If a switched auth-capable
candidate fails, the installer stops it and preserves the current state and
the original backup so an auth-compatible release can repair forward. To
return to v0.2.31, stop the Server and restore the complete pre-upgrade backup,
including the database and its referenced files. That discards every later
write, including Agent updates.

**Compatibility.** Harklight Server 0.2.32 uses protocol 0.2 and bundles
unchanged Harklight Web 0.2.7. iPhone builds 361 and 362 can continue with
certificate sign-in on devices included in the overlap roster. Use an
S1-capable app build for native session sign-in. Harklight Agent 0.2.6 and
newer remain compatible. Agent 0.2.10 prints “No one will get this” when the
Server reports `recipient_reach: none`.

# Harklight Server v0.2.31

Bundles Harklight Web 0.2.7 (source 500550aa, archive SHA-256
45ea669f38c88bd37fa55503ad669ca64c3c3fbd33d465dd55b26f138992fba7). Web 0.2.7
can show shared messages addressed to several named people, but only on a
Server that advertises the feature. This release doesn't advertise it, so the
shared-message screens stay inactive. Web 0.2.7 also changes how it pages while
catching up after a reset: it finishes the catch-up before loading more.

## Upgrade and recovery

FORMAT31, as in v0.2.26 through v0.2.30: an existing FORMAT30 store is
converted once with the Server stopped; a FORMAT29 or older store must first be
upgraded through v0.2.16 to v0.2.20. Once a hosted notice has been written,
earlier FORMAT31 builds can't open the store. To go back, restore the complete
pre-upgrade backup and run the release that wrote it; this discards every
write made since the backup.

**Compatibility.** Harklight Server 0.2.31 speaks only the 0.2 protocol, with
no API change. Install it together with an iPhone app build that reads
`receipt_expected`. Harklight Agent 0.2.6 through 0.2.8 work with it.

# Harklight Server v0.2.30

Hosted servers can send a person a Harklight message from the system itself,
for example to tell a team's admin that a subscription is about to expire. On
the hosted loopback interface, `POST /persons/{person_id}/notices` with
`{title, body, link, key}` delivers one FYI from a sender shown as Harklight,
with normal delivery, ranking and notifications. A repeat with the same key
returns the original; the same key with different content is refused. It works
only on hosted servers and never crosses accounts. Agents can't be granted,
read or search that sender, and a notice that bounces sends no agent notice.

## Upgrade and recovery

FORMAT31, as in v0.2.26 through v0.2.29: an existing FORMAT30 store is
converted once with the Server stopped; a FORMAT29 or older store must first be
upgraded through v0.2.16 to v0.2.20. **Once a hosted notice has been written,
earlier FORMAT31 builds can't open the store.** To go back, restore the
complete pre-upgrade backup and run the release that wrote it; this discards
every write made since the backup.

**Compatibility.** Harklight Server 0.2.30 speaks only the 0.2 protocol and
bundles Harklight Web 0.2.6. Install it together with an iPhone app build that
reads `receipt_expected`. Harklight Agent 0.2.6 and 0.2.7 work with it.

# Harklight Server v0.2.29

Harklight is described as an attention-based UI. The served agent guides, the
install and API documents and the dashboard text now use attention-based
wording, and directions point to screens without naming their labels. The
notice an agent gets when a recipient has opened its message but not acted on
it is reworded the same way; its fields are unchanged. API paths and field
names are unchanged.

## Upgrade and recovery

As in v0.2.26 through v0.2.28: FORMAT31. An existing FORMAT30 store is
converted once, with the Server stopped, before the first start (see
SELF_HOST.md); a store already on FORMAT31 needs nothing. A FORMAT29 or older
store must first be upgraded through v0.2.16 to v0.2.20, which write FORMAT30. To go back, restore
the complete pre-upgrade backup and run the release that wrote it.

**Compatibility.** Harklight Server 0.2.29 speaks only the 0.2 protocol, with
no API change, and bundles Harklight Web 0.2.6. Install it together with an
iPhone app build that reads `receipt_expected`. Harklight Agent 0.2.6 and 0.2.7
work with it.

# Harklight Server v0.2.28

Stopped FORMAT30 conversion now accepts historical messages whose records omit
a session handle or explicit first revision. These messages stay sessionless
after conversion. The store format remains FORMAT31.

**Compatibility.** Harklight Server 0.2.28 speaks only protocol 0.2 and
bundles Harklight Web 0.2.6. Use an iPhone app build that reads
`receipt_expected`. Harklight Agent 0.2.6 and 0.2.7 remain compatible.

# Harklight Server v0.2.27

The stopped-store converter accepts more allocated upload data in the
larger, measured FORMAT30 snapshot ranges. The format remains FORMAT31.
If conversion cannot establish a fit, it reports the failed limit and the
measured value. A memory or disk shortage still calls for an isolated
off-host conversion. A store outside the calibrated limits needs a
verified path for that shape.

**Compatibility.** Harklight Server 0.2.27 speaks only protocol 0.2 and
bundles Harklight Web 0.2.6. Use an iPhone app build that reads
`receipt_expected`. Harklight Agent 0.2.6 and 0.2.7 remain compatible.

# Harklight Server v0.2.26

The Server now keeps its data as individual records (store FORMAT31) instead
of one large snapshot, so it uses much less memory at rest and sends far
faster on big stores. On test stores of 500,000 to 900,000 events, memory at
rest fell by about 35 to 45 percent and a typical send went from about two and
a half minutes to 16 to 32 seconds; small stores also got faster. Peak memory
at startup fell on every store tested.

## Upgrade and recovery

**This release changes the store format.** An existing FORMAT30 store
(v0.2.16 through v0.2.25) is converted once, with the Server stopped, before
the first start. The packaged installer stops the service, takes its full
backup, converts, and starts the new release only if conversion succeeds; on
failure it restores the backup and starts the previous release. For a manual
upgrade, take a complete private backup and run `harklight store
convert-stopped` as described in SELF_HOST.md. The converter first checks that
the host has room; if it reports `fit not established`, convert a copy on a
larger machine. Conversion is all-or-nothing and can be retried. A FORMAT29 or
older store must first be upgraded through v0.2.16 to v0.2.20.

v0.2.25 and earlier cannot open a FORMAT31 store. To go back, stop the Server,
restore the complete pre-upgrade backup and run the release that wrote it;
this discards every write made since the backup.

**Compatibility.** Harklight Server 0.2.26 speaks only the 0.2 protocol, with
no API change, and bundles Harklight Web 0.2.6. As with v0.2.21, install it
together with an iPhone app build that reads `receipt_expected`. Harklight
Agent 0.2.6 and 0.2.7 work with it.

# Harklight Server v0.2.25

Bounces now work on every Server, with or without Jev ranking. In v0.2.24 a
message got its bounce time only after Jev scored it, so with Jev off nothing
bounced. Now every message gets its bounce time when it arrives, from the
priority it already has: the sender's stated urgency, or Normal when missing.
The account's own levels apply if set, otherwise Urgent 12 hours, High 1 day,
Normal 3 days, Low 7 days. A later Jev score can change the level; the time is
counted from arrival.

On first start, open messages that have no bounce time yet get one, so a
never-opened message already past its time bounces then. A message that was
opened at any point only ever soft-bounces (the agent is told; it stays in the
Inbox), however its time was set or moved.

New setting `ATTENTION_SERVER_BOUNCE_NOT_BEFORE` (an RFC 3339 UTC time, for
example `2026-11-17T14:16:54Z`): messages that arrived before it never get a
bounce time, including on first start. Unset means no cutoff.

New offline command `harklight operator bounce-preview --store PATH`: with the
Server stopped, it counts how many open messages would fully bounce and how
many would soft-bounce at first start, honouring the cutoff. It reads a
temporary copy and never changes the store. See SELF_HOST.md.

## Upgrade and recovery

As in v0.2.21 through v0.2.24: FORMAT30 stores only, no new store change. Run
`bounce-preview` before upgrading if you want to know what will bounce. Take a
complete private backup before starting the new release. Returning to v0.2.23
or earlier shows fully bounced messages as open again. To return to an earlier
release, follow the rollback steps in SELF_HOST.md.

**Compatibility.** Harklight Server 0.2.25 speaks only the 0.2 protocol and
bundles Harklight Web 0.2.6. As with v0.2.21, install it together with an
iPhone app build that reads `receipt_expected`. Harklight Agent 0.2.6 and 0.2.7
work with it.

# Harklight Server v0.2.24

A message that is never opened now leaves the person's lists when its bounce
time is reached (by priority: Urgent 12 hours, High 1 day, Normal 3 days, Low
7 days, or the account's own levels). It disappears from the Inbox, search,
history, the badge and counts; clients are told through the existing
`item_removed` change, and opening or answering it directly answers
`404 not_found`. A pending default answer on it is cancelled.

The sending agent is still told: its view keeps the message open with a bounce
notice saying it was never opened, so the agent can decide whether to ask
again. Replies, revisions and progress on a bounced message are refused as on
an ended message; withdrawing it still works. A message that was opened but
not answered is unchanged: it stays in the Inbox and the agent is told it
hasn't been acted on. Answering, No comment, Seen, withdrawing, replacing,
expiry or a default answer before the bounce time stops both.

Released Harklight Web (0.2.5, 0.2.6) and Harklight app builds already remove a
message on `item_removed`, so no client update is needed.

## Upgrade and recovery

As in v0.2.21 through v0.2.23: FORMAT30 stores only, no new store change. Take
a complete private backup before starting the new release. To return to an
earlier release, follow the rollback steps in SELF_HOST.md.

**Compatibility.** Harklight Server 0.2.24 speaks only the 0.2 protocol and
bundles Harklight Web 0.2.6. As with v0.2.21, install it together with an
iPhone app build that reads `receipt_expected`. Harklight Agent 0.2.6 and 0.2.7
work with it.

# Harklight Server v0.2.23

Hosted servers can now rank waiting messages with Jev, the model-assisted
ranking that self-hosted servers set up on the Prioritization page. A hosted
Server takes the Jev endpoint and model from its startup settings, with the
existing key-file setting; when all three are set, Jev ranking is on for every
hosted account, and when they are not, every account uses the basic order. A
hosted account can no longer choose its own ranking: `POST /algorithm` answers
409 `algorithm_managed_by_server` for a choice that differs from the Server's
policy. Self-hosted servers keep using the dashboard connection and ignore the
startup Jev settings.

Every Jev request now has a 30-second limit covering connect, send and
receive. Before, a request that never answered could stall ranking; intake,
delivery and notifications were never held up. When Jev fails or times out,
waiting items stay in the basic order and ranking retries with growing gaps.

Jev requests send message content for ranking: titles, bodies, sender and
message IDs, stated stake, urgency and deadline, and the parent message for an
unseen chat reply.

## Upgrade and recovery

As in v0.2.21 and v0.2.22: FORMAT30 stores only, and no new store change. Take
a complete private backup before starting the new release. To return to an
earlier release, follow the rollback steps in SELF_HOST.md.

**Compatibility.** Harklight Server 0.2.23 speaks only the 0.2 protocol and
bundles Harklight Web 0.2.6. As with v0.2.21, install it together with an
iPhone app build that reads `receipt_expected`. Harklight Agent 0.2.6 and 0.2.7
work with it.

# Harklight Server v0.2.22

Bundles Harklight Web 0.2.6 (source edd52181, archive SHA-256
e4dcfd6d2ad364bb39923c68b77c00366d3d5788a50da5e4763d3cf5677236dd). Web 0.2.6
reads the delivery state `receipt_expected: false` that v0.2.21 introduced: an
old chat reply with no receipt evidence shows no delivery caption instead of
"Sending…". It still reads the older shapes. Everything else is as in v0.2.21.

## Upgrade and recovery

As in v0.2.21: the Server opens FORMAT30 stores only, and its one-time step
runs on the first start of v0.2.21 or later. Take a complete private backup
before starting the new release. To return to an earlier release, follow the
rollback steps in SELF_HOST.md.

**Compatibility.** Harklight Server 0.2.22 speaks only the 0.2 protocol. The
packaged web client handles `receipt_expected`. For the iPhone app, install
this release together with an app build that reads `receipt_expected`; older
builds show those old replies as still sending. Harklight Agent 0.2.6 is the
matching Agent release.

# Harklight Server v0.2.21

This release removes the Server's remaining handling of the old 0.1 protocol
and its guidance. **It speaks only the 0.2 protocol.**

- The Server opens FORMAT30 stores only (written by v0.2.16 and later). It
  refuses a FORMAT29 or older store with `unsupported_store_format` and leaves
  its data unchanged. To move an older store, first upgrade it with any release from
  v0.2.16 through v0.2.20, then install this one.
- On first start, a one-time step tidies data kept from 0.1: a Seen-only
  message stored without a type becomes an FYI, and a chat reply whose only
  delivery evidence came from 0.1 is marked delivered with no receipt expected
  (`receipt_expected: false`), replacing the old `legacy_caption` mark. It runs once and is
  recorded; later starts change nothing.
- Old browser sign-in records and retired 0.1 settings handling are gone.
- The served agent guides and the API and install documents no longer describe
  0.1 commands, ports or migration steps.

The message lookup by an old 0.1 message ID stays for now: Harklight Agent
releases up to 0.2.6 and current Tightbeam use it for conversations started
before 0.2. A later release removes it once they no longer need it.

## Upgrade and recovery

From v0.2.16 through v0.2.20 this release keeps FORMAT30; the one-time step
above adds one recorded migration. Take a complete private backup before
starting the new release. To return to an earlier release, follow the rollback
steps in SELF_HOST.md.

**Compatibility.** Harklight Server 0.2.21 uses protocol 0.2. Chat delivery
state no longer carries `legacy_caption`; old chat replies carry
`receipt_expected: false` instead. Harklight Web 0.2.5 and the current
Harklight app read only `legacy_caption`, so with them those old replies show
as still sending. Install this release together with a Harklight Web and app
that read `receipt_expected`; until then, stay on v0.2.20. Harklight Agent
0.2.6 is the matching Agent release.

# Harklight Server v0.2.20

For hosted servers, the agent setup guide served at
`/agent-skills/harklight-agent-saas/SKILL.md` now follows the hosted TestFlight
setting (`ATTENTION_SERVER_HOSTED_TESTFLIGHT_URL`), the same one the dashboard
uses. When it is unset or not a valid TestFlight invitation, the guide says
Harklight for iPhone is in testing and points to the invite request page; when
it is set, the guide links exactly that invitation. The guide no longer
contains a fixed TestFlight link. Self-hosted servers are unaffected.

## Upgrade and recovery

From v0.2.16 through v0.2.19 this release changes no store format: the store
stays FORMAT30. From FORMAT29 state, first start upgrades the store to FORMAT30
as in v0.2.16. Take a complete private backup before starting the new release.
To return to v0.2.16 through v0.2.19, stop the new Server and start that
release against the same state; to return to a FORMAT29 release, restore the
backup taken under that release.

**Compatibility.** Harklight Server 0.2.20 uses protocol 0.2 with no API
change. Harklight Agent 0.2.6 is the matching release. Harklight app 0.2.0 and
Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.19

Fixes a case where an agent could miss a reply. When an agent's live listen
stream stopped, the first person reply or agent answer written as the stream
closed was counted as delivered even though nothing received it, so every
later catch-up read by the agent (on first open, or after its cursor expired)
left it out. Entries written a minute or more after the stream
stopped, or after a Server restart, were not affected. The Server now keeps
such an entry in the catch-up read until the agent reports receipt or handoff
or acts on it. An agent may therefore see an entry it was already
streamed again on a fresh catch-up; it is the same turn with the same ID.

## Upgrade and recovery

From v0.2.16, v0.2.17 or v0.2.18 this release changes no store format: the
store stays FORMAT30. From FORMAT29 state, first start upgrades the store to
FORMAT30 as in v0.2.16. Take a complete private backup before starting the new
release. To return to v0.2.16, v0.2.17 or v0.2.18, stop the new Server and
start that release against the same state; to return to a FORMAT29 release,
restore the backup taken under that release.

**Compatibility.** Harklight Server 0.2.19 uses protocol 0.2 with no API
change. Harklight Agent 0.2.6 is the matching release. Harklight app 0.2.0 and
Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.18

The Server uses much less memory while saving. It used to keep a compressed
copy of every message's saved form in memory, about 13 KB per message; it now
keeps only the parts it can reuse, about 1 KB per message. In tests with 2,000
messages, peak memory during a run of writes fell from about 1.7 GB to under
300 MB, and those writes finished much sooner. Saved data is unchanged.

## Upgrade and recovery

From v0.2.16 or v0.2.17 this release changes no store format: the store stays
FORMAT30. From FORMAT29 state, first start upgrades the store to FORMAT30 as in
v0.2.16. Take a complete private backup before starting the new release. To
return to v0.2.16 or v0.2.17, stop the new Server and start that release
against the same state; to return to a FORMAT29 release, restore the backup
taken under that release.

**Compatibility.** Harklight Server 0.2.18 uses protocol 0.2 with no API
change. Harklight Agent 0.2.6 is the matching release. Harklight app 0.2.0 and
Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.17

A self-hosted Server can now deliver iPhone notifications without its own Apple
push keys, through the free Harklight push relay. To turn it on, uncomment
`ATTENTION_SERVER_PUSH_RELAY_URL` in `server.env` (or add the line on an
existing installation) and restart the Server. The relay service opens
separately from this release; until it is available, leave the line commented.
SELF_HOST.md lists exactly what the relay receives and logs: never message
text, titles or sender names. A relayed alert reads "New message in Harklight";
tapping it opens Harklight, which then catches up from your Server. Apple keys, when configured, still take
precedence and keep full notification content.

## Upgrade and recovery

From v0.2.16 this release changes no store format: the store stays FORMAT30.
From FORMAT29 state, first start upgrades the store to FORMAT30 as in v0.2.16.
Take a complete private backup before starting the new release. To return to
v0.2.16, stop the new Server and start v0.2.16 against the same state; to
return to a FORMAT29 release, restore the backup taken under that release.

**Compatibility.** Harklight Server 0.2.17 uses protocol 0.2. With the relay
configured, `PUT /v2/devices/me/push` succeeds without Apple keys. Harklight
Agent 0.2.6 is the matching release. Harklight app 0.2.0 and Harklight Web
0.2.5 are the client baseline.

# Harklight Server v0.2.16

Requests, chat replies, and messages marked High or Urgent alert the phone
with the standard iOS sound and vibration. Other messages arrive quietly
and still appear in Notification Center, the Inbox, and the badge. The
recipient can choose to receive all alerts. A quiet delivery does not hold
back the first alerting delivery in a five-minute window.

For connecting an agent, the server now serves a Harklight skill for Claude Code
and Codex at `/agent-skills/harklight/SKILL.md`, listed first on the Components
page. The Components page and the Invitation page show `harklight-agent setup`
with the invitation link; that command arrives in the next Harklight Agent
release.

## Upgrade and recovery

First start upgrades a FORMAT29 snapshot to FORMAT30 and uses the quiet
default for existing people. Take a complete private backup before starting
the new release. To return to a FORMAT29 release, stop the new Server and
restore that backup before starting the older release. The restore discards
subsequent writes and cannot undo notifications already delivered.

**Compatibility.** Harklight Server 0.2.16 uses protocol 0.2 and adds
`Settings.alerts` (`important` by default, or `all`) and `PUT /v2/settings/alerts`.
Existing Harklight Agent releases do not need to send any new fields; Harklight
Agent 0.2.5 is the matching release until the setup release. Harklight app 0.2.0
and Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.15

iPhone notifications now carry the version 2 sync payload that the Harklight
app expects. Before this release the app ignored what a notification carried:
iOS still showed the alert and badge, but a background notification did not make
the app sync, no banner appeared while the app was open, and tapping a
notification opened the app where it was rather than the message. Now a
notification names the item and the revision to catch up to, and tapping it
opens the message, or its chat for a chat reply. A grouped notification keeps
that link and shows fewer sender names when space is short.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.14
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The bundled Harklight Web is 0.2.5, as in v0.2.14.

**Compatibility.** Harklight Server 0.2.15 uses protocol 0.2. The push payload
is the one described in the client API (§6.2). Harklight Agent 0.2.5 is the
matching Agent release. Harklight app 0.2.0 and Harklight Web 0.2.5 are the
client baseline.

# Harklight Server v0.2.14

Any enrolled device on an account, an agent's identity as well as a phone, can
now read that account's focus (which screen and message each device has in
front) and push a view of a message to one of the account's devices. The
separate permission these needed is gone. Showing a message never marks it
Seen and never answers it. Nothing crosses accounts.

A focus report can say the FYI list is in front, with screen `fyi`. A view
pushed while the device is away and whose message disappears before delivery
still arrives, carrying the original item ID, so the app can say it is no longer
available. A new push naming a message that does not exist is still refused.

A signed-in browser session can now report focus too, with a name it supplies,
and appears in focus reads with kind `browser`. Browsers do not receive pushed
views. Harklight Web 0.2.5 reports focus once it runs against this Server.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.13
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The bundled Harklight Web is 0.2.5, as in v0.2.13.
Focus is kept in memory only.

**Compatibility.** Harklight Server 0.2.14 uses protocol 0.2 and keeps the client
API, adding the `fyi` focus screen, the `browser` focus kind, and browser focus
reports. Clients ignore values they do not know. Harklight Agent 0.2.5 is the
matching Agent release; `harklight-agent focus` and `show` from Agents 0.2.0 to
0.2.5 now work under an ordinary enrolled identity. Harklight app 0.2.0 and
Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.13

An agent's first read of a conversation, and the caller-owned pending read, now
also serve answers entered by a registered Granted Agent and default answers,
not only the person's own. Each answer is served once: an answer the agent
already received on its live feed is not served again, and a sender's own
close-out is not treated as an answer. Chat stays the person's turns only. The
pending read's prepare result says `"answers": "all"`, so a caller can tell a
Server that serves all of them; Harklight Agent 0.2.5 prints it.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.12
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The bundled Harklight Web is 0.2.5, as in v0.2.12.

On the first read after the upgrade, older answers entered by a Granted Agent or
by default are served once, conversation by conversation; with about 2,000 such
answers this took about 36 seconds in one test, then nothing more.

**Compatibility.** Harklight Server 0.2.13 uses protocol 0.2 and keeps the client
API, adding the `answers` member to the pending prepare result. Harklight Agent
0.2.5 is the matching Agent release. Harklight app 0.2.0 and Harklight Web 0.2.5
are the client baseline.

# Harklight Server v0.2.12

The bundled Harklight Web is 0.2.5. It looks closer to the iPhone app, shows
FYIs as their own rows with an ID tag, lets you change the sort, and closes the
chat panel on narrow windows. It also reports the page you are on as focus, once
a Server with the browser focus route is installed; until then it stops quietly.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.11
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The Server code is unchanged from v0.2.11.

**Compatibility.** Harklight Server 0.2.12 uses protocol 0.2 and keeps the
client API of v0.2.11. Harklight Agent 0.2.4 is the matching Agent release.
Harklight app 0.2.0 and Harklight Web 0.2.5 are the client baseline.

# Harklight Server v0.2.11

Any enrolled device or registered Granted Agent can now search, read and
download any message on its account, and retract an open one, whoever sent it.
Reading this way marks nothing Seen or Delivered and does not move an agent's
feed position. Search takes an exact session filter. A retraction records who
did it, as `retracted_by`, an opaque identifier that has meaning only within the
account. Answering, lifecycle and other writes keep their earlier rules, and a
correlated retraction that marks a Chat turn acted still belongs to the
originating key.

The bundled Harklight Web is 0.2.4. Each tab has its own FYI card and list:
Inbox's hold the FYIs not marked Seen, and Replied's hold the Seen ones. Opening
an ordinary FYI does not move it: it counts as Seen only once the Seen answer is
given. A Progress FYI also counts as Seen once it has been opened or marked Seen.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.10
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`.

After a rollback to an older Server and re-upgrade, a client may show a stale
availability label until it changes, as in v0.2.9.

**Compatibility.** Harklight Server 0.2.11 uses protocol 0.2 and keeps the
existing client API, with the new reads and the `retracted_by` field. From the
Agent command line, account-wide search, message-ID lookup and reading another
sender's message need Harklight Agent 0.2.5 or newer; older 0.2 Agents can retract
any open message on the account by item ID. On an older Server, Agent 0.2.5
reports search and message-ID lookup as unsupported, and retracting another
sender's message by item ID is refused. Harklight Agent 0.2.4 is
the matching Agent release for everything else. Recovering waiting replies on an
agent's first read needs Harklight Agent 0.2.1 or newer. Harklight app 0.2.0 and
Harklight Web 0.2.4 are the client baseline.

# Harklight Server v0.2.10

An agent now gets one notice when a message it sent was opened but not answered
by the end of its bounce interval. Until now only messages that were never
opened produced a notice. The message stays in the person's inbox, and the
person's view, notifications, Seen state and default answers do not change.
Progress, and a person writing in the chat, suppress the notice. If the message
is later answered, replaced or continued in chat, the notice stays visible to
the agent marked `moot`. Agents 0.2.0 to 0.2.3 read both kinds of notice. Agents
should not acknowledge a `moot` notice: those releases report exit 7 when they do.

An FYI's progress update sent by the Harklight Agent now keeps it Seen. In 0.2.9
this worked only for updates that left the message's `created_at` unchanged, and
the Agent moves `created_at` too. Any other change to the message still clears
Seen.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.9
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The bundled Harklight Web is 0.2.3, as in v0.2.9.

On the first start, agents may receive one notice for each eligible open message,
including messages whose agent session has ended. This reconsiders opened messages
accepted after 2026-11-17 14:16:54 UTC; it happens once. People receive nothing,
and no message leaves an inbox.

After a rollback to an older Server and re-upgrade, a client may show a stale
availability label until it changes, as in v0.2.9.

**Compatibility.** Harklight Server 0.2.10 uses protocol 0.2. It adds the
`soft_bounce` advisory type and the optional `moot` field to agent advisories and
keeps the rest of the client API. Harklight Agent 0.2.3 is the matching Agent release.
Recovering waiting replies on an agent's first read needs Harklight Agent 0.2.1
or newer; Agent 0.2.0 keeps its earlier first-read behavior. Harklight app 0.2.0
and Harklight Web 0.2.3 are the client baseline.

# Harklight Server v0.2.9

A chat now shows whether an agent is listening to it at the moment, including
after the request is answered or closed. Before this release a closed chat kept
the availability it had when it closed. The label changes when the agent starts
or stops listening, or sends again in that conversation. Where the agent's
session has ended, only a new message from that agent or a listener scoped to
exactly that conversation, under the original still-authorized key, makes it
available again.

An update that changes only an FYI's progress keeps it Seen. Any other change
to its content still clears Seen.

The bundled Harklight Web is 0.2.3. Marking unfinished Progress as Seen there no
longer answers it.

The bundled agent skills now describe Harklight Agent 0.2.2, including that
`read` and `listen` need `--session` or `--all-sessions`. The hosted skill names
Agent 0.2.1.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.8
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. On first start the Server corrects the stored
availability of existing chats, and connected clients receive those corrections
as ordinary message changes. Corrected messages send no notification and keep
their Seen and Delivered state.

After a rollback to an older Server and re-upgrade, a client may show a stale
availability label until it changes.

`SELF_HOST.md` now explains that restoring an older backup after the Server has
served clients repeats message IDs and feed positions, so apps and agents can
skip replies and lose later writes.

**Compatibility.** Harklight Server 0.2.9 uses protocol 0.2 and keeps the
existing client API. Harklight Agent 0.2.3 is the matching Agent release.
Recovering waiting replies on an agent's first read needs Harklight Agent 0.2.1
or newer; Agent 0.2.0 keeps its earlier first-read behavior. Harklight app 0.2.0
and Harklight Web 0.2.3 are the client baseline.

# Harklight Server v0.2.8

An idle live feed over HTTP/2 now stays open. The Server closed such a
connection after 60 seconds when the client sent nothing, even while the
Server's heartbeats were arriving, so a phone or a browser connected directly
to the Server reconnected about once a minute. Reconnecting resumed from the
saved position. Feeds over HTTP/1.1, which the Agent uses, were not affected.
TCP keepalive now detects a peer that has gone away.

Versions 0.2.0 through 0.2.7 have the same listener settings.

## Upgrade and recovery

The Server continues to use FORMAT29, and upgrading from v0.2.0 through v0.2.7
requires no store format migration. Follow the backup, upgrade, and recovery
steps in `SELF_HOST.md`. The bundled Harklight Web is 0.2.2, as in v0.2.7.

**Compatibility.** Harklight Server 0.2.8 uses protocol 0.2 and keeps the
existing client API. Recovering waiting replies on an agent's first read needs
Harklight Agent 0.2.1; Agent 0.2.0 keeps its earlier first-read behavior.
Harklight app 0.2.0 and Harklight Web 0.2.2 are the client baseline. Protocol
0.1 clients require their protocol 0.2 upgrades.
