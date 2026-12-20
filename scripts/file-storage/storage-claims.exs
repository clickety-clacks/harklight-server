alias AttentionServer.{ConversationFiles, HostedHTTP, JSON, Relay}
alias AttentionServer.ClientAPI.Router
[root] = System.argv()
File.mkdir_p!(root)
Application.put_env(:attention_server, :task_files, true)
Application.put_env(:attention_server, :message_files, false)
Code.require_file("../../support/tls_fixtures.ex", __DIR__)
certs = AttentionServer.TLSFixtures.create!()
cert = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
path = Path.join(root, "store.sqlite3")

start = fn ->
  {:ok, relay} = Relay.start_link(store_path: path)
  {:ok, hosted} = HostedHTTP.start_link(relay: relay, ip: {127, 0, 0, 1}, port: 0)
  {relay, hosted}
end

stop = fn {relay, hosted} ->
  :ok = Supervisor.stop(hosted)
  :ok = GenServer.stop(relay)
end

state = {relay, _} = start.()
:ok = Relay.setup_person(relay, "A")
{:ok, _} = Relay.setup_device_certificate(relay, "A", cert)
:inets.start()

control = fn {_, hosted}, method, ref, body ->
  url = String.to_charlist("http://127.0.0.1:#{HostedHTTP.port(hosted)}/storage-accounts/" <> ref)

  request =
    if method == :get, do: {url, []}, else: {url, [], ~c"application/json", JSON.encode!(body)}

  {:ok, {{_, status, _}, _, bytes}} = :httpc.request(method, request, [], body_format: :binary)
  {:ok, decoded} = JSON.decode_line(bytes <> "\n")
  {status, decoded}
end

projection = fn version, people, allowance, billing, url ->
  %{
    "version" => version,
    "person_ids" => people,
    "allowance_bytes" => allowance,
    "billing_person_ids" => billing,
    "billing_url" => url
  }
end

upload = fn {relay, _} ->
  conn =
    Plug.Test.conn(:post, "/v2/files", "x")
    |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: cert})

  conn =
    Enum.reduce(
      [
        {"idempotency-key", ConversationFiles.new_upload_id()},
        {"content-type", "text/plain"},
        {"content-length", "1"},
        {"content-disposition", "attachment; filename*=UTF-8''claim.txt"}
      ],
      conn,
      fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end
    )
    |> Router.call(Router.init(relay: relay))

  {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
  {conn.status, body}
end

source10 = projection.(10, ["A"], 0, ["A"], "https://source.invalid/manage")
destination30 = projection.(30, ["A"], 0, [], nil)
source40 = projection.(40, [], 100, [], nil)
{200, _} = control.(state, :put, "source", source10)
{409, %{"billing_url" => "https://source.invalid/manage?account=A"}} = upload.(state)
stop.(state)
older = Path.join(root, "before-move.sqlite3")
File.cp!(path, older)
File.cp_r!(path <> ".uploads", older <> ".uploads")
state = start.()
{200, _} = control.(state, :put, "destination", destination30)
# Previously unaccepted source sequence is new for that account, but older than
# the successful destination claim. It must not restore payer or billing access.
{200, %{"version" => 20}} =
  control.(
    state,
    :put,
    "source",
    projection.(20, ["A"], 100, ["A"], "https://stale.invalid/manage")
  )

{409, denied} = upload.(state)
false = Map.has_key?(denied, "billing_url")
{200, _} = control.(state, :put, "source", source40)
{200, _} = control.(state, :put, "destination", destination30)
stop.(state)
state = start.()
{409, denied} = upload.(state)
false = Map.has_key?(denied, "billing_url")
# A Server-only restore is repaired by Hosted GET/readback plus current roster
# reprojection. Source removal arrives first with a sequence above destination.
stop.(state)
File.cp!(older, path)
File.rm_rf!(path <> ".uploads")
File.cp_r!(older <> ".uploads", path <> ".uploads")
state = start.()
{200, %{"version" => 10}} = control.(state, :get, "source", nil)
{404, %{"error" => "unknown_storage_account"}} = control.(state, :get, "destination", nil)
{200, _} = control.(state, :put, "source", source40)
{200, _} = control.(state, :put, "destination", destination30)
{409, denied} = upload.(state)
false = Map.has_key?(denied, "billing_url")
# Removal does not advance the person's claim fence: an earlier-generated
# destination claim can still arrive after its source removal.
{200, _} = control.(state, :put, "destination", projection.(60, [], 0, [], nil))

{200, _} =
  control.(
    state,
    :put,
    "source",
    projection.(50, ["A"], 0, ["A"], "https://source.invalid/current")
  )

{409, %{"billing_url" => "https://source.invalid/current?account=A"}} = upload.(state)
{200, _} = control.(state, :put, "source", projection.(70, [], 0, [], nil))
stop.(state)
state = start.()
# Keep the fence even with no current mapping, including across restart. This
# delayed first-seen account must not claim the person or impose its allowance.
{200, _} =
  control.(
    state,
    :put,
    "earlier",
    projection.(15, ["A"], 0, ["A"], "https://earlier.invalid/manage")
  )

{201, _} = upload.(state)
{200, %{"used_bytes" => 0, "reserved_bytes" => 0}} = control.(state, :get, "earlier", nil)
stop.(state)
File.rm_rf!(certs)

IO.puts(
  "storage claims: global person fences, delayed source, removal order, restart and Hosted reprojection after Server-only restore passed"
)
