#!/usr/bin/env bash
# Job-local native fixture layouts; not distributable release packages.
set -euo pipefail
umask 077
action="${1:?expected build, init, serve-old, upgrade, or serve-candidate, invitation, approve-fixture-device, or web}"
root="$(realpath -m "${2:?expected new job-local directory}")"
script_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
fixture="$root/fixture"
packages="$root/packages"
case "$action" in
  build)
    candidate="${3:?expected exact candidate commit}"
    [[ "$candidate" =~ ^[0-9a-f]{40}$ ]]
    mkdir "$root"
    mkdir "$root/sources" "$packages"
    for stage in 0.1.49 0.2.16 candidate; do
      ref="v$stage"
      if [[ "$stage" == candidate ]]; then ref="$candidate"; fi
      source_dir="$root/sources/$stage"
      package="$packages/$stage"
      git init --quiet "$source_dir"
      git -C "$source_dir" remote add origin https://github.com/clickety-clacks/harklight-server.git
      git -C "$source_dir" fetch --quiet --depth 1 origin "$ref"
      git -C "$source_dir" checkout --quiet --detach FETCH_HEAD
      (
        cd "$source_dir"
        export MIX_ENV=prod ATTENTION_SERVER_ENABLE=0
        mix deps.get --only prod
        mix release attention_server --path "$package" --overwrite
        install -m 755 scripts/harklight "$package/bin/harklight"
        install -m 755 scripts/bootstrap.sh "$package/bin/harklight-bootstrap"
        if [[ -f scripts/build-skills.sh ]]; then
          scripts/build-skills.sh "$package/skills"
        fi
        printf 'version=%s\nsource_commit=%s\n' \
          "$(sed -n 's/^version=//p' scripts/build-package.sh)" \
          "$(git rev-parse HEAD)" > "$package/BUILD_INFO"
      )
    done
    ;;
  init) exec "$script_dir/fixture.sh" init "$fixture" "$packages/0.1.49" "${3:-localhost}" ;;
  serve-old) exec "$script_dir/fixture.sh" serve "$fixture" "$packages/0.1.49" ;;
  upgrade) exec "$script_dir/fixture.sh" upgrade "$fixture" "$packages/candidate" "$packages/0.2.16" ;;
  serve-candidate) exec "$script_dir/fixture.sh" serve "$fixture" "$packages/candidate" ;;
  invitation|approve-fixture-device)
    source "$fixture/state/server.env"
    owner=("$packages/0.1.49/bin/harklight" owner)
    endpoint=(--connect 127.0.0.1 --name "$ATTENTION_SERVER_JOIN_NAME"
      --port "$ATTENTION_SERVER_OWNER_PORT" --ca "$fixture/state/tls/ca.pem"
      --cert "$fixture/state/owner/identity.pem" --key "$fixture/state/owner/identity.key"
      --person "$(cat "$fixture/state/person-id")")
    if [[ "$action" == invitation ]]; then
      "${owner[@]}" invite "${endpoint[@]}" --output "$fixture/invitation.json" \
        > "$fixture/invitation.log" 2>&1
    else
      code_file="${3:?expected private simulator approval code file}"
      code="$(tr -d '\r\n' < "$code_file")"
      # Ordinary owner lookup displays the device label in this private log;
      # the real pending code selects the request and the CLI binds its exact key.
      printf 'APPROVE\n' | "${owner[@]}" approve "${endpoint[@]}" --code "$code" \
        > "$fixture/approval.log" 2>&1
    fi
    ;;
  web)
    web="$(realpath "${3:?expected pinned Web source checkout with dependencies}")"
    "$script_dir/fixture.sh" browser-handoff "$fixture" "$packages/candidate" "$fixture/handoff.txt" \
      > "$fixture/handoff.log" 2>&1
    client_build="$(git -C "$web" rev-parse HEAD)"
    expected_build="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["source_commit"])' \
      "$root/sources/candidate/priv/harklight-web/manifest.json")"
    [[ "$client_build" == "$expected_build" ]]
    python3 - "$fixture/results/manifest.json" "$fixture/metadata.json" "$client_build" <<'PYWEB'
import json, sys
manifest = json.load(open(sys.argv[1]))
manifest["client_build"] = sys.argv[3]
with open(sys.argv[2], "w") as output:
    json.dump(manifest, output)
PYWEB
    export UPGRADE_HISTORY_HANDOFF_URL="$(cat "$fixture/handoff.txt")"
    export UPGRADE_HISTORY_METADATA="$fixture/metadata.json"
    export UPGRADE_HISTORY_REPORT="$fixture/results/web.json"
    (cd "$web" && npx playwright test --config playwright.upgrade.config.ts) \
      > "$fixture/browser.log" 2>&1 || {
        echo 'Web history check failed; browser output remains private.' >&2
        exit 1
      }
    ;;
  *) echo 'unknown source fixture action' >&2; exit 2 ;;
esac
