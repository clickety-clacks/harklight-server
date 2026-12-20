# File storage implementation

The Server still writes files to its existing local uploads directory by
default. Existing attachment paths, metadata, download IDs, access checks,
retention and upload caps are unchanged. This slice adds a dormant byte adapter;
there is no startup setting selecting it yet. The subsequent integration slice
will persist each file's storage location and preserve legacy local reads before
allowing an operator to change the write backend. Selecting a backend must not
imply migrating retained files.

## Byte adapter

`AttentionServer.FileStorage` accepts an `{adapter, configuration}` pair and an
object key for `put_file/3`, `fetch_file/3` and `delete/2`. A put keeps the source
for retry. A fetch writes a caller-owned temporary file. Deletes are idempotent.
Failures return `{:error, :storage_unavailable}`. The caller verifies bytes using
the existing Store integrity checks before committing metadata or responding.
The adapter grants no file authority, imposes no size or quota policy and
performs no metadata commit. Call it in a connection/worker process, outside the
serialized Relay.

The local adapter receives the existing directory. The S3 adapter uses ExAws S3
with its Req HTTP adapter and SDK multipart upload/download. SDK task trees
run in unlinked monitored workers, so part failures return a storage error to
the connection and remove the partial destination. SDK range operations feed
a writer that checks every positional write and close result, including small
files that would otherwise fail only when delayed output is flushed. Failed multipart writes
attempt an SDK abort using the retained upload ID. If initiation loses its
response, or the service also refuses the abort, incomplete parts may remain;
operators can reconcile these using their provider's multipart inventory or
its incomplete-upload lifecycle policy. No lifecycle policy is created by Server. It accepts a bucket,
optional endpoint (including a path prefix), region and path-style addressing,
plus SDK request options. `upload_options` accepts SDK part `timeout` and
`max_concurrency`; `download_options` accepts the SDK download options. For
slow links, set the task timeout and HTTP receive timeout together, for example
`upload_options: [timeout: 120_000]` and
`options: [http_opts: [receive_timeout: 120_000]]`. No new upload size cap is added.
Omitted credentials use ExAws's normal credential resolution; explicit access
key, secret and session token can be supplied through SDK options. Credential
resolution and request signing belong to the established SDK. Provider-specific
settings need no provider-specific Server code. A provider must implement the
S3 operations used by the SDK, including multipart transfers, HEAD, ranged GET
and DELETE. See [ExAws S3](https://hexdocs.pm/ex_aws_s3/ExAws.S3.html).

Internal fixture example (synthetic credentials only):

```elixir
adapter = AttentionServer.FileStorage.S3.new(
  bucket: "harklight-fixture", endpoint: "http://s3:5000",
  region: "us-east-1", path_style: true,
  options: [access_key_id: "fixture", secret_access_key: "fixture"])
:ok = AttentionServer.FileStorage.put_file(adapter, "object-key", source_path)
```

## Isolated verification

From a checkout with Docker available:

```sh
scripts/file-storage/e2e.sh
```

The script builds a disposable Moto 5.1.20 S3-compatible protocol service, creates
a fresh bucket, and transfers empty, binary and multipart files through both
adapters. Write, fetch and delete each run in a fresh BEAM process, proving that
no client process cache is needed to find the bytes. It compares every fetched
byte, checks a pre-existing local file is untouched and verifies repeated delete
and missing-file failure. A second synthetic HTTP service injects a later-range
refusal, full destination, multipart part/completion failures and part timeouts;
the caller survives, partial downloads disappear, known failed multipart IDs
are aborted, and increasing the configured timeout allows a slow upload. It
also verifies an endpoint path prefix is preserved. The fixture uses generated test content, a private
Docker network and scratch state, and removes its service and client containers
on exit. No external storage account is used. `HARKLIGHT_FILE_TEST_BEAM_IMAGE`
can select an available Elixir 1.19.5/OTP27 build image.

This is an adapter protocol test, not a retained-store migration rehearsal or
certification against AWS/R2. Store integration, permission/scope, recovery and
quota admission tests remain separate work. Existing Server store and file tests
continue to cover the unchanged default local path.
