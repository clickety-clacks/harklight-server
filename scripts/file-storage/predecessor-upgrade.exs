# The store was written by unmodified c984891e, not a new-code promotion.
alias AttentionServer.{ConversationFiles, JSON, Relay}
alias AttentionServer.ClientAPI.Router
[root, endpoint] = System.argv()

{:ok, fixture} =
  File.read!(Path.join(root, "fixture.json")) |> then(&JSON.decode_line(&1 <> "\n"))

true = fixture["has_staged_identity"]
Application.put_env(:attention_server, :message_files, false)
Application.put_env(:attention_server, :task_files, true)

adapter =
  AttentionServer.FileStorage.S3.new(
    bucket: "predecessor-upgrade",
    endpoint: endpoint,
    region: "us-east-1",
    path_style: true,
    options: [access_key_id: "fixture", secret_access_key: "fixture"]
  )

{_, config} = adapter

{:ok, _} =
  ExAws.S3.put_bucket("predecessor-upgrade", "us-east-1") |> ExAws.request(config.options)

Application.put_env(:attention_server, :file_storage_backends, %{"upgrade" => adapter})
Application.put_env(:attention_server, :file_storage_write_backend, "upgrade")
Code.require_file("../../support/tls_fixtures.ex", __DIR__)
cert_actor = AttentionServer.TLSFixtures.certificate_der!(Path.join(root, "certs"), "a1")
{:ok, relay} = Relay.start_link(store_path: Path.join(root, "relay.sqlite3"))

request = fn method, url, body, headers ->
  Enum.reduce(headers, Plug.Test.conn(method, url, body), fn {k, v}, c ->
    Plug.Conn.put_req_header(c, k, v)
  end)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert_actor})
  |> Router.call(Router.init(relay: relay))
end

project = fn version, allowance ->
  GenServer.call(
    relay,
    {:client_api, AttentionServer.StorageAccounts,
     {:put, "legacy",
      %{
        "version" => version,
        "allowance_bytes" => allowance,
        "person_ids" => ["A"],
        "billing_person_ids" => []
      }}}
  )
end

size = fixture["size"]
{:ok, %{"used_bytes" => ^size, "reserved_bytes" => ^size}} = project.(1000, 2 * size)
# A distinct, unused staged file has exactly the same name, size and hash. It
# remains charged separately; only the explicit staged identity is an alias.
headers = [
  {"idempotency-key", ConversationFiles.new_upload_id()},
  {"content-type", "text/plain"},
  {"content-length", "1"},
  {"content-disposition", "attachment; filename*=UTF-8''new.txt"}
]

%{status: 409} = request.(:post, "/v2/files", "n", headers)
{:ok, _} = project.(1001, 2 * size + 1)
%{status: 201, resp_body: body} = request.(:post, "/v2/files", "n", headers)
{:ok, %{"file_id" => handle}} = JSON.decode_line(body <> "\n")

%{status: 200} =
  request.(:post, "/v2/agent/messages/i1/files", JSON.encode!(%{"file_ids" => [handle]}), [
    {"idempotency-key", ConversationFiles.new_upload_id()},
    {"content-type", "application/json"}
  ])

old_id = "fu" <> fixture["upload"]
%{status: 200, resp_body: old} = request.(:get, "/v2/files/" <> old_id, "", [])
^size = byte_size(old)
fixture_hash = fixture["sha256"]
^fixture_hash = Base.encode16(:crypto.hash(:sha256, old), case: :lower)
store = :sys.get_state(relay).store
true = Enum.any?(store.engine.uploads, fn {_, u} -> is_map(u[:storage]) end)
false = is_map(Map.fetch!(store.engine.uploads, fixture["upload"])[:storage])

{:ok, %{"used_bytes" => used, "reserved_bytes" => ^size}} =
  GenServer.call(
    relay,
    {:client_api, AttentionServer.StorageAccounts, {:get, "legacy", nil}}
  )

true = used == size + 1
:ok = GenServer.stop(relay)
{:ok, relay} = Relay.start_link(store_path: Path.join(root, "relay.sqlite3"))

%{status: 200, resp_body: ^old} =
  Plug.Test.conn(:get, "/v2/files/" <> old_id)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert_actor})
  |> Router.call(Router.init(relay: relay))

:ok = GenServer.stop(relay)

IO.puts(
  "predecessor upgrade: c984891e Chat/live-handle overlap counted once, separate identical file counted, new S3 bytes and old local ID/restart passed"
)
