# Server performance adapter

Run from the Server checkout on Ubuntu 24.04 with the same Elixir and OTP
versions as Server CI (Elixir 1.19.5 and OTP 27.3.3), Hex, Rebar, OpenSSL
and the usual native build tools for Exqlite. Fetch the locked Mix dependencies
first.

```sh
mix deps.get
PERF_PROFILE=0 perf/run /absolute/path/to/output
```

The adapter builds in `MIX_ENV=prod`, starts the production HTTP/2 client API
listener on an ephemeral loopback port, and seeds a fresh FORMAT32 SQLite
database using synthetic API calls. It provisions synthetic mTLS identities in
scratch and removes the scratch database and certificates at exit. It needs
no installed Harklight service, account, external database, or privileged
command. On shared Linux machines, follow local resource and contention rules.

| Journey | Fixed dimensions | Per-observation latency |
| --- | --- | --- |
| `sse_fanout` | 12 open streams, 20 serial sends | From submitting each send to parsing the matching item on each stream. Stream setup and backlog are outside the sample. |
| `message_burst` | 8 concurrent persistent connections, 24 sends each | From issuing each POST to receipt of its complete HTTP response. |
| `catchup_pagination` | 4 full reads from cursor zero, 32 changes per page | Each GET through the terminal cursor, including the last page. Each pass checks every expected item ID exactly once. |
| `long_chat_read` | 320 seeded entries of 252 text bytes, 4 concurrent readers, 5 full reads each, 50 entries per page | Each GET, including the last partial page. Each pass checks the complete entry order. |

`samples.tsv` contains one finite numeric observation per row. The shared runner
computes percentiles. `raw/fixture.json` records fixture dimensions,
toolchain and scheduler count, and `raw/run.log` records execution progress and
errors. Use a separate output directory per run.

SQL samples come from timed Exqlite execute, step and fetch calls made by the
actual workload. A fetch records the full fetch call, while a row-by-row
statement records each step. The lock-acquire sample is the wall duration of
a successful SQLite `BEGIN IMMEDIATE`. It includes SQLite work and scheduling
as well as any lock wait. The lock-hold sample runs from successful acquire
through SQLite's return from commit or rollback. Failed attempts are distinct
measurements. Read-only journeys report lock samples only when a transaction
actually acquires a write lock. SQLite exposes no pure lock-wait time for these
calls.

BEAM total/process memory, process count and scheduler run queue are sampled at
journey boundaries and every 100 ms. Utilization is sampled per normal or
dirty CPU scheduler as the ratio of active to total counter deltas. Journey
elapsed time is measured separately with the monotonic clock. The client driver and
instrumentation share the disposable BEAM with the Server, so VM samples are
whole-node values. Compare runs with the same fixture and runner configuration.

Set `PERF_PROFILE=1` to run an additional burst with OTP call-count profiling
for the Relay and SQLite store. The profile is in `raw/call-profile.tsv` and its
requests do not enter the baseline samples.

## PostgreSQL Step 2 personal workload

Use a disposable local PostgreSQL database inside the test network namespace.
Build the candidate with `scripts/build-package.sh` and keep the package's
`BUILD_INFO` and archive SHA-256 with the measurement. Apply
`priv/postgres/001_initial.sql` through `007_serve_publication.sql` in order
as the database setup role. Give a separate `harklight` login the existing
runtime grants in `scripts/migration/package-rehearsal.py`. That login needs
read access to lifecycle tables and normal read/write access to serving
tables.

Provision a synthetic CA and client certificates in `CAL_STATE/server/tls`.
Write `CAL_STATE/seats.json` in the load driver's existing format. Each
active seat has an organization number (`org`), a synthetic account ID
(`person`), an Agent certificate basename (`sender`), and three device
certificate basenames (`devices`). The seed script also creates five inactive
seats per organization. With the setup connection in
`ATTENTION_SERVER_POSTGRES_URL` and `ATTENTION_SERVER_POSTGRES_PASSWORD_FILE`,
run the script with the Server disabled:

```sh
ATTENTION_SERVER_ENABLE=0 MIX_ENV=prod mix run perf/postgres-seed.exs
```

To seed with the candidate package instead, point `SEED_SCRIPT` at the
absolute path to `perf/postgres-seed.exs` in the checkout and run:

```sh
ATTENTION_SERVER_ENABLE=0 /path/to/package/bin/attention_server eval \
  '{:ok, _} = Application.ensure_all_started(:attention_server); Code.require_file(System.fetch_env!("SEED_SCRIPT"))'
```

Set `CAL_BUILD_INFO` to the extracted candidate's `BUILD_INFO` and
`CAL_ARCHIVE_SHA256` to the candidate archive digest. The script prints the
path to the synthetic publication identity. Start the packaged Server with
`ATTENTION_SERVER_ENABLE=1`, `ATTENTION_SERVER_STORE_BACKEND=postgres`,
`ATTENTION_SERVER_POSTGRES_SERVE_MODE=isolated`, and
`ATTENTION_SERVER_POSTGRES_IDENTITY_FILE` set to that path. Use the runtime
login and set the existing TLS and port variables for the device and web
listeners. The fixture requires no Hosted services or installer run.

The effective write scope is one PostgreSQL transaction per personal send.
It locks the recipient and Agent feed heads until their changes and the
idempotency receipt commit. Clients continue to read the committed feed by
its existing revision, and an Agent page uses one snapshot for its bounds
and projections. Comment answers use the existing conditional terminal write.

The personal performance workload uses fresh request messages, device inbox
reads, device SSE and `Last-Event-ID` reconnect. It uses no push or browser
subscriptions. Compare the backends at overlapping stored counts per
recipient. PostgreSQL currently rebuilds the recipient's rank view from their
ordinary messages and replies while holding that recipient's feed lock. Agent
catch-up also holds a connection while projecting one bounded page.

The isolated path covers ordinary Agent message changes and advisories
produced by new PostgreSQL operations. The reader returns a storage error and
keeps the saved position if a page contains unsupported imported chat entries
or imported session advisories without the runtime ID lookup. Shared-capable
feeds need the separate shared slice. Organization accounts may discover
shared features through `/v2/me` today.

The PostgreSQL path does not expose Agent listening presence or focus frames,
push hints or delivery, Progress reminder scheduling, or answer handoff
receipts. It accepts fresh personal sends without files, grouped choices or
supersedes, and comment answers from the recent certificate lane. Retained
certificate-lane answers and other answer kinds are outside this fixture.
The released default remains SQLite.

## PostgreSQL Step 2 busy group

Use a separate fixture with one synthetic organization and provision its
active seats with the same manifest. Set `CAL_GROUP_NAME` when seeding. The
seed gives every active seat group membership and creates group ID
`step2-fixture-group` in the Server's self-hosted organization. Start the
same Server with its existing `ATTENTION_SERVER_SHARED_MESSAGES=1` and
`ATTENTION_SERVER_GROUPS=1` options.

Send with the released `Harklight-Features: shared_messages,groups` header
and `"recipients":{"kind":"group","name":"<CAL_GROUP_NAME>"}`. Use the same
header on each device's inbox and feed. Pass the inbox's continuation back
with `Harklight-Continuation` on the feed and resume with `Last-Event-ID`.
Match the Agent response's shared ID to `shared.shared_id` on each device
event. Each recipient has its own item ID. The group case exercises the
first-answer policy. A second answer to the same request gets the released
`409 already_answered` response.

A shared Agent obtains its feed continuation from its delivery baseline.
The baseline replays supported personal comment answers and shared answers
in feed revision order. Unsupported chat entries and other ordinary terminal
responses still cause the baseline to fail before it issues a position.
Baseline setup and pagination are outside the timed group workload.

Group send and answer update the affected device feeds and the originating
Agent feed transactionally. The writer holds locks for those feeds and the
answered message. It allocates no group-wide sequence. This portion of
the fixture supports group messages and the first winning answer. Chat
writes, other answer policies and delivery handoff acknowledgments remain
outside the benchmark.
