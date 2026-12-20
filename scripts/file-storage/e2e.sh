#!/usr/bin/env bash
# Isolated S3-compatible protocol fixture; no provider account or live state.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
fixture="harklight-files-$$"
beam_image=${HARKLIGHT_FILE_TEST_BEAM_IMAGE:-elixir:1.19.5-otp-27}
cleanup() {
  docker rm -f "$fixture-beam" "$fixture-s3" "$fixture-failures" "$fixture-pg" >/dev/null 2>&1 || true
  docker network rm "$fixture" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker build -q -t harklight-files-moto:5.1.20 -f "$root/scripts/file-storage/Dockerfile" "$root/scripts/file-storage"
docker network create "$fixture" >/dev/null
docker run -d --name "$fixture-s3" --network "$fixture" --network-alias s3 harklight-files-moto:5.1.20 >/dev/null
docker run -d --name "$fixture-failures" --network "$fixture" --network-alias failures -v "$root/scripts/file-storage/failure-service.py:/failure-service.py:ro" --entrypoint python harklight-files-moto:5.1.20 /failure-service.py >/dev/null
docker run -d --name "$fixture-beam" --network "$fixture" -v "$root:/work" -w /work "$beam_image" sleep infinity >/dev/null
# Fetch dependencies before exercising; only the synthetic fixture service is used as S3.
docker exec "$fixture-beam" sh -c 'mix local.hex --force && mix local.rebar --force && mix deps.get && mix compile'
for attempt in $(seq 1 60); do
  if docker exec "$fixture-s3" python -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:5000/")' >/dev/null 2>&1; then break; fi
  if [ "$attempt" = 60 ]; then exit 1; fi
  sleep 1
done
for phase in write read delete; do
  docker exec "$fixture-beam" mix run scripts/file-storage/exercise.exs "$phase" "/tmp/file-fixture" http://s3:5000
done

docker exec "$fixture-beam" mix run scripts/file-storage/failures.exs /tmp/failure-fixture http://failures:5001

docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/retained.exs /tmp/retained-fixture http://s3:5000'

docker exec -e ATTENTION_SERVER_TASK_FILES=1 -e ATTENTION_SERVER_FILE_STORAGE_CONFIG=/work/scripts/file-storage/operator-config.exs -e FILE_FIXTURE_ENDPOINT=http://s3:5000 "$fixture-beam" mix run scripts/file-storage/config-check.exs

docker exec -e ATTENTION_SERVER_TASK_FILES=1 -e ATTENTION_SERVER_FILE_STORAGE_CONFIG=/work/scripts/file-storage/operator-config.exs -e FILE_FIXTURE_ENDPOINT=http://s3:5000 -e FILE_FIXTURE_BUCKET=harklight-fixture -e FILE_FIXTURE_EXPECT_REMOTE=1 "$fixture-beam" sh -c 'MIX_ENV=test mix test test/client_api_shared_send_test.exs --only file_storage_shared'

docker exec -e ATTENTION_SERVER_ENABLE=0 -e ATTENTION_SERVER_FILE_STORAGE_CONFIG=/work/scripts/file-storage/operator-config.exs -e FILE_FIXTURE_ENDPOINT=http://s3:5000 -e FILE_FIXTURE_BUCKET=retained-fixture "$fixture-beam" mix run --no-start scripts/file-storage/export-cold.exs /tmp/retained-fixture/relay.sqlite3 /tmp/retained-cold-export

docker exec "$fixture-beam" mix run scripts/file-storage/cleanup.exs /tmp/cleanup-fixture http://s3:5000

docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/task-files.exs /tmp/task-fixture'

docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/quota.exs /tmp/quota-fixture'

docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/quota.exs /tmp/quota-remote-fixture http://s3:5000'

# Preserve the quota catalog losslessly when migrating to an unpublished target.
# This does not activate PostgreSQL or claim runtime quota/task support there.
docker run -d --name "$fixture-pg" --network "$fixture" --network-alias pg -e POSTGRES_USER=fixture -e POSTGRES_PASSWORD=fixture-password -e POSTGRES_DB=fixture postgres:16-alpine >/dev/null
for attempt in $(seq 1 30); do
  if docker exec -e PGPASSWORD=fixture-password "$fixture-pg" psql -h 127.0.0.1 -U fixture -d fixture -Atqc 'SELECT 1' >/dev/null 2>&1; then break; fi
  if [ "$attempt" = 30 ]; then exit 1; fi
  sleep 1
done
cat "$root"/priv/postgres/00*.sql | docker exec -i "$fixture-pg" psql -X -v ON_ERROR_STOP=1 -U fixture -d fixture -f - >/dev/null
docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/quota-import.exs /tmp/quota-fixture/export postgres://fixture:fixture-password@pg:5432/fixture'

docker exec -e ATTENTION_SERVER_TASK_FILES=1 -e ATTENTION_SERVER_FILE_STORAGE_CONFIG=/work/scripts/file-storage/operator-config.exs -e FILE_FIXTURE_ENDPOINT=http://s3:5000 -e FILE_FIXTURE_BUCKET=harklight-fixture "$fixture-beam" sh -c 'MIX_ENV=test mix test test/hosted_person_deletion_test.exs:36'

# Build the exact predecessor in its own tree and VM. Driver code creates only
# synthetic input through its ordinary APIs; no predecessor source is patched.
predecessor=c984891ef9767cb03103704642a29732f4cf7fd1
if ! git -C "$root" cat-file -e "$predecessor^{commit}" 2>/dev/null; then
  git -C "$root" fetch --no-tags --depth=1 origin "$predecessor"
fi
docker exec "$fixture-beam" mkdir /tmp/predecessor-source
git -C "$root" archive "$predecessor" | docker exec -i "$fixture-beam" tar -x -C /tmp/predecessor-source
docker exec "$fixture-beam" ln -s /work/deps /tmp/predecessor-source/deps
docker exec "$fixture-beam" sh -c 'cd /tmp/predecessor-source && MIX_ENV=test mix run /work/scripts/file-storage/predecessor-create.exs /tmp/predecessor-store'
docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/predecessor-upgrade.exs /tmp/predecessor-store http://s3:5000'
docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/storage-claims.exs /tmp/storage-claims'

docker exec "$fixture-beam" sh -c 'MIX_ENV=test mix run scripts/file-storage/raw-cleanup.exs /tmp/raw-cleanup http://s3:5000'
