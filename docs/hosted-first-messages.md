# Hosted first-message counts

`POST /admin/first-messages` uses the existing plain HTTP Hosted loopback
listener. It has no separate credential and is not a public endpoint.

Request:

```json
{"person_ids":["person-a","person-b","unknown-person"]}
```

Response (HTTP 200):

```json
{"accounts_sent":2,"days":[{"day":"2026-12-01","accounts":1},{"day":"2026-12-03","accounts":1}]}
```

Each supplied person counts once, on the UTC day of the earliest agent-authored
message the Server still holds for them. Time is the Server's original message
acceptance time, rather than the agent-supplied creation time. Agent CLI and
MCP/connector connections count, including shared messages authored by that
person's agent. Receiving someone else's shared message does not count.
Automatic Hosted FYIs and system notices do not count. Duplicate and unknown
person ids do not add accounts. Days are ascending and contain only positive
counts. An empty roster returns `{"accounts_sent":0,"days":[]}`.

The read uses existing retained messages on SQLite and PostgreSQL; it adds no
history. A withdrawal or deletion removes a message from this calculation only
when the Server no longer holds it. The response contains aggregate counts
only, with no person records or message content.

A malformed request returns HTTP 400 with `{"error":"invalid_request"}`.
Unavailable storage returns HTTP 503 with `{"error":"storage_unavailable"}`.
