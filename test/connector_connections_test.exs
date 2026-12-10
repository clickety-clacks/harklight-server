defmodule AttentionServer.ConnectorConnectionsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{ConnectorGrants, JSON, Relay, Server, TLSFixtures, Via}

  @origin "https://app.example.test"
  @grant "00000000-0000-4000-8000-000000000001"
  @other "00000000-0000-4000-8000-000000000002"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "harklight-connector-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, server} =
      Server.start_link(
        store_path: Path.join(dir, "state.sqlite3"),
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem"),
        deployment_mode: :saas,
        upload_cap: 1_000_000,
        public_base_url: @origin <> "/",
        hosted_port: 0,
        relay_name: :"connector_http_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    port = Server.hosted_port(server)
    relay = Server.relay(server)

    assert {200, %{"person_id" => person}} =
             request(port, "POST", "/accounts", %{"account_ref" => "connector-account"})

    %{port: port, relay: relay, person: person}
  end

  test "provision makes the grant an agent connection, renamed by re-provision", ctx do
    %{port: port, relay: relay, person: person} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    key = ConnectorGrants.connection_key(@grant)

    assert {200, %{"grant_id" => @grant}} = request(port, "POST", "/connector-grants", binding)

    assert %{:person => ^person, :revoked => false, :label => "Claude", "agent_connection" => true,
             "connector_grant" => @grant} = engine(relay).devices[key]

    version = :sys.get_state(relay).store.version
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    assert :sys.get_state(relay).store.version == version

    assert {200, _} = request(port, "POST", "/connector-grants", %{binding | "label" => "Renamed"})
    assert engine(relay).devices[key].label == "Renamed"
    assert engine(relay).connector_grants[@grant].label == "Renamed"

    unnamed = %{"account_ref" => "connector-account", "grant_id" => @other}
    assert {200, _} = request(port, "POST", "/connector-grants", unnamed)
    assert engine(relay).devices[ConnectorGrants.connection_key(@other)].label == "Connector"
  end

  test "the agent API runs as the grant's connection and keeps a connector via", ctx do
    %{port: port, relay: relay, person: person} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    key = ConnectorGrants.connection_key(@grant)

    send_body = %{
      "sender" => "Planner",
      "session" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "message" => %{"title" => "Question", "created_at" => 1}
    }

    headers = [{"harklight-connector-grant", @grant}, {"idempotency-key", op(10)}]

    assert {200, %{"message" => %{"item_id" => item}} = sent} =
             request(port, "POST", "/v2/agent/messages", send_body, headers)

    assert {200, ^sent} = request(port, "POST", "/v2/agent/messages", send_body, headers)

    engine = engine(relay)
    assert [record] = for {{^person, _, _}, %{origin: ^key} = record} <- engine.messages, do: record
    assert %{"kind" => "connector", "label" => "Claude", "id" => @grant} = Via.origin(engine, record.origin)

    get_headers = [{"harklight-connector-grant", @grant}]
    assert {200, read} = request(port, "GET", "/v2/agent/messages/#{item}", nil, get_headers)
    assert inspect(read) =~ "connector"

    assert {401, %{"error" => "unauthorized"}} =
             request(port, "GET", "/v2/agent/messages/#{item}", nil, [])

    assert {401, %{"error" => "unauthorized"}} =
             request(port, "GET", "/v2/agent/messages/#{item}", nil, [{"harklight-connector-grant", @other}])
  end

  test "revoking the grant removes the connection, and calls answer 410 grant_revoked", ctx do
    %{port: port, relay: relay} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    key = ConnectorGrants.connection_key(@grant)
    headers = [{"harklight-connector-grant", @grant}]

    assert {204, _} = request(port, "DELETE", "/connector-grants/#{@grant}", nil)
    assert {204, _} = request(port, "DELETE", "/connector-grants/#{@grant}", nil)
    assert engine(relay).devices[key].revoked
    assert engine(relay).connector_grants[@grant].revoked

    assert {410, %{"error" => "grant_revoked", "retryable" => false}} =
             request(port, "GET", "/v2/agent/messages/i_x", nil, headers)

    assert {410, %{"error" => "grant_revoked"}} = request(port, "POST", "/connector-grants", binding)
  end

  test "a connector-only account reads agent-connected true, still after revocation", ctx do
    %{port: port, person: person} = ctx
    path = "/persons/#{person}/agent-connected"
    assert {200, %{"agent_connected" => false}} = request(port, "GET", path, nil)

    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    assert {200, %{"agent_connected" => true}} = request(port, "GET", path, nil)

    assert {200, %{"person_id" => other}} =
             request(port, "POST", "/accounts", %{"account_ref" => "empty-account"})

    assert {200, %{"agent_connected" => false}} =
             request(port, "GET", "/persons/#{other}/agent-connected", nil)

    # Like an agent enrollment, a revoked connector keeps the account connected.
    assert {204, _} = request(port, "DELETE", "/connector-grants/#{@grant}", nil)
    assert {200, %{"agent_connected" => true}} = request(port, "GET", path, nil)
  end

  test "removing the connection on Devices revokes the grant", ctx do
    %{port: port, relay: relay} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    key = ConnectorGrants.connection_key(@grant)

    assert :ok = Relay.revoke_device(relay, key)
    assert engine(relay).connector_grants[@grant].revoked

    assert {410, %{"error" => "grant_revoked"}} =
             request(port, "GET", "/v2/agent/messages/i_x", nil, [{"harklight-connector-grant", @grant}])

    assert {410, _} = request(port, "POST", "/connector-grants", binding)
    assert {404, _} = request(port, "POST", "/connector-grants/#{@grant}/send", %{})
  end

  test "a grant provisioned before connections gets its connection on first use", ctx do
    %{port: port, relay: relay, person: person} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    key = ConnectorGrants.connection_key(@grant)
    assert {:ok, ^person, ^key} = Relay.connector_principal(relay, @grant)

    # The previous release stored the grant alone.
    earlier = %{engine(relay) | devices: Map.delete(engine(relay).devices, key)}

    assert {:ok, next} = ConnectorGrants.ensure_connection(earlier, @grant, 1)
    assert %{"connector_grant" => @grant, "agent_connection" => true, label: "Claude", revoked: false} =
             next.devices[key]
  end

  test "GET /v2/me names the connection by its Devices label, and omits it without one", ctx do
    %{port: port, relay: relay, person: person} = ctx
    binding = %{"account_ref" => "connector-account", "grant_id" => @grant, "label" => "Claude"}
    assert {200, _} = request(port, "POST", "/connector-grants", binding)
    headers = [{"harklight-connector-grant", @grant}]

    assert {200, %{"principal" => %{"connection_name" => "Claude"}}} =
             request(port, "GET", "/v2/me", nil, headers)

    assert {200, _} = request(port, "POST", "/connector-grants", %{binding | "label" => "Renamed"})

    assert {200, %{"principal" => %{"connection_name" => "Renamed"}}} =
             request(port, "GET", "/v2/me", nil, headers)

    assert :ok = Relay.setup_device(relay, person, "unlabeled-device")
    principal = %{kind: :device, person: person, key: "unlabeled-device"}
    assert {:ok, %{"principal" => unlabeled}} = AttentionServer.ClientAPI.Reads.me(relay, principal)
    refute Map.has_key?(unlabeled, "connection_name")
  end

  defp engine(relay), do: :sys.get_state(relay).store.engine

  defp op(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  defp request(port, method, path, body, headers \\ []) do
    payload = if is_nil(body), do: "", else: JSON.encode!(body)

    header_lines =
      Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

    content =
      if is_nil(body),
        do: "",
        else: "Content-Type: application/json\r\nContent-Length: #{byte_size(payload)}\r\n"

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw])

    :ok =
      :gen_tcp.send(socket, [
        "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n",
        header_lines,
        content,
        "\r\n",
        payload
      ])

    response = recv_all(socket, "")
    :gen_tcp.close(socket)
    [head, rest] = String.split(response, "\r\n\r\n", parts: 2)
    [_, status] = Regex.run(~r/\AHTTP\/1\.1 (\d{3})/, head)

    decoded =
      case JSON.decode_line(rest <> "\n") do
        {:ok, map} -> map
        _ -> rest
      end

    {String.to_integer(status), decoded}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end
end
