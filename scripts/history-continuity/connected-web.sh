#!/usr/bin/env bash
# Invoked inside the same private network namespace as the upgrade fixture.
set -euo pipefail
umask 077
packages="${1:?package directory}"
fixture="${2:?fixture directory}"
web="${3:?pinned Web checkout}"
script_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
candidate=("$packages"/harklight-server-*-linux-x86_64/)
phase() { printf '%s\n' "$1" > "$packages/diagnostic.txt"; }
phase initialize
"$script_dir/fixture.sh" init "$fixture" "$packages/0.1.49"
phase upgrade
"$script_dir/fixture.sh" upgrade "$fixture" "${candidate[0]}" "$packages/0.2.16"
if [[ "${HISTORY_CONNECTED_WEB:-0}" != 1 ]]; then exit 0; fi
phase serve
HISTORY_DASHBOARD_PORT=18447 "$script_dir/fixture.sh" serve "$fixture" "${candidate[0]}" > "$fixture/server.log" 2>&1 &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true' EXIT
for attempt in {1..60}; do
  if curl --silent --cacert "$fixture/state/tls/ca.pem" https://localhost:18447/sign-in -o /dev/null; then break; fi
  kill -0 "$server_pid"
  sleep 1
done
curl --fail --silent --cacert "$fixture/state/tls/ca.pem" https://localhost:18447/sign-in -o /dev/null
phase browser-handoff
"$script_dir/fixture.sh" browser-handoff "$fixture" "${candidate[0]}" "$fixture/handoff.txt"
# Chromium on Linux uses the user's NSS trust store. This is an ephemeral runner.
mkdir -p "$HOME/.pki/nssdb"
certutil -N --empty-password -d "sql:$HOME/.pki/nssdb"
certutil -A -d "sql:$HOME/.pki/nssdb" -n history-fixture -t 'C,,' -i "$fixture/state/tls/ca.pem"
client_build=$(jq -r .source_commit "$GITHUB_WORKSPACE/priv/harklight-web/manifest.json")
jq --arg client_build "$client_build" '. + {client_build:$client_build}' \
  "$fixture/results/manifest.json" > "$fixture/metadata.json"
phase web
export UPGRADE_HISTORY_HANDOFF_URL="$(cat "$fixture/handoff.txt")"
export UPGRADE_HISTORY_METADATA="$fixture/metadata.json"
export UPGRADE_HISTORY_REPORT="$fixture/results/web.json"
# Keep the one-use URL and any browser error context private, even on failure.
(cd "$web" && npx playwright test --config playwright.upgrade.config.ts) > "$fixture/browser.log" 2>&1 || {
  echo 'Web history check failed; private browser output is not uploaded.' >&2
  exit 1
}
phase release-gate
archive=("$packages"/harklight-server-*-linux-x86_64.tar.gz)
package_sha256=$(sha256sum "${archive[0]}" | cut -d' ' -f1)
jq -n --slurpfile manifest "$fixture/results/manifest.json" --slurpfile web "$fixture/results/web.json" \
  --arg package_sha256 "$package_sha256" \
  '{manifest:$manifest[0], results:[$web[0]], package_sha256:$package_sha256}' > "$packages/history-proof.json"
python3 "$script_dir/verify.py" release-gate "$packages/history-proof.json" \
  "$(jq -r .server_version "$fixture/results/manifest.json")" "$GITHUB_SHA"
phase passed
