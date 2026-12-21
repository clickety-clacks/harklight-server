# Self-hosted company access observations

This increment provides an isolated observer composition for SQLite company
members. It registers no production provider, makes no live provider calls and
adds no administrator control. Normal Server startup has no observation worker.
The existing company connection and all personal sign-in methods keep their
current defaults and conditions.

An explicitly composed observer supplies its supported issuers and receives only
the bound issuer, subject and configured client ID. It receives no connection
secret, provider token or settings snapshot. Interactive OIDC failures are not
background observations. A denial applies only when it explicitly concludes
company-access denial for that exact issuer, subject and client ID. Errors,
ambiguous results and mismatched identity or authority cannot lock an account.

Only enabled connections with a supported issuer, an existing issuer/subject
binding and positive current local affiliation are scheduled. The configured
recovery owner is excluded. Unlinked and personal people are excluded. A legacy
store without the stored local-affiliation projection is also excluded; this
worker neither creates that projection nor infers it from account names, email
or owners. Explicit affiliation removal excludes the person independently.

The supervised worker claims due work through Relay, performs observation I/O
outside Relay and returns the result for revalidation. The internal starting
interval is 30 minutes with identity spread, not a customer setting or timing
guarantee. Claims carry settings and interactive-proof revisions. Settings
changes, Off/on, newer validated member proof, deletion, changed binding and
loss of affiliation supersede old results. The administrator's non-binding
setup test does not count as member proof. An interactive return must still
match the current connection revision before it updates proof metadata or
clears the company hold, including when settings change during provider I/O.

A current conclusive denial uses the existing People company-source lock
transaction and its session/connected-access withdrawal. Background allowed
results never clear a hold. Turning the company connection Off retains existing
holds. A fresh validated interactive company proof can clear only the company
hold; independent administrator restrictions remain in force. Existing owner
recovery, invitation, code, passkey, legacy link, native and Agent paths are
unchanged. Recovery keeps their existing semantics: enrolled devices resume
once the effective hold clears; withdrawn browser sessions and unfinished
native approvals remain withdrawn.

## Persistence and verification scope

`harklight_company_observations` stores only issuer/subject/person identity,
due time, claim ID, settings/proof revisions, last-attempt time and categorical
outcome. No provider responses, credentials or tokens are stored there. Rows
survive restart, and person deletion removes that person's rows with their
bindings and flows. Observation metadata does not restore access: the existing
People holds remain authoritative.

The ordered schema is registered for the private FORMAT32 export and stopped
SQLite backup. PostgreSQL import skips this source-only table, as it skips
SQLite company bindings/settings/flows. A supported member cutover needs a
separate decision preserving durable bindings and effective holds; re-entering
settings or matching email does not recreate identity bindings.

`test/company_observations_test.exs` exercises the composed worker with controlled
due state and an invented OIDC provider. `test/migration_bundle_test.exs` covers
the normal private exporter/catalog. These are isolated functional checks, not
evidence of a supported live provider, real 30-minute cadence, App decoding,
local cache withdrawal or push delivery. No release, deployment or activation is
part of this increment.
