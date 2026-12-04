#!/usr/bin/env bash
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$repo_dir"
if [[ "$(uname -s)" != Linux || "$(uname -m)" != x86_64 ]]; then
  echo "This package supports Linux x86_64; build on the declared target." >&2
  exit 2
fi
version=0.2.39
dist_dir="$repo_dir/dist"
if [[ $# -gt 0 ]]; then dist_dir=$1; fi
mkdir -p "$dist_dir"
dist_dir="$(cd "$dist_dir" && pwd)"
export MIX_ENV=prod ATTENTION_SERVER_ENABLE=0
mix deps.get --only prod
stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT
name="harklight-server-$version-linux-x86_64"
mix release attention_server --path "$stage/$name" --overwrite
install -m 755 scripts/harklight "$stage/$name/bin/harklight"
install -m 755 scripts/bootstrap.sh "$stage/$name/bin/harklight-bootstrap"
install -m 755 scripts/install-release.sh "$stage/$name/bin/harklight-release-install"
install -m 755 scripts/migration-export.sh "$stage/$name/bin/harklight-migration"
install -m 644 docs/postgres-migration-source.md "$stage/$name/MIGRATION.md"
install -m 755 scripts/check-store-compatibility.py "$stage/$name/bin/harklight-check-store"
install -m 755 scripts/start-server-checked.sh "$stage/$name/bin/harklight-start-server-checked"
install -m 755 scripts/harklight-postgres.sh "$stage/$name/bin/harklight-postgres"
install -d "$stage/$name/libexec"
install -m 644 scripts/postgres/format32-backup.py "$stage/$name/libexec/format32-backup.py"
install -m 644 scripts/postgres/format32-recovery.py "$stage/$name/libexec/format32-recovery.py"
install -m 644 scripts/postgres/stage-package.py "$stage/$name/libexec/stage-package.py"
install -m 644 scripts/postgres/installed-material.py "$stage/$name/libexec/installed-material.py"
install -m 644 scripts/postgres/serve-handoff.py "$stage/$name/libexec/serve-handoff.py"
install -m 644 scripts/postgres/serve-driver.py "$stage/$name/libexec/serve-driver.py"
install -m 644 scripts/postgres/runtime-handoff.py "$stage/$name/libexec/runtime-handoff.py"
install -m 644 scripts/postgres/runtime-launcher.py "$stage/$name/libexec/runtime-launcher.py"
install -m 644 scripts/postgres/validation-report.py "$stage/$name/libexec/validation-report.py"
install -m 644 SELF_HOST.md "$stage/$name/SELF_HOST.md"
install -m 644 GUIDED_JOIN.md "$stage/$name/GUIDED_JOIN.md"
mkdir -p "$stage/$name/fixtures/compatibility"
install -m 644 scripts/compatibility/profile.exs "$stage/$name/fixtures/compatibility/profile.exs"
install -m 755 scripts/compatibility/run.sh "$stage/$name/fixtures/compatibility/run.sh"
for fixture in run.exs scenarios.exs README.md; do
  install -m 644 "scripts/compatibility/$fixture" "$stage/$name/fixtures/compatibility/$fixture"
done
install -m 644 support/tls_fixtures.ex "$stage/$name/fixtures/compatibility/tls_fixtures.ex"
"$repo_dir/scripts/build-skills.sh" "$stage/$name/skills"
cp -a third_party "$stage/$name/THIRD_PARTY"
for application in "$stage/$name"/lib/*; do
  component="$(basename "$application")"
  dependency="$(printf '%s' "$component" | sed 's/-[^-]*$//')"
  for notice in LICENSE LICENSE.md LICENSE.txt NOTICE COPYING; do
    if [[ -f "deps/$dependency/$notice" ]]; then
      mkdir -p "$stage/$name/THIRD_PARTY/$component"
      install -m 644 "deps/$dependency/$notice" "$stage/$name/THIRD_PARTY/$component/$notice"
    fi
  done
done
{
  printf 'product=Harklight Server\nversion=%s\n' "$version"
  printf 'relay_store_format=32\nauth_generation=1\n'
  printf 'source_commit=%s\n' "$(git rev-parse HEAD)"
  printf 'source_status=%s\n' "$(git status --porcelain)"
  printf 'build_system=%s\n' "$(uname -srvmo)"
  mix --version
  printf 'native_dependencies\n'
  erl -noshell -eval 'io:format("crypto_library=~p~n", [crypto:info_lib()]), halt().'
  ldd "$stage/$name"/erts-*/bin/beam.smp
  ldd "$stage/$name"/lib/exqlite-*/priv/sqlite3_nif.so
  ldd "$stage/$name"/lib/crypto-*/priv/lib/crypto.so
} > "$stage/$name/BUILD_INFO"
epoch="$(git show -s --format=%ct HEAD)"
tar --sort=name --mtime="@$epoch" --owner=0 --group=0 --numeric-owner \
  -C "$stage" -cf - "$name" | gzip -n > "$dist_dir/$name.tar.gz"
(cd "$dist_dir" && sha256sum "$name.tar.gz" > SHA256SUMS)
printf '%s\n' "$dist_dir/$name.tar.gz"
