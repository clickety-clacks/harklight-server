defmodule AttentionServer.DashboardConnectionsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{ConnectorGrants, Engine, GuidedJoin, Relay, TLSFixtures, Via}

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "harklight-dashboard-connections-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(dir, "relay.sqlite3"),
        join_configuration: join,
        deployment_mode: :saas,
        dashboard_origin: "https://app.example.test"
      )

    {:ok, person} = Relay.hosted_account_create(relay, "acct-a")
    {:ok, other} = Relay.hosted_account_create(relay, "acct-b")
    owner = Engine.hosted_owner_key(engine(relay), person)
    other_owner = Engine.hosted_owner_key(engine(relay), other)
    %{relay: relay, person: person, other: other, owner: owner, other_owner: other_owner}
  end

  test "Devices lists an MCP client once, by its grant, beside agent connections", %{
    certs: certs,
    relay: relay,
    person: person,
    owner: owner
  } do
    agent = approve(relay, certs, person, owner, "a1", "Laptop agent", nil, 1)
    grant = uuid(10)
    provision(relay, grant, "Claude")
    # First use creates the grant's agent connection device row.
    assert {:ok, ^person, _key} = Relay.connector_principal(relay, grant)
    assert Map.has_key?(engine(relay).devices, ConnectorGrants.connection_key(grant))

    {:ok, inventory} = Relay.dashboard_inventory(relay, person, owner, nil)

    assert [%{device_id: ^grant, kind: "connector", label: "Claude", revoked: false}] =
             Enum.filter(inventory.devices, &(&1.kind == "connector"))

    assert [%{device_id: key, kind: "agent", label: "Laptop agent"}] =
             Enum.filter(inventory.devices, &(&1.kind == "agent"))

    assert key == agent
    refute Enum.any?(inventory.devices, &(&1.device_id == ConnectorGrants.connection_key(grant)))
  end

  test "the owner renames a device and an MCP client; the client's name sticks", %{
    certs: certs,
    relay: relay,
    person: person,
    owner: owner,
    other_owner: other_owner
  } do
    agent = approve(relay, certs, person, owner, "a1", "Laptop agent", nil, 1)
    grant = uuid(10)
    provision(relay, grant, "Claude")
    assert {:ok, ^person, connection} = Relay.connector_principal(relay, grant)

    assert Relay.owner_connection_rename(relay, person, owner, agent, "  Build   box ") == :ok
    assert engine(relay).devices[agent].label == "Build box"

    assert Relay.owner_connection_rename(relay, person, owner, grant, "Writing helper") == :ok
    assert engine(relay).connector_grants[grant].label == "Writing helper"
    assert engine(relay).devices[connection].label == "Writing helper"
    assert Via.origin(engine(relay), "hosted-connector:" <> grant)["label"] == "Writing helper"

    # Using the connector again keeps the new name.
    assert {:ok, ^person, ^connection} = Relay.connector_principal(relay, grant)
    assert engine(relay).devices[connection].label == "Writing helper"

    assert Relay.owner_connection_rename(relay, person, owner, agent, "   ") == {:error, :invalid_name}

    assert Relay.owner_connection_rename(relay, person, owner, agent, String.duplicate("x", 201)) ==
             {:error, :invalid_name}

    assert Relay.owner_connection_rename(relay, person, other_owner, agent, "Mine") == {:error, :forbidden}
    assert Relay.owner_connection_rename(relay, person, owner, uuid(99), "X") == {:error, :not_found}
    assert engine(relay).devices[agent].label == "Build box"
  end

  test "the owner removes a device and an MCP client", %{
    certs: certs,
    relay: relay,
    person: person,
    owner: owner,
    other_owner: other_owner
  } do
    agent = approve(relay, certs, person, owner, "a1", "Laptop agent", nil, 1)
    grant = uuid(10)
    provision(relay, grant, "Claude")

    assert Relay.owner_connection_remove(relay, person, other_owner, agent) == {:error, :forbidden}
    refute engine(relay).devices[agent].revoked

    assert Relay.owner_connection_remove(relay, person, owner, agent) == :ok
    assert engine(relay).devices[agent].revoked

    assert Relay.owner_connection_remove(relay, person, owner, grant) == :ok
    assert engine(relay).connector_grants[grant].revoked
    assert {:error, _} = Relay.connector_principal(relay, grant)

    {:ok, inventory} = Relay.dashboard_inventory(relay, person, owner, nil)
    assert Enum.all?(inventory.devices, & &1.revoked)

    # Removed connections can't be renamed, and removing again changes nothing.
    assert Relay.owner_connection_rename(relay, person, owner, grant, "X") == {:error, :not_found}
    assert Relay.owner_connection_remove(relay, person, owner, grant) == :ok
    assert Relay.owner_connection_remove(relay, person, owner, uuid(99)) == {:error, :not_found}
  end

  # A request that names no kind is approved as an agent connection, as an
  # older Agent CLI's was; one that says "agent" is refused.
  defp approve(relay, certs, person, owner, cert, label, kind, n) do
    {:ok, %{"invite_token" => token}} = Relay.owner_invite_create(relay, person, owner, uuid(100 + n))
    secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    {:ok, %{"approval_code" => code, "device_id" => key}} =
      Relay.invited_enroll(relay, token, TLSFixtures.certificate_der!(certs, cert), label, secret, kind)

    {:ok, _} = Relay.owner_pending_approve(relay, person, owner, code, key, nil, [], label)
    key
  end

  defp provision(relay, grant, label) do
    body = %{"account_ref" => "acct-a", "grant_id" => grant, "label" => label}
    assert {:ok, _} = relay |> Relay.connector_grant(:provision, nil, body) |> ConnectorGrants.response()
  end

  defp engine(relay), do: :sys.get_state(relay).store.engine

  defp uuid(n),
    do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
end
