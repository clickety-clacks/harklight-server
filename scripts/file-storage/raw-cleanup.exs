alias AttentionServer.{ConversationFiles, FileStorage, Relay, Store}
alias AttentionServer.FileStorage.{S3, UploadTransfer}
[root, endpoint] = System.argv()
Application.put_env(:attention_server, :task_files, true)
Application.put_env(:attention_server, :message_files, false)

adapter =
  S3.new(
    bucket: "raw-cleanup",
    endpoint: endpoint,
    region: "us-east-1",
    options: [access_key_id: "fixture", secret_access_key: "fixture"]
  )

{_, config} = adapter
{:ok, _} = ExAws.S3.put_bucket("raw-cleanup", "us-east-1") |> ExAws.request(config.options)
Application.put_env(:attention_server, :file_storage_backends, %{"raw" => adapter})

exists = fn
  path when is_binary(path) ->
    File.exists?(path)

  {:remote, location} ->
    match?(
      {:ok, _},
      ExAws.S3.head_object("raw-cleanup", location["key"]) |> ExAws.request(config.options)
    )
end

remove = fn
  path when is_binary(path) -> :ok = File.rm(path)
  {:remote, location} -> :ok = FileStorage.delete(adapter, location["key"])
end

for mode <- [:local, :s3] do
  Application.put_env(:attention_server, :file_storage_write_backend, if(mode == :s3, do: "raw"))
  dir = Path.join(root, to_string(mode))
  File.mkdir_p!(dir)
  path = Path.join(dir, "store.sqlite3")
  {:ok, relay} = Relay.start_link(store_path: path, name: :raw_cleanup_writer)
  :ok = Relay.setup_person(relay, "A")
  :ok = Relay.setup_device(relay, "A", "actor")
  :ok = Relay.setup_sender(relay, "actor", "app:raw")

  project = fn writer, version, allowance ->
    GenServer.call(
      writer,
      {:client_api, AttentionServer.StorageAccounts,
       {:put, "raw",
        %{
          "version" => version,
          "allowance_bytes" => allowance,
          "person_ids" => ["A"],
          "billing_person_ids" => []
        }}}
    )
  end

  {:ok, _} = project.(relay, 100, 0)
  source = Path.join(dir, "source")
  bytes = "synthetic raw bytes"
  File.write!(source, bytes)
  hash = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  attrs = fn ->
    %{
      "op_id" => ConversationFiles.new_upload_id(),
      "sender_id" => "app:raw",
      "message_id" => "fixture",
      "revision" => 1,
      "name" => "raw.bin"
    }
  end

  prepare = fn writer, attrs ->
    {:ok, upload, directory, ^writer} =
      GenServer.call(writer, {:upload_prepare, "actor", attrs, byte_size(bytes), hash, nil})

    {:ok, staged} = Store.stage_upload(directory, upload, source)
    {:ok, published} = Store.publish_staged_upload(directory, upload, staged)
    _ = File.rm(staged)
    {upload, directory, published}
  end

  {:error, {:storage_quota_exceeded, _}} =
    Relay.upload_file(relay, "actor", attrs.(), source, byte_size(bytes), hash)

  if mode == :local do
    [] =
      File.ls!(path <> ".uploads")
      |> Enum.filter(&File.regular?(Path.join(path <> ".uploads", &1)))
  else
    {:ok, %{body: body}} =
      ExAws.S3.list_objects_v2("raw-cleanup") |> ExAws.request(config.options)

    [] = Map.get(body, :contents) || []
  end

  {upload, directory, published} = prepare.(relay, attrs.())
  tag = GenServer.call(relay, {:upload_commit, "actor", upload, published, nil})
  {:not_committed, ^relay, {:error, {:storage_quota_exceeded, _}}} = tag

  {:error, {:storage_quota_exceeded, _}} =
    UploadTransfer.finish(tag, relay, upload, published, directory)

  false = exists.(published)
  # An untagged error has no deletion proof, even if metadata looks absent.
  {upload, directory, published} = prepare.(relay, attrs.())

  {:error, :storage_unavailable} =
    UploadTransfer.finish({:error, :storage_unavailable}, relay, upload, published, directory)

  true = exists.(published)
  remove.(published)
  # The refusing PID must answer. A new writer under the registered name cannot
  # confirm an older attempt; local assertions precede legacy startup pruning.
  {upload, directory, published} = prepare.(relay, attrs.())
  tag = GenServer.call(relay, {:upload_commit, "actor", upload, published, nil})
  {:not_committed, ^relay, _} = tag

  {:error, {:storage_quota_exceeded, _}} =
    UploadTransfer.finish(tag, self(), upload, published, directory)

  true = exists.(published)
  :ok = GenServer.stop(relay)

  replacement =
    if mode == :s3 do
      {:ok, pid} = Relay.start_link(store_path: path, name: :raw_cleanup_writer)
      pid
    end

  {:error, {:storage_quota_exceeded, _}} =
    UploadTransfer.finish(tag, relay, upload, published, directory)

  true = exists.(published)
  remove.(published)

  relay =
    if replacement,
      do: replacement,
      else: elem(Relay.start_link(store_path: path, name: :raw_cleanup_writer), 1)

  {:ok, _} = project.(relay, 101, nil)
  # Competing prepares share the operation but own distinct fresh locations.
  # The loser cleans its bytes without touching the successful upload's key.
  request = attrs.()
  {first, directory, one} = prepare.(relay, request)
  {second, _, two} = prepare.(relay, request)

  {:ok, %{"duplicate" => false}} =
    GenServer.call(relay, {:upload_commit, "actor", first, one, nil})

  duplicate = GenServer.call(relay, {:upload_commit, "actor", second, two, nil})

  {:ok, %{"duplicate" => true, "upload_id" => first_id}} =
    UploadTransfer.finish(duplicate, relay, second, two, directory)

  true = first_id == first.id
  true = exists.(one)
  false = exists.(two)
  # Kill the linked persistence worker after SQLite COMMIT but before its
  # response. The public caller gets uncertainty; restart must recover bytes
  # and replay the original upload ID, with no deletion based on an old state.
  crash_request = attrs.()
  handler = "raw-after-commit-#{mode}"

  :ok =
    :telemetry.attach(
      handler,
      [:harklight, :store, :commit, :committed],
      fn _, _, _, _ -> Process.exit(self(), :kill) end,
      nil
    )

  monitor = Process.monitor(relay)
  Process.unlink(relay)

  {:ok, lease} = Relay.upload_begin(relay, "actor", crash_request, byte_size(bytes))

  result =
    try do
      Relay.upload_file(relay, "actor", crash_request, source, byte_size(bytes), hash, lease)
    after
      Relay.upload_end(relay, lease)
    end

  {:error, :storage_unavailable} = result

  receive do
    {:DOWN, ^monitor, :process, ^relay, _} -> :ok
  after
    5_000 -> raise "synthetic writer did not stop"
  end

  :ok = :telemetry.detach(handler)
  {:ok, relay} = Relay.start_link(store_path: path, name: :raw_cleanup_writer)

  recovered =
    :sys.get_state(relay).store.engine.uploads
    |> Map.values()
    |> Enum.find(&(&1.op_id == crash_request["op_id"]))

  true = is_map(recovered)
  recovered_source = FileStorage.Managed.source(directory, recovered)
  true = exists.(recovered_source)

  :ok =
    FileStorage.Managed.with_file(Map.put(recovered, :path, recovered_source), fn file ->
      ^bytes = File.read!(file.path)
      :ok
    end)

  recovered_id = recovered.id

  {:ok, %{"duplicate" => true, "upload_id" => ^recovered_id}} =
    Relay.upload_file(relay, "actor", crash_request, source, byte_size(bytes), hash)

  :ok = GenServer.stop(relay)
  IO.puts("raw #{mode}: committed bytes recovered and original ID replayed after writer failure")

  IO.puts(
    "raw #{mode}: definite refusal cleaned outside Relay, uncertainty/dead writer retained, duplicate winner preserved"
  )
end
