defmodule AttentionServer.SenderLabelsTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{ConnectorGrants, Engine, Message, Via}

  @person "00000000-0000-4000-8000-000000000001"
  @grant "00000000-0000-4000-8000-0000000000aa"

  describe "sender name is a friendly label" do
    test "any non-blank text without control characters is accepted" do
      for label <- ["Claude Code", "Harklight exec", "app:agent/build", "app:harklight/notices", "José ✓"] do
        assert Message.sender_id?(label), label
      end

      for label <- ["", "   ", "line\nbreak", "tab\there", <<0xFF>>, nil, 7] do
        refute Message.sender_id?(label), inspect(label)
      end
    end
  end

  describe "Harklight notices for registered agents" do
    test "are recognized by origin, not by the sender label" do
      alias AttentionServer.AgentAccess
      agent = %{kind: :agent}
      notice = %{origin: Message.hosted_notice_sender()}
      labeled = %{origin: "device-key"}

      refute AgentAccess.visible_record?(agent, notice)
      assert AgentAccess.visible_record?(agent, labeled)
      assert AgentAccess.visible_record?(%{kind: :device}, notice)
      assert AgentAccess.notice?(notice)
      refute AgentAccess.notice?(labeled)
      refute AgentAccess.notice?(nil)
    end
  end

  describe "retired sender_names" do
    test "agent connections list grants or app:agent/, others list nothing" do
      assert Engine.legacy_sender_names(true, MapSet.new(["app:b", "app:a"])) == ["app:a", "app:b"]
      assert Engine.legacy_sender_names(true, MapSet.new()) == ["app:agent/"]
      assert Engine.legacy_sender_names(true, []) == ["app:agent/"]
      assert Engine.legacy_sender_names(false, MapSet.new(["app:a"])) == []
    end
  end

  describe "via" do
    setup do
      engine = Engine.new()
      {:ok, engine} = Engine.setup_person(engine, @person)
      {:ok, engine} = Engine.setup_device(engine, @person, "named")
      {:ok, engine} = Engine.setup_device(engine, @person, "unnamed")
      named = Map.put(engine.devices["named"], :label, "Build box tool")
      engine = Engine.put_row(engine, :devices, "named", named)
      %{engine: engine}
    end

    test "a device carries its current Devices label, a removed one keeps it", %{engine: engine} do
      assert %{"kind" => "device", "label" => "Build box tool", "id" => "named"} =
               Via.origin(engine, "named")

      assert %{"kind" => "device", "label" => "Unnamed device"} = Via.origin(engine, "unnamed")
      {:ok, revoked} = Engine.revoke_device(engine, "named")
      assert %{"label" => "Build box tool"} = Via.origin(revoked, "named")
    end

    test "Server notices are the only harklight via", %{engine: engine} do
      assert %{"kind" => "harklight", "label" => "Harklight"} =
               Via.origin(engine, Message.hosted_notice_sender())

      assert Via.origin(engine, "unknown") == nil
    end

    test "a connector is labeled from provision or Connector", %{engine: engine} do
      grant = %{account_ref: "acct", person: @person, revoked: false}
      engine = Engine.put_row(engine, :connector_grants, @grant, grant)

      assert %{"kind" => "connector", "label" => "Connector", "id" => @grant} =
               Via.origin(engine, "hosted-connector:" <> @grant)

      engine = Engine.put_row(engine, :connector_grants, @grant, Map.put(grant, :label, "Claude"))
      assert %{"label" => "Claude"} = Via.origin(engine, "hosted-connector:" <> @grant)
    end

    test "entries by the origin and the Server carry via; person entries do not" do
      device = Via.device("k", "Tool")
      assert %{"via" => ^device} = Via.put_entry(%{"author" => "origin"}, device)
      assert %{"via" => %{"kind" => "harklight"}} = Via.put_entry(%{"author" => "server"}, device)
      refute Map.has_key?(Via.put_entry(%{"author" => "person"}, device), "via")
      refute Map.has_key?(Via.put_entry(%{"author" => "origin"}, nil), "via")
    end
  end

  describe "connector label at provision" do
    setup do
      engine = Engine.new()
      {:ok, engine} = Engine.setup_person(engine, @person)
      engine = Engine.put_row(engine, :hosted_accounts, "acct", %{person: @person})
      %{engine: engine}
    end

    defp provision(engine, extra) do
      body = Map.merge(%{"account_ref" => "acct", "grant_id" => @grant}, extra)
      ConnectorGrants.transition(engine, :provision, nil, body, 0)
    end

    test "trims, collapses whitespace and keeps up to 200 characters", %{engine: engine} do
      {engine, {:ok, _}} = provision(engine, %{"label" => "  Claude \n  Desktop  "})
      assert engine.connector_grants[@grant].label == "Claude Desktop"

      long = String.duplicate("a", 250)
      {engine, {:ok, _}} = provision(engine, %{"label" => long})
      assert engine.connector_grants[@grant].label == String.duplicate("a", 200)
      assert ConnectorGrants.valid_record?(engine, @grant, engine.connector_grants[@grant])
    end

    test "empty is absent and a replay with another label updates it", %{engine: engine} do
      {engine, {:ok, _}} = provision(engine, %{"label" => "   "})
      refute Map.has_key?(engine.connector_grants[@grant], :label)

      {engine, {:ok, _}} = provision(engine, %{"label" => "First"})
      {engine, {:ok, _}} = provision(engine, %{"label" => "Second"})
      assert engine.connector_grants[@grant].label == "Second"
      assert {^engine, {:ok, _}} = provision(engine, %{"label" => "Second"})
    end

    test "a label that is not a string is refused", %{engine: engine} do
      assert {_, {:error, :invalid_request}} = provision(engine, %{"label" => 5})
      assert {_, {:error, :invalid_request}} = provision(engine, %{"other" => "x"})
    end
  end
end
