# E2e stack fixture

`stack` starts real Harklight Servers from release packages for end-to-end tests,
each in a scratch folder with its own certificate authority, free ports and data.
It writes `stack.json`, which tells any client how to connect. Harklight's and
Tightbeam's e2e harnesses both use it.

It ships in every Server package as `fixtures/e2e-stack/stack`. Take it from the
release marked latest and point it at whichever package you want to start: the
current release, the previous one, a candidate or an older release such as
0.1.49. It uses only the package's own `bin/harklight-bootstrap`,
`bin/attention_server` and `bin/harklight`, so older packages work unchanged.

It needs Python 3.12 or later and `openssl`, and runs plain processes, with no
containers and no root. Release packages are Linux x86_64. The script itself uses
nothing Linux-only, so it can also start a package folder built on macOS. Each Server listens on free ports, so several stacks
and several runs can share a host.

The Agent is an input. Every verb that uses an Agent takes the path of a
`harklight-agent` binary that you supply. The fixture never downloads one.

## Verbs

Every verb takes `--root DIR`, the scratch folder that holds `stack.json`.
Verbs that act on one Server take `--server NAME` (default `main`).

```sh
stack up --root R --server-package harklight-server-0.2.46-linux-x86_64.tar.gz --people owner,alice
stack enroll --root R agent bot --agent ./harklight-agent             # agent sender for the first person
stack enroll --root R device phone --agent ./harklight-agent          # the person's own client
stack enroll --root R device alicephone --person alice --agent ./harklight-agent
stack enroll --root R person bob                                      # another person
stack seed --root R bot                                               # standard messages
stack person --root R phone inbox                                     # act as the person
stack person --root R phone answer --item-id i2 --request-revision 1 --choice choice-1
stack owner --root R invite                                           # owner actions
stack stop --root R; stack start --root R
stack upgrade --root R --server-package NEWER.tar.gz [--via BRIDGE.tar.gz]
stack down --root R
```

| Verb | What it does |
|---|---|
| `up` | Copies or unpacks the package into the root, bootstraps state with its own CA, creates one person per name in `--people` (default `owner`), picks free ports and starts the Server. Add more Servers to the same root with `--server NAME`. Options: `--listen ADDR` (address every listener binds and clients connect to; default 127.0.0.1), `--cert-name NAME` (DNS name in the Server certificate; default localhost), `--web DIST` (a Web bundle laid over the bundled one), `--chat-window-ms N`, `--feature-flags FILE`, `--push-sink` (see below), and `--env KEY=VALUE` for any other start-up setting. |
| `enroll person NAME` | Adds a person with its own owner credential. If the Server is running it is stopped and started around this, because only one process may write the store; that cuts every open connection. Tests that run in parallel should create their people with `up --people`. |
| `enroll device NAME` / `enroll agent NAME` | Real enrolment: the package's `harklight enroll start`, owner approval of that exact request, then `enroll status`. `--person` picks the person (default: the first). `--agent` records the Agent this identity uses. `--label` sets the device label the owner sees (default `e2e NAME`). An `agent` identity is also granted the sender prefix `--sender-grant` (default `app:e2e/`) on Servers that use sender grants. |
| `importance-feedback [--person P] on\|off` | Switches Not pressing, Buried and the trace on or off for one person, as Hosted does for its administrators. No self-hosted Server can do this: the fixture writes this root's synthetic store with the package's own code, stopping and starting a running Server around it, which cuts every open connection. Read a person's trace with the package's `harklight operator importance-trace --store STATE_DIR/relay.sqlite3 --person PERSON_ID`, running Server or not. |
| `owner [--person P] COMMAND ARGS` | Runs the package's `harklight owner COMMAND` with that person's owner credential and the Server's owner endpoint: `approve --code`, `decline --code`, `invite`, `sign-in-code`, `browser-sign-in`, `revoke-device --device` and the rest. Confirmation words are typed for you. `invite`, `browser-sign-in` and `sign-in-code` write to a private file in the root unless you pass `--output`; for `sign-in-code` the file holds just the one-time code. |
| `person [--agent BIN] IDENTITY ARGS` | Runs the identity's Agent with ARGS and that identity's client environment: `answer`, `seen`, `person-reply`, `dismiss`, `inbox`, `item-get` and so on. When the Agent has no such command (Agents for protocol 0.1 have no person commands), ARGS go to the package's own `harklight device` client instead (`read`, `respond`). Output and exit status are the client's. |
| `seed IDENTITY` | Sends a standard set through an agent identity's Agent: an FYI, a Request with the choices Proceed and Defer, and a Request asking for a written reply. Titles are unique per run. Each send's result is recorded under `seeded`. |
| `stop` / `start` | Stops or starts the Server on the same data and ports. |
| `upgrade --server-package NEW [--via BRIDGE]...` | Stops the Server, keeps a stopped backup of its state under `backups/`, starts and stops each `--via` package in turn, runs NEW's stopped-store converter when NEW writes FORMAT31 or later, then starts NEW. A 0.1 store needs `--via` a 0.2.16 to 0.2.20 package, as SELF_HOST.md describes. |
| `down` | Stops every Server in the root and anything else still running from it, then deletes the root. |

Verbs that change the stack (everything except `person`) take a lock on the root,
so they run one at a time and can be called from parallel tests. `person` doesn't
change `stack.json` and runs freely.

An `agent` identity's sender grant is a prefix: send with any sender id under it,
such as `app:e2e/my-test`. Servers that no longer use grants accept any sender id.

Messages between people follow the Server's own rules: a person sees what is
sent to them. Seed from an agent identity that belongs to the person you want
to receive the messages.

`--push-sink` starts a small HTTP listener on 127.0.0.1 next to the Server and
points the Server's `ATTENTION_SERVER_PUSH_RELAY_URL` at it, so the Server accepts
push registration and its pushes are captured instead of sent. The sink answers
the push relay contract: `POST .../servers` gets `201 {"key": "v1.<server>.capture"}`
and every other request gets `200 {"apns_status": 200}`. It appends each request
to `push_sink.captures` as one JSON line: `at_ms`, `method`, `path`, `headers`
and `body` (parsed JSON when it is JSON). The Server registers with the sink and
sends pushes on its own schedule. Pushes to one device are about five minutes
apart, so wait on the captures file with a deadline rather than a fixed sleep. The
sink keeps running across `stop`, `start` and `upgrade`, and `down` stops it.

The relay route carries no alert text. To capture what the Server would send to
Apple directly (alert text, sender names, badge), bring your own sink: the
Server's APNs client speaks only HTTP/2 over TLS, which this script does not
serve. Pass its address and trust root with `up --env
ATTENTION_SERVER_TEST_APNS_URL=https://...` and `--env
ATTENTION_SERVER_TEST_APNS_CA_FILE=...`, together with the normal
`ATTENTION_SERVER_APNS_KEY_PATH`, `ATTENTION_SERVER_APNS_KEY_ID` and
`ATTENTION_SERVER_APNS_TEAM_ID` settings (any P-256 key and ten-character ids).
Servers built from harklight-server PR #694 onward honour the test address.

`--chat-window-ms` sets the Server's `ATTENTION_SERVER_CHAT_WINDOW_MS` start-up
setting, which shortens the Chat window for tests. Servers that predate the
setting ignore it. `settings_read` in `stack.json` says, for each setting, whether
the running package's start-up configuration reads it, so a test can tell that a
short window did not apply and report that instead of waiting.

Browser sign-in. A Server started with `up --env ATTENTION_SERVER_SIGN_IN_S1=1`
(durable sign-in, Server 0.2.32 and later) refuses one-use browser sign-in
links. Sign a browser in the Server's own way instead: `stack owner [--person P]
sign-in-code --output FILE` issues a one-time code (one use, ten minutes) and
writes it to FILE; the browser opens `/sign-in` on the Server's Web address,
enters the code in the One-time code field and submits. The session survives
`stop`/`start` and `upgrade`. On a Server without durable sign-in,
`sign-in-code` fails and `browser-sign-in` gives the link as before, so a
caller can try the code first and fall back to the link.

Other test-only start-up settings work the same way through `up --env`, for
example `ATTENTION_SERVER_TEST_CLOCK_OFFSET_MS`, `ATTENTION_SERVER_TEST_APNS_URL`
`ATTENTION_SERVER_TEST_APNS_CA_FILE` (harklight-server PR #694) and
`ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS=<floor_ms>,<spacing_ms>` (Progress
reminder timings, normally 30 minutes and 24 hours). Each is
recorded under `settings`, with `settings_read` showing whether the Server reads it.

## stack.json

`stack.json` is rewritten after every verb. Clients take every address and path
from it.

```json
{
  "schema": 1,
  "root": "/abs/root",
  "servers": {
    "main": {
      "version": "0.2.46",
      "source_commit": "<commit>",
      "package_sha256": "<sha256 of the .tar.gz; null when started from a folder>",
      "package_dir": "/abs/root/main/packages/0.2.46",
      "history": [{"version": "0.1.49", "source_commit": "...", "package_sha256": "...", "backup": "/abs/..."}],
      "running": true,
      "pid": 12345,
      "log": "/abs/root/main/logs/server.log",
      "dir": "/abs/root/main",
      "connect": "127.0.0.1",
      "name": "localhost",
      "ports": {"device": 0, "enroll": 0, "owner": 0, "origin": 0, "dashboard": 0},
      "ca_file": "/abs/root/main/state/tls/ca.pem",
      "state_dir": "/abs/root/main/state",
      "web_url": "https://localhost:<dashboard port>/inbox",
      "settings": {"ATTENTION_SERVER_CHAT_WINDOW_MS": "5000"},
      "settings_read": {"ATTENTION_SERVER_CHAT_WINDOW_MS": false},
      "people": {
        "owner": {
          "person_id": "<uuid>",
          "owner_cert": "/abs/.../identity.pem",
          "owner_key": "/abs/.../identity.key",
          "identities": {
            "phone": {
              "kind": "device",
              "dir": "/abs/root/main/identities/phone",
              "agent": "/abs/harklight-agent",
              "env": {
                "HARKLIGHT_IDENTITY_DIR": "/abs/root/main/identities/phone/identity",
                "HARKLIGHT_CA_FILE": "/abs/root/main/state/tls/ca.pem",
                "HARKLIGHT_DEVICE_PORT": "<port>",
                "HARKLIGHT_AGENT_STATE_DIR": "/abs/root/main/identities/phone/state",
                "HARKLIGHT_ORIGIN_PORT": "<port>"
              }
            },
            "bot": {"kind": "agent", "sender_grant": "app:e2e/", "...": "same fields as above"}
          }
        }
      },
      "seeded": [{"identity": "bot", "kind": "request-choice", "title": "Seed choice ...", "result": {}}],
      "push_sink": {"url": "http://127.0.0.1:<port>", "captures": "/abs/root/main/logs/push-captures.jsonl", "port": 0, "pid": 12346}
    }
  },
  "hosted": {"site_url": "https://...", "mail_url": "http://..."}
}
```

`hosted` is written only by Hosted's candidate-stack scripts, when they wrap a
Server in the Hosted site: `site_url` is the Hosted site address and `mail_url`
the local mail catcher. The fixture never writes it and keeps it as it is. A
script that writes `stack.json` holds an exclusive `flock` on `ROOT/.lock` while
it reads and rewrites the file, as the fixture's own verbs do.

The schema stays at 1 and only grows: fields are added, never renamed or removed.

The first name in `people` is the person the bootstrap created; the Web dashboard
belongs to that person. Identity names are unique within a Server. Each identity
folder also has `client.env`, the same environment as shell `export` lines.
`ports.origin` is used only by protocol-0.1 Agents. `fixture.log` in the root
records every command the fixture ran and its output.

The root holds private keys and synthetic data. Keep it on the test host and
don't upload it.
