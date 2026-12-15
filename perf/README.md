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
