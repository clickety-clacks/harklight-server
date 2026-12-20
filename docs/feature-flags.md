# Feature flags

Temporary flags hide unfinished features on `main`. Follow the rules in
[AGENTS.md](../AGENTS.md). Add a row in the PR introducing a flag, update it when
the default changes, and delete it in the PR removing the flag. Use a public
team or role for the owner and a public issue or work-item reference; keep private
machine names and user identifiers out of this register.

**E2e areas** names the end-to-end areas (contract C3 in
clickety-clacks/harklight-e2e) to run with the flag on. A flag lists areas when
turning it on changes what a person or agent sees, what is stored, what goes over
the wire or who is let in; diagnostic and operator-only flags list "none".

| Flag | Purpose | Owner | Work item | Default | Remove when | E2e areas |
| --- | --- | --- | --- | --- | --- | --- |
| `ATTENTION_SERVER_STORE_BACKEND=postgres` for explicit environment startup, or `config :attention_server, :postgres_repository, true` for programmatic fixture startup | Opt in to the isolated PostgreSQL repository pool after migration and activation. Environment startup reads `ATTENTION_SERVER_POSTGRES_URL`, `ATTENTION_SERVER_POSTGRES_PASSWORD_FILE`, optional `ATTENTION_SERVER_POSTGRES_CA_FILE` and `ATTENTION_SERVER_POSTGRES_POOL_SIZE` (default 4). The normal Server startup continues using FORMAT32 until the PostgreSQL request routes are wired. | Harklight Server maintainers | wi_c2713234-6e80-4de4-a6da-4e7acef48057 | Off | PostgreSQL migration and adoption are accepted on Hosted and self-hosted installs | `upgrade`, `inbox`, `feed`, `files` |
| `config :attention_server, :commit_profile, true` or explicit `CommitProfile.capture/2` option `enabled: true` | Enable bounded commit-path diagnostics in isolated fixtures; disabled captures install no trace hooks | Harklight Server maintainers | wi_c2713234-6e80-4de4-a6da-4e7acef48057 | Off | Scale-out diagnostics are accepted as a supported operator tool; keep manual capture opt-in | none |
| `config :attention_server, :keyed_validation` | Choose the keyed commit validator: `:full` whole-state check, `:incremental` per-address check, or `:both` (run both, raise on disagreement). Keyed commits always derive change-log rows from their touched addresses; `:both` also computes the whole-map log and raises naming any differing part | Harklight Server maintainers | W3 incremental keyed validation (W3a, stacked on #336; change logs W3d) | `:incremental`; `:both` in the test environment | Per-address validation is the production default (W3e) in a published release and accepted; then remove the whole-state keyed path | `send`, `answer`, `feed`, `upgrade`, `chat`, `files` |
| `ATTENTION_SERVER_SHARED_MESSAGES=1` or Server startup option `shared_messages: true` | Enable shared messaging where the Server has an authoritative organization | Harklight Server maintainers | wi_29a0d5b3-ed6d-499a-8f3a-429a58a69244 | Off | Shared messaging is available in a published release with supported discovery and client projections | `shared-groups`, `feed`, `inbox`, `push`, `answer`, `chat`, `files` |
| `ATTENTION_SERVER_GROUPS=1` or Server startup option `groups: true` | Enable Harklight groups when shared messaging is also enabled. Hosted group exposure is controlled by the hosted component rollout | Harklight Server maintainers | wi_29a0d5b3-ed6d-499a-8f3a-429a58a69244 | Off | Group provisioning, client discovery and entitlement behavior are accepted in a published release | `shared-groups`, `inbox` |
| `ATTENTION_SERVER_SIGN_IN_S1=1` | Activate durable sign-in before the Server accepts traffic. A store already activated retains its auth generation on restart. | Harklight Server maintainers | wi_a080b661-df8a-414c-89f6-7fd006746149 | Off | After the S1 release is accepted and the gate is removed | `enroll`, `upgrade`, `hosted-account` |
| `ATTENTION_SERVER_NATIVE_PASSKEYS=1` | Offer passkey sign-in in app sheets. Use only in an isolated acceptance fixture until the supported real-phone flow is verified. | Harklight Server maintainers | wi_a080b661-df8a-414c-89f6-7fd006746149 | Off | After the supported App passkey paths are accepted | `enroll` |
| `ATTENTION_SERVER_HOSTED_PHONE_CONFIGURE_ENABLED=1` | Offer account-bound phone configure links only on Hosted Server with S1 active. Hosted Setup also requires its shared sign-in and phone configure switches. | Harklight Server maintainers | wi_bf58b2d4-9775-49e4-bb5e-cc53ba971845 | Off | After the Hosted and iOS configure flow is accepted | `enroll`, `hosted-account`, `hosted-onboarding` |
| `ATTENTION_SERVER_PEOPLE` or Server startup option `people` | People on a self-hosted Server: an administrator invites people, names them, locks them out, deletes their accounts and chooses other administrators while it runs. Needs S1 sign-in. `saas` mode ignores it. | Harklight Server maintainers | wi_3495afd8-6bfe-400d-9b9a-6e8134e134ff | On for packaged SQLite Servers. Direct starts opt in with `people: true`. | The People page is accepted in a published release | `enroll` |
| `ATTENTION_SERVER_PROGRESS_SEEN` or Server startup option `progress_seen` | Seen state, Progress due times and update reminders, bulk Progress dismissal ([progress-seen.md](progress-seen.md)) | Harklight Server maintainers | wi_8e4984df-94b3-4fe8-9fd8-429fa86878fa | On for packaged SQLite Servers. Set `ATTENTION_SERVER_PROGRESS_SEEN=0` to opt out. Direct starts opt in with `progress_seen: true`. | The feature is on in a published release and accepted on Hosted and self-hosted installs | `inbox`, `fyi-progress`, `push`, `feed` |

The whole-server `ATTENTION_SERVER_ENABLE` startup switch and permanent operator
configuration are not temporary feature flags. This register does not declare
flags for unmerged work; authors add actual flags with their implementation.
