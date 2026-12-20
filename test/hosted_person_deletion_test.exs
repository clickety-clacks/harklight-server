defmodule AttentionServer.HostedPersonDeletionTest do
  use ExUnit.Case, async: false

  import AttentionServer.ClientAPIFeedClient
  alias AttentionServer.{JSON, Relay, Server, TLSFixtures}
  alias AttentionServer.Store.RecordTable

  @moduletag :tmp_dir
  @features [{"harklight-features", "shared_messages, groups"}]

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)

    opts = [
      store_path: Path.join(dir, "state.sqlite3"),
      certfile: Path.join(certs, "server.pem"),
      keyfile: Path.join(certs, "server.key"),
      cacertfile: Path.join(certs, "ca.pem"),
      public_base_url: "https://app.example.test/",
      deployment_mode: :saas,
      shared_messages: true,
      groups: true,
      hosted_port: 0,
      enrollment_enabled: false,
      port: 0
    ]

    server = start_supervised!({Server, opts}, restart: :temporary)
    relay = Server.relay(server)
    port = Server.hosted_port(server)

    %{server: server, relay: relay, port: port, certs: certs, opts: opts}
  end

  test "Hosted deletes account authority and private history while another recipient keeps their copy",
       %{server: server, relay: relay, port: port, certs: certs, opts: opts} do
    previous_task_files = Application.get_env(:attention_server, :task_files)
    Application.put_env(:attention_server, :task_files, true)
    on_exit(fn ->
      if is_nil(previous_task_files), do: Application.delete_env(:attention_server, :task_files),
        else: Application.put_env(:attention_server, :task_files, previous_task_files)
    end)

    assert {200, %{"person_id" => person}} =
             hosted(port, "POST", "/accounts", %{"account_ref" => "trial"})

    assert {200, %{"person_id" => peer}} =
             hosted(port, "POST", "/accounts", %{"account_ref" => "paid"})

    assert {200, %{"used_bytes" => 0, "reserved_bytes" => 0}} =
      hosted(port, "PUT", "/storage-accounts/deletion-fixture", %{
        "version" => 1, "allowance_bytes" => nil, "person_ids" => [person, peer], "billing_person_ids" => []})

    assert {204, _} =
             hosted(port, "PUT", "/organizations/team/members", %{"person_ids" => [person, peer]})

    assert {200, %{"group_id" => group}} =
             hosted(port, "PUT", "/organizations/team/groups/shared", %{
               "name" => "Shared",
               "person_ids" => [person, peer],
               "version" => 1
             })

    assert {:ok, device} =
             Relay.setup_device_certificate(
               relay,
               person,
               TLSFixtures.certificate_der!(certs, "a1")
             )

    assert {:ok, second_device} =
             Relay.setup_device_certificate(
               relay,
               person,
               TLSFixtures.certificate_der!(certs, "b1")
             )

    assert {:ok, _} =
             Relay.setup_device_certificate(
               relay,
               peer,
               TLSFixtures.certificate_der!(certs, "a2")
             )

    assert :ok = Relay.setup_sender(relay, second_device, "app:trial")

    grant = key(1)

    assert {200, _} =
             hosted(port, "POST", "/connector-grants", %{
               "account_ref" => "trial",
               "grant_id" => grant
             })

    connector = "/connector-grants/#{grant}/send"

    ordinary = %{
      "op_id" => key(2),
      "message" => %{"title" => "Private trial item", "created_at" => 1}
    }

    assert {200, _} = hosted(port, "POST", connector, ordinary)

    assert {200, _} =
             hosted(port, "POST", "/persons/#{peer}/notices", %{
               "title" => "Independent item",
               "body" => "Keep this",
               "key" => "paid-notice"
             })

    private = stage(server, certs, "a1", 3, "Trial-only bytes")
    shared = stage(server, certs, "b1", 4, "Shared bytes")

    send = %{
      "sender" => "app:trial",
      "message" => %{"title" => "Shared item", "created_at" => 1},
      "file_ids" => [shared],
      "recipients" => %{"kind" => "group", "group_id" => group}
    }

    %{status: 200, body: body} =
      client(
        server,
        certs,
        "b1",
        "POST",
        "/v2/agent/messages",
        json_headers(5) ++ @features,
        JSON.encode!(send)
      )

    assert %{"message" => %{"item_id" => room, "files" => [%{"file_id" => file}]}} = decode(body)
    reply = JSON.encode!(%{"text" => "Shared chat remains"})

    assert %{status: 200} =
             client(
               server,
               certs,
               "b1",
               "POST",
               "/v2/agent/messages/#{room}/replies",
               json_headers(6) ++ @features,
               reply
             )

    assert %{status: 200, body: inbox} =
             client(server, certs, "a2", "GET", "/v2/inbox", @features)

    assert %{"items" => items} = decode(inbox)

    assert %{"item_id" => peer_item} =
             Enum.find(items, &(&1["message"]["title"] == "Shared item"))

    assert %{status: 200, body: "Shared bytes"} =
             client(server, certs, "a2", "GET", "/v2/files/#{file}", @features)

    assert {200, %{"used_bytes" => 12, "reserved_bytes" => 16}} =
      hosted(port, "GET", "/storage-accounts/deletion-fixture")

    {conn, feed} = open_feed(connect(Server.port(server), certs, "a1"))
    {conn, feed} = await_open(conn, feed)
    assert feed.status == 200

    assert {200, %{"status" => "deleted"}} = hosted(port, "DELETE", "/persons/#{person}")
    assert {200, %{"used_bytes" => 12, "reserved_bytes" => 0}} =
      hosted(port, "GET", "/storage-accounts/deletion-fixture")
    projection = %{"version" => 1, "allowance_bytes" => nil,
      "person_ids" => [person, peer], "billing_person_ids" => []}
    assert {200, %{"version" => 1, "used_bytes" => 12}} =
      hosted(port, "PUT", "/storage-accounts/deletion-fixture", projection)
    assert {422, %{"error" => "unknown_person", "person_id" => ^person}} =
      hosted(port, "PUT", "/storage-accounts/deletion-fixture", %{projection | "version" => 2})
    {conn, feed, closing} = until_closing(conn, feed)
    assert closing == %{event: "closing", data: %{"reason" => "revoked"}}
    assert {_conn, %{done: true}} = drain(conn, feed)
    assert %{status: status} = client(server, certs, "a1", "GET", "/v2/inbox")
    assert status in [401, 403]

    assert %{status: status} =
             client(server, certs, "b1", "GET", "/v2/agent/messages/#{room}", @features)

    assert status in [401, 403]
    assert {404, _} = hosted(port, "POST", connector, ordinary)
    assert {200, %{"status" => "unknown"}} = hosted(port, "DELETE", "/persons/#{person}")

    store = :sys.get_state(relay).store
    refute Map.has_key?(store.engine.persons, person)
    refute Map.has_key?(store.engine.devices, device)
    refute Map.has_key?(store.engine.devices, second_device)
    refute Map.has_key?(store.engine.connector_grants, grant)
    assert Map.keys(store.engine.groups[group].members) == [peer]
    refute Enum.any?(store.engine.messages, fn {{recipient, _, _}, _} -> recipient == person end)

    assert {:ok, []} =
             RecordTable.select(store.db, "SELECT rev FROM client_changes WHERE person_id = ?", [
               person
             ])

    assert {:ok, []} =
             RecordTable.select(store.db, "SELECT rev FROM agent_changes WHERE person_id = ?", [
               person
             ])

    refute File.exists?(Path.join([store.upload_dir, "client-api-v2-staged", private]))
    refute File.exists?(Path.join([store.upload_dir, "client-api-v2-staged", shared]))

    stop_supervised!(Server)
    server = start_supervised!({Server, opts}, restart: :temporary)

    assert {200, %{"status" => "unknown"}} =
             hosted(Server.hosted_port(server), "DELETE", "/persons/#{person}")

    assert %{status: 200, body: inbox} =
             client(server, certs, "a2", "GET", "/v2/inbox", @features)

    assert Enum.sort(Enum.map(decode(inbox)["items"], & &1["message"]["title"])) == [
             "Independent item",
             "Shared item"
           ]

    assert %{status: 200, body: entries} =
             client(server, certs, "a2", "GET", "/v2/items/#{peer_item}/entries", @features)

    assert %{"entries" => [%{"text" => "Shared chat remains"}]} = decode(entries)

    assert %{status: 200, body: "Shared bytes"} =
             client(server, certs, "a2", "GET", "/v2/files/#{file}", @features)
  end

  test "an interrupted file unlink is retried after restart", %{
    server: server,
    port: port,
    certs: certs,
    opts: opts
  } do
    relay = Server.relay(server)

    assert {200, %{"person_id" => person}} =
             hosted(port, "POST", "/accounts", %{"account_ref" => "trial"})

    assert {:ok, _} =
             Relay.setup_device_certificate(
               relay,
               person,
               TLSFixtures.certificate_der!(certs, "a1")
             )

    id = stage(server, certs, "a1", 1, "Trial file")
    store = :sys.get_state(relay).store
    path = Path.join([store.upload_dir, "client-api-v2-staged", id])

    File.rm!(path)
    File.mkdir!(path)

    assert {503, %{"error" => "storage_unavailable"}} =
             hosted(port, "DELETE", "/persons/#{person}")

    refute Map.has_key?(:sys.get_state(relay).store.engine.persons, person)

    stop_supervised!(Server)
    server = start_supervised!({Server, opts}, restart: :temporary)
    File.rmdir!(path)

    assert {200, %{"status" => "unknown"}} =
             hosted(Server.hosted_port(server), "DELETE", "/persons/#{person}")

    store = :sys.get_state(Server.relay(server)).store

    assert {:ok, []} =
             RecordTable.select(store.db, "SELECT file_id FROM hosted_person_file_deletions", [])
  end

  defp hosted(port, method, path, payload \\ nil) do
    assert {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
    headers = if payload, do: [{"content-type", "application/json"}], else: []
    body = if payload, do: JSON.encode!(payload)
    response = request(conn, method, path, headers, body)
    {response.status, if(response.body == "", do: nil, else: decode(response.body))}
  end

  defp client(server, certs, device, method, path, headers \\ [], body \\ nil) do
    conn = connect(Server.port(server), certs, device)
    request(conn, method, path, headers, body)
  end

  defp request(conn, method, path, headers, body) do
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    {conn, response} = collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp stage(server, certs, device, sequence, bytes) do
    headers = [
      {"content-type", "text/plain"},
      {"content-disposition", "attachment; filename*=UTF-8''sample.txt"},
      {"idempotency-key", key(sequence)}
    ]

    assert %{status: 201, body: body} =
             client(server, certs, device, "POST", "/v2/files", headers, bytes)

    assert %{"file_id" => id} = decode(body)
    id
  end

  defp json_headers(sequence),
    do: [{"content-type", "application/json"}, {"idempotency-key", key(sequence)}]

  defp key(sequence),
    do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(sequence), 12, "0")

  defp decode(body) do
    assert {:ok, decoded} = JSON.decode_line(body <> "\n")
    decoded
  end
end
