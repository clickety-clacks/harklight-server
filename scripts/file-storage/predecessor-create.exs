# Run unmodified predecessor code; only this synthetic driver is mounted in.
alias AttentionServer.{ConversationFiles, JSON, Relay}
alias AttentionServer.ClientAPI.Router
[root] = System.argv()
Application.put_env(:attention_server, :message_files, false)
File.mkdir_p!(root)
Code.require_file(Path.join(File.cwd!(), "support/tls_fixtures.ex"))
certs = AttentionServer.TLSFixtures.create!()
cert_actor = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
cert_reader = AttentionServer.TLSFixtures.certificate_der!(certs, "a2")
{:ok, relay} = Relay.start_link(store_path: Path.join(root, "relay.sqlite3"))
:ok = Relay.setup_person(relay, "A")
{:ok, actor} = Relay.setup_device_certificate(relay, "A", cert_actor)
{:ok, _} = Relay.setup_device_certificate(relay, "A", cert_reader)
:ok = Relay.setup_sender(relay, actor, "app:predecessor")

frame = %{
  "v" => 1,
  "type" => "forward",
  "op_id" => ConversationFiles.new_upload_id(),
  "session_handle" => ConversationFiles.new_upload_id(),
  "message" => %{
    "sender_id" => "app:predecessor",
    "message_id" => "legacy",
    "created_at" => 1,
    "title" => "Fixture"
  }
}

{:ok, line} = Relay.request_line(relay, actor, JSON.encode!(frame) <> "\n")
{:ok, %{"type" => "ok"}} = JSON.decode_line(line)

request = fn method, url, body, headers ->
  Enum.reduce(headers, Plug.Test.conn(method, url, body), fn {k, v}, conn ->
    Plug.Conn.put_req_header(conn, k, v)
  end)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert_reader})
  |> Router.call(Router.init(relay: relay))
end

bytes = "synthetic predecessor attachment"

handles =
  for _ <- 1..2 do
    headers = [
      {"idempotency-key", ConversationFiles.new_upload_id()},
      {"content-type", "text/plain"},
      {"content-length", to_string(byte_size(bytes))},
      {"content-disposition", "attachment; filename*=UTF-8''same.txt"}
    ]

    %{status: 201, resp_body: body} = request.(:post, "/v2/files", bytes, headers)
    {:ok, %{"file_id" => id}} = JSON.decode_line(body <> "\n")
    id
  end

[attached, independent] = handles

%{status: 200} =
  request.(
    :post,
    "/v2/items/i1/replies",
    JSON.encode!(%{"text" => "Fixture", "file_ids" => [attached]}),
    [{"idempotency-key", ConversationFiles.new_upload_id()}, {"content-type", "application/json"}]
  )

[upload] = :sys.get_state(relay).store.engine.uploads |> Map.values()
true = upload[:staged_file_id] == attached

File.write!(
  Path.join(root, "fixture.json"),
  JSON.encode!(%{
    "attached" => attached,
    "independent" => independent,
    "upload" => upload.id,
    "size" => byte_size(bytes),
    "sha256" => upload.sha256,
    "has_staged_identity" => is_binary(upload[:staged_file_id])
  })
)

File.cp_r!(certs, Path.join(root, "certs"))
:ok = GenServer.stop(relay)
File.rm_rf!(certs)

IO.puts(
  "predecessor fixture: ordinary Chat and two live same-content handles created; retained staged identity=#{is_binary(upload[:staged_file_id])}"
)
