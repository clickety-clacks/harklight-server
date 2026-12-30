# Relay memory

The Relay keeps the current Engine, its indexes, the current priority and rank
views, and the current snapshot encoding cache. Snapshot encoding runs in the
store owner, where the cached records and compressed fragments can share memory
with the snapshot. The SQLite worker receives the encoded binary and transaction
rows. Snapshot encoding and blob cleanup run in the owner. The read barrier
still serves eligible reads from the committed generation while the SQLite
worker writes.

A commit to the keyed store hands the SQLite worker the changed records and the
rows of its side tables, never an Engine. The worker is a separate process, so
anything it is handed is copied into it, and an Engine is most of the Relay's
memory. The steps of a commit that read an Engine (the retained receipt of an
app write, a shared chat or a group change, and sign-in activation) run in the
Relay when the worker's transaction reaches them, on the same connection.

Retained snapshot memory grows with the number and byte size of live records
(messages, conversation and lifecycle events, sessions, receipts, and other
stored facts), the keys in their indexes and projections, and the compressed
bytes of the current snapshot. The cache holds one generation. During a write
the owner can temporarily hold the prior and next generations, with unchanged
records and compressed fragments shared. Encoding can also allocate an output
binary as large as the compressed snapshot. BEAM heap and allocator capacity,
SQLite, active connections, and temporary request data add to process RSS.
Unique Agent Show receipts add a traffic-dependent term for their existing
30-day retention window.

## Memory outside the Relay

The packaged Server loads a library's code when it is first called
(`RELEASE_MODE=interactive`, set in the release's `env.sh`). Its own modules
are loaded when it starts. Starting it with `RELEASE_MODE=embedded` in the
environment loads every bundled library at start instead, which costs about
60 MB of resident memory on a running Server and more on an idle one.

Each HTTP listener runs ten acceptor processes. A connection gets a process of
its own once accepted, and a listener's connection ceiling is the library's
default.

## Memory and the saved store

The Relay answers from memory and saves only the records a change names. Once a
second, between requests, it compares one range of 200 records with the saved
store: first every saved row with memory, then every record in memory with the
saved keys. After the last range it starts again. The place it has reached is
not saved, so a restart starts over.

The records of a range that differ are saved again from memory through one
normal commit, together with their index rows, and each is logged:

```
event=harklight_store_mismatch record=messages resource=item:i12 key=<sha256> difference=not_saved outcome=repaired
```

`resource` gives the item or entry number, for messages and conversation events.
Server logs do not name people or their keys, so `key` is the SHA-256 of the
row's `relay_records` key. To see which record it is, give the hash and a copy
of the store to:

```sh
python3 - relay.sqlite3 <sha256> <<'PY'
import hashlib, re, sqlite3, sys
db = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
for (key,) in db.execute("SELECT key FROM relay_records"):
    if hashlib.sha256(key).hexdigest() == sys.argv[2]:
        print(*(part.decode() for part in re.findall(rb"[ -~]{2,}", key)))
PY
```

It prints the readable parts of the key: the kind of record, then the person and
the ids. A record logged as `not_saved` and `not_repaired` has no row to find.
`difference` is `not_saved`, `only_saved`, `changed` or
`unreadable`. `outcome` is `repaired`, `not_repaired` when the commit refused
the record in memory, or `saved_is_newer` when the saved generation is ahead of
memory. The last two change nothing. When a commit of several records is
refused, the next steps try each half of them, so that only the refused record
is left out. Any of these lines means that a change was
saved without its mark, or that the saved row was damaged, and is worth a report.

A restart before the comparison reaches a record loads the saved side. If that
side is incomplete, for example a feed entry without its feed's high, the store
does not open.

Each commit first checks the collections in which no record is named. If one of
them changed, nothing is written, the request fails with the retryable
`storage_unavailable`, and the Server logs
`event=harklight_unmarked_change records=messages outcome=refused`. The check
does not read the rows, so it cannot see a record left out of a collection in
which another record is named. All feeds of a kind count as one collection.
Only the comparison above finds such a record.

### Parked chats

A parked chat is the Chat of a closed item whose entries are kept in the saved
store only: the item record stays in memory, its conversation events and the
index entries made from them do not. The Relay remembers which chats are parked
(`AttentionServer.ParkedChats`): for each, how many entries it has saved, the
position and order of its newest agent reply, which ranking reads without the
chat, and whether any entry holds stored large content. The comparison above leaves a parked chat's saved entries alone
instead of removing them as `only_saved`, and the checks of a commit count them
with the entries in memory.

A read of a parked chat goes to the saved store. The Relay reads the whole chat
through the item's rows in `relay_entries`, uses it for that one step, and keeps
nothing: the chat stays parked. The index entries of a parked chat are made
only for a reader that looks an entry up through them; a catch-up reads the
entries alone. The entries are searched for large-content markers to attach
only if the chat holds stored large content. Reading a chat costs the same however much history the store
holds.

A write to a parked chat brings the whole chat back into memory first, so the
write runs on the records it would have had: a new entry, a change to an
existing one, a read position, or a change to the item itself. The commit then
compares against a state with the same chat brought back, so the entries the
chat already had are not saved again and add no change-log rows. Deleting an
account brings every parked chat back first, because that commit weighs every
record against every other.

Chats are parked while the temporary flag
`ATTENTION_SERVER_PARK_CLOSED_CHATS` is on
([feature-flags.md](feature-flags.md)). A packaged Server has it on by default,
and `ATTENTION_SERVER_PARK_CLOSED_CHATS=0` turns it off. With it on, the
Relay looks once a minute, and first a second after it starts, for chats in
memory that are due: the item closed at least a day ago
(`ATTENTION_SERVER_PARK_CLOSED_CHATS_AFTER_MS` sets another time, in
milliseconds), every agent reply in the chat has been read, and no bounce choice
is waiting on the item. It parks those and collects the memory they held. A chat
that a write brought back is parked again at the next look, once it is due
again.

Receipts are parked with the chats (`AttentionServer.ParkedReceipts`). A
receipt records that a write with a given operation id was taken, and what it
answered; it is asked for by its exact key when a write arrives. With the flag
on, the same look moves the receipts saved since the last one out of memory, and
out of the index of who owns each record, which names records in memory. A write
whose receipt is not in memory reads it from the saved store by that key. A
change that needs every receipt brings them all back first: an account
deletion, a test-account reset, and any change after which a person's or an
actor's records are checked again (a person removed, a device or agent whose
identity changed). The periodic comparison with the saved store leaves parked
receipts alone, and still reports a saved receipt that cannot be read.

An agent's feed holds a copy of each chat entry the agent was told or said,
and the delivery acknowledgments recorded for it. An item's feed entries can be
kept in the saved store only, like its chat (`AttentionServer.ParkedFeeds`): the
Relay remembers per item how many entries of each agent's feed are out of
memory, and each feed counts its own, so the two still add up to the feed's
high position. A read of one such entry, or of its acknowledgments, goes to the
saved store by its exact key. A write that concerns one (a new entry for the
item, an acknowledgment, a receipt or an action recorded against an entry)
brings the item's feed entries back first, together with its chat.

The look described above parks an item's feed entries once the item has been
closed for the same time, its chat is out of memory, and no new baseline would
serve any of its entries to the agent again. That is so for a person's turn or
answer once the agent has confirmed it (a receipt, an action on it, or
delivery to a listener), and for an answer given by another agent or by
default once a baseline or the feed has served it. Until then the entries stay
in memory, while the chat itself is parked as before. An agent's baseline
therefore passes over parked entries without reading them. The one reader that
still needs them is a retry of the baseline page that served such an answer:
it finds the parked entries that its own attempt marked through `relay_feed`
and serves them again. The stored status of an agent session
(`Conversation.status/5`) counts the entries in memory only; the Server uses
its availability, which does not depend on entries.

The files that parked feed entries name stay known to the Relay
(`parked_feed_uploads` in the route index), so both indexes of referenced
files still count them when they are built from memory.

A start with the flag on does not load the chats that look would park. It reads
the saved records up to three times (`AttentionServer.Store.ParkedStart`). The
first reading loads everything but chat entries, which tells which items have
been closed long enough. The second reads the chat entries: those of every other
chat are loaded, and those of a closed chat are checked as a load checks them
and summed up into what the Relay remembers of a parked chat. A closed chat that
turns out to have an unread agent reply, or a large-content marker without its
file, belongs in memory, so a third reading loads those. An item's feed entries
are read with the chat entries and treated the same way: those the look would
park are checked as a load checks them (the entry, the files it names, and
the acknowledgments, receipt and action recorded against it) and summed up
into what the Relay remembers of them, and the third reading loads those of an
item whose chat stays in memory, whose agent has not confirmed them all, or
which hold a large-content marker without its file. Start-up memory then
follows the chats and feed entries that are loaded, not the history saved. The large content of
the chats and feed entries left out is kept: their rows in
`relay_large_data_refs` stay as saved, their files are verified, counted as
owned and not pruned. Receipts are not
loaded either, apart from those of browser sessions, which a start goes through
and removes; each receipt left out is checked to belong to a known actor, as a
load checks it. A start with the flag off loads every chat and receipt, as
before.

A start checks every loaded record before anything can be read from the saved
store, so no such check may need an entry of a chat that was left out. Two
checks concern entries of an item's chat: the delivery acknowledgments of an
agent's feed entry, and a receipt made from such an acknowledgment when an
agent reports what it did with a file. For a parked chat both go by the feed's
own record of the acknowledgment and leave the chat's entry unread. The same
holds for feed entries: the check of everything in memory passes over a
receipt or an action recorded against a parked feed entry, which was checked
with its entry.

## Reproduce

Use a Linux development environment with Elixir 1.19.5 and OTP 27.3.4.21.
The script accepts a fresh directory for the seed and reopens only a directory
it marked as synthetic. Run each case in two separate BEAM instances with
two schedulers. The Server application starts its Registry and the script
starts the Relay directly. It opens no network listeners.

```sh
export ATTENTION_SERVER_ENABLE=0 MIX_ENV=prod ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1'
mix deps.get
mix compile
scratch=$(mktemp -d)
mix run --no-compile scripts/relay-memory.exs seed "$scratch/fixture" 1600 1600 10
mix run --no-compile scripts/relay-memory.exs measure "$scratch/fixture" 1600 10
```

Pass the desired final message count, discussion event count, and session count
to `seed`. The fixture contains 20 fewer messages so `measure` can add the
last 20 through the Relay. It then repeats 750 existing operations, cursor
reads and bounded requests to `GET /v2/inbox`. It records RSS after a 15-second
idle period.
The script measures a forced major GC separately and reports process, ETS,
binary, and field sizes. A flattened field size counts shared subterms for
each reference and serves as an upper bound for copied heap terms.

## Measurements

Linux x86-64, two schedulers, 4 GiB cap. The baseline was `97f9a78`.
Values are in MiB. Each case starts with a fresh synthetic store.

| Messages | Discussion events | Sessions | Peak RSS before → after | RSS after 15 s idle before → after |
| ---: | ---: | ---: | ---: | ---: |
| 400 | 400 | 10 | 383 → 148 | 126 → 109 |
| 1,600 | 1,600 | 10 | 1,462 → 250 | 286 → 137 |
| 5,000 | 5,000 | 10 | 3,220 → 522 | 877 → 266 |
| 1,600 | 1,600 | 1,600 | 1,247 → 311 | 405 → 158 |
| 1,600 | 16,000 | 10 | 3,561 → 646 | 876 → 257 |
| 2,400 | 100,000 | 10 | Killed at 4 GiB during open → 2,364 | — → 958 |
