alias AttentionServer.FileStorage
alias AttentionServer.FileStorage.S3
[root, endpoint] = System.argv()
File.mkdir_p!(root)
# Expected SDK task failures are checked by the surviving caller below.
Logger.configure(level: :none)

base = [
  bucket: "fixture",
  endpoint: endpoint <> "/storage/v1/s3",
  region: "us-east-1",
  options: [access_key_id: "fixture", secret_access_key: "fixture", retries: [max_attempts: 1]],
  download_options: [max_concurrency: 1]
]

adapter = S3.new(base)
path = Path.join(root, "partial")
:ok = FileStorage.fetch_file(adapter, "fine", path)
true = File.stat!(path).size == 3 * 1024 * 1024
{:error, :storage_unavailable} = FileStorage.fetch_file(adapter, "getfail", path)
false = File.exists?(path)
IO.puts("download later-range refusal: caller survived, partial path removed")

# A caller-owned path on a full destination must fail and be removed as well.
:ok = File.ln_s("/dev/full", path)
{:error, :storage_unavailable} = FileStorage.fetch_file(adapter, "fine", path)
{:error, :enoent} = File.lstat(path)
true = File.exists?("/dev/full")
IO.puts("download full destination: caller survived, temporary path removed")

# Small transfers must not report success when buffered output would fail at
# close. The adapter now checks direct writes and close rather than SDK flush.
:ok = FileStorage.fetch_file(adapter, "small", path)
true = File.stat!(path).size == 20
File.rm!(path)
:ok = File.ln_s("/dev/full", path)
{:error, :storage_unavailable} = FileStorage.fetch_file(adapter, "small", path)
{:error, :enoent} = File.lstat(path)
true = File.exists?("/dev/full")
IO.puts("20-byte download full destination: failure propagated, path removed")

source = Path.join(root, "source")
File.write!(source, :binary.copy("synthetic bytes\n", 800_000))

for key <- ["partfail", "completefail", "complete200"] do
  {:error, :storage_unavailable} = FileStorage.put_file(adapter, key, source)
end

short = S3.new(Keyword.put(base, :upload_options, timeout: 5, max_concurrency: 1))
{:error, :storage_unavailable} = FileStorage.put_file(short, "slowpart-timeout", source)
long = S3.new(Keyword.put(base, :upload_options, timeout: 5_000, max_concurrency: 1))
:ok = FileStorage.put_file(long, "slowpart-success", source)
{:ok, response} = Req.get(endpoint <> "/observed")
events = response.body

for key <- ["partfail", "completefail", "complete200", "slowpart-timeout"] do
  true =
    Enum.any?(events, fn [method, target] ->
      method == "DELETE" and String.starts_with?(target, "/storage/v1/s3/fixture/" <> key <> "?") and
        String.contains?(target, "uploadId=synthetic-upload")
    end)
end

IO.puts("part/completion/timeout failures: caller survived and multipart upload aborted")
IO.puts("endpoint prefix and configurable upload timeout: passed")
