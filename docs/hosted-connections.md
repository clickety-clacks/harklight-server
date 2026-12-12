# Hosted Connections

Hosted renders the Connections page itself. It lists the account's Hosted MCP
connector grants from its own records and everything else from the Server
through the two routes below. Self-hosted installations keep the Server's own
Connections page, which is unchanged.

Both routes are on the existing trusted loopback management listener, with the
same authority as `/agent-connect/*` and `/persons/{person_id}/agent-connected`:
the Hosted component derives `person_id` from the signed-in account. They are
not part of the `/v2` client API, so no `Harklight-Api-Version` applies.

## List

`GET /persons/{person_id}/connections` returns `200`:

```json
{"connections": [
  {"id": "<64 lowercase hex>", "name": "Sample phone", "kind": "app", "state": "connected",
   "added_at_ms": 1765500000000, "last_active_ms": 1765530000000},
  {"id": "<64 lowercase hex>", "name": "Claude Code on laptop", "kind": "agent", "state": "connected",
   "added_at_ms": 1765400000000, "last_active_ms": null},
  {"id": "<64 lowercase hex>", "name": "Tightbeam on build box", "kind": "agent", "state": "pending",
   "added_at_ms": null, "last_active_ms": null, "review_path": "/devices/waiting/ABCDEFGHJK"}
]}
```

- The rows are the person's devices and agent connections that have not been
  removed, and enrollment requests waiting for this person's approval. MCP
  connector grants and their agent connections are not listed. Order is not
  significant.
- `id` is the connection's device key. A waiting request's `id` is the key it
  asks to connect, which is the connected row's `id` once approved.
- `name` is the connection's label, as Rename sets it, or `Device` and the
  first eight characters of the key when it has none.
- `kind` is `app` for the Harklight app (iPhone or iPad; the Server does not
  record which) or another client that reads the person's inbox, and `agent`
  for a Harklight Agent connection (Claude Code, Codex, Tightbeam or another;
  the Server knows only the name it was given). It follows the enrollment's
  agent marker, except that a device recorded as reading the person feed is an
  `app` (app builds before enrollment kinds were sent enrolled as agents).
  Treat a value you do not know as other.
- `state` is `connected` or `pending`.
- `added_at_ms` is when the connection was enrolled, in milliseconds since
  the epoch, or `null` when the Server has no time for it.
- `last_active_ms` is when an `app` connection last used the API, at day
  precision, from the per-connection record described in
  [api-versions.md](api-versions.md#per-connection-record). It is `null` for a
  connection that has not used the API since that record existed, and always
  `null` for agent connections, whose use is not recorded.
- `review_path` is present on waiting requests only. It is the Server's
  existing review page, where the owner approves or declines; after a decision
  the page returns to `/connections`.

Errors: `404 {"error":"unknown_person"}` for a person that is not a Hosted
account, and `503 {"error":"storage_unavailable"}`.

## Remove

`DELETE /persons/{person_id}/connections/{id}` returns `204` with no body.

It is Connections' "Remove device permanently": the device is revoked, its
certificate and sessions are refused from then on, and the removal is
recorded with the actor `hosted_component`. Removing a connection of this
person that is already removed also returns `204`.

Errors: `404 {"error":"not_found"}` when `id` is not one of the person's
devices or agent connections, including a waiting request (decline it on its
review page) and a connector grant's connection (revoke the grant with
`DELETE /connector-grants/{id}`), and `503 {"error":"storage_unavailable"}`.

## Agent invitations

Tightbeam still connects with an Agent invitation. The Hosted page posts the
same form the Server's Connections page posts, `POST /devices/invitation/new`
with `confirm=new_invitation` and a new UUIDv4 `request_id`, from the account's
signed-in browser, and the Server shows its invitation page. The agent's
request then appears in the list as a `pending` row whose `review_path` opens
the Server's review page. The `/devices/*` pages therefore stay routed to the
Server.
