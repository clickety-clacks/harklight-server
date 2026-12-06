defmodule AttentionServer.HostedDevicesTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{GuidedJoin, HostedRequests, JSON, Relay, TLSFixtures, Via}

  @origin "https://app.example.test"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "harklight-hosted-devices-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    relay = start_relay(certs, dir)
    {:ok, person} = Relay.hosted_account_create(relay, "acct-a")
    {:ok, other} = Relay.hosted_account_create(relay, "acct-b")
    %{dir: dir, relay: relay, person: person, other: other}
  end

  test "an unknown person is not_found on every endpoint", %{relay: relay} do
    base = "/persons/nobody"
    body = %{"key" => String.duplicate("a", 64), "expires_at_ms" => nil}

    for {method, path, payload} <- [
          {:get, base <> "/connections", %{}},
          {:post, base <> "/pending/AAAAAAAAAA/approve", body},
          {:post, base <> "/pending/AAAAAAAAAA/decline", body},
          {:delete, base <> "/connections/x", %{}},
          {:put, base <> "/connections/x/name", %{"name" => "X"}},
          {:post, base <> "/invitations", %{"kind" => "agent", "request_id" => uuid(1)}}
        ] do
      assert request(relay, method, path, payload) == {404, %{"error" => "not_found"}}
    end
  end

  test "invitations carry the dashboard's values and are idempotent per request id", %{
    relay: relay,
    person: person
  } do
    path = "/persons/#{person}/invitations"

    assert {200, agent} = request(relay, :post, path, %{"kind" => "agent", "request_id" => uuid(1)})
    assert %{"kind" => "agent", "join_url" => "harklight://join#" <> _, "server_name" => "relay.test"} = agent
    assert agent["setup_command"] == "harklight-agent setup '#{agent["join_url"]}'"
    assert "https://app.example.test/join#" <> token = agent["tappable_url"]
    assert byte_size(token) == 64
    assert Map.fetch!(agent, "expires_at_ms") == nil

    assert request(relay, :post, path, %{"kind" => "agent", "request_id" => uuid(1)}) == {200, agent}

    assert {200, device} = request(relay, :post, path, %{"kind" => "device", "request_id" => uuid(2)})
    assert device["kind"] == "device"
    refute Map.has_key?(device, "setup_command")
    refute device["tappable_url"] == agent["tappable_url"]

    for bad <- [
          %{"kind" => "phone", "request_id" => uuid(3)},
          %{"kind" => "agent", "request_id" => "not-a-uuid"},
          %{"kind" => "agent"}
        ] do
      assert request(relay, :post, path, bad) == {400, %{"error" => "invalid_request"}}
    end
  end

  test "pending requests are listed, approved, declined and bound to what the person saw", %{
    certs: certs,
    relay: relay,
    person: person,
    other: other
  } do
    agent = enroll(relay, certs, person, "a1", "Laptop  agent", "agent", 1)
    phone = enroll(relay, certs, person, "a2", "Phone", "device", 2)
    extra = enroll(relay, certs, person, "b1", "Unwanted", nil, 3)

    assert {200, %{"connections" => [], "pending" => pending}} =
             request(relay, :get, "/persons/#{person}/connections", %{})

    assert Enum.sort_by(pending, & &1["code"]) == pending

    assert Enum.sort_by(pending, & &1["name"]) == [
             %{"code" => agent.code, "name" => "Laptop  agent", "kind" => "agent", "key" => agent.key, "expires_at_ms" => nil},
             %{"code" => phone.code, "name" => "Phone", "kind" => "device", "key" => phone.key, "expires_at_ms" => nil},
             %{"code" => extra.code, "name" => "Unwanted", "kind" => "agent", "key" => extra.key, "expires_at_ms" => nil}
           ]

    assert {200, %{"connections" => [], "pending" => []}} =
             request(relay, :get, "/persons/#{other}/connections", %{})

    approve = "/persons/#{person}/pending/#{agent.code}/approve"
    binding = %{"key" => agent.key, "expires_at_ms" => nil}

    assert request(relay, :post, "/persons/#{other}/pending/#{agent.code}/approve", binding) ==
             {404, %{"error" => "not_found"}}

    assert request(relay, :post, "/persons/#{person}/pending/ZZZZZZZZZZ/approve", binding) ==
             {404, %{"error" => "not_found"}}

    assert request(relay, :post, approve, %{binding | "key" => phone.key}) ==
             {409, %{"error" => "request_changed"}}

    assert request(relay, :post, approve, %{binding | "expires_at_ms" => 5}) ==
             {409, %{"error" => "request_changed"}}

    assert request(relay, :post, approve, %{"expires_at_ms" => nil}) ==
             {400, %{"error" => "invalid_request"}}

    assert {200, approved} = request(relay, :post, approve, Map.put(binding, "name", "  Build box  "))

    assert %{"id" => id, "kind" => "agent", "name" => "Build box", "state" => "active", "created_at_ms" => created} =
             approved

    assert id == agent.key and is_integer(created)
    refute Map.has_key?(approved, "platform")
    refute Map.has_key?(approved, "last_used_at_ms")

    # A lost response retries to the same connection.
    assert request(relay, :post, approve, Map.put(binding, "name", "  Build box  ")) == {200, approved}

    # The name is optional and defaults to the request's label.
    assert {200, phone_row} =
             request(relay, :post, "/persons/#{person}/pending/#{phone.code}/approve", %{"key" => phone.key})

    assert %{"kind" => "device", "name" => "Phone", "platform" => "ios"} = phone_row

    decline = "/persons/#{person}/pending/#{extra.code}/decline"
    extra_binding = %{"key" => extra.key, "expires_at_ms" => nil}
    assert request(relay, :post, decline, %{extra_binding | "key" => agent.key}) == {409, %{"error" => "request_changed"}}
    assert request(relay, :post, decline, extra_binding) == {204, ""}
    assert request(relay, :post, decline, extra_binding) == {409, %{"error" => "request_changed"}}

    assert request(relay, :post, "/persons/#{person}/pending/#{extra.code}/approve", extra_binding) ==
             {409, %{"error" => "request_changed"}}

    assert {200, %{"connections" => connections, "pending" => []}} =
             request(relay, :get, "/persons/#{person}/connections", %{})

    assert connections == Enum.sort_by([approved, phone_row], & &1["id"])
  end

  test "connections are renamed and removed, connectors included, and names survive a restart", %{
    certs: certs,
    dir: dir,
    relay: relay,
    person: person,
    other: other
  } do
    agent = enroll(relay, certs, person, "a1", "Agent", "agent", 1)

    assert {200, _} =
             request(relay, :post, "/persons/#{person}/pending/#{agent.code}/approve", %{"key" => agent.key})

    grant = uuid(50)
    unnamed = uuid(51)

    assert {200, _} =
             request(relay, :post, "/connector-grants", %{"account_ref" => "acct-a", "grant_id" => grant, "label" => "Claude"})

    assert {200, _} = request(relay, :post, "/connector-grants", %{"account_ref" => "acct-a", "grant_id" => unnamed})

    assert {200, %{"connections" => connections}} =
             request(relay, :get, "/persons/#{person}/connections", %{})

    assert %{"kind" => "connector", "name" => "Claude", "state" => "active"} = find(connections, grant)
    assert %{"kind" => "connector", "name" => "Connector"} = find(connections, unnamed)
    assert {200, %{"connections" => []}} = request(relay, :get, "/persons/#{other}/connections", %{})

    rename = fn who, id, name -> request(relay, :put, "/persons/#{who}/connections/#{id}/name", %{"name" => name}) end

    assert {200, %{"id" => _, "name" => "Build box", "kind" => "agent"}} = rename.(person, agent.key, "  Build \n  box ")
    assert Via.origin(engine(relay), agent.key)["label"] == "Build box"
    assert rename.(person, agent.key, " \t ") == {400, %{"error" => "invalid_name"}}
    assert rename.(person, agent.key, String.duplicate("é", 201)) == {400, %{"error" => "invalid_name"}}
    assert {200, %{"name" => long}} = rename.(person, agent.key, String.duplicate("é", 200))
    assert String.length(long) == 200
    assert {200, _} = rename.(person, agent.key, "Build box")
    assert rename.(other, agent.key, "Mine") == {404, %{"error" => "not_found"}}
    assert rename.(person, "missing", "Mine") == {404, %{"error" => "not_found"}}

    assert request(relay, :put, "/persons/#{person}/connections/#{agent.key}/name", %{}) ==
             {400, %{"error" => "invalid_request"}}

    assert {200, %{"name" => "Writing helper", "kind" => "connector"}} = rename.(person, grant, "Writing   helper")
    assert Via.origin(engine(relay), "hosted-connector:" <> grant)["label"] == "Writing helper"

    # A re-provision with a label updates the same stored name.
    assert {200, _} =
             request(relay, :post, "/connector-grants", %{"account_ref" => "acct-a", "grant_id" => grant, "label" => "Claude"})

    assert {200, %{"connections" => connections}} = request(relay, :get, "/persons/#{person}/connections", %{})
    assert find(connections, grant)["name"] == "Claude"
    assert {200, _} = rename.(person, grant, "Writing helper")

    remove = fn who, id -> request(relay, :delete, "/persons/#{who}/connections/#{id}", %{}) end
    assert remove.(other, agent.key) == {404, %{"error" => "not_found"}}
    assert remove.(other, grant) == {404, %{"error" => "not_found"}}
    assert remove.(person, agent.key) == {204, ""}
    assert remove.(person, agent.key) == {204, ""}
    assert remove.(person, grant) == {204, ""}
    assert remove.(person, grant) == {204, ""}

    # Removal is the grant's revoke: the connector can no longer send or re-provision.
    send_body = %{"op_id" => uuid(60), "message" => %{"title" => "After removal", "created_at" => 1}}
    assert {404, _} = request(relay, :post, "/connector-grants/#{grant}/send", send_body)

    assert request(relay, :post, "/connector-grants", %{"account_ref" => "acct-a", "grant_id" => grant}) ==
             {410, %{"error" => "grant_revoked"}}

    assert {200, %{"connections" => active}} = request(relay, :get, "/persons/#{person}/connections", %{})
    assert Enum.map(active, & &1["id"]) == [unnamed]

    assert :ok = GenServer.stop(relay)
    relay = start_relay(certs, dir)

    assert {200, %{"connections" => all}} =
             request(relay, :get, "/persons/#{person}/connections?include_removed=1", %{})

    assert %{"name" => "Build box", "state" => "removed"} = find(all, agent.key)
    assert %{"name" => "Writing helper", "state" => "removed"} = find(all, grant)
    assert %{"state" => "active"} = find(all, unnamed)
  end

  defp enroll(relay, certs, person, cert, label, kind, n) do
    {200, %{"tappable_url" => url}} =
      request(relay, :post, "/persons/#{person}/invitations", %{"kind" => "agent", "request_id" => uuid(100 + n)})

    token = url |> String.split("#") |> List.last()
    secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    {:ok, %{"approval_code" => code, "device_id" => key}} =
      Relay.invited_enroll(relay, token, TLSFixtures.certificate_der!(certs, cert), label, secret, kind)

    %{code: code, key: key}
  end

  defp start_relay(certs, dir) do
    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(dir, "relay.sqlite3"),
        join_configuration: join,
        deployment_mode: :saas,
        dashboard_origin: @origin
      )

    relay
  end

  defp request(relay, method, path, body) do
    response =
      method
      |> Plug.Test.conn(path, JSON.encode!(body))
      |> HostedRequests.call(HostedRequests.init(relay: relay))

    {response.status, decode(response.resp_body)}
  end

  defp decode(""), do: ""

  defp decode(body) do
    {:ok, decoded} = JSON.decode_line(body <> "\n")
    decoded
  end

  defp find(connections, id), do: Enum.find(connections, &(&1["id"] == id))
  defp engine(relay), do: :sys.get_state(relay).store.engine

  defp uuid(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
end
