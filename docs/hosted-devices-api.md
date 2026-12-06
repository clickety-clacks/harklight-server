# Hosted Devices loopback API

Hosted serves Devices inside its signed-in account shell. These routes give it
the operations. They run on the SaaS-only HostedHTTP loopback listener, with
the same trust as `/accounts` and `/connector-grants`: Hosted has already
authenticated the person. Do not forward them through public ingress. The
Server's own `/devices` page stays for self-hosted Servers.

Every path is scoped by `{person}`, the Hosted account's person id. The Server
acts as that person's account owner with its server-held owner key, applying
the checks the dashboard applies to the person's own devices. It never touches
another person's rows. An unknown person is `404 {"error": "not_found"}` on
every route.

Bodies are JSON objects up to 4,096 bytes. Errors are `{"error": "<token>"}`.
A body with a missing or wrongly typed member is `400 invalid_request`.

| Route | Request | Success |
| --- | --- | --- |
| `GET /persons/{person}/connections[?include_removed=1]` | — | `200 {connections, pending}` |
| `POST /persons/{person}/pending/{code}/approve` | `{key, expires_at_ms, name?}` | `200` connection |
| `POST /persons/{person}/pending/{code}/decline` | `{key, expires_at_ms}` | `204` |
| `DELETE /persons/{person}/connections/{id}` | — | `204` |
| `PUT /persons/{person}/connections/{id}/name` | `{name}` | `200` connection |
| `POST /persons/{person}/invitations` | `{kind, request_id}` | `200` invitation |

## Connections

```json
{ "id": "<device key or connector grant id>", "kind": "device" | "agent" | "connector",
  "name": "Build box", "state": "active" | "removed", "platform": "ios",
  "created_at_ms": 0 }
```

- `kind` is `agent` for agent connections, `device` for phones and other
  devices, and `connector` for Hosted connector grants. A connector grant's
  agent connection is the same connection and is listed once, by grant id.
- `name` is the connection name: the Devices label, which is also `via.label`.
- `platform` appears only on `device` rows the Server knows came from the
  Harklight iPhone app (a native sign-in or a phone enrollment).
- `created_at_ms` appears when the Server knows it. The Server records no
  last-use or removal time, so `last_used_at_ms` is never present.
- Removed connections are listed only with `?include_removed=1`.

## Pending requests

```json
{ "code": "<approval code>", "name": "<label the request sent>", "kind": "device" | "agent",
  "key": "<requested device key>", "expires_at_ms": null }
```

Only requests this person may approve are listed. `code` is the code the
joining device shows. Approve and decline bind to the request the person saw:
send back `key` and `expires_at_ms` exactly as listed, `null` included (current
requests have no deadline). The approval `name` is optional, trimmed, and
defaults to the request's label.

Errors: `404 not_found` (unknown, or another person's code), `409
request_changed` (the key or deadline doesn't match, or the request already
closed), `410 expired` (an older stored request whose deadline passed).
Approving an approved request again returns the same connection.

## Remove and rename

Removing a device or agent connection revokes it, as Remove on the dashboard
does. Removing a connector revokes its grant. Removing an already removed
connection is `204`; another person's connection is `404 not_found`.

A name is trimmed with whitespace runs collapsed. Empty, or over 200
characters, is `400 invalid_name`. A rename changes the stored Devices label or
connector label, and so `via.label` from then on. A connector re-provision with
a label writes the same stored name.

## Invitations

```json
{ "kind": "agent", "join_url": "harklight://join#…", "tappable_url": "https://…/join#…",
  "setup_command": "harklight-agent setup '…'", "expires_at_ms": null, "server_name": "…" }
```

These are the values the dashboard's Invitation ready page shows;
`setup_command` is present for agent invitations. `request_id` is a UUIDv4 and
makes creation idempotent. A new id doesn't cancel earlier invitations. A full
invitation capacity is `409 invitation_limit`; other failures are `503
storage_unavailable`.
