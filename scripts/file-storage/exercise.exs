# Each invocation is a fresh BEAM: write, read after client restart, then delete.
alias AttentionServer.FileStorage
alias AttentionServer.FileStorage.{Local, S3}

[phase, root, endpoint] = System.argv()
File.mkdir_p!(root)
local = {Local, root}

s3 =
  S3.new(
    bucket: "harklight-fixture",
    endpoint: endpoint,
    region: "us-east-1",
    path_style: true,
    options: [access_key_id: "fixture", secret_access_key: "fixture", retries: [max_attempts: 1]]
  )

if phase == "write" do
  {_, %{options: opts}} = s3
  {:ok, _} = ExAws.S3.put_bucket("harklight-fixture", "us-east-1") |> ExAws.request(opts)
  File.write!(Path.join(root, "legacy-file"), "retained legacy fixture")
end

for {backend, adapter} <- [{"local", local}, {"s3", s3}],
    {label, bytes} <- [
      {"empty", ""},
      {"binary", <<0, 255, 1, 128>>},
      {"multipart", :binary.copy("synthetic attachment bytes\n", 500_000)}
    ] do
  key = backend <> "-" <> label
  source = Path.join(root, key <> ".source")
  fetched = Path.join(root, key <> ".fetched")

  case phase do
    "write" ->
      File.write!(source, bytes)
      :ok = FileStorage.put_file(adapter, key, source)
      ^bytes = File.read!(source)

    "read" ->
      :ok = FileStorage.fetch_file(adapter, key, fetched)
      ^bytes = File.read!(fetched)

    "delete" ->
      :ok = FileStorage.delete(adapter, key)
      :ok = FileStorage.delete(adapter, key)
      {:error, :storage_unavailable} = FileStorage.fetch_file(adapter, key, fetched)
  end
end

"retained legacy fixture" = File.read!(Path.join(root, "legacy-file"))
IO.puts("file storage #{phase}: local and S3 passed; legacy local file unchanged")
