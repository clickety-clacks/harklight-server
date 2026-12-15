# Hosted Connections

Hosted renders the Connections page itself. It lists the account's Hosted MCP
connector grants from its own records and everything else from the Server
through the routes below. Self-hosted installations keep the Server's own
Connections page, which is unchanged.

The routes are on the existing trusted loopback management listener, with the
same authority as `/agent-connect/*` and `/persons/{person_id}/agent-connected`:
the Hosted component derives `person_id` from the signed-in account. They are
not part of the `/v2` client API, so no `Harklight-Api-Version` applies.

## List

`GET /persons/{person_id}/connections` returns `200`:

```json
{"connections": [
  {"id": "<64 lowercase hex>", "name": "Sample phone", "kind": "device", "platform": "ios",
   "added_at": 1765500000000, "last_active_at": 1765530000000},
  {"id": "<64 lowercase hex>", "name": "Claude Code on laptop", "kind": "agent", "platform": null,
   "added_at": 1765400000000, "last_active_at": 1765440000000},
  {"id": "<64 lowercase hex>", "name": "Web browser", "kind": "web", "platform": null,
   "created_at": 1765400000000, "added_at": 1765400000000, "last_active_at": 1765450000000}
 ]}
```

`connections` holds the person's devices, agent connections and signed-in
browsers whose sessions are still valid. MCP connector grants and
their agent connections are not listed, nor are enrollment requests still
waiting for approval: an agent appears once it is connected. Order is not
significant.

- `id` is a device's key, or for a browser the lowercase hex SHA-256 of its
  session.
- `name` is a device's label, as Rename sets it, or `Device` and the first
  eight characters of its key when it has none. A browser is `Web browser`; the
  Server keeps no other name for it.
- `kind` is `device` for the Harklight app, `agent` for a Harklight Agent
  connection (Claude Code, Codex, Tightbeam or another), and `web` for a
  signed-in browser. A device follows its enrollment's agent marker, except
  that one recorded as reading the person feed is a `device` (app builds
  before enrollment kinds were sent enrolled as agents). The Server does not
  know which program an agent is beyond its name. Treat a value you do not
  know as other.
- `platform` is as the Server's Connections page sets it: `ios` for a
  `device` enrolled with a certificate (only the iPhone app enrolls such a
  device; the Server does not tell iPhone from iPad), and `null` otherwise,
  including a phone that signed in through Hosted.
- `added_at` is when a device was enrolled with a certificate or when a browser
  session was created, in milliseconds since the epoch. It is `null` when the
  Server has no creation or enrollment time.
- `created_at` is present on browser rows only and equals `added_at`. Legacy
  sessions without a recorded creation time return `null` for both. Clients
  can treat an absent field from an older Server the same as `null`.
- Browser sessions expire after 90 days from the latest recorded browser
  activity or creation. A legacy session with neither timestamp stays valid
  until its first recorded use starts the inactivity window. Expired sessions
  disappear from this list and cannot authenticate.
- `last_active_at` is when the connection last used the client API with its
  own credential, in milliseconds since the epoch, at day precision, from the
  per-connection record described in
  [api-versions.md](api-versions.md#per-connection-record). It is `null` until
  the connection first uses the API on a Server that records it.

Errors: `404 {"error":"unknown_person"}` for a person that is not a Hosted
account, and `503 {"error":"storage_unavailable"}`.

## Remove

`DELETE /persons/{person_id}/connections/{id}` returns `204` with no body.

For a device or agent connection it is Connections' "Remove device
permanently": the device is revoked, its certificate and sessions are refused
from then on, and the removal is recorded with the actor `hosted_component`.
For a browser it is Sign out: the session ends and its open feeds close.

Errors: `404 {"error":"not_found"}` when `id` is not one of the person's
listed connections (including one already removed, expired or signed out, and a
connector grant's connection: revoke the grant with
`DELETE /connector-grants/{id}`), and `503 {"error":"storage_unavailable"}`.

## Rename

`PUT /persons/{person_id}/connections/{id}/name` with `{"name": "..."}` returns
`200 {"id": "<id>", "name": "<stored name>"}`. It is Connections' Rename: the
name is trimmed with whitespace runs collapsed and must be 1 to 200
characters. It applies to devices and agent connections.

Errors: `400 {"error":"invalid_name"}`, `404 {"error":"not_found"}` (including
browsers), and `503 {"error":"storage_unavailable"}`.
