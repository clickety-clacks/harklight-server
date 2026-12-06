defmodule AttentionServer.HostedAccountTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    ClientAPI,
    DashboardReadHTTP,
    DeviceIdentity,
    Engine,
    GuidedJoin,
    HostedRequests,
    JSON,
    Relay,
    RelayReaders,
    Server,
    Store,
    TLSFixtures
  }

  alias Exqlite.Sqlite3

  @origin "https://app.example.test"
  @test_account "acct-test"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "harklight-hosted-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp start_relay(certs, dir, opts) do
    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(
        [store_path: Path.join(dir, "relay.sqlite3"), join_configuration: join] ++ opts
      )

    relay
  end

  defp hosted_group_request(relay, method, path, body, enabled? \\ true) do
    response =
      method
      |> Plug.Test.conn(path, JSON.encode!(body))
      |> HostedRequests.call(HostedRequests.init(relay: relay, groups: enabled?))

    decoded =
      case response.resp_body do
        "" -> ""
        body ->
          {:ok, decoded} = JSON.decode_line(body <> "\n")
          decoded
      end

    {response.status, decoded}
  end

  describe "hosted accounts in the relay" do
    test "organization rosters replace atomically and survive restart", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, [])
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, bob} = Relay.hosted_account_create(relay, "acct-bob")

      opts = HostedRequests.init(relay: relay)
      body = JSON.encode!(%{"person_ids" => [alice, bob]})

      assert %{status: 204} =
               :put
               |> Plug.Test.conn("/organizations/business-a/members", body)
               |> HostedRequests.call(opts)
      assert :ok = Relay.replace_hosted_organization(relay, "business-b", [alice])
      before = :sys.get_state(relay).store

      assert :ok = Relay.replace_hosted_organization(relay, "business-a", [bob, alice, alice])
      assert :sys.get_state(relay).store.version == before.version
      assert {:error, :invalid_members} =
               Relay.replace_hosted_organization(relay, "business-a", [bob, "unknown"])

      assert :ok = Relay.replace_hosted_organization(relay, "business-a", [bob])
      assert :ok = GenServer.stop(relay)
      relay = start_relay(certs, dir, [])
      rosters = :sys.get_state(relay).store.engine.hosted_organizations
      assert rosters["business-a"].id == before.engine.hosted_organizations["business-a"].id
      assert rosters["business-a"].members == MapSet.new([bob])
      assert rosters["business-b"].members == MapSet.new([alice])

      opts = HostedRequests.init(relay: relay)

      assert %{status: 204} =
               :delete
               |> Plug.Test.conn("/organizations/business-a")
               |> HostedRequests.call(opts)

      assert :ok = Relay.delete_hosted_organization(relay, "business-a")
      refute Map.has_key?(:sys.get_state(relay).store.engine.hosted_organizations, "business-a")
      assert :ok = GenServer.stop(relay)
    end

    test "versioned Hosted groups reject delayed rosters and retain tombstones", %{certs: certs, dir: dir} do
      relay_opts = [deployment_mode: :saas, shared_messages: true, groups: true]
      relay = start_relay(certs, dir, relay_opts)
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, bob} = Relay.hosted_account_create(relay, "acct-bob")
      assert :ok = Relay.replace_hosted_organization(relay, "business-a", [alice, bob])

      path = "/organizations/business-a/groups/first"
      initial = %{"name" => "Planning", "person_ids" => [alice, bob], "version" => 1}
      assert {404, ""} = hosted_group_request(relay, :put, path, initial, false)
      assert {200, %{"group_id" => first, "rev" => 1} = initial_result} =
               hosted_group_request(relay, :put, path, initial)

      assert :ok = Relay.replace_hosted_organization(relay, "business-a", [alice])
      version_before_replay = :sys.get_state(relay).store.version
      assert {200, ^initial_result} =
               hosted_group_request(relay, :put, path, %{initial | "person_ids" => [bob, alice, alice]})
      store = :sys.get_state(relay).store
      assert store.version == version_before_replay
      assert store.engine.groups[first].members == %{alice => false}

      assert {409, %{"error" => "version_conflict"}} =
               hosted_group_request(relay, :put, path, %{initial | "person_ids" => [alice]})
      assert {422, %{"error" => "not_affiliated"}} =
               hosted_group_request(relay, :put, path, %{initial | "version" => 2})
      assert {200, %{"group_id" => ^first, "rev" => 2}} =
               hosted_group_request(relay, :put, path,
                 %{initial | "version" => 2, "name" => "Renamed", "person_ids" => [alice]})
      assert {409, %{"error" => "stale_version"}} = hosted_group_request(relay, :put, path, initial)

      second_path = "/organizations/business-a/groups/second"
      consent = %{"name" => "Second group", "person_ids" => [alice], "version" => 1}
      assert {200, %{"group_id" => second}} = hosted_group_request(relay, :put, second_path, consent)
      assert first != second
      assert {204, ""} = hosted_group_request(relay, :delete, path, %{})
      assert {204, ""} = hosted_group_request(relay, :delete, path, %{})
      assert :ok = Relay.delete_hosted_organization(relay, "business-a")
      assert :ok = GenServer.stop(relay)

      relay = start_relay(certs, dir, relay_opts)
      assert {410, %{"error" => "group_deleted"}} = hosted_group_request(relay, :put, path, initial)
      assert {410, %{"error" => "group_deleted"}} = hosted_group_request(relay, :put, second_path, consent)
      assert {204, ""} = hosted_group_request(relay, :delete, second_path, %{})
      assert :ok = Relay.replace_hosted_organization(relay, "business-a", [alice])
      third_path = "/organizations/business-a/groups/third"
      assert {200, %{"group_id" => third, "rev" => 1}} = hosted_group_request(relay, :put, third_path, consent)
      refute third in [first, second]
      assert :ok = GenServer.stop(relay)
    end

    test "first shared self-hosted startup affiliates existing local owners only", %{certs: certs, dir: dir} do
      path = Path.join(dir, "relay.sqlite3")
      person = "10000000-0000-4000-8000-000000000001"
      hosted = "10000000-0000-4000-8000-000000000002"
      assert {:ok, store} = Store.open_relay(path)
      {engine, :ok, touched} =
        Engine.with_touches(store.engine, fn engine ->
          {:ok, engine} = Engine.operator_bootstrap(engine, person, String.duplicate("a", 64))
          {:ok, engine, _} = Engine.hosted_account_create(engine, "hosted", false, hosted, String.duplicate("b", 64))
          {engine, :ok}
        end)

      audit = %{person: person, actor: "fixture", action: "existing_owner"}
      assert {:ok, store} = Store.commit(store, {engine, touched}, audit)
      assert :ok = Store.close(store)

      relay = start_relay(certs, dir, shared_messages: true)
      assert :sys.get_state(relay).store.engine.local_organizations.default == MapSet.new([person])
      assert :ok = Relay.operator_organization_member(relay, person, false)
      assert :ok = GenServer.stop(relay)

      relay = start_relay(certs, dir, shared_messages: true)
      assert :sys.get_state(relay).store.engine.local_organizations.default == MapSet.new()
      assert :ok = GenServer.stop(relay)
    end

    test "a newly created hosted owner has an empty inbox", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert {:ok, person} = Relay.hosted_account_create(relay, "acct-empty-inbox")

      # Check the real hosted-account path before the local device fixture seam.
      assert Map.has_key?(:sys.get_state(relay).priority_views, person)
      assert :ok = Relay.setup_device(relay, person, "first-device")
      before = :sys.get_state(relay)

      assert {:ok, %{"items" => [], "counts" => %{"unresolved" => 0}} = inbox} =
               ClientAPI.Reads.inbox(relay, "first-device")

      refute Map.has_key?(inbox, "next_page")
      assert :sys.get_state(relay).store.engine == before.store.engine
      GenServer.stop(relay)
    end

    test "local operator manages only local organization affiliations", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, [])
      assert {:ok, person} = Relay.operator_bootstrap(relay, TLSFixtures.certificate_der!(certs, "a1"))
      assert {:ok, hosted} = Relay.hosted_account_create(relay, "acct-external")

      assert :sys.get_state(relay).store.engine.local_organizations.default == MapSet.new([person])
      assert {:error, :unknown_local_person} = Relay.operator_organization_member(relay, hosted, true)
      assert :ok = Relay.operator_organization_member(relay, person, false)
      assert :ok = GenServer.stop(relay)

      relay = start_relay(certs, dir, [])
      assert :sys.get_state(relay).store.engine.local_organizations.default == MapSet.new()
      assert :ok = Relay.operator_organization_member(relay, person, true)
      assert :sys.get_state(relay).store.engine.local_organizations.default == MapSet.new([person])
      assert :ok = GenServer.stop(relay)
    end

    test "an operator-created owner has an empty inbox", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, [])
      owner_certificate = TLSFixtures.certificate_der!(certs, "a1")
      assert {:ok, person} = Relay.operator_bootstrap(relay, owner_certificate)

      # Check the real person-creation path before the local device fixture seam.
      assert Map.has_key?(:sys.get_state(relay).priority_views, person)
      assert :ok = Relay.setup_device(relay, person, "first-device")
      before = :sys.get_state(relay)

      assert {:ok, %{"items" => [], "counts" => %{"unresolved" => 0}} = inbox} =
               ClientAPI.Reads.inbox(relay, "first-device")

      refute Map.has_key?(inbox, "next_page")
      assert :sys.get_state(relay).store.engine == before.store.engine
      GenServer.stop(relay)
    end

    test "an account maps to one person whose server-held owner key reaches only that person",
         %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, dashboard_origin: @origin)

      {:ok, self_hosted} =
        Relay.operator_bootstrap(relay, TLSFixtures.certificate_der!(certs, "a1"))

      {:ok, self_hosted_key} =
        DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, "a1"))

      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, ^alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, bob} = Relay.hosted_account_create(relay, "acct-bob")
      assert bob != alice
      assert AttentionServer.Message.uuid_v4?(alice)
      assert alice != bob
      assert {:error, :invalid_account_ref} = Relay.hosted_account_create(relay, "")
      assert {:error, :invalid_account_ref} = Relay.hosted_account_create(relay, "has space")

      # A hosted sign-in names a hosted person only; a self-hosted person is out of reach.
      assert {:error, :not_hosted} = Relay.hosted_sign_in_create(relay, self_hosted, "Mallory")
      assert {:error, :invalid_label} = Relay.hosted_sign_in_create(relay, alice, "")
      assert {:error, :invalid_label} = Relay.hosted_sign_in_create(relay, alice, nil)

      assert {:ok, url} = Relay.hosted_sign_in_create(relay, alice, "Alice")
      assert String.starts_with?(url, @origin <> "/sign-in#hbs1_")
      token = url |> String.split("#", parts: 2) |> List.last()

      assert {:ok, principal} = Relay.consume_browser_sign_in(relay, token)
      assert principal.person_id == alice
      assert principal.display_name == "Alice"
      assert principal.scope == :person_owner
      assert {:error, _} = Relay.consume_browser_sign_in(relay, token)

      owner_key = principal.owner_key
      assert owner_key != self_hosted_key

      # The key reaches Alice's own view and nobody else's.
      assert {:ok, %{person_name: ^alice, devices: [], waiting: []}} =
               Relay.dashboard_inventory(relay, alice, owner_key, nil)

      assert {:error, :forbidden} = Relay.dashboard_inventory(relay, self_hosted, owner_key, nil)
      assert {:error, :forbidden} = Relay.dashboard_inventory(relay, bob, owner_key, nil)
      assert {:error, _} = Relay.owner_invite_create(relay, self_hosted, owner_key)

      # The self-hosted owner's own view and links are unchanged.
      assert {:ok, credential} =
               Relay.owner_browser_sign_in_create(relay, self_hosted, self_hosted_key)

      assert {:ok, own} = Relay.consume_browser_sign_in(relay, credential["sign_in_token"])
      refute Map.has_key?(own, :display_name)

      # A later label replaces the earlier one.
      assert {:ok, url} = Relay.hosted_sign_in_create(relay, alice, "Alice B.")
      token = url |> String.split("#", parts: 2) |> List.last()
      assert {:ok, %{display_name: "Alice B."}} = Relay.consume_browser_sign_in(relay, token)

      # A hosted invitation carries the label for the join page; a self-hosted one does not.
      assert {:ok, invitation} = Relay.owner_invite_create(relay, alice, owner_key)
      assert {:ok, resolved} = Relay.invitation_resolve(relay, invitation["invite_token"])
      assert resolved["account_label"] == "Alice B."
      assert resolved["person_id"] == alice

      assert {:ok, invitation} = Relay.owner_invite_create(relay, self_hosted, self_hosted_key)
      assert {:ok, resolved} = Relay.invitation_resolve(relay, invitation["invite_token"])
      refute Map.has_key?(resolved, "account_label")
    end

    test "the sign-in link needs a public origin", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, [])
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:error, :no_public_origin} = Relay.hosted_sign_in_create(relay, alice, "Alice")
    end

    test "tracks typed enrollment on the approved account through restart and revocation", %{
      certs: certs, dir: dir
    } do
      relay = start_relay(certs, dir, [])
      assert {:ok, person} = Relay.hosted_account_create(relay, "acct-history")
      assert {:ok, other} = Relay.hosted_account_create(relay, "acct-other")
      owner = relay_engine(relay).owners[person].key
      assert Relay.hosted_agent_connected(relay, person) == {:ok, false}
      path = "/persons/#{person}/agent-connected"
      assert hosted_group_request(relay, :get, path, %{}) ==
               {200, %{"agent_connected" => false}}

      assert hosted_group_request(relay, :get, "/persons/missing/agent-connected", %{}) ==
               {404, %{"error" => "unknown_person"}}

      for {cert, kind, expected} <- [{"a1", "device", false}, {"a2", nil, nil}, {"b1", "agent", true}] do
        assert {:ok, %{"invite_token" => invite}} = Relay.owner_invite_create(relay, person, owner)
        identity = TLSFixtures.certificate_der!(certs, cert)
        secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

        assert {:ok, %{"approval_code" => code, "device_id" => device, "expires_at" => deadline}} =
                 Relay.invited_enroll(relay, invite, identity, "Synthetic", secret, kind)

        assert Relay.hosted_agent_connected(relay, other) == {:ok, false}

        assert {:ok, ^device} =
                 Relay.owner_pending_approve(relay, person, owner, code, device, deadline, ["app:agent/"])

        assert Relay.hosted_agent_connected(relay, person) == {:ok, expected}
        assert hosted_group_request(relay, :get, path, %{}) ==
                 {200, %{"agent_connected" => expected}}

        assert :ok = Relay.owner_revoke_device(relay, person, owner, device)
      end

      assert :ok = GenServer.stop(relay)
      relay = start_relay(certs, dir, [])
      assert Relay.hosted_agent_connected(relay, person) == {:ok, true}
      assert Relay.hosted_agent_connected(relay, other) == {:ok, false}
    end

    test "an old account remains unknown until a registered Agent is recorded", %{certs: certs, dir: dir} do
      path = Path.join(dir, "relay.sqlite3")
      person = "10000000-0000-4000-8000-000000000001"
      owner = String.duplicate("a", 64)
      assert {:ok, store} = Store.open_relay(path)

      {engine, :ok, touched} =
        Engine.with_touches(store.engine, fn engine ->
          {:ok, engine} = Engine.operator_bootstrap(engine, person, owner)
          legacy = %{person: person, label: nil, test: false}
          {Engine.put_row(engine, :hosted_accounts, "acct-legacy", legacy), :ok}
        end)

      assert {:ok, store} =
               Store.commit(store, {engine, touched}, %{
                 person: person,
                 actor: "fixture",
                 action: "legacy_account"
               })

      assert :ok = Store.close(store)
      relay = start_relay(certs, dir, [])
      assert {:ok, ^person} = Relay.hosted_account_create(relay, "acct-legacy")
      assert Relay.hosted_agent_connected(relay, person) == {:ok, nil}

      agent_id = "10000000-0000-4000-8000-000000000002"
      agent_key = String.duplicate("b", 64)
      assert :ok = Relay.owner_register_agent(relay, person, owner, agent_id, agent_key)
      assert :ok = Relay.owner_revoke_agent(relay, person, owner, agent_key)
      assert :ok = GenServer.stop(relay)
      relay = start_relay(certs, dir, [])
      assert Relay.hosted_agent_connected(relay, person) == {:ok, true}
      assert Relay.hosted_agent_connected(:postgres, person) == {:error, :storage_unavailable}
    end

    test "hosted accounts survive a restart", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, _} = Relay.hosted_sign_in_create(relay, alice, "Alice")
      GenServer.stop(relay)

      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert {:ok, ^alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, url} = Relay.hosted_sign_in_create(relay, alice, "Alice")
      token = url |> String.split("#", parts: 2) |> List.last()

      assert {:ok, %{person_id: ^alice, display_name: "Alice"}} =
               Relay.consume_browser_sign_in(relay, token)
    end
  end

  describe "test account reset" do
    test "acts only on the designated account and reaches real product states",
         %{certs: certs, dir: dir} do
      relay =
        start_relay(certs, dir, dashboard_origin: @origin, hosted_test_account: @test_account)

      assert {:error, :unknown_state} = Relay.hosted_test_reset(relay, "everything")
      assert {:error, :not_created} = Relay.hosted_test_reset(relay, "no-devices")

      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-alice")
      assert {:ok, _} = Relay.hosted_sign_in_create(relay, alice, "Alice")
      alice_device = String.duplicate("a", 64)
      :ok = Relay.setup_device(relay, alice, alice_device)

      assert {:ok, tester} = Relay.hosted_account_create(relay, @test_account)
      assert tester != alice

      # The test account is always shown as "Test account", whatever label arrives.
      assert {:ok, url} = Relay.hosted_sign_in_create(relay, tester, "Whatever")
      token = url |> String.split("#", parts: 2) |> List.last()
      assert {:ok, principal} = Relay.consume_browser_sign_in(relay, token)
      assert principal.display_name == "Test account"
      owner_key = principal.owner_key

      assert {:ok, %{state: "device-waiting", person_id: ^tester, code: code}} =
               Relay.hosted_test_reset(relay, "device-waiting")

      assert {:ok, %{devices: [], waiting: [waiting]}} =
               Relay.dashboard_inventory(relay, tester, owner_key, nil)

      assert waiting.label == "Test device"
      assert waiting.code == code
      assert waiting.person_name == tester

      assert {:ok, %{state: "device-enrolled", person_id: ^tester}} =
               Relay.hosted_test_reset(relay, "device-enrolled")

      assert {:ok, %{devices: [device], waiting: []}} =
               Relay.dashboard_inventory(relay, tester, owner_key, nil)

      assert device.label == "Test device"
      refute device.revoked
      assert device.connection == :unknown

      assert {:ok, %{state: "no-devices", person_id: ^tester}} =
               Relay.hosted_test_reset(relay, "no-devices")

      assert {:ok, %{devices: [], waiting: []}} =
               Relay.dashboard_inventory(relay, tester, owner_key, nil)

      # The reset never touched anyone else, and the test person's sign-in still works.
      assert {:ok, %{devices: [%{device_id: ^alice_device}]}} =
               Relay.dashboard_inventory(
                 relay,
                 alice,
                 Engine.hosted_owner_key(relay_engine(relay), alice),
                 nil
               )

      assert {:ok, url} = Relay.hosted_sign_in_create(relay, tester, "Test account")
      token = url |> String.split("#", parts: 2) |> List.last()
      assert {:ok, %{person_id: ^tester}} = Relay.consume_browser_sign_in(relay, token)
    end

    test "refuses when no test account is designated", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert {:ok, _} = Relay.hosted_account_create(relay, @test_account)
      assert {:error, :not_designated} = Relay.hosted_test_reset(relay, "no-devices")
    end

    test "the designation is durable on the account record", %{certs: certs, dir: dir} do
      relay =
        start_relay(certs, dir, dashboard_origin: @origin, hosted_test_account: @test_account)

      assert {:ok, tester} = Relay.hosted_account_create(relay, @test_account)
      assert {:ok, _} = Relay.hosted_test_reset(relay, "device-waiting")
      GenServer.stop(relay)

      {:ok, store} = Store.open(Path.join(dir, "relay.sqlite3"))

      assert %{person: ^tester, test: true, label: "Test account"} =
               store.engine.hosted_accounts[@test_account]

      assert :ok = Store.close(store)
    end
  end

  defp relay_engine(relay), do: :sys.get_state(relay).store.engine

  defp relay_op(n),
    do:
      "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp relay_request(relay, key, frame) do
    request_line = JSON.encode!(Map.put(frame, "v", 1)) <> "\n"
    assert {:ok, response_line} = Relay.request_line(relay, key, request_line)
    assert {:ok, reply} = JSON.decode_line(response_line)
    reply
  end

  describe "store format" do
  end

  describe "hosted delivery state" do
    test "validates hosted scope, is idempotent, preserves sign-in, and survives restart", %{
      certs: certs,
      dir: dir
    } do
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert :ok = Relay.setup_person(relay, "self-hosted")
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-delivery-alice")
      assert {:ok, bob} = Relay.hosted_account_create(relay, "acct-delivery-bob")

      assert {400, %{"error" => "invalid_state"}} =
               hosted_post(relay, "/delivery-state", %{"person_id" => alice})

      assert {400, %{"error" => "invalid_state"}} =
               hosted_post(relay, "/delivery-state", %{"person_id" => alice, "state" => "paused"})

      assert {404, %{"error" => "unknown_person"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => "self-hosted",
                 "state" => "STOPPED"
               })

      assert {404, %{"error" => "unknown_person"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => "not-hosted",
                 "state" => "STOPPED"
               })

      assert {200, %{"person_id" => ^alice, "state" => "STOPPED"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => alice,
                 "state" => "STOPPED"
               })

      assert {200, %{"person_id" => ^bob, "state" => "RESTORED"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => bob,
                 "state" => "RESTORED"
               })

      version = :sys.get_state(relay).store.version

      assert {200, %{"person_id" => ^alice, "state" => "STOPPED"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => alice,
                 "state" => "STOPPED"
               })

      assert :sys.get_state(relay).store.version == version
      assert relay_engine(relay).delivery_states == %{alice => "STOPPED", bob => "RESTORED"}

      assert {200, %{"sign_in_url" => sign_in_url}} =
               hosted_post(relay, "/sign-in-links", %{"person_id" => alice, "label" => "Alice"})

      token = sign_in_url |> String.split("#", parts: 2) |> List.last()
      assert {:ok, %{person_id: ^alice}} = Relay.consume_browser_sign_in(relay, token)

      GenServer.stop(relay)
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert relay_engine(relay).delivery_states == %{alice => "STOPPED", bob => "RESTORED"}

      assert {200, %{"person_id" => ^alice, "state" => "RESTORED"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => alice,
                 "state" => "RESTORED"
               })

      GenServer.stop(relay)
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert relay_engine(relay).delivery_states == %{alice => "RESTORED", bob => "RESTORED"}
      GenServer.stop(relay)
    end

    test "reports storage failure without applying the stop", %{certs: certs, dir: dir} do
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert {:ok, person} = Relay.hosted_account_create(relay, "acct-delivery-storage")

      :sys.replace_state(relay, fn state ->
        assert :ok =
                 Sqlite3.execute(
                   state.store.db,
                   "CREATE TRIGGER reject_delivery_state BEFORE UPDATE ON relay_record_generation " <>
                     "BEGIN SELECT RAISE(ABORT, 'forced storage failure'); END;"
                 )

        state
      end)

      assert {503, %{"error" => "storage_unavailable"}} =
               hosted_post(relay, "/delivery-state", %{
                 "person_id" => person,
                 "state" => "STOPPED"
               })

      assert relay_engine(relay).delivery_states == %{}
      GenServer.stop(relay)
    end

    test "refuses new content without mutation, suppresses push, and preserves person answers", %{
      certs: certs,
      dir: dir
    } do
      relay = start_relay(certs, dir, dashboard_origin: @origin, push_enabled: true)
      assert {:ok, alice} = Relay.hosted_account_create(relay, "acct-delivery-gate")
      assert {:ok, bob} = Relay.hosted_account_create(relay, "acct-delivery-other")

      for {person, origin, reader} <- [
            {alice, "alice-origin", "alice-reader"},
            {bob, "bob-origin", "bob-reader"}
          ] do
        assert :ok = Relay.setup_device(relay, person, origin)
        assert :ok = Relay.setup_device(relay, person, reader)
        assert :ok = Relay.setup_sender(relay, origin, "app:test")
      end

      assert %{"type" => "ok"} =
               relay_request(relay, "alice-reader", %{
                 "type" => "push_register",
                 "op_id" => relay_op(201),
                 "revision" => 1,
                 "profile_id" => "harklight-sandbox",
                 "address_kind" => "apns_token",
                 "address" => String.duplicate("ab", 32)
               })

      original = %{
        "type" => "forward",
        "op_id" => relay_op(202),
        "session_handle" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "message" => %{
          "sender_id" => "app:test",
          "message_id" => "accepted-before-stop",
          "created_at" => 1,
          "title" => "Accepted before stop"
        }
      }

      assert %{"type" => "ok", "seq" => 1} = relay_request(relay, "alice-origin", original)

      assert %{"type" => "ok", "event_id" => discussion_event_id} =
               relay_request(relay, "alice-reader", %{
                 "type" => "discussion",
                 "op_id" => relay_op(203),
                 "sender_id" => "app:test",
                 "message_id" => "accepted-before-stop",
                 "request_revision" => 1,
                 "text" => "Please explain"
               })

      assert {:ok, %{person_id: ^alice, state: "STOPPED"}} =
               Relay.hosted_delivery_state(relay, alice, "STOPPED")

      stopped_engine = relay_engine(relay)

      assert %{"type" => "ok", "duplicate" => true} =
               relay_request(relay, "alice-origin", original)

      # The origin's send, revise and reply as the request line's forward,
      # conversation_revise and conversation_reply frames.
      assert %{"type" => "error", "reason" => "inactive_account"} =
               relay_request(relay, "alice-origin", %{
                 "type" => "forward",
                 "op_id" => relay_op(204),
                 "session_handle" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                 "message" => %{
                   "sender_id" => "app:test",
                   "message_id" => "refused-while-stopped",
                   "created_at" => 2,
                   "title" => "Refused while stopped"
                 }
               })

      assert %{"type" => "error", "reason" => "inactive_account"} =
               relay_request(relay, "alice-origin", %{
                 "type" => "conversation_revise",
                 "op_id" => relay_op(205),
                 "sender_id" => "app:test",
                 "message_id" => "accepted-before-stop",
                 "base_revision" => 1,
                 "in_reply_to" => String.to_integer(discussion_event_id),
                 "message" => %{
                   "sender_id" => "app:test",
                   "message_id" => "accepted-before-stop",
                   "created_at" => 2,
                   "title" => "Refused revision"
                 }
               })

      assert %{"type" => "error", "reason" => "inactive_account"} =
               relay_request(relay, "alice-origin", %{
                 "type" => "conversation_reply",
                 "op_id" => relay_op(206),
                 "sender_id" => "app:test",
                 "message_id" => "accepted-before-stop",
                 "request_revision" => 1,
                 "in_reply_to" => String.to_integer(discussion_event_id),
                 "text" => "Refused reply"
               })

      assert relay_engine(relay) == stopped_engine
      assert {:ok, nil} = Relay.claim_push(relay, System.system_time(:millisecond) + 300_001)
      assert {:ok, [delivery], 1} = RelayReaders.events(relay, "alice-reader", 0)
      assert delivery["message"]["message_id"] == "accepted-before-stop"
      assert {:ok, conversation_events, _high} =
               RelayReaders.conversation_events(relay, "alice-reader", 0)
      assert Enum.any?(conversation_events, &(&1["kind"] == "discussion"))
      refute Enum.any?(conversation_events, &(&1["kind"] in ["reply", "acted"]))

      assert %{"type" => "ok", "seq" => 2} =
               relay_request(relay, "alice-reader", %{
                 "type" => "answer",
                 "op_id" => relay_op(207),
                 "sender_id" => "app:test",
                 "message_id" => "accepted-before-stop",
                 "answer" => "Answered while stopped"
               })

      assert %{"type" => "ok", "seq" => 1} =
               relay_request(relay, "bob-origin", %{
                 "type" => "forward",
                 "op_id" => relay_op(208),
                 "message" => %{
                   "sender_id" => "app:test",
                   "message_id" => "other-person-still-active",
                   "created_at" => 1,
                   "title" => "Other hosted person"
                 }
               })

      GenServer.stop(relay)
      relay = start_relay(certs, dir, dashboard_origin: @origin)
      assert relay_engine(relay).delivery_states[alice] == "STOPPED"

      assert %{"type" => "error", "reason" => "inactive_account"} =
               relay_request(relay, "alice-origin", %{
                 "type" => "forward",
                 "op_id" => relay_op(209),
                 "message" => %{
                   "sender_id" => "app:test",
                   "message_id" => "still-refused-after-restart",
                   "created_at" => 3,
                   "title" => "Still stopped"
                 }
               })

      assert {:ok, %{state: "RESTORED"}} =
               Relay.hosted_delivery_state(relay, alice, "RESTORED")

      assert %{"type" => "ok", "seq" => 3} =
               relay_request(relay, "alice-origin", %{
                 "type" => "forward",
                 "op_id" => relay_op(210),
                 "message" => %{
                   "sender_id" => "app:test",
                   "message_id" => "fresh-after-restore",
                   "created_at" => 4,
                   "title" => "Fresh after restore"
                 }
               })

      messages = relay_engine(relay).messages
      assert Map.has_key?(messages, {alice, "app:test", "accepted-before-stop"})
      assert Map.has_key?(messages, {alice, "app:test", "fresh-after-restore"})
      refute Map.has_key?(messages, {alice, "app:test", "refused-while-stopped"})
      refute Map.has_key?(messages, {alice, "app:test", "still-refused-after-restart"})
      assert Map.has_key?(messages, {bob, "app:test", "other-person-still-active"})
      GenServer.stop(relay)
    end
  end

  describe "hosted listener" do
    setup ctx do
      server = start_hosted_listener(ctx)
      %{server: server, port: Server.hosted_port(server)}
    end

    test "creates accounts, issues sign-in links and resets the test account", %{
      port: port,
      server: server
    } do
      assert {200, %{"person_id" => alice}} =
               post(port, "/accounts", %{"account_ref" => "acct-alice"})

      assert {200, %{"person_id" => ^alice}} =
               post(port, "/accounts", %{"account_ref" => "acct-alice"})

      assert {400, %{"error" => "invalid_account_ref"}} = post(port, "/accounts", %{})
      assert {400, %{"error" => "invalid_json"}} = raw_post(port, "/accounts", "not json")

      assert {200, %{"person_id" => ^alice, "state" => "STOPPED"}} =
               post(port, "/delivery-state", %{"person_id" => alice, "state" => "STOPPED"})

      assert {200, %{"sign_in_url" => url}} =
               post(port, "/sign-in-links", %{"person_id" => alice, "label" => "Alice"})

      assert String.starts_with?(url, @origin <> "/sign-in#hbs1_")
      token = url |> String.split("#", parts: 2) |> List.last()
      relay = Server.relay(server)

      assert {:ok, %{person_id: ^alice, display_name: "Alice"}} =
               Relay.consume_browser_sign_in(relay, token)

      assert {404, %{"error" => "unknown_person"}} =
               post(port, "/sign-in-links", %{"person_id" => "nobody", "label" => "X"})

      assert {400, %{"error" => "invalid_label"}} =
               post(port, "/sign-in-links", %{"person_id" => alice, "label" => ""})

      assert {400, %{"error" => "unknown_state"}} = post(port, "/test-reset", %{"state" => "all"})

      assert {404, %{"error" => "not_created"}} =
               post(port, "/test-reset", %{"state" => "no-devices"})

      assert {200, %{"person_id" => tester}} =
               post(port, "/accounts", %{"account_ref" => @test_account})

      assert {200, %{"state" => "no-devices", "person_id" => ^tester}} =
               post(port, "/test-reset", %{"state" => "no-devices"})

      assert {405, _} =
               request(
                 port,
                 "GET /accounts HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
               )

      assert {404, _} = post(port, "/other", %{})
    end

    test "connector Request refreshes the jev-set priority view and cache epoch", %{
      port: port,
      server: server
    } do
      relay = Server.relay(server)
      # Exercise Hosted's jev-set fallback without making a provider request.
      :sys.replace_state(relay, &%{&1 | hosted_jev_connection: {"https://example.test", nil}})

      assert {200, %{"person_id" => person}} =
               post(port, "/accounts", %{"account_ref" => "priority-account"})

      grant = connector_id(1)

      assert {200, _} =
               post(port, "/connector-grants", %{
                 "account_ref" => "priority-account",
                 "grant_id" => grant
               })

      before = :sys.get_state(relay)
      assert before.priority_views[person].algorithm == "jev-set"
      epoch = Map.get(before.priority_cache_epochs, person, 0)

      send_body = %{
        "op_id" => connector_id(10),
        "message" => %{
          "title" => "Question",
          "created_at" => 1
        }
      }

      assert {200, sent} = post(port, "/connector-grants/#{grant}/send", send_body)
      after_send = :sys.get_state(relay)
      assert after_send.priority_cache_epochs[person] > epoch
      assert after_send.priority_views[person].entries != []
      assert after_send.priority_views[person].algorithm == "jev-set"
      # Idempotent replay does not invalidate a second time.
      assert {200, ^sent} = post(port, "/connector-grants/#{grant}/send", send_body)
      assert :sys.get_state(relay).priority_cache_epochs == after_send.priority_cache_epochs
    end

    test "connector send accepts native and legacy Progress through ordinary validation", %{
      port: port
    } do
      assert {200, _} = post(port, "/accounts", %{"account_ref" => "progress-account"})
      grant = connector_id(1)

      assert {200, _} =
               post(port, "/connector-grants", %{
                 "account_ref" => "progress-account",
                 "grant_id" => grant
               })

      for {type, op} <- [{"progress", 10}, {"fyi", 11}] do
        message = %{
          "title" => "Working",
          "created_at" => 1,
          "message_type" => type,
          "progress" => %{"percent" => 10},
          "answer_ui" => AttentionServer.Message.seen_descriptor()
        }

        assert {200, _} =
                 post(port, "/connector-grants/#{grant}/send", %{
                   "op_id" => connector_id(op),
                   "message" => message
                 })

        assert {400, %{"error" => "invalid_message"}} =
                 post(port, "/connector-grants/#{grant}/send", %{
                   "op_id" => connector_id(op + 10),
                   "message" => Map.delete(message, "answer_ui")
                 })
      end
    end

    test "connector grants bind to one Hosted account and scope send replay", %{port: port} do
      assert {200, %{"person_id" => _}} = post(port, "/accounts", %{"account_ref" => "first"})
      assert {200, %{"person_id" => _}} = post(port, "/accounts", %{"account_ref" => "second"})

      grant = "00000000-0000-4000-8000-000000000001"
      peer = "00000000-0000-4000-8000-000000000002"
      other = "00000000-0000-4000-8000-000000000003"
      first = %{"account_ref" => "first", "grant_id" => grant}
      assert {200, provisioned} = post(port, "/connector-grants", first)
      assert {200, ^provisioned} = post(port, "/connector-grants", first)
      assert {409, _} = post(port, "/connector-grants", %{first | "account_ref" => "second"})
      assert {200, _} = post(port, "/connector-grants", %{first | "grant_id" => peer})

      assert {200, _} =
               post(port, "/connector-grants", %{"account_ref" => "second", "grant_id" => other})

      send_body = %{
        "op_id" => "00000000-0000-4000-8000-000000000010",
        "message" => %{"title" => "Connector test", "created_at" => 1}
      }

      assert {200, %{"conversation" => conversation, "item_id" => item} = sent} =
               post(port, "/connector-grants/#{grant}/send", send_body)

      assert {200, ^sent} = post(port, "/connector-grants/#{grant}/send", send_body)

      assert {200, %{"conversation" => peer_conversation, "item_id" => peer_item}} =
               post(port, "/connector-grants/#{peer}/send", send_body)

      assert {200, %{"conversation" => other_conversation, "item_id" => other_item}} =
               post(port, "/connector-grants/#{other}/send", send_body)

      assert MapSet.size(MapSet.new([conversation, peer_conversation, other_conversation])) == 3

      for {caller, target, target_item} <- [
            {grant, peer_conversation, peer_item},
            {peer, conversation, item},
            {grant, other_conversation, other_item},
            {other, conversation, item}
          ] do
        assert {404, _} =
                 post(port, "/connector-grants/#{caller}/updates", %{"conversation" => target})

        assert {404, _} =
                 post(port, "/connector-grants/#{caller}/reply", %{
                   "conversation" => target,
                   "item_id" => target_item,
                   "in_reply_to" => target <> ".2",
                   "text" => "Outside this grant",
                   "op_id" => connector_id(11)
                 })
      end
    end

    test "connector catches up with an answer and Chat, and revoke survives a keyed reopen",
         ctx do
      %{port: port, server: server} = ctx
      relay = Server.relay(server)
      assert %{mode: :keyed} = :sys.get_state(relay).store

      assert {200, %{"person_id" => person}} =
               post(port, "/accounts", %{"account_ref" => "connector-account"})

      grant = connector_id(1)
      peer = connector_id(2)
      binding = %{"account_ref" => "connector-account", "grant_id" => grant}
      assert {200, _} = post(port, "/connector-grants", binding)
      assert {200, _} = post(port, "/connector-grants", %{binding | "grant_id" => peer})
      base = "/connector-grants/#{grant}"
      peer_base = "/connector-grants/#{peer}"
      message = %{"title" => "Question", "created_at" => 1}
      send_body = %{"op_id" => connector_id(10), "message" => message}

      assert {400, %{"error" => "invalid_request"}} =
               post(port, base <> "/send", %{
                 send_body
                 | "message" => Map.put(message, "sender_id", "app:test")
               })

      assert {200, %{"conversation" => conversation, "item_id" => item}} =
               post(port, base <> "/send", send_body)

      assert {200, %{"conversation" => peer_conversation, "item_id" => peer_item}} =
               post(port, peer_base <> "/send", send_body)

      assert {409, %{"error" => "operation_conflict"}} =
               post(port, base <> "/send", %{
                 send_body
                 | "message" => %{message | "title" => "Different"}
               })

      assert {200, %{"events" => [], "next_cursor" => nil, "has_more" => false}} =
               post(port, base <> "/updates", %{"conversation" => conversation})

      assert :ok = Relay.setup_device(relay, person, "fixture-recipient")
      assert map_size(relay_engine(relay).devices) == 1

      {sender, origin} = connector_message(relay, person, conversation)
      {peer_sender, _} = connector_message(relay, person, peer_conversation)
      assert sender != peer_sender
      assert {:error, _} = Engine.authorized_person(relay_engine(relay), origin)

      assert %{"type" => "ok"} =
               connector_person_write(relay, sender, conversation, "answer", 20, %{
                 "answer" => nil
               })

      assert %{"type" => "ok"} =
               connector_person_write(relay, sender, conversation, "discussion", 21, %{
                 "text" => "Follow-up"
               })

      assert %{"type" => "ok"} =
               connector_person_write(relay, peer_sender, peer_conversation, "discussion", 22, %{
                 "text" => "Other grant"
               })

      page = %{"conversation" => conversation, "limit" => 1}

      assert {200,
              %{
                "events" => [
                  %{
                    "kind" => "answer",
                    "item_id" => ^item,
                    "answer" => nil,
                    "event_id" => answer_id
                  }
                ],
                "next_cursor" => answer_id,
                "has_more" => true
              }} =
               post(port, base <> "/updates", page)

      next = Map.put(page, "after", answer_id)

      assert {200,
              %{
                "events" => [
                  %{
                    "kind" => "chat",
                    "item_id" => ^item,
                    "text" => "Follow-up",
                    "entry_id" => chat
                  }
                ],
                "next_cursor" => chat,
                "has_more" => false
              } = chat_page} =
               post(port, base <> "/updates", next)

      assert {200, ^chat_page} = post(port, base <> "/updates", next)

      assert {404, _} =
               post(port, peer_base <> "/updates", %{next | "conversation" => peer_conversation})

      assert {404, _} =
               post(port, base <> "/updates", Map.put(page, "after", conversation <> ".999"))

      assert {200, %{"events" => [%{"entry_id" => peer_chat}]}} =
               post(port, peer_base <> "/updates", %{"conversation" => peer_conversation})

      reply = %{
        "conversation" => conversation,
        "item_id" => item,
        "in_reply_to" => chat,
        "text" => "Connector reply",
        "op_id" => connector_id(30)
      }

      assert {404, _} = post(port, base <> "/reply", %{reply | "in_reply_to" => answer_id})
      assert {404, _} = post(port, base <> "/reply", %{reply | "in_reply_to" => peer_chat})
      assert {404, _} = post(port, base <> "/reply", %{reply | "item_id" => peer_item})
      assert {404, _} = post(port, peer_base <> "/reply", reply)
      assert {200, %{"entry_id" => _} = replied} = post(port, base <> "/reply", reply)
      assert {200, ^replied} = post(port, base <> "/reply", reply)
      assert {404, _} = post(port, base <> "/reply", %{reply | "item_id" => peer_item})

      assert {409, %{"error" => "operation_conflict"}} =
               post(port, base <> "/reply", %{reply | "text" => "Different"})

      assert {:ok, %{state: "STOPPED"}} = Relay.hosted_delivery_state(relay, person, "STOPPED")
      assert {403, %{"error" => "account_paused"}} = post(port, base <> "/updates", page)

      assert {403, %{"error" => "account_paused"}} =
               post(port, base <> "/send", %{send_body | "op_id" => connector_id(32)})

      assert {403, %{"error" => "account_paused"}} =
               post(port, base <> "/reply", %{reply | "op_id" => connector_id(33)})

      assert {:ok, %{state: "RESTORED"}} = Relay.hosted_delivery_state(relay, person, "RESTORED")
      assert {200, ^chat_page} = post(port, base <> "/updates", next)

      assert {204, ""} = delete_connector(port, base)
      assert {204, ""} = delete_connector(port, base)
      assert {404, _} = post(port, base <> "/reply", reply)
      assert {404, _} = post(port, base <> "/send", send_body)
      assert {404, _} = post(port, base <> "/updates", page)
      assert {410, %{"error" => "grant_revoked"}} = post(port, "/connector-grants", binding)
      assert {404, _} = delete_connector(port, "/connector-grants/#{connector_id(999)}")

      assert %{"type" => "ok"} =
               connector_person_write(relay, sender, conversation, "discussion", 31, %{
                 "text" => "Customer history remains usable"
               })

      assert :ok = Supervisor.stop(server)
      restarted = start_hosted_listener(ctx)
      port = Server.hosted_port(restarted)
      relay = Server.relay(restarted)

      assert {410, _} = post(port, "/connector-grants", binding)
      assert {404, _} = post(port, base <> "/reply", reply)
      assert {404, _} = post(port, base <> "/send", send_body)
      assert {404, _} = post(port, base <> "/updates", page)

      assert {200, _} =
               post(port, peer_base <> "/updates", %{"conversation" => peer_conversation})

      engine = relay_engine(relay)

      assert %{terminal: %{state: "answered", answer: nil}} =
               engine.messages[{person, sender, conversation}]

      assert [
               %{"text" => "Follow-up"},
               %{"text" => "Connector reply"},
               %{"text" => "Customer history remains usable"}
             ] =
               engine
               |> ClientAPI.Resources.entries({person, sender, conversation})
               |> Enum.filter(&(&1["kind"] == "reply"))
    end

    test "notices use normal FYI delivery and persist a receipt scoped to the person", %{
      port: port,
      server: server
    } do
      assert {200, %{"person_id" => alice}} =
               post(port, "/accounts", %{"account_ref" => "notice-alice"})

      assert {200, %{"person_id" => bob}} =
               post(port, "/accounts", %{"account_ref" => "notice-bob"})

      path = "/persons/#{alice}/notices"

      notice = %{
        "title" => "Trial ending",
        "body" => "Your trial expires soon.",
        "key" => "trial"
      }

      url = "https://app.example.test/account"
      linked_notice = Map.put(notice, "link", url)
      relay = Server.relay(server)

      assert :ok = Relay.setup_device(relay, alice, "alice-reader")
      assert :ok = Relay.setup_device(relay, bob, "bob-reader")
      assert :ok = Relay.enable_push(relay)

      assert %{"type" => "ok"} =
               relay_request(relay, "alice-reader", %{
                 "type" => "push_register",
                 "op_id" => relay_op(301),
                 "revision" => 1,
                 "profile_id" => "harklight-sandbox",
                 "address_kind" => "apns_token",
                 "address" => String.duplicate("ab", 32)
               })

      results =
        1..2
        |> Task.async_stream(fn _ -> post(port, path, linked_notice) end)
        |> Enum.map(fn {:ok, result} -> result end)

      assert [{200, %{"item_id" => id, "created" => false}}, {200, %{"created" => true}}] =
               Enum.sort_by(results, fn {_, result} -> result["created"] end)

      assert {200, %{"item_id" => id, "created" => true}} in results

      assert {:ok, %{"item" => %{"item_id" => ^id, "message" => message, "via" => notice_via}}} =
               ClientAPI.Reads.item(relay, "alice-reader", id)

      assert %{"kind" => "harklight", "label" => "Harklight"} = notice_via
      expected_body = "Your trial expires soon.\n\n" <> url

      assert %{
               "sender_id" => "app:harklight/notices",
               "display_name" => "Harklight",
               "message_type" => "fyi",
               "title" => "Trial ending",
               "body" => ^expected_body
             } = message

      assert {:error, :not_found} = ClientAPI.Reads.item(relay, "bob-reader", id)

      engine = relay_engine(relay)
      assert engine.push_bindings[{alice, "alice-reader"}].pending_high == 1
      assert engine.persons[alice] == 1

      assert {409, _} = post(port, path, notice)
      assert {409, _} = post(port, path, %{linked_notice | "body" => "Different body"})
      assert {404, _} = post(port, "/persons/unknown/notices", notice)

      for invalid <- [
            Map.delete(notice, "key"),
            %{notice | "title" => " "},
            %{notice | "body" => nil},
            Map.put(notice, "link", "http://app.example.test"),
            Map.put(notice, "link", "https:///account"),
            Map.put(notice, "person_id", bob),
            Map.put(notice, "sender_id", "app:other")
          ] do
        assert {400, _} = post(port, path, invalid)
      end

      assert :ok = Supervisor.terminate_child(server, :relay)
      assert {:ok, restarted} = Supervisor.restart_child(server, :relay)
      assert {200, %{"item_id" => ^id, "created" => false}} = post(port, path, linked_notice)
      assert relay_engine(restarted).persons[alice] == 1

      assert {:ok, 200, %{"item" => %{"seen" => true}}, false} =
               ClientAPI.Writes.seen(restarted, "alice-reader", id, relay_op(303))

      assert {200, %{"item_id" => ^id, "created" => false}} = post(port, path, linked_notice)
      assert {200, %{"created" => true}} = post(port, "/persons/#{bob}/notices", notice)

      assert {:error, :forbidden} =
               Relay.setup_sender(restarted, "alice-reader", "app:harklight/notices")

      assert :ok = Relay.setup_sender(restarted, "alice-reader", "app:harklight/")

      # The sender name is only a label, so an agent may use Harklight's.
      # Its item still shows the connection it came through, never Harklight.
      assert %{"type" => "ok"} =
               relay_request(restarted, "alice-reader", %{
                 "type" => "forward",
                 "op_id" => relay_op(302),
                 "message" => %{message | "message_id" => "forged"}
               })

      engine = relay_engine(restarted)
      assert %{origin: "alice-reader"} = engine.messages[{alice, "app:harklight/notices", "forged"}]
      assert %{"kind" => "device"} = AttentionServer.Via.origin(engine, "alice-reader")
    end

    test "agents cannot read, search for, or answer Harklight notices", %{
      port: port,
      server: server
    } do
      relay = Server.relay(server)
      sender = AttentionServer.Message.hosted_notice_sender()
      agent_key = String.duplicate("a", 64)

      assert {200, %{"person_id" => person}} =
               post(port, "/accounts", %{"account_ref" => "notice-agent"})

      assert {200, %{"item_id" => item_id}} =
               post(port, "/persons/#{person}/notices", %{
                 "title" => "Trial ending",
                 "body" => "Your trial expires soon.",
                 "key" => "trial"
               })

      owner = Engine.hosted_owner_key(relay_engine(relay), person)
      assert :ok = Relay.owner_register_agent(relay, person, owner, relay_op(311), agent_key)

      assert {:error, :stale_or_invalid_grant} =
               Relay.owner_replace_agent_grants(relay, person, owner, agent_key, 1, [sender], [])

      assert {:error, :stale_or_invalid_grant} =
               Relay.owner_replace_agent_grants(relay, person, owner, agent_key, 1, [], [sender])

      assert :ok =
               Relay.owner_replace_agent_grants(
                 relay,
                 person,
                 owner,
                 agent_key,
                 1,
                 ["app:harklight/"],
                 ["app:harklight/"]
               )

      # The label is granted, but the item came from Harklight itself.
      engine = relay_engine(relay)
      assert {:ok, _} = Engine.client_agent_answer_scope(engine, agent_key, sender)

      {{^person, ^sender, message_id}, _} =
        Enum.find(engine.messages, fn {{p, _, _}, record} ->
          p == person and AttentionServer.AgentAccess.notice?(record)
        end)

      assert {:error, "forbidden", nil, nil} =
               Engine.client_agent_answer(
                 engine,
                 agent_key,
                 %{"type" => "answer", "sender_id" => sender, "message_id" => message_id},
                 0
               )

      agent = %{kind: :agent, person: person, key: agent_key}
      assert {:ok, %{"items" => []}} = ClientAPI.Reads.inbox(relay, agent)
      assert {:error, :not_found} = ClientAPI.Reads.item(relay, agent, item_id)
      assert {:error, :not_found} = ClientAPI.Reads.entries(relay, agent, item_id)
      assert {:error, :not_found} = ClientAPI.Reads.revision(relay, agent, item_id, "1")

      ctx = %ClientAPI.Context{principal: agent, relay: relay, request_id: "notice-search"}
      search = ClientAPI.Reads.get_search(Plug.Test.conn(:get, "/v2/search"), ctx)
      assert search.status == 200
      assert {:ok, %{"items" => []}} = JSON.decode_line(search.resp_body <> "\n")

      # The sender filter is a plain label; the notice still stays hidden.
      conn = Plug.Test.conn(:get, "/v2/search?" <> URI.encode_query(%{"sender" => sender}))
      search = ClientAPI.Reads.get_search(conn, ctx)
      assert search.status == 200
      assert {:ok, %{"items" => []}} = JSON.decode_line(search.resp_body <> "\n")

      assert {:ok, changes, false, _} = ClientAPI.FeedStep.read(relay, agent, 0, 100)
      refute inspect(changes) =~ sender
      refute inspect(changes) =~ "Trial ending"
    end

    test "Hosted algorithm requests cannot override Server settings", %{server: server} do
      relay = Server.relay(server)
      assert {:ok, person} = Relay.hosted_account_create(relay, "acct-priority")
      version = :sys.get_state(relay).store.version

      assert {200, %{"person_id" => ^person, "algorithm_id" => "baseline"}} =
               hosted_post(relay, "/algorithm", %{
                 "person_id" => person,
                 "algorithm_id" => "baseline"
               })

      assert {409, %{"error" => "algorithm_managed_by_server"}} =
               hosted_post(relay, "/algorithm", %{
                 "person_id" => person,
                 "algorithm_id" => "jev-set"
               })

      assert {400, %{"error" => "unknown_algorithm"}} =
               hosted_post(relay, "/algorithm", %{
                 "person_id" => person,
                 "algorithm_id" => "future"
               })

      assert {404, %{"error" => "unknown_person"}} =
               hosted_post(relay, "/algorithm", %{
                 "person_id" => "missing",
                 "algorithm_id" => "baseline"
               })

      assert :sys.get_state(relay).store.version == version
    end

    test "the public base address, not the listener's own, is the dashboard origin", %{
      server: server
    } do
      assert Relay.dashboard_origin(Server.relay(server)) == @origin
    end
  end

  describe "server configuration" do
    test "disables hosted routes for invalid hosted settings without refusing server startup", %{
      certs: certs,
      dir: dir
    } do
      base = [
        store_path: Path.join(dir, "state.sqlite3"),
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")
      ]

      assert_optional_child_disabled(
        base ++ [hosted_port: 0, deployment_mode: :self_hosted],
        :hosted_http
      )

      for public_base_url <- [
            "http://app.example.test",
            "https://app.example.test/account/",
            "https://user@app.example.test"
          ] do
        assert_optional_child_disabled(
          base ++
            [
              deployment_mode: :saas,
              upload_cap: 1_000,
              hosted_port: 0,
              public_base_url: public_base_url
            ],
          :hosted_http
        )
      end
    end

    test "hosted addresses are configuration for saas mode only", %{certs: certs, dir: dir} do
      base = [
        store_path: Path.join(dir, "state.sqlite3"),
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")
      ]

      assert_optional_child_disabled(base ++ [hosted_sign_in_url: "/sign-in"], :hosted_http)

      saas = base ++ [deployment_mode: :saas, upload_cap: 1_000, public_base_url: @origin]

      assert_optional_child_disabled(
        saas ++ [hosted_port: 0, hosted_sign_out_url: "http://app.example.test/sign-out"],
        :hosted_http
      )

      assert_optional_child_disabled(
        saas ++ [hosted_port: 0, hosted_account_url: "account"],
        :hosted_http
      )

      assert_optional_child_disabled(
        base ++
          [
            deployment_mode: :saas,
            upload_cap: 1_000,
            hosted_port: 0,
            hosted_account_url: "/account"
          ],
        :hosted_http
      )
    end
  end

  defp assert_optional_child_disabled(opts, id) do
    assert {:ok, {_flags, children}} = Server.init(opts)
    refute Enum.any?(children, fn child_spec -> child_spec.id == id end)
  end

  defmodule Backend do
    @alice "00000000-0000-4000-8000-00000000a11c"

    def resolve_session("hosted-session"), do: {:ok, %{person_id: @alice, display_name: "Alice"}}
    def resolve_session("plain-session"), do: {:ok, %{person_id: @alice}}
    def resolve_session(_), do: {:error, :invalid_session}

    def end_session(cookie) do
      send(self(), {:session_ended, cookie})
      :ok
    end

    def list_devices(%{person_id: @alice} = principal) do
      name = Map.get(principal, :display_name, @alice)

      {:ok,
       %{
         person_name: name,
         devices: [%{label: "Phone", person_name: name, revoked: false}],
         waiting: []
       }}
    end

    def create_invitation({%{person_id: @alice}, _request_id}), do: {:error, :forbidden}

    def resolve_invitation("f" <> _) do
      {:ok,
       %{
         "person_id" => @alice,
         "account_label" => "Alice",
         "server_name" => "relay.test",
         "expires_at" => 1,
         "join_url" => "harklight://join#" <> String.duplicate("f", 64)
       }}
    end

    def resolve_invitation(_token), do: {:error, :unavailable}
  end

  describe "hosted dashboard wording and origin" do
    setup %{dir: dir} do
      skill = Path.join(dir, "SKILL.md")
      File.write!(skill, "# Operate Harklight\n")

      %{
        hosted:
          DashboardReadHTTP.init(
            backend: Backend,
            skill_path: skill,
            skill_path_saas: skill,
            hosted: true,
            expected_origin: @origin
          ),
        addressed:
          DashboardReadHTTP.init(
            backend: Backend,
            skill_path: skill,
            skill_path_saas: skill,
            hosted: true,
            expected_origin: @origin,
            hosted_addresses: %{
              sign_in: @origin <> "/sign-in",
              sign_out: @origin <> "/signed-out",
              account: @origin <> "/account"
            }
          ),
        plain:
          DashboardReadHTTP.init(
            backend: Backend,
            skill_path: skill,
            skill_path_saas: skill
          )
      }
    end

    test "a hosted browser without a session is sent to the hosted sign-in address", %{
      addressed: addressed,
      hosted: hosted
    } do
      for session <- [nil, "stale-session"] do
        conn = "/devices" |> secure_get(session) |> DashboardReadHTTP.call(addressed)
        assert conn.status == 303
        assert Plug.Conn.get_resp_header(conn, "location") == [@origin <> "/sign-in"]
        assert %{"__Host-harklight" => %{max_age: 0}} = conn.resp_cookies
      end

      # Without configured addresses the hosted dashboard answers as before.
      conn = "/devices" |> secure_get() |> DashboardReadHTTP.call(hosted)
      assert conn.status == 401
    end

    test "signing out ends the session and sends the browser to the sign-out address", %{
      addressed: addressed,
      hosted: hosted
    } do
      conn = sign_out_post(addressed, @origin, "hosted-session")
      assert conn.status == 303
      assert Plug.Conn.get_resp_header(conn, "location") == [@origin <> "/signed-out"]
      assert %{"__Host-harklight" => %{max_age: 0}} = conn.resp_cookies
      assert_received {:session_ended, "hosted-session"}

      refused = sign_out_post(addressed, "https://www.example.com", "hosted-session")
      assert refused.status == 403
      refute_received {:session_ended, _}

      # Only the sign-in address configured: sign-out lands there too.
      sign_in_only =
        DashboardReadHTTP.init(
          backend: Backend,
          skill_path: addressed.skill_path,
          skill_path_saas: addressed.skill_path_saas,
          hosted: true,
          expected_origin: @origin,
          hosted_addresses: %{sign_in: @origin <> "/sign-in"}
        )

      conn = sign_out_post(sign_in_only, @origin, "hosted-session")
      assert Plug.Conn.get_resp_header(conn, "location") == [@origin <> "/sign-in"]

      # Hosted without addresses still signs out, back to its own devices page.
      conn = sign_out_post(hosted, @origin, "hosted-session")
      assert conn.status == 303
      assert Plug.Conn.get_resp_header(conn, "location") == ["/devices"]
    end

    test "hosted pages carry the Account link and Sign out; self-hosted output does not", %{
      addressed: addressed,
      hosted: hosted,
      plain: plain
    } do
      page = "/devices" |> secure_get("hosted-session") |> DashboardReadHTTP.call(addressed)
      assert page.status == 200
      assert page.resp_body =~ ~s(<a href="#{@origin}/account">Account</a>)
      assert page.resp_body =~ ~s(<form action="/sign-out" method="post">)
      assert page.resp_body =~ "Sign out"

      # The account link is the hosted side's; without an address none is rendered.
      page = "/devices" |> secure_get("hosted-session") |> DashboardReadHTTP.call(hosted)
      refute page.resp_body =~ "Account</a>"
      assert page.resp_body =~ "Sign out"

      # Self-hosted: no hosted redirect or chrome, and sign-out returns to local help.
      assert ("/devices" |> secure_get() |> DashboardReadHTTP.call(plain)).status == 401
      own = "/devices" |> secure_get("plain-session") |> DashboardReadHTTP.call(plain)
      assert own.status == 200
      refute own.resp_body =~ "Sign out"
      refute own.resp_body =~ "Account</a>"
      refute own.resp_body =~ "/sign-out"
      sign_out = sign_out_post(plain, "https://www.example.com", "plain-session")
      assert sign_out.status == 303
      assert Plug.Conn.get_resp_header(sign_out, "location") == ["/sign-in?signed_out=1"]

      # Hosted addresses given to a self-hosted listener change nothing.
      ignored =
        DashboardReadHTTP.init(
          backend: Backend,
          skill_path: addressed.skill_path,
          skill_path_saas: addressed.skill_path_saas,
          hosted_addresses: %{sign_in: @origin <> "/sign-in", account: @origin <> "/account"}
        )

      same = "/devices" |> secure_get("plain-session") |> DashboardReadHTTP.call(ignored)
      assert without_request_id(same.resp_body) == without_request_id(own.resp_body)
      assert ("/devices" |> secure_get() |> DashboardReadHTTP.call(ignored)).status == 401
    end

    test "pages name the person by label and never send a hosted user to an owner", %{
      addressed: addressed,
      hosted: hosted,
      plain: plain
    } do
      devices = "/devices" |> secure_get("hosted-session") |> DashboardReadHTTP.call(hosted)
      assert devices.status == 200
      assert devices.resp_body =~ "Alice"
      refute devices.resp_body =~ "00000000-0000-4000-8000-00000000a11c"

      [_, request_id] = Regex.run(~r/name="request_id" value="([^"]+)"/, devices.resp_body)

      failure =
        form_post(hosted, "/devices/invitation/new", request_id, @origin, "hosted-session")

      assert failure.status == 403
      assert failure.resp_body =~ "Your access changed."
      assert failure.resp_body =~ "Alice"
      refute failure.resp_body =~ "owner"

      join = "/join" |> secure_get() |> DashboardReadHTTP.call(hosted)
      assert join.status == 200
      assert join.resp_body =~ "<title>Connect an iPhone</title>"
      assert join.resp_body =~ "<h1>Connect an iPhone</h1>"

      assert join.resp_body =~
               "This invitation is for adding an iPhone to your existing Hosted account."

      assert join.resp_body =~ "If you have the Harklight iPhone app"
      refute join.resp_body =~ "Install the Harklight iPhone app first"
      refute join.resp_body =~ "compatible"
      assert join.resp_body =~ "reopen the original invitation"
      assert join.resp_body =~ ~s(<a href="/account/setup#phone">Hosted iPhone setup steps</a>)
      assert join.resp_body =~
               "match the code shown in the app to the request in Devices. Then approve that request separately."
      assert join.resp_body =~ "<h2>Agent CLI setup</h2>"
      assert join.resp_body =~ ~s(<a id="open-harklight" hidden>Open in Harklight</a>)
      assert join.resp_body =~ ~s(<a href="/account/sign-in">sign in to your Hosted account</a>)
      assert join.resp_body =~ ~s(full Agent invitation from <a href="/devices">Devices</a>)

      assert join.resp_body =~
               ~s(<a href="/agent-skills/harklight-agent-saas/SKILL.md">Hosted Agent guide</a>)

      refute join.resp_body =~ "harklight://join#"
      refute join.resp_body =~ "owner"
      refute join.resp_body =~ "Ask the"

      self_hosted_join = "/join" |> secure_get() |> DashboardReadHTTP.call(plain)
      assert self_hosted_join.resp_body =~ "<h1>Join Harklight</h1>"

      assert self_hosted_join.resp_body =~
               "approve that request separately."

      refute self_hosted_join.resp_body =~ "/account/sign-in"
      refute self_hosted_join.resp_body =~ "/account/setup"
      refute self_hosted_join.resp_body =~ "Hosted Agent guide"

      script = "/join.js" |> secure_get() |> DashboardReadHTTP.call(hosted)
      assert script.resp_body =~ "account_label"
      assert script.resp_body =~ ~s|history.replaceState(null, "", location.pathname);|
      assert script.resp_body =~ ~s(credentials: "omit")
      refute script.resp_body =~ "owner"
      refute script.resp_body =~ "Ask the"

      sign_in = "/sign-in.js" |> secure_get() |> DashboardReadHTTP.call(hosted)
      refute sign_in.resp_body =~ "owner"
      refute sign_in.resp_body =~ "Ask the"

      # A failed one-use link shows the way back only where a sign-in address exists.
      again = ~s(<a id="sign-in-again" href="#{@origin}/sign-in" hidden>Sign in again</a>)
      assert ("/sign-in" |> secure_get() |> DashboardReadHTTP.call(addressed)).resp_body =~ again

      refute ("/sign-in" |> secure_get() |> DashboardReadHTTP.call(hosted)).resp_body =~
               "sign-in-again"

      refute ("/sign-in" |> secure_get() |> DashboardReadHTTP.call(plain)).resp_body =~
               "sign-in-again"
    end

    test "the configured public address is the origin browsers must post from", %{
      hosted: hosted,
      plain: plain
    } do
      accepted =
        form_post(hosted, "/devices/invitation/new", request_id(), @origin, "hosted-session")

      assert accepted.resp_body =~ "Your access changed."

      refused =
        form_post(
          hosted,
          "/devices/invitation/new",
          request_id(),
          "https://www.example.com",
          "hosted-session"
        )

      assert refused.status == 403
      assert refused.resp_body =~ "could not be verified"

      resolve = fn token ->
        %{
          Plug.Test.conn(:post, "/join/resolve", token)
          | scheme: :https,
            port: 443
        }
        |> Plug.Conn.put_req_header("origin", @origin)
        |> Plug.Conn.put_req_header("content-type", "text/plain")
        |> DashboardReadHTTP.call(hosted)
      end

      valid = resolve.(String.duplicate("f", 64))
      assert valid.status == 200

      assert {:ok, %{"account_label" => "Alice", "join_url" => "harklight://join#" <> _}} =
               JSON.decode_line(valid.resp_body <> "\n")

      invalid = resolve.("not-an-invitation")
      assert {invalid.status, invalid.resp_body} == {400, "Invalid invitation request"}

      unavailable = resolve.(String.duplicate("e", 64))
      assert {unavailable.status, unavailable.resp_body} == {404, "Invitation unavailable"}

      # Self-hosted keeps the listener's own host as the origin and its owner wording.
      own =
        form_post(
          plain,
          "/devices/invitation/new",
          request_id(),
          "https://www.example.com",
          "plain-session"
        )

      assert own.resp_body =~ "Your owner access changed. Sign in again with a new owner link."

      foreign =
        form_post(plain, "/devices/invitation/new", request_id(), @origin, "plain-session")

      assert foreign.resp_body =~ "could not be verified"

      join = "/join" |> secure_get() |> DashboardReadHTTP.call(plain)
      assert join.resp_body =~ "approve that request separately."
    end
  end

  defp request_id, do: "11111111-1111-4111-8111-111111111111"

  defp form_post(opts, path, request_id, origin, session) do
    body = URI.encode_query(%{"confirm" => "new_invitation", "request_id" => request_id})

    %{Plug.Test.conn(:post, path, body) | scheme: :https, port: 443}
    |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{session}")
    |> Plug.Conn.put_req_header("origin", origin)
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> DashboardReadHTTP.call(opts)
  end

  # Each render carries a fresh request identity; compare everything else.
  defp without_request_id(html),
    do: Regex.replace(~r/name="request_id" value="[^"]+"/, html, ~s(name="request_id"))

  defp sign_out_post(opts, origin, session) do
    %{Plug.Test.conn(:post, "/sign-out", "confirm=sign_out") | scheme: :https, port: 443}
    |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{session}")
    |> Plug.Conn.put_req_header("origin", origin)
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> DashboardReadHTTP.call(opts)
  end

  defp secure_get(path, session \\ nil) do
    conn = %{Plug.Test.conn(:get, path) | scheme: :https}

    if session do
      Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=#{session}")
    else
      conn
    end
  end

  defp post(port, path, body), do: raw_post(port, path, JSON.encode!(body))

  defp start_hosted_listener(%{certs: certs, dir: dir}) do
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
        hosted_test_account: @test_account,
        relay_name: :"hosted_http_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp connector_id(n) do
    "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
  end

  defp connector_message(relay, person, conversation) do
    [{{^person, sender, ^conversation}, %{origin: origin}}] =
      Enum.filter(relay_engine(relay).messages, fn {{p, _, id}, _} ->
        p == person and id == conversation
      end)

    {sender, origin}
  end

  defp connector_person_write(relay, sender, conversation, type, op, extra) do
    frame =
      Map.merge(extra, %{
        "v" => 1,
        "type" => type,
        "op_id" => connector_id(op),
        "sender_id" => sender,
        "message_id" => conversation,
        "request_revision" => 1
      })

    assert {:ok, line} =
             Relay.request_line(relay, "fixture-recipient", JSON.encode!(frame) <> "\n")

    assert {:ok, response} = JSON.decode_line(line)
    response
  end

  defp delete_connector(port, path) do
    request(port, "DELETE #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  end

  defp hosted_post(relay, path, body) do
    conn =
      Plug.Test.conn(:post, path, JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> HostedRequests.call(HostedRequests.init(relay: relay))

    {:ok, decoded} = JSON.decode_line(conn.resp_body <> "\n")
    {conn.status, decoded}
  end

  defp raw_post(port, path, body) do
    request(port, [
      "POST #{path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n",
      "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
      body
    ])
  end

  defp request(port, request) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw])
    :ok = :gen_tcp.send(socket, request)
    response = recv_all(socket, "")
    :gen_tcp.close(socket)
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    [_, status] = Regex.run(~r/\AHTTP\/1\.1 (\d{3})/, head)

    decoded =
      case JSON.decode_line(body <> "\n") do
        {:ok, map} -> map
        _ -> body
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
