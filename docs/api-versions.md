# Harklight client API versions

The client API (`/v2`, docs/client-api-v2.md) has dated versions, so clients we
do not update (installed apps, open browser tabs, installed `harklight-agent`
CLIs and the programs that embed them) keep working while the API changes.

## How a client declares a version

- Each client build declares one version, fixed when the build is made, on
  every request: `Harklight-Api-Version: 2026-12-10`.
- Where a header cannot be set (a browser's `EventSource`), the same value goes
  in the query: `?api_version=2026-12-10`. When both are present, the header
  wins.
- A stream keeps the version declared on the request that opened it.

## How the Server resolves it

The Server uses the newest version it has that is not later than the date the
client sent. No value, an unreadable value or a date before the baseline means
the baseline. A date later than every version means the newest. There are no
error cases.

Every reply carries `Harklight-Api-Version: <the version applied>`. A reply
without it came from a Server that predates versioning, so it is the baseline.
`GET /v2/me` carries
`"api": {"version": "<applied>", "oldest": "<oldest supported>", "newest": "<newest>"}`.

`Harklight-Features` and the feature tokens keep working exactly as before, in
every version. `features` on `/v2/me` still says what a Server or account has
switched on, which is a different question from the shape of the wire.

## Naming rule

- A version is named by a date, `YYYY-MM-DD`: the day (UTC) its change merges
  to the Server's `main`.
- If that date is already a version (the baseline or another change), the new
  version takes the next day that is not. Two changes never share a date.
- Once a Server release serves a version, its date never changes.
- The baseline is `2026-12-09`: the API as every Server before versioning
  serves it (0.2.50 and earlier).
- The `/v2` path prefix stays as it is. It names the protocol family, not the
  version.

## What needs a new version

Only a breaking change makes a version.

| Needs no new version (appears in every version) | Needs a new version |
|---|---|
| A new optional member in a reply | Removing or renaming a member, a path or a token |
| A new endpoint | Changing what an existing member, path or token means |
| A new optional member in a request | A new value in a list a shipped client treats as closed: Agent feed change kinds and SSE event names, feed `closing` reasons, error tokens, `terminal.state`, entry `kind`, bulk outcomes |
| A new key in `features` | Making an optional request member required |
| A new message type or answer format, for clients at or after `2026-12-10` (they show content they do not recognise as a placeholder). For clients before it, the change that adds the kind decides, in its own change module, whether to translate it down or to have the Server refuse the send. | Changing what an existing number counts (for example the badge) |

## How the Server applies versions

The Server's core speaks only the newest API. Everything about how the API
looked before a change lives in that change's module in
`lib/attention_server/api_versions/`, listed in `@changes` in
`lib/attention_server/api_versions.ex`. Outside `api_versions/`, nothing
mentions a version: the router resolves it once and the reply exits call the
gate.

- Routes: a change's `older_routes/0` gives paths as earlier clients know them.
- Requests: `older_request/2` rewrites an earlier request body into the current
  shape, oldest change first, where request bodies are read.
- Replies: `older/2` rewrites each resource in a reply, feed batch, feed event
  and push into the earlier shape, newest change first, at every place a reply
  leaves the Server, including stored replies to repeated writes.
- Pushes: `PUT /v2/devices/me/push` stores the version the registering build
  declared on the push binding, and pushes to that device are shaped for it.

## Per-connection record

For each app device and browser session of a person, the Server records the
version it last declared and when it last used the API. A request that
declares no version refreshes only the time, so a client that declares a
version keeps it when some of its requests (such as attachment links) carry
none; a connection that has never declared one is recorded at the baseline.
A device is classified by the API it uses: one that reads the person feed
(`GET /v2/changes`) is recorded as an app device even when the Server enrolled
it as an agent connection (app builds before 2026-12-01 sent no enrolment
kind). The Agent CLI never reads that feed; its person-inbox commands do use
`/v2/items` and `/v2/inbox`, so those do not classify a device. A changed version is recorded at once; otherwise the time is
written at most once a day. An agent connection's use is recorded too, for its
last-used time only (Hosted's Connections list shows it); it plays no part in
version checks. Connector connections are not recorded.
A send check can ask whether every app device and browser a person used in the
last 30 days declared a version at or after a given change.

## Adding a version

1. Write `lib/attention_server/api_versions/<change>.ex` implementing
   `AttentionServer.ApiVersions.Change`: `version/0` (the date, under the naming
   rule above), `summary/0` (one line for the changelog) and only the
   translations it needs. `older/2` must leave resources it does not touch,
   and resources already in the older shape, unchanged.
2. Add the module to the end of `@changes`.
3. Run `mix attention.api_versions` to regenerate the changelog below.
4. Add the version to docs/client-api-v2.md where the change is described.

The test build also registers a test-only change dated 2099-01-01
(`support/compiled/api_version_test_change.ex`, listed in `config/test.exs`).
Its translations touch only marked data, and `test/api_versions_test.exs`
uses it to run every hook end to end. Real changes still go before it in
date order.

## Changelog

Newest first. Generated by `mix attention.api_versions` from each change's
summary.

<!-- changelog:start -->
- **`2026-12-23`**: Focus shows can open the thread that contains an item.
- **`2026-12-13`**: Focus shows can open a URL on the addressed client.
- **`2026-12-12`**: Seen is split: the checkmark is `acknowledged`; `seen` now means the person viewed the item and is never sent to agents.
- **`2026-12-11`**: Grouped choices: a request can ask several questions, answered with one outcome of kind `groups`.
- **`2026-12-10`**: Unknown content is shown as a placeholder: clients at or after this version show an unrecognised message type, answer format or entry kind as "Can't show this message. Please update Harklight." Nothing on the wire changes.
- **`2026-12-09`** (baseline): the API as every Server before versioning serves it (0.2.50 and earlier).
<!-- changelog:end -->
