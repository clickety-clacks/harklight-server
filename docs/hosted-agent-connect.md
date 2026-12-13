# Agent Connect

The Agent starts or resumes a certificate enrollment on a Server's web origin.
The browser handles sign-in and consent. Server owns the pending request and
commits the exact certificate key and label under the approving account. Hosted
and self-hosted Servers use the same public API, so the Agent needs no
per-installation variant.

- On Hosted, the Hosted component serves the approval page and handles account
  selection through the management adapter below.
- On a self-hosted or local Server, the Server's own dashboard serves the
  approval page at `/account/agents/connect/<ref>`. The person signs in with the
  dashboard's usual sign-in, can edit the proposed connection name and chooses **Connect**
  or **Decline**. The approval URL uses the origin the agent reached: the
  configured public origin when one is set, otherwise the dashboard's own host
  and port, such as a LAN address. Self-hosted approval needs guided enrollment
  configured (`ATTENTION_SERVER_JOIN_NAME`); otherwise the three routes return
  400 `unsupported`.

## Public Server API

All three routes use POST over HTTPS on the Server's web origin: the Hosted
origin, or a self-hosted dashboard. An account cookie provides no authority for
these requests.

- `/v2/agent-connect/start` takes `request_id`, `public_certificate` (PEM),
  `label`, and `status_secret_hash` (lowercase hex SHA-256 of the 32-byte status
  secret). A successful response is
  `{"attempt_id":"<attempt>","approval_url":"https://app.example.test/account/agents/connect/<ref>","state":"pending"}`.
  Save the original request and private status secret before submitting it.
  Repeating the same intent under the same request ID returns the initial
  response across Server restart. Read status for the latest outcome.
- `/v2/agent-connect/status` takes `attempt_id` and `status_secret` (the 32
  bytes encoded as lowercase hex). It returns `{"state":"pending"}`, a terminal
  `declined`, `cancelled`, or `expired` state, or the existing approved
  enrollment shape, for example
  `{"state":"approved","person_id":"<person>","device_id":"<connection>","request_generation":1,"server_name":"relay.example.test","device_url":"https://relay.example.test:18443","ca_pem":"<PEM>","ca_sha256":"<64 lowercase hex>"}`.
  The four TLS fields come from the Server's existing guided enrollment
  configuration. `ca_sha256` is the SHA-256 of the certificate DER. An approved
  result includes `account_name` when Hosted has recorded the name.
  Pending attempts use the existing enrollment lifetimes. Revoked connections
  cannot recover an approved result.
- `/v2/agent-connect/cancel` takes the same private proof. It returns the current
  outcome and changes only a pending attempt to `cancelled`. An approval already
  committed remains valid. Revoke an enrolled connection through Connections.

Public errors use the Client API envelope with `error`, `retryable`, and
`request_id`. Codes are 400 `invalid_field`, 400 `unsupported` for a
self-hosted Server without guided enrollment, 401 `unauthorized` for invalid
proof (never on `start`), 404 `not_found` for unknown or revoked attempts, 409 `conflict` for
changed intent or enrollment conflicts, 413 `payload_too_large`, and retryable
503 `storage_unavailable` or `retry_later`.

## Hosted management adapter

Self-hosted Servers do not use this adapter; their dashboard approves directly.

These POST routes are on the existing trusted loopback management listener.
The Hosted component derives `person_id` from its selected eligible account.
Each request contains `browser_attempt_ref` and `person_id`. Approval also accepts
an optional `connection_name`.

- `/agent-connect/inspect` reads the attempt and returns `{"state":"pending","label":"Exact label"}`.
  Inspection does not bind or approve a connection.
- `/agent-connect/approve` accepts optional `connection_name` to name the
  connection on approval. Leading and trailing whitespace is trimmed; a blank
  or missing name keeps the agent's proposed label. The browser field allows
  up to 200 characters, like pending approval. It responds with
  `{"state":"approved","connection_id":"<connection>"}` on approval. Repeating
  approval for the same account returns the same connection ID. A different
  account cannot adopt a bound attempt. Terminal refusal returns its state.
  Inspect and approval replay return `404 not_found` after Connections revokes
  the enrolled connection.
- `/agent-connect/decline` returns the resulting state, such as
  `{"state":"declined"}`. It acts only on a pending attempt.

Management errors return `{"error":"<code>"}` using 400 `invalid_field` (or
`invalid_json` for malformed JSON), 401 `unauthorized`, 404 `not_found`, 409
`conflict`, or 503 `storage_unavailable`. No GET route approves. The browser
reference authorizes neither status reads nor enrollment on its own.
