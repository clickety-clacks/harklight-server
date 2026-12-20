alias AttentionServer.{ConversationFiles, JSON, Relay}
alias AttentionServer.ClientAPI.Router
[root] = System.argv()
File.mkdir_p!(root)
Code.require_file("../../support/tls_fixtures.ex", __DIR__)
certs = AttentionServer.TLSFixtures.create!()
cert = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
other = AttentionServer.TLSFixtures.certificate_der!(certs, "b1")
peer = AttentionServer.TLSFixtures.certificate_der!(certs, "a2")
path = Path.join(root, "relay.sqlite3")
{:ok, relay} = Relay.start_link(store_path: path)
:ok = Relay.setup_person(relay, "A")
:ok = Relay.setup_person(relay, "B")
{:ok, actor} = Relay.setup_device_certificate(relay, "A", cert)
{:ok, _} = Relay.setup_device_certificate(relay, "A", peer)
{:ok, _} = Relay.setup_device_certificate(relay, "B", other)
:ok = Relay.setup_sender(relay, actor, "app:task")
thread = ConversationFiles.new_upload_id()

for {id, i} <- [{"anchor", 1}, {"sibling", 2}, {"outside", 3}] do
  message = %{
    "sender_id" => "app:task",
    "message_id" => id,
    "created_at" => i,
    "title" => "Fixture"
  }

  message = if i < 3, do: Map.put(message, "thread", thread), else: message

  frame = %{
    "v" => 1,
    "type" => "forward",
    "op_id" => ConversationFiles.new_upload_id(),
    "message" => message
  }

  {:ok, reply} = Relay.request_line(relay, actor, JSON.encode!(frame) <> "\n")
  {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
end

req = fn relay, cert, method, url, bytes, headers ->
  Enum.reduce(headers, Plug.Test.conn(method, url, bytes), fn {k, v}, conn ->
    Plug.Conn.put_req_header(conn, k, v)
  end)
  |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert})
  |> Router.call(Router.init(relay: relay))
end

Application.put_env(:attention_server, :message_files, false)
url = "/v2/agent/messages/i1/files"
Application.put_env(:attention_server, :task_files, false)
%{status: 404} = req.(relay, cert, :get, url, "", [])
Application.put_env(:attention_server, :task_files, true)
%{status: 200, resp_body: discovery} = req.(relay, cert, :get, "/v2/me", "", [])

{:ok, %{"features" => %{"task_files" => true, "message_files" => false}}} =
  JSON.decode_line(discovery <> "\n")

bytes = "synthetic task bytes"

headers = [
  {"idempotency-key", ConversationFiles.new_upload_id()},
  {"content-type", "text/plain"},
  {"content-length", to_string(byte_size(bytes))},
  {"content-disposition", "attachment; filename*=UTF-8''task.txt"}
]

%{status: 201, resp_body: payload} = req.(relay, cert, :post, "/v2/files", bytes, headers)
{:ok, %{"file_id" => handle}} = JSON.decode_line(payload <> "\n")
key = ConversationFiles.new_upload_id()
body = JSON.encode!(%{"file_ids" => [handle]})
headers = [{"idempotency-key", key}, {"content-type", "application/json"}]
before = :sys.get_state(relay).store.engine.conversation_events
%{status: 200, resp_body: payload} = req.(relay, cert, :post, url, body, headers)
{:ok, %{"files" => [%{"file_id" => file}]}} = JSON.decode_line(payload <> "\n")
^before = :sys.get_state(relay).store.engine.conversation_events
replay = req.(relay, cert, :post, url, body, headers)
200 = replay.status
["true"] = Plug.Conn.get_resp_header(replay, "idempotent-replayed")
%{status: 409} = req.(relay, cert, :post, url, JSON.encode!(%{"file_ids" => []}), headers)

empty_headers = [
  {"idempotency-key", ConversationFiles.new_upload_id()},
  {"content-type", "application/json"}
]

%{status: 200} = req.(relay, cert, :post, url, JSON.encode!(%{"file_ids" => []}), empty_headers)
empty_replay = req.(relay, cert, :post, url, JSON.encode!(%{"file_ids" => []}), empty_headers)
200 = empty_replay.status
["true"] = Plug.Conn.get_resp_header(empty_replay, "idempotent-replayed")
%{status: 404} = req.(relay, peer, :get, url, "", [])
%{status: 404} = req.(relay, other, :get, url, "", [])
%{status: 404} = req.(relay, other, :get, "/v2/files/" <> file, "", [])

for item <- ["i1", "i2"] do
  %{status: 200, resp_body: list} =
    req.(relay, cert, :get, "/v2/agent/messages/" <> item <> "/files", "", [])

  {:ok, %{"files" => [%{"file_id" => ^file}]}} = JSON.decode_line(list <> "\n")
end

%{status: 200, resp_body: empty} = req.(relay, cert, :get, "/v2/agent/messages/i3/files", "", [])
{:ok, %{"files" => []}} = JSON.decode_line(empty <> "\n")
%{status: 200, resp_body: ^bytes} = req.(relay, cert, :get, "/v2/files/" <> file, "", [])
# A task list must catch an ordinary Agent entry projection fault at the route
# boundary, leaving the writer and unrelated authenticated reads available.
frame = %{
  "v" => 1,
  "type" => "forward",
  "op_id" => ConversationFiles.new_upload_id(),
  "session_handle" => ConversationFiles.new_upload_id(),
  "message" => %{
    "sender_id" => "app:task",
    "message_id" => "fault",
    "created_at" => 4,
    "title" => "Fixture"
  }
}

{:ok, reply} = Relay.request_line(relay, actor, JSON.encode!(frame) <> "\n")
{:ok, %{"type" => "ok"}} = JSON.decode_line(reply)

%{status: 200} =
  req.(relay, peer, :post, "/v2/items/i4/replies", JSON.encode!(%{"text" => "Fixture"}), [
    {"idempotency-key", ConversationFiles.new_upload_id()},
    {"content-type", "application/json"}
  ])

Application.put_env(:attention_server, :client_api_projection_fault, fn
  {:entry, _} -> raise "synthetic task-list projection fault"
  _ -> :ok
end)

%{status: 500} = req.(relay, cert, :get, "/v2/agent/messages/i4/files", "", [])
true = Process.alive?(relay)
%{status: 200} = req.(relay, cert, :get, "/v2/me", "", [])
Application.delete_env(:attention_server, :client_api_projection_fault)
%{status: 200} = req.(relay, cert, :get, "/v2/agent/messages/i4/files", "", [])
:ok = GenServer.stop(relay)
{:ok, relay} = Relay.start_link(store_path: path)
%{status: 200, resp_body: ^bytes} = req.(relay, cert, :get, "/v2/files/" <> file, "", [])
:ok = GenServer.stop(relay)
File.rm_rf!(certs)

IO.puts(
  "task files: authorized thread list/save, no Chat, replay/conflict, scope, independent discovery/rendering off, projection isolation, restart passed"
)
