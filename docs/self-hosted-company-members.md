# Self-hosted company member sign-in

Company member sign-in is optional and off by default. An administrator saves
provider settings on **Company sign-in**, then turns it on there. Personal
installations need no company setup. The administrator's **Test my sign-in**
remains a non-binding check and works while member sign-in is off.

When on, the modern sign-in page offers **Sign in with your company**, and a
People invitation offers company proof alongside creating a passkey. Existing
codes, passkeys, remembered-method controls, first-owner setup, recovery and
older one-use links retain their existing conditions. Company Workspace settings
do not change personal Google sign-in.

## Join, link and return

A company login cannot create an account without a People invitation. The
invitation determines the new person; provider proof is saved in the existing
People join transaction with invitation consumption, the person row and browser
session. A proof-save failure leaves the invitation usable.

An existing person first signs in using an existing method and chooses **Link
company sign-in to this account** on Connections. The initiating account and
session are rechecked on return. A validated issuer and subject are associated
with that person. Email never selects or merges accounts, and an identity
already associated with a different person cannot replace that association.

Later company sign-in resolves the existing issuer/subject association and
returns to that same person. An unlinked login asks for an invitation or an
existing sign-in method and shows the optional company contact. It creates no
person. Oidcc validates provider identity; provider tokens are discarded.

A fresh bound company login clears only a held `company` lock through the
existing Relay People unlock operation. Sign-in then uses the normal effective
lock check. An independent administrator hold continues to refuse access.
Turning company sign-in off retains all held lock sources. Hosted invitation
recovery behavior is not imported into the self-hosted Server.

## Entry, callback and native contract

The configured callback stays `/company-sign-in/callback` at the public Server
origin. Stored continuation kind distinguishes member login from the separate
administrator setup test. Each member continuation retains its purpose, intended
account or invitation, browser correlation and return/native transaction.

Browser entry is `GET /sign-in/company`. `return=connections` returns to
Connections; an existing `/account/agents/connect/<reference>` return resumes
that same approval after sign-in. The existing approval operation is unchanged.
`POST /connections/company` starts explicit signed-in linking.
`POST /invitation/company` accepts the existing invitation token proof context.

When enabled, `GET /v2/auth/methods` includes `company` alongside the existing
self-hosted methods. When off it omits `company`. Other method conditions remain.
A native client first creates the existing verifier-bound transaction, then
opens `/sign-in/company?return=app&transaction=<original>`. On success the
provider callback authorizes that transaction with method `company` and returns
`harklight://sign-in?transaction=<original>`. Existing signed device-proof
redemption at `POST /v2/auth/sign-in` returns `person_id`, `device_id`,
`method: "company"` and `duplicate`, preserving the device/method on an identical
retry. Native app UI/compatibility and live activation are separately delivered.

## SQLite data and export scope

`harklight_company_bindings(issuer, subject, person_id)` holds durable account
associations. `harklight_company_flows(state, browser_hash, person_id, payload)`
holds member continuations; snapshots may contain the client secret but never
provider tokens. Treat both as private Server data. Person deletion removes
that person's bindings and person-owned flows in the existing transaction;
server-wide settings remain.

The existing private FORMAT32 export and SQLite backup preserve these tables.
Both are explicitly `source_only` for PostgreSQL import and target verification.
This increment has no PostgreSQL member feature or supported cutover promise.
Pending flows can restart, but re-entering settings cannot recreate existing
issuer/subject associations, and email matching cannot restore them. Supported
PostgreSQL member cutover requires a separate decision about preserving bindings
or safe relinking. A copied SQLite store containing a pending row is not subject
to a separate store-identity check.

Provider offboarding/liveness checks, elapsed-time claims, app/cache behavior,
provider accounts and live activation are outside this increment.

## Evidence

`test/company_members_test.exs` traverses local-provider invitation, explicit
binding, bound return, source locks, native proof completion and existing Agent
approval routes with invented people. `test/company_setup_test.exs` preserves
setup test independence and administrator controls. The normal migration bundle
fixture checks private export acceptance and source-only classification.
