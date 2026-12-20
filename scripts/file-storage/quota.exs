alias AttentionServer.{ConversationFiles, HostedHTTP, JSON, Relay}
alias AttentionServer.ClientAPI.Router

defmodule QuotaStoreFixture do
  def handle_call({old_id, upload}, _from, state) do
    alias AttentionServer.{Engine, Store}

    next =
      %{state.store.engine | touched_keys: MapSet.new()}
      |> Engine.delete_row(:uploads, old_id)
      |> Engine.put_row(:uploads, upload.id, upload)

    case Store.commit(state.store, next, %{
           person: upload.person,
           actor: upload.uploader,
           action: "fixture_replace"
         }) do
      {:ok, store} -> {:reply, :admitted, %{state | store: store}}
      {:error, reason, _} -> {:reply, {:error, reason}, state}
    end
  end
end

[root | args] = System.argv()
Application.put_env(:attention_server, :message_files, false)
Application.put_env(:attention_server, :task_files, false)

if args != [] do
  [endpoint] = args

  adapter =
    AttentionServer.FileStorage.S3.new(
      bucket: "quota-fixture",
      endpoint: endpoint,
      region: "us-east-1",
      path_style: true,
      options: [access_key_id: "fixture", secret_access_key: "fixture"]
    )

  {_, config} = adapter
  {:ok, _} = ExAws.S3.put_bucket("quota-fixture", "us-east-1") |> ExAws.request(config.options)
  Application.put_env(:attention_server, :file_storage_backends, %{"quota" => adapter})
  Application.put_env(:attention_server, :file_storage_write_backend, "quota")
end

File.mkdir_p!(root)
Code.require_file("../../support/tls_fixtures.ex", __DIR__)
certs = AttentionServer.TLSFixtures.create!()
cert_a = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
cert_b = AttentionServer.TLSFixtures.certificate_der!(certs, "b1")
cert_reader = AttentionServer.TLSFixtures.certificate_der!(certs, "a2")
path = Path.join(root, "relay.sqlite3")
{:ok, relay} = Relay.start_link(store_path: path)
:ok = Relay.setup_person(relay, "A")
:ok = Relay.setup_person(relay, "B")
{:ok, actor} = Relay.setup_device_certificate(relay, "A", cert_a)
{:ok, _} = Relay.setup_device_certificate(relay, "B", cert_b)
{:ok, _} = Relay.setup_device_certificate(relay, "A", cert_reader)
:ok = Relay.setup_sender(relay, actor, "app:quota")

req = fn relay, cert, method, url, bytes, headers ->
  Enum.reduce(headers, Plug.Test.conn(method, url, bytes), fn {k, v}, conn ->
    Plug.Conn.put_req_header(conn, k, v)
  end)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert})
  |> Router.call(Router.init(relay: relay))
end

upload = fn cert, key, bytes ->
  req.(relay, cert, :post, "/v2/files", bytes, [
    {"idempotency-key", key},
    {"content-type", "text/plain"},
    {"content-length", to_string(byte_size(bytes))},
    {"content-disposition", "attachment; filename*=UTF-8''quota.txt"}
  ])
end

%{status: 201, resp_body: old_body} = upload.(cert_a, ConversationFiles.new_upload_id(), "old")
{:ok, %{"file_id" => old}} = JSON.decode_line(old_body <> "\n")
legacy_path = Path.join(root, "legacy")
File.write!(legacy_path, "ll")

legacy_attrs = %{
  "op_id" => ConversationFiles.new_upload_id(),
  "sender_id" => "app:quota",
  "message_id" => "legacy",
  "revision" => 1,
  "name" => "legacy.txt"
}

{:ok, %{"upload_id" => legacy_id}} =
  Relay.upload_file(
    relay,
    actor,
    legacy_attrs,
    legacy_path,
    2,
    Base.encode16(:crypto.hash(:sha256, "ll"), case: :lower)
  )

Application.put_env(:attention_server, :task_files, false)
{:ok, hosted} = HostedHTTP.start_link(relay: relay, ip: {127, 0, 0, 1}, port: 0)
port = HostedHTTP.port(hosted)
:inets.start()

control = fn method, ref, body ->
  url = String.to_charlist("http://127.0.0.1:#{port}/storage-accounts/" <> ref)

  request =
    if method == :get, do: {url, []}, else: {url, [], ~c"application/json", JSON.encode!(body)}

  {:ok, {{_, status, _}, _, bytes}} = :httpc.request(method, request, [], body_format: :binary)
  decoded = if bytes == "", do: nil, else: elem(JSON.decode_line(bytes <> "\n"), 1)
  {status, decoded}
end

{404, nil} = control.(:get, "team", nil)
Application.put_env(:attention_server, :task_files, true)
%{status: 200, resp_body: discovery} = req.(relay, cert_a, :get, "/v2/me", "", [])

{:ok, %{"features" => %{"task_files" => true, "message_files" => false}}} =
  JSON.decode_line(discovery <> "\n")

projection = %{
  "version" => 1,
  "allowance_bytes" => 8,
  "person_ids" => ["A", "B"],
  "billing_person_ids" => ["A"],
  "billing_url" => "https://hosted.invalid/account/billing"
}

{200, %{"used_bytes" => 2, "reserved_bytes" => 3}} = control.(:put, "team", projection)
{200, _} = control.(:put, "team", projection)

{409, %{"error" => "version_conflict"}} =
  control.(:put, "team", Map.put(projection, "allowance_bytes", 7))

{422, %{"error" => "unknown_person", "person_id" => "unknown"}} =
  control.(:put, "team", %{projection | "version" => 2, "person_ids" => ["A", "unknown"]})

{200, %{"version" => 1}} = control.(:get, "team", nil)
%{status: 201} = upload.(cert_b, ConversationFiles.new_upload_id(), "new")
key = ConversationFiles.new_upload_id()
%{status: 409, resp_body: denied} = upload.(cert_a, key, "x")

{:ok,
 %{
   "error" => "storage_quota_exceeded",
   "retryable" => true,
   "used_bytes" => 2,
   "reserved_bytes" => 6,
   "billing_url" => "https://hosted.invalid/account/billing?account=A"
 }} = JSON.decode_line(denied <> "\n")

%{status: 409, resp_body: member} = upload.(cert_b, ConversationFiles.new_upload_id(), "x")
{:ok, member} = JSON.decode_line(member <> "\n")
false = Map.has_key?(member, "billing_url")
# Refusals rolled back both staged metadata and receipts; the same key succeeds.
{200, _} = control.(:put, "team", %{projection | "version" => 2, "allowance_bytes" => 9})
%{status: 201} = upload.(cert_a, key, "x")
{409, %{"error" => "stale_version"}} = control.(:put, "team", projection)
# Lowering never deletes retained/staged bytes and doesn't prevent text or reuse.
{200, _} = control.(:put, "team", %{projection | "version" => 3, "allowance_bytes" => 0})

frame = %{
  "v" => 1,
  "type" => "forward",
  "session_handle" => ConversationFiles.new_upload_id(),
  "op_id" => ConversationFiles.new_upload_id(),
  "message" => %{
    "sender_id" => "app:quota",
    "message_id" => "quota",
    "created_at" => 1,
    "title" => "Fixture"
  }
}

{:ok, text} = Relay.request_line(relay, actor, JSON.encode!(frame) <> "\n")
{:ok, %{"type" => "ok"}} = JSON.decode_line(text)

# Ordinary Chat attachment commit also promotes the same reservation.
%{status: 200} =
  req.(
    relay,
    cert_reader,
    :post,
    "/v2/items/i1/replies",
    JSON.encode!(%{"text" => "Fixture", "file_ids" => [old]}),
    [{"idempotency-key", ConversationFiles.new_upload_id()}, {"content-type", "application/json"}]
  )

{200, %{"used_bytes" => 5, "reserved_bytes" => 4}} = control.(:get, "team", nil)

headers = [
  {"idempotency-key", ConversationFiles.new_upload_id()},
  {"content-type", "application/json"}
]

%{status: 200, resp_body: saved} =
  req.(
    relay,
    cert_a,
    :post,
    "/v2/agent/messages/i1/files",
    JSON.encode!(%{"file_ids" => [old]}),
    headers
  )

{:ok, %{"files" => [%{"file_id" => file}]}} = JSON.decode_line(saved <> "\n")
{200, %{"used_bytes" => 5, "reserved_bytes" => 4}} = control.(:get, "team", nil)
%{status: 200, resp_body: "old"} = req.(relay, cert_a, :get, "/v2/files/" <> file, "", [])
# A store transition which releases old bytes and introduces a smaller new file
# still cannot add new bytes while the account remains above its lowered quota.
store = :sys.get_state(relay).store

replacement =
  Map.fetch!(store.engine.uploads, legacy_id)
  |> Map.merge(%{
    id: ConversationFiles.new_upload_id(),
    op_id: ConversationFiles.new_upload_id(),
    name: "replacement.txt",
    size: 1,
    sha256: Base.encode16(:crypto.hash(:sha256, "r"), case: :lower)
  })
  |> AttentionServer.FileStorage.Managed.select(store.engine.relay_instance_id)

replacement_source = Path.join(root, "replacement")
File.write!(replacement_source, "r")

{:ok, staged} =
  AttentionServer.Store.stage_upload(store.upload_dir, replacement, replacement_source)

{:ok, published} =
  AttentionServer.Store.publish_staged_upload(store.upload_dir, replacement, staged)

{:error, {:storage_quota_exceeded, _}} =
  GenServer.call(
    relay,
    {:client_api, QuotaStoreFixture, {legacy_id, replacement}}
  )

true = Map.has_key?(:sys.get_state(relay).store.engine.uploads, legacy_id)
false = Map.has_key?(:sys.get_state(relay).store.engine.uploads, replacement.id)

if is_binary(published),
  do: File.rm!(published),
  else:
    AttentionServer.ClientAPI.SharedAttachments.cleanup_uncommitted([{replacement, published}])

%{status: 201} = upload.(cert_a, ConversationFiles.new_upload_id(), "")
{200, %{"used_bytes" => 5, "reserved_bytes" => 4}} = control.(:get, "team", nil)
IO.puts("over-limit replacement: smaller new file refused atomically; zero bytes allowed")
# New raw and inline attachments are denied without consuming the operation.
{:error, {:storage_quota_exceeded, _}} =
  Relay.upload_file(
    relay,
    actor,
    %{legacy_attrs | "op_id" => ConversationFiles.new_upload_id()},
    legacy_path,
    2,
    Base.encode16(:crypto.hash(:sha256, "ll"), case: :lower)
  )

inline_frame = %{
  frame
  | "op_id" => ConversationFiles.new_upload_id(),
    "message" => %{frame["message"] | "message_id" => "inline"}
}

inline_frame = Map.put(inline_frame, "session_handle", ConversationFiles.new_upload_id())

inline_frame =
  Map.put(inline_frame, "files", [
    %{"name" => "inline.txt", "data_base64" => Base.encode64("iii")}
  ])

{:ok, denied_inline} = Relay.request_line(relay, actor, JSON.encode!(inline_frame) <> "\n")
{:ok, %{"type" => "error", "error" => "storage_quota_exceeded"}} = JSON.decode_line(denied_inline)
{200, _} = control.(:put, "team", %{projection | "version" => 4, "allowance_bytes" => 12})
{:ok, accepted_inline} = Relay.request_line(relay, actor, JSON.encode!(inline_frame) <> "\n")
{:ok, %{"type" => "ok"}} = JSON.decode_line(accepted_inline)
{200, %{"used_bytes" => 8, "reserved_bytes" => 4}} = control.(:get, "team", nil)
# Competing authenticated staging requests can admit only the remaining slot.
{200, _} = control.(:put, "team", %{projection | "version" => 5, "allowance_bytes" => 15})

results =
  [cert_a, cert_b]
  |> Enum.map(fn cert ->
    Task.async(fn -> upload.(cert, ConversationFiles.new_upload_id(), "ccc") end)
  end)
  |> Enum.map(&Task.await(&1, 30_000))

[201, 409] = Enum.sort(Enum.map(results, & &1.status))
{200, %{"used_bytes" => 8, "reserved_bytes" => 7}} = control.(:get, "team", nil)
File.cp!(legacy_path, Path.join(root, "backup-copy"))
{200, %{"used_bytes" => 8, "reserved_bytes" => 7}} = control.(:get, "team", nil)
# Moving B's future bytes to a new payer preserves the original payer of old bytes.
{200, _} =
  control.(:put, "personal-b", %{
    "version" => 6,
    "person_ids" => ["B"],
    "billing_person_ids" => [],
    "allowance_bytes" => nil
  })

{200, _} = control.(:put, "team", %{projection | "version" => 5, "allowance_bytes" => 15})
%{status: 201, resp_body: unused_body} = upload.(cert_b, ConversationFiles.new_upload_id(), "bb")
{:ok, %{"file_id" => unused}} = JSON.decode_line(unused_body <> "\n")
{200, %{"used_bytes" => 0, "reserved_bytes" => 2}} = control.(:get, "personal-b", nil)
{200, %{"used_bytes" => 8, "reserved_bytes" => 7}} = control.(:get, "team", nil)

%{status: 204} =
  req.(relay, cert_b, :delete, "/v2/files/" <> unused, "", [
    {"idempotency-key", ConversationFiles.new_upload_id()}
  ])

{200, %{"used_bytes" => 0, "reserved_bytes" => 0}} = control.(:get, "personal-b", nil)

if args != [] do
  uploads = :sys.get_state(relay).store.engine.uploads |> Map.values()
  true = Enum.any?(uploads, &is_map(&1[:storage]))
  true = Enum.any?(uploads, &is_nil(&1[:storage]))
end

:ok = Supervisor.stop(hosted)
:ok = GenServer.stop(relay)
{:ok, relay} = Relay.start_link(store_path: path)

{:ok, %{"used_bytes" => 8, "reserved_bytes" => 7}} =
  GenServer.call(relay, {:client_api, AttentionServer.StorageAccounts, {:get, "team", nil}})

%{status: 200, resp_body: "old"} = req.(relay, cert_a, :get, "/v2/files/" <> file, "", [])
:ok = GenServer.stop(relay)
bundle = Path.join(root, "export")

{:ok, _} =
  AttentionServer.Migration.Bundle.export(path, bundle,
    supervisor: {:operator, "synthetic quota fixture", "Relay stopped"}
  )

Application.put_env(:attention_server, :file_storage_backends, %{})
{:ok, manifest, _} = AttentionServer.Migration.Bundle.verify(bundle)

for table <-
      ~w(storage_accounts storage_account_people storage_objects storage_object_refs storage_reservations storage_upload_objects storage_person_claims) do
  true = Map.has_key?(manifest.data.tables, table)
end

IO.puts(
  "quota catalog and upload aliases: FORMAT32 export/offline verification preserved durable tables"
)

File.rm_rf!(certs)

IO.puts(
  "storage accounts: loopback versions/backfill/payer move; staged quota rollback/same-key upgrade; raw/inline denial, retained promotion, atomic competitors, read/text/restart passed"
)
