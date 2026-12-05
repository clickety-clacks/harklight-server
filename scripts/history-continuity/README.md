# Release history continuity

Dispatch **Harklight release history verification** on the exact Server candidate
ref with `proof_json` empty. On `ubuntu-24.04` it builds that commit, downloads
published 0.1.49 and 0.2.16 Linux packages from GitHub Releases and verifies their
SHA256SUMS, then runs the existing stopped upgrade and ordinary Web acceptance
flow in one private network namespace. Chromium trusts the synthetic fixture CA.
The Web runner comes from the source commit in `priv/harklight-web/manifest.json`
and exercises the bundle served by the candidate, with no response replay.

The manual run validates and uploads `accepted-connected-history-proof`, containing
`history-proof.json` (manifest plus actual Web result). The publishing workflow
accepts this artifact without changes. PR runs retain the Server inventory check
only. Failure diagnostics contain the phase and synthetic result JSON, retained
for three days; private keys, state, handoff URLs and browser logs are not uploaded.
The required accepted proof receipt is retained on successful manual runs.

The release gate requires a passing Web result; any iPhone or iPad result supplied
must also pass, including cold relaunch. Native checks are manual/release-only.
The supplied `proof_json` route remains available for results collected from the
same shared disposable fixture and exact Server candidate.

## Fixture

Use extracted, checksum-verified Linux packages for published v0.1.49,
published v0.2.16 and the exact Server candidate. Choose a new private
directory on the isolated lab host and a certificate name the clients can
reach over the approved lab route. The fixture defaults to loopback listeners
and generates a new synthetic owner and CA. Keep private fixture keys and
backup state in the lab.

    scripts/history-continuity/fixture.sh init "$FIXTURE" "$OLD_PACKAGE" "$LAB_NAME"
    scripts/history-continuity/fixture.sh serve "$FIXTURE" "$OLD_PACKAGE"

Enroll the test App devices using the ordinary device flow and the fixture CA.
Use the fixture owner to approve each enrollment. Capture the old App history
before stopping the sole old Server process. Configure the Web sign-in on the
same disposable account using the package's normal dashboard settings.
Keep the same fixture CA, profile and account throughout.

    scripts/history-continuity/fixture.sh upgrade "$FIXTURE" "$CANDIDATE" "$BRIDGE_PACKAGE"
    scripts/history-continuity/fixture.sh serve "$FIXTURE" "$CANDIDATE"

The upgrade retains a private stopped-state backup and checks predecessor
inventory against the upgraded Server. Capture i1 in Inbox, i2 in Replied with
“Synthetic answer”, and i3 with its e1 Chat entry “Synthetic discussion”
through ordinary client navigation after upgrade and relaunch. Use the already
enrolled device profiles. On Web use an attached browser session on the
upgraded fixture.

For Web on the disposable lab host, start the candidate with
`HISTORY_DASHBOARD_PORT=18447` and run the fixture's `browser-handoff`
command with a fresh private output path. Provide the saved one-use HTTPS
link to the browser runner through its environment. Keep the link out of
logs and artifacts. Chromium must trust the fixture CA in its isolated
test context. Record the bundle actually served by the candidate.

Each client result JSON records `platform` (iPhone, iPad or Web), exact
`client_build`, `outcome`, observed `observations`, and the matching
`server_version`, `server_commit` and `fixture_sha256` from
`results/manifest.json`. The App runner emits the six flat
`expected` fields and `relaunch: "pass"`. The Web runner emits the same six
observations. Earlier connected runner output with nested `current`,
`answered` and `discussed` observations is also accepted. Preserve the client run evidence alongside its
result, including the ordinary view and history opened on that run.

    scripts/history-continuity/verify.py gate "$FIXTURE/results/manifest.json" \
      iphone.json ipad.json web.json

The continuity check passes when the upgraded Server inventory and Web result
pass on the same fixture and exact Server build; supplied native results must pass too.
Captured-response replay is supplemental evidence. The workflow uploads the sanitized accepted proof receipt.

## Required publication evidence

Build the exact candidate from its intended release commit and use that
package on the isolated fixture. After the ordinary App and Web checks,
combine their actual result files with that fixture's generated manifest:

    jq -n --slurpfile manifest manifest.json --slurpfile iphone iphone.json \
      --slurpfile ipad ipad.json --slurpfile web web.json \
      '{manifest:$manifest[0], results:[$iphone[0], $ipad[0], $web[0]]}' > proof.json

Dispatch **Harklight release history verification** on the candidate ref
with `proof_json` set to the contents of `proof.json`. Use only sanitized
synthetic evidence. The accepted artifact is produced only after verification.
Add `history-proof-run: RUN_ID` on its own line in the annotated release tag,
alongside the existing rehearsal fields. The publishing workflow validates
that run and rechecks the artifact against the tag's exact commit and version
before building or uploading a release. If the candidate commit changes,
use connected evidence from that new candidate. The Server-only inventory
artifact does not satisfy publication.

## Job-local macOS native fixture

`source-fixture.sh` assembles disposable native Mix releases from the two published
source tags and an exact candidate commit. These layouts are fixture inputs, not
Linux release assets or published packages. It calls `fixture.sh` for the same
bootstrap, seed, inventory and stopped upgrade; it does not implement App tests.
Use a standard manual macOS job with Erlang/OTP 27.3.3, Elixir 1.19.5, Python 3,
OpenSSL, and GNU coreutils (`brew install coreutils`, with its `libexec/gnubin`
on PATH for `realpath -m` and `sha256sum`). Install Hex before building.

    runner=scripts/history-continuity/source-fixture.sh
    "$runner" build "$RUNNER_TEMP/native-history" "$EXACT_SERVER_COMMIT"
    "$runner" init "$RUNNER_TEMP/native-history"
    "$runner" serve-old "$RUNNER_TEMP/native-history" > "$RUNNER_TEMP/old-server.log" 2>&1 &
    old_pid=$!

Enroll the fresh simulators on the predecessor using the ordinary App flow,
retaining their profiles, and capture predecessor history. Stop the sole Server
before the upgrade; the App worker owns the UI sequence and simulator lifecycle.

    kill "$old_pid"
    wait "$old_pid" || true
    "$runner" upgrade "$RUNNER_TEMP/native-history"
    "$runner" serve-candidate "$RUNNER_TEMP/native-history"

Paths relative to `$RUNNER_TEMP/native-history`: fixture state and CA are in
`fixture/state` (CA `tls/ca.pem`); owner certificate/key are in `fixture/state/owner`;
the existing manifest is `fixture/results/manifest.json`. Package layouts are
`packages/{0.1.49,0.2.16,candidate}`. Keep private state, logs and enrollment links
job-local. Native results use that manifest's pins and expected fields and add
`relaunch: "pass"`; preserve sanitized native evidence separately.
macOS feasibility requires readback of an actual App job, not this wrapper alone.

While the predecessor is serving, `source-fixture.sh invitation ROOT` uses the
ordinary owner CLI to write the private `ROOT/fixture/invitation.json` for the
synthetic person. `source-fixture.sh approve-fixture-device ROOT CODE_FILE` reads
the real simulator pending approval code, uses ordinary owner lookup and approval
of that exact request/key, and retains label/readback in private `fixture/approval.log`.
Neither command prints invitation or code. Run approval for each simulator before
stopping the predecessor. Do not upload these files or logs.

Web release acceptance runs on Ubuntu against the checksum-verified published
Linux predecessor packages and exact candidate package. The source-built macOS
fixture is for native checks; its evidence stays separate from that Ubuntu receipt.
Do not run Web in the macOS job or use the source-built macOS layouts as Linux
release-package proof. A native result may join a release receipt only when every
leg exercised the same actual fixture and passes the existing exact-candidate
checks. Results from these separate macOS and Ubuntu fixtures cannot be joined.
The manual native cloud run does not require a combined proof or new validator.

The current stopped-store conversion CLI measures memory through Linux `/proc`
interfaces. On macOS, native source builds and predecessor enrollment can run,
but this conversion cannot measure host memory and the upgraded native checks
cannot complete through the current CLI. `source-fixture.sh upgrade` preserves
the exit status and prints a short constant diagnostic for measurement failures;
full command output stays in private `ROOT/fixture/upgrade.log`. Do not upload it.
This wrapper does not bypass conversion measurements or add macOS product support.
