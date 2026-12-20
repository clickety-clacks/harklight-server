alias AttentionServer.{ConversationFiles, FileStorage, JSON, Relay, Store}
alias AttentionServer.ClientAPI.{Reads, Router}
alias AttentionServer.FileStorage.S3
[root, endpoint] = System.argv()
File.mkdir_p!(root)
Code.require_file("../../support/tls_fixtures.ex", __DIR__)
certs = AttentionServer.TLSFixtures.create!()
cert = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
other_cert = AttentionServer.TLSFixtures.certificate_der!(certs, "b1")

s3 =
  S3.new(
    bucket: "retained-fixture",
    endpoint: endpoint,
    region: "us-east-1",
    options: [access_key_id: "fixture", secret_access_key: "fixture"]
  )

{_, %{options: options}} = s3
{:ok, _} = ExAws.S3.put_bucket("retained-fixture", "us-east-1") |> ExAws.request(options)
path = Path.join(root, "relay.sqlite3")
Application.put_env(:attention_server, :message_files, false)
Application.put_env(:attention_server, :file_storage_backends, %{"fixture" => s3})
Application.put_env(:attention_server, :file_storage_write_backend, "fixture")
{:ok, relay} = Relay.start_link(store_path: path)
:ok = Relay.setup_person(relay, "A")
:ok = Relay.setup_person(relay, "B")
:ok = Relay.setup_device(relay, "A", "origin")
{:ok, reader} = Relay.setup_device_certificate(relay, "A", cert)
{:ok, other} = Relay.setup_device_certificate(relay, "B", other_cert)
:ok = Relay.setup_sender(relay, "origin", "app:files")

issue = fn relay, actor, frame ->
  {:ok, reply} = Relay.request_line(relay, actor, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")
  {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
end

issue.(relay, "origin", %{
  "type" => "forward",
  "op_id" => ConversationFiles.new_upload_id(),
  "session_handle" => ConversationFiles.new_upload_id(),
  "message" => %{
    "sender_id" => "app:files",
    "message_id" => "retained",
    "created_at" => 1,
    "title" => "Fixture"
  }
})

save = fn relay, name, bytes ->
  op = ConversationFiles.new_upload_id()

  attrs = %{
    "op_id" => op,
    "sender_id" => "app:files",
    "message_id" => "retained",
    "revision" => 1,
    "name" => name
  }

  source = Path.join(root, name)
  File.write!(source, bytes)
  hash = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  size = byte_size(bytes)
  {:ok, lease} = Relay.upload_begin(relay, reader, attrs, size)
  {:ok, %{"upload_id" => id}} = Relay.upload_file(relay, reader, attrs, source, size, hash, lease)
  :ok = Relay.upload_end(relay, lease)

  issue.(relay, reader, %{
    "type" => "discussion",
    "op_id" => op,
    "sender_id" => "app:files",
    "message_id" => "retained",
    "request_revision" => 1,
    "text" => "Synthetic fixture",
    "files" => [%{"upload_id" => id, "name" => name, "size" => size, "sha256" => hash}]
  })

  {id, bytes}
end

request = fn relay, certificate, id ->
  Plug.Test.conn(:get, "/v2/files/fu" <> id)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
  |> Router.call(Router.init(relay: relay))
end

legacy = save.(relay, "legacy.bin", <<1, 2, 3>>)
Application.put_env(:attention_server, :message_files, true)
remote = save.(relay, "remote.bin", :binary.copy("synthetic remote\n", 800_000))
state = :sys.get_state(relay)
{remote_id, _} = remote
%{storage: %{"key" => key}} = state.store.engine.uploads[remote_id]
false = File.exists?(Path.join(state.store.upload_dir, remote_id))

for {id, bytes} <- [legacy, remote] do
  %{status: 200, resp_body: ^bytes} = request.(relay, cert, id)
  %{status: 404} = request.(relay, other_cert, id)
  {:error, :not_found} = Relay.fetch_file(relay, other, id)
end

# An uncommitted publish is unreachable and is removed on the next open.
# Aliases for the same bucket must not let one registry entry delete another's retained key.
Application.put_env(:attention_server, :file_storage_backends, %{"fixture" => s3, "same-bucket" => s3})
instance = state.store.engine.relay_instance_id
orphan = "harklight/" <> instance <> "/uploads/" <> ConversationFiles.new_upload_id()
:ok = FileStorage.put_file(s3, orphan, Path.join(root, "legacy.bin"))
:ok = GenServer.stop(relay)
{:ok, relay} = Relay.start_link(store_path: path)
{:error, _} = ExAws.S3.head_object("retained-fixture", orphan) |> ExAws.request(options)
{:ok, _} = ExAws.S3.head_object("retained-fixture", key) |> ExAws.request(options)

for {id, bytes} <- [legacy, remote] do
  %{status: 200, resp_body: ^bytes} = request.(relay, cert, id)
end

# Off returns new writes to local, while previously remote bytes stay readable.
Application.put_env(:attention_server, :message_files, false)
local = save.(relay, "local-again.bin", <<4, 5, 6>>)
{local_id, _} = local
false = Map.has_key?(:sys.get_state(relay).store.engine.uploads[local_id], :storage)

for {id, bytes} <- [legacy, remote, local] do
  %{status: 200, resp_body: ^bytes} = request.(relay, cert, id)
end

{:ok, store} = {:ok, :sys.get_state(relay).store}
:ok = Store.verify_retained_uploads(store)
# Missing object fails the file request while ordinary reads remain available.
:ok = FileStorage.delete(s3, key)
%{status: 503} = request.(relay, cert, remote_id)
{:ok, _} = Reads.me(relay, reader)
# Same-size corruption is also refused before any body bytes reach the caller.
corrupt = Path.join(root, "corrupt.bin")
File.write!(corrupt, :binary.copy(<<0>>, byte_size(elem(remote, 1))))
:ok = FileStorage.put_file(s3, key, corrupt)
%{status: 503} = request.(relay, cert, remote_id)
# Repair uses the same locator; no ID or metadata rewrite.
:ok = FileStorage.put_file(s3, key, Path.join(root, "remote.bin"))
%{status: 200} = request.(relay, cert, remote_id)
:ok = GenServer.stop(relay)
File.rm_rf!(certs)

IO.puts(
  "retained local/S3: upload, authorized HTTP download, restart, orphan recovery, flag off, missing-object repair passed"
)
