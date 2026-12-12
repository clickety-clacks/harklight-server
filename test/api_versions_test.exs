defmodule AttentionServer.ApiVersionsTest do
  # Dated API versions through a running Server over HTTPS. The test build
  # registers a test-only change dated 2099-01-01
  # (support/compiled/api_version_test_change.ex), so a client declaring
  # 2026-12-10 is older than it and gets its translations, and a client
  # declaring 2099-01-01 gets none.
  use ExUnit.Case, async: false

  alias AttentionServer.{ApiVersions, ClientAPIFeedClient, JSON, Relay, Server, TLSFixtures}
  alias AttentionServer.ApiVersions.{Connections, TestChange, UnknownContentPlaceholder}
  alias AttentionServer.Store.RecordTable

  @older "2026-12-10"
  @newest "2099-01-01"

  setup_all do
    certs = TLSFixtures.create!(server_san: "DNS:relay.test,IP:127.0.0.1")
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir =
      Path.join(System.tmp_dir!(), "harklight-api-versions-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, server} =
      Server.start_link(
        store_path: Path.join(dir, "relay.sqlite3"),
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem"),
        port: 0,
        ip: {127, 0, 0, 1},
        enroll_port: 0,
        enroll_ip: {127, 0, 0, 1},
        owner_port: 0,
        owner_ip: {127, 0, 0, 1}
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)

    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "person-a")
    # a1 sends, so the Server marks it an agent connection; a2 is the app.
    assert {:ok, agent} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a1")
             )

    assert {:ok, app} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a2")
             )

    assert :ok = Relay.setup_sender(relay, agent, "app:test")

    forward(relay, agent, 1, "marked", "api-version-test")
    forward(relay, agent, 2, "plain", "plain title")

    %{server: server, relay: relay, certs: certs, agent: agent, app: app}
  end

  test "an older client gets the older shape of a resource; the newest gets the current one",
       ctx do
    inbox = fn headers -> get(ctx, "a2", "/v2/inbox", headers) end

    for {headers, applied, older?} <- [
          {[], "2026-12-09", true},
          {[{"harklight-api-version", @older}], @older, true},
          {[{"harklight-api-version", @newest}], @newest, false}
        ] do
      response = inbox.(headers)
      assert response.status == 200
      assert header(response, "harklight-api-version") == applied
      items = json(response)["items"]
      marked = Enum.find(items, &(&1["message"]["title"] == "api-version-test"))
      plain = Enum.find(items, &(&1["message"]["title"] == "plain title"))
      assert marked && plain, inspect(items)
      assert Map.get(marked, "api_version_test") == if(older?, do: "older")
      refute Map.has_key?(plain, "api_version_test")

      item = get(ctx, "a2", "/v2/items/" <> marked["item_id"], headers)
      assert item.status == 200
      assert get_in(json(item), ["item", "api_version_test"]) == if(older?, do: "older")
    end

    # The feed's changes carry the item too.
    conn = ClientAPIFeedClient.connect(Server.port(ctx.server), ctx.certs, "a2")
    {conn, 200, older} = ClientAPIFeedClient.batch(conn, "", [{"harklight-api-version", @older}])

    {conn, 200, newest} =
      ClientAPIFeedClient.batch(conn, "", [{"harklight-api-version", @newest}])

    Mint.HTTP.close(conn)

    assert marked_items(older) != [] and
             Enum.all?(marked_items(older), &(&1["api_version_test"] == "older"))

    assert marked_items(newest) != [] and
             Enum.all?(marked_items(newest), &(not Map.has_key?(&1, "api_version_test")))
  end

  test "an older route exists only for older clients", ctx do
    older = get(ctx, "a2", "/v2/api-version-test/me", [{"harklight-api-version", @older}])
    assert older.status == 200

    assert json(older)["api"] == %{
             "version" => @older,
             "oldest" => "2026-12-09",
             "newest" => @newest
           }

    assert get(ctx, "a2", "/v2/api-version-test/me", [{"harklight-api-version", @newest}]).status ==
             404

    assert get(ctx, "a2", "/v2/me", [{"harklight-api-version", @newest}]).status == 200
  end

  test "request bodies, empty ones included, are translated for older clients", ctx do
    :ets.new(TestChange, [:named_table, :public, :bag])

    item =
      Enum.find(
        json(get(ctx, "a2", "/v2/inbox", []))["items"],
        &(&1["message"]["title"] == "plain title")
      )

    # Before 2026-12-12 this path acknowledges.
    path = "/v2/items/#{item["item_id"]}/seen"

    seen =
      request(ctx, "a2", "POST", path, "", [
        {"harklight-api-version", @older},
        {"idempotency-key", op(10)}
      ])

    assert seen.status == 200, seen.body

    assert [{:request, {AttentionServer.ClientAPI.Writes, :post_acknowledge}, %{}}] =
             :ets.lookup(TestChange, :request)

    :ets.delete_all_objects(TestChange)

    seen =
      request(ctx, "a2", "POST", "/v2/items/#{item["item_id"]}/acknowledge", "", [
        {"harklight-api-version", @newest},
        {"idempotency-key", op(11)}
      ])

    assert seen.status == 200, seen.body
    assert :ets.lookup(TestChange, :request) == []
  end

  test "the connection record keeps declared versions and classifies devices by the API they use",
       ctx do
    # The app declares a version, then makes a request that declares none.
    assert get(ctx, "a2", "/v2/me", [{"harklight-api-version", @older}]).status == 200
    assert get(ctx, "a2", "/v2/me", []).status == 200
    assert rows(ctx) == [{"device", ctx.app, @older}]

    # The agent-marked device is not recorded as an app device for /v2/me or
    # the person inbox; only its last-used time is kept, at the baseline…
    assert get(ctx, "a1", "/v2/me", [{"harklight-api-version", @older}]).status == 200
    assert get(ctx, "a1", "/v2/inbox", []).status == 200

    assert Enum.sort(rows(ctx)) ==
             Enum.sort([{"device", ctx.app, @older}, {"agent", ctx.agent, "2026-12-09"}])

    # …but reading the person feed makes it an app device (an app build from
    # before enrolment kinds), recorded at the baseline it implicitly speaks.
    conn = ClientAPIFeedClient.connect(Server.port(ctx.server), ctx.certs, "a1")
    {conn, 200, _body} = ClientAPIFeedClient.batch(conn, "")
    Mint.HTTP.close(conn)

    assert Enum.sort(rows(ctx)) ==
             Enum.sort([
               {"device", ctx.app, @older},
               {"device", ctx.agent, "2026-12-09"},
               {"agent", ctx.agent, "2026-12-09"}
             ])

    now = System.system_time(:millisecond)
    db = :sys.get_state(ctx.relay).store.db
    refute Connections.recent_support?(db, "person-a", UnknownContentPlaceholder, now)

    assert get(ctx, "a1", "/v2/me", [{"harklight-api-version", @older}]).status == 200
    assert Connections.recent_support?(db, "person-a", UnknownContentPlaceholder, now)
    refute Connections.recent_support?(db, "person-a", TestChange, now)
    assert ApiVersions.newest() == @newest
  end

  defp forward(relay, sender, n, message_id, title) do
    frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => op(n),
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => message_id,
        "created_at" => n,
        "title" => title
      }
    }

    assert {:ok, line} = Relay.request_line(relay, sender, JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
  end

  defp rows(ctx) do
    db = :sys.get_state(ctx.relay).store.db

    {:ok, rows} =
      RecordTable.select(
        db,
        "SELECT kind, connection_id, api_version FROM #{Connections.table()}",
        []
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  defp marked_items(body) do
    body["changes"]
    |> Enum.flat_map(fn change -> [change["data"], get_in(change, ["data", "item"])] end)
    |> Enum.filter(&(is_map(&1) and get_in(&1, ["message", "title"]) == "api-version-test"))
  end

  defp get(ctx, name, path, headers), do: request(ctx, name, "GET", path, nil, headers)

  defp request(ctx, name, method, path, body, headers) do
    conn = ClientAPIFeedClient.connect(Server.port(ctx.server), ctx.certs, name)
    headers = [{"accept", "application/json"} | headers]
    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp header(response, name) do
    Enum.find_value(response.headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  defp json(response) do
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    body
  end

  defp op(n), do: "00000000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")
end
