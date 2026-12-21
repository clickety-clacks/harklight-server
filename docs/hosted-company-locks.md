# Hosted account locks (company offboarding)

The trusted Hosted listener can lock one Hosted account for a named reason and
lift it again. Hosted decides when: it owns the provider conclusions, the
membership checks and which reason a result means. The Server only holds the
lock and refuses the account while any reason holds it. Nothing here is
reachable from outside the loopback listener, and a self-hosted Server has no
such route (its own People lock is unchanged).

## Requests

`POST /person-locks`, body `{"person_id":"…","source":"company"|"administrator","locked":true|false}`

| Status | Body | When |
| --- | --- | --- |
| 200 | `{"person_id","source","locked","sources":[…],"billing_stopped","restricted"}` | Applied (committed) or already so. `locked` is the named source's state; `sources` lists every reason now holding the account, sorted; `restricted` is whether the account is stopped at all (a lock or billing). |
| 400 | `{"error":"invalid_request"}` | A missing or mistyped field, or a `source` other than `company` or `administrator`. |
| 404 | `{"error":"unknown_person"}` | Not a Hosted account. |
| 503 | `{"error":"storage_unavailable"}` | Nothing was applied. |

`GET /persons/:person_id/locks` returns 200 `{"person_id","sources":[…],"billing_stopped":bool}`
or 404 `unknown_person`, to reconcile after a restart.

A request is idempotent and atomic: a 503 or a lost reply means repeat the same request. Who set a lock stays in Hosted; the Server records only the source (its audit shows the Hosted component as actor).  Each reason sets and lifts only its own: lifting
`company` leaves `administrator`, and the account stays locked while either
holds it. The Server never lifts a lock itself, and turning company sign-in off
in Hosted does not touch locks.

## Optional company sign-in help contact

A `source: "company"` request may add `company_sign_in_contact`, an object with
independently optional string `name` and `email` display fields. Omission keeps
the previous projection for compatible existing callers. An object replaces it:
nonblank values are trimmed; `null` explicitly removes the saved contact.
An empty object `{}` or no usable display values also removes it. Administrator-source requests do not change this metadata.
The source-company response echoes the accepted `company_sign_in_contact`
object, using `null` for no saved contact. An older Server may omit the echo;
that acknowledges lock authority, not contact delivery. Hosted may keep separate
contact-only pending work for an ordinary delayed retry, but must still accept
the applied lock and use App fallback. Missing/mismatched optional help metadata
does not fail or block accepted lock authority and never fabricates contact.

Hosted selects only the existing contact for that exact person's team. Contact
edits/removal use the same ordinary projection retry for existing company holds,
including when the team sign-in option is Off. The Server does not infer a team
from a login method, issuer or email, and stores only the optional display values
on the existing account row. Binary keys preserve the existing safe ETF encoding
convention; there is no new table or catalog family. The existing private FORMAT32
export retains the row and Hosted person deletion removes it. Generic import
retaining the record does not promise PostgreSQL live contact serving.

Only authenticated enrolled `GET /v2/me` for that exact person, while a current
company-source hold exists, may expose nonempty
`account.company_sign_in_contact`. It is omitted without usable contact or a
current company hold, including administrator/billing-only pauses. Self-hosted
SQLite reads its existing saved company contact without writing or initializing
settings, and retains this help for a hold when company sign-in is Off.
Contact is help display metadata only: it does not change lock sources,
`account.state`, methods, authorization or recovery. No provider, client secret,
team settings or another person's contact is projected to the App.

## Billing is separate

`POST /delivery-state` keeps its request and response. While the account is
locked it only records the billing state (its response `state` is the state
requested); delivery stays stopped. Lifting the last lock restores delivery
unless billing has stopped it. `billing_stopped` in the `GET` reports it.

## What a locked account is refused

Stored on the account row, so it survives restart. On locking, in the same
commit: the account's own browser sessions end and its approved but unredeemed
app sign-ins are withdrawn. Other accounts signed in on the same browser keep
their sessions. After that:

* Browser sign-in: `POST /session-grants` (browser or app) and
  `POST /sign-in-links` answer 403 `{"error":"locked"}`; a grant issued
  before the lock fails at `POST /session-grants/redeem` with 401
  `unauthorized`; an app sign-in already authorized is refused at redemption.
  This holds for every method (`google`, `apple`, `email_code`, `passkey`,
  `company`).
* Reads, sends, feeds, Agent API and connector grants: delivery is stopped, so
  they answer 403 `account_paused` as for a billing stop; open feeds close,
  and new push stops (see Push below). `GET /v2/me` still answers and reports the
  stopped delivery.
* Approvals made before the lock do not come back when it lifts: pending
  browser grants, sign-in links, app sign-ins and phone links of that person are
  withdrawn when the lock is set (other people's are kept; spent transaction
  markers stay, so a used transaction cannot be issued again), and a phone link is
  also refused while locked (403 `locked` from `POST /session-link-tokens`).
* Push: the lock stops new push claims for the account. Work already claimed
  before the lock commits may still be sent: the dispatcher does not recheck,
  and one already handed to the push service cannot be recalled.
* Nothing is deleted. Messages, devices and grants remain and work again once
  every reason is lifted.

## What an enrolled device can read

An enrolled phone or agent (bearer or certificate) calling `GET /v2/me` gets
`account.company_locked`: `true` when that person holds a company-source lock
(Hosted `company`, or the self-hosted People `company` source), `false` when
the store shows none, and nothing when the store cannot say. It is answerable
while the account is paused and does not change `account.state`. Billing and
administrator holds never count as company, and no other person's lock data is
exposed.

## Rollback and storage

The store format (FORMAT32) is unchanged, but account rows can carry lock fields
and the optional saved contact. Distinguish the intended older reader:

* The immediately preceding, lock-aware Server (for example `7543c8e2`) supports
  the existing locks and billing state but rejects the added contact key.
  Explicitly clear every projected contact on the current Server using
  `company_sign_in_contact: null` (or `{}`), while preserving the current lock
  sources and billing state. Keep the request's `locked` value equal to the
  current company hold; contact removal does not require lifting that hold or
  any other supported hold. Omitting contact preserves it and is not enough.
* A substantially older, lock-unaware reader also cannot read the lock fields.
  That target additionally needs all holds it cannot represent lifted, as well
  as saved contact cleared, subject to the existing compatibility and stopped
  backup/rollback limits in SELF_HOST.md. This is not a general instruction to
  unlock accounts or a promise that arbitrary older code can read this store.

Contact cleanup and lock authority are independent inputs. Rolling back code
alone does not downgrade a store, and these documented prerequisites do not
execute or authorize a live rollback.

Compatibility with older Hosted API callers or a missing contact echo is a
wire contract, distinct from older Server store readers. The earlier synthetic
lock-only rollback check did not cover contact-bearing stores, and this
increment does not claim an older-reader rollback rehearsal. Private FORMAT32
export and generic import retain the complete existing account row; that is
separate from PostgreSQL live lock/contact serving support.

## Not covered here

Hosted must pick the reason, check fresh company authentication before it sends
`locked:false`, and show the person a locked message (the Server's 403 `locked`
and 403 `account_paused` are what it sees). Clients that keep messages already
loaded (web and phone) need their own handling of the stopped-delivery answer.
Notifications already delivered, and copies held outside Harklight, cannot be
recalled. The legacy certificate request line, which is not enabled for Hosted,
still lets a stopped account answer items already delivered, as for a billing
stop.

Evidence: `test/hosted_company_lock_test.exs` (contract, persistence,
billing independence, sessions, withdrawn pending approvals, every sign-in
method, phone, reads, open-feed closing, connector and Agent refusal, failed
write and retry, restore) and `test/hosted_account_test.exs` (push
suppression and refusal of new content).
