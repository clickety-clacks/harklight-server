# Company connection setup on a self-hosted Server

Administrators can open **Company sign-in** in the current navigation when
modern sign-in is available. The configured owner can use it with People off;
People-enabled designated administrators use the same authority check. A personal installation needs no
company configuration and keeps its current setup and sign-in choices.

Save the provider issuer, client ID and client secret if required. Register
the callback shown on the page with the provider: the configured public
Server dashboard origin followed by `/company-sign-in/callback`. Contact
name and email are optional. An empty secret field keeps the saved secret;
the page never displays it.

**Test my sign-in** uses the saved settings for the current administrator's
own provider login while the connection is off. Oidcc handles discovery,
authorization-code exchange and ID-token validation. The result returns to
the settings page and tokens are discarded. Success confirms only that login,
not staff assignment, offline access or offboarding timing.

Member company sign-in is separately controlled by the administrator’s on/off
choice and defaults off; see [member sign-in](self-hosted-company-members.md).
The setup test creates
no person, binding, regular session, membership or lock change. Passkeys,
codes, remembered methods, legacy owner links where configured, native
sign-in and agent returns keep their current conditions. Company Workspace
configuration never changes personal Google options.

## Contract for the member increment

`CompanySetup` stores a singleton settings document and separate single-use
test continuations in SQLite side tables. `Relay.company_setup/4` serializes
access and checks People administrator authority, including configured owner.
The page adapter returns public settings with a saved-secret boolean.
Test snapshots are bound to the initiating administrator and browser session
and consumed on callback.

`CompanyOIDC.authorize/3` and `complete/4` are setup-test operations. They
return neither tokens nor identity claims for binding. The member flow uses its own binding/continuation contract and cannot use
setup-test success to grant access. Issuer/client/contact configuration can be reused. Member bindings and login are described in the member guide. Provider grant
renewal, offboarding, app compatibility and live activation remain separate.

## Verification

`test/company_setup_test.exs` exercises administrator authorization, secret
omission, saved settings/contact after restart, unchanged personal and Hosted
visibility, and successful/refused login against a local TLS provider. It
checks unchanged people, regular sessions and locks. Existing People and
sign-in suites regress independent methods and returns. All accounts and
provider fixtures are invented.

## SQLite backup and migration-export scope

Stopped SQLite backups and the private FORMAT32 export preserve the settings
and pending test tables, including secret-bearing data. Treat them as private
Server state. Both tables are registered as source-only for PostgreSQL import:
this increment does not import company configuration or secrets there. The
company setup page is unavailable on PostgreSQL in this increment. A callback cannot resume a test if the destination store lacks its pending
test row. PostgreSQL import skips those rows; this is not a separate store
identity check against a full SQLite copy containing them. Future supported cutover and
configuration preservation need their own decision; this increment makes no
customer reconnect promise.

An empty saved secret uses Oidcc’s unauthenticated (public-client) context.
Deleting a person also removes pending setup tests they initiated; server-wide
settings and other administrators’ tests remain.
