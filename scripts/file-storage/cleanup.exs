alias AttentionServer.{ConversationFiles, FileStorage, Relay}
alias AttentionServer.ClientAPI.SharedAttachments
alias AttentionServer.FileStorage.{Managed, S3}
[root, endpoint] = System.argv()
File.mkdir_p!(root)

adapter =
  S3.new(
    bucket: "cleanup-fixture",
    endpoint: endpoint,
    region: "us-east-1",
    options: [access_key_id: "fixture", secret_access_key: "fixture"]
  )

{_, %{options: options}} = adapter
{:ok, _} = ExAws.S3.put_bucket("cleanup-fixture", "us-east-1") |> ExAws.request(options)
Application.put_env(:attention_server, :message_files, true)
Application.put_env(:attention_server, :file_storage_backends, %{"fixture" => adapter})
Application.put_env(:attention_server, :file_storage_write_backend, "fixture")
{:ok, relay} = Relay.start_link(store_path: Path.join(root, "relay.sqlite3"))
:ok = Relay.setup_person(relay, "A")
:ok = Relay.setup_device(relay, "A", "actor")
store = :sys.get_state(relay).store
source = Path.join(root, "source")
File.write!(source, "synthetic cleanup bytes")

meta = fn ->
  %{
    id: ConversationFiles.new_upload_id(),
    person: "A",
    uploader: "actor",
    op_id: ConversationFiles.new_upload_id(),
    sender_id: "app:fixture",
    message_id: "fixture",
    revision: 1,
    name: ConversationFiles.new_upload_id() <> ".bin",
    size: 23,
    sha256: Base.encode16(:crypto.hash(:sha256, File.read!(source)), case: :lower),
    last_activity_ms: 1
  }
  |> Managed.select(store.engine.relay_instance_id)
end

first = meta.()
confirm = &SharedAttachments.uncommitted(relay, &1)

{:error, :invalid_field} =
  SharedAttachments.stage_and_apply(
    store.upload_dir,
    [{first, source}],
    fn staged -> SharedAttachments.not_committed({:error, :invalid_field}, staged) end,
    confirm
  )

{:error, _} =
  ExAws.S3.head_object("cleanup-fixture", first.storage["key"]) |> ExAws.request(options)

IO.puts("definite non-commit: fresh object deleted after live-writer confirmation")

partial = meta.()
missing = meta.()

{:error, :storage_unavailable} =
  SharedAttachments.stage_and_apply(
    store.upload_dir,
    [{partial, source}, {missing, Path.join(root, "missing")}],
    fn _ -> raise "must not apply partial batch" end,
    confirm
  )

{:error, _} =
  ExAws.S3.head_object("cleanup-fixture", partial.storage["key"]) |> ExAws.request(options)

IO.puts("partial batch failure: completed fresh object deleted outside Relay")

uncertain = meta.()

{:error, :storage_unavailable} =
  SharedAttachments.stage_and_apply(
    store.upload_dir,
    [{uncertain, source}],
    fn _ -> {:error, :storage_unavailable} end,
    fn _ -> {:error, :uncertain} end
  )

{:ok, _} =
  ExAws.S3.head_object("cleanup-fixture", uncertain.storage["key"]) |> ExAws.request(options)

:ok = FileStorage.delete(adapter, uncertain.storage["key"])
:ok = GenServer.stop(relay)
IO.puts("uncertain outcome: object retained, no destructive snapshot sweep")
