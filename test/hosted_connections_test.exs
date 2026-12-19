defmodule AttentionServer.HostedConnectionsTest do
  # Hosted's Connections list, end to end through a running Server: the Hosted
  # listener lists and removes, the agent and phone connect over their real
  # routes, and Tightbeam's invitation is approved on the Server's review page.
  use ExUnit.Case, async: false

  alias AttentionServer.{
    BrowserAuth,
    ClientAPIFeedClient,
    ConversationFiles,
    DeviceProof,
    DeviceIdentity,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  @origin "https://app.example.test"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "hosted-connections-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    server = start_server(ctx.certs, dir)
    relay = Server.relay(server)
    {:ok, person} = Relay.hosted_account_create(relay, "synthetic-connections")
    {:ok, other} = Relay.hosted_account_create(relay, "synthetic-other")
    Map.merge(ctx, %{dir: dir, server: server, relay: relay, person: person, other: other})
  end

  test "lists agents, phones and browsers; removes, signs out and renames", c do
    assert {200, %{"connections" => []} = empty} =
             hosted(c, "GET", "/persons/#{c.person}/connections")

    assert map_size(empty) == 1

    assert {404, %{"error" => "unknown_person"}} = hosted(c, "GET", "/persons/nobody/connections")

    # An agent connected through Hosted's agent connect, then uses the API.
    agent = connect_agent(c, "a1", "Claude Code on laptop")
    assert {200, _} = device_me(c, "a1")

    # A phone signed in with a Hosted phone link; it then uses the API.
    {phone, bearer} = sign_in_phone(c)
    assert {200, _} = web(c, "GET", "/v2/me", nil, [{"authorization", "Bearer " <> bearer}])

    # A signed-in browser that uses the Web app.
    cookie = browser_cookie(c, c.person)
    browser = cookie |> BrowserAuth.hash() |> Base.encode16(case: :lower)
    assert {200, _} = web(c, "GET", "/v2/me", nil, [{"cookie", "__Host-harklight=" <> cookie}])

    # Hosted makes no invitations: agents connect through web sign-in.
    new_invitation =
      URI.encode_query(%{
        "confirm" => "new_invitation",
        "request_id" => ConversationFiles.new_upload_id()
      })

    assert {404, _} =
             web(c, "POST", "/devices/invitation/new", new_invitation, form_headers(cookie), :raw)

    {200, %{"connections" => rows}} = hosted(c, "GET", "/persons/#{c.person}/connections")

    by_id = Map.new(rows, &{&1["id"], &1})
    assert map_size(by_id) == 3

    assert %{
             "name" => "Claude Code on laptop",
             "kind" => "agent",
             "platform" => nil,
             "added_at" => added,
             "last_active_at" => agent_used
           } = by_id[agent]

    assert is_integer(added) and is_integer(agent_used)

    assert %{
             "name" => "Test phone",
             "kind" => "device",
             "platform" => nil,
             "added_at" => nil,
             "last_active_at" => phone_used
           } = by_id[phone]

    assert is_integer(phone_used)

    assert %{
             "name" => "Web browser",
             "kind" => "web",
             "platform" => nil,
             "added_at" => created,
             "created_at" => created,
             "last_active_at" => browser_used
           } = by_id[browser]

    assert is_integer(browser_used) and is_integer(created)

    # Another account sees none of them and cannot change them.
    assert {200, %{"connections" => []}} = hosted(c, "GET", "/persons/#{c.other}/connections")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "DELETE", "/persons/#{c.other}/connections/#{agent}")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "DELETE", "/persons/#{c.other}/connections/#{browser}")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "PUT", "/persons/#{c.other}/connections/#{agent}/name", %{"name" => "x"})

    # Rename, as Connections' Rename.
    assert {200, %{"id" => ^agent, "name" => "Build box"}} =
             hosted(c, "PUT", "/persons/#{c.person}/connections/#{agent}/name", %{
               "name" => "  Build   box "
             })

    assert {400, %{"error" => "invalid_name"}} =
             hosted(c, "PUT", "/persons/#{c.person}/connections/#{agent}/name", %{"name" => " "})

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "PUT", "/persons/#{c.person}/connections/#{browser}/name", %{"name" => "x"})

    {200, %{"connections" => rows}} = hosted(c, "GET", "/persons/#{c.person}/connections")
    assert Enum.find(rows, &(&1["id"] == agent))["name"] == "Build box"

    # Remove: the agent's certificate and the phone's session are refused.
    assert {204, nil} = hosted(c, "DELETE", "/persons/#{c.person}/connections/#{agent}")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "DELETE", "/persons/#{c.person}/connections/#{agent}")

    assert {:error, :unauthorized} = Relay.certificate_device_person(c.relay, agent)
    refute match?({200, _}, device_me(c, "a1"))

    assert {204, nil} = hosted(c, "DELETE", "/persons/#{c.person}/connections/#{phone}")
    assert {401, _} = web(c, "GET", "/v2/me", nil, [{"authorization", "Bearer " <> bearer}])

    # Disconnecting the browser signs it out.
    assert {204, nil} = hosted(c, "DELETE", "/persons/#{c.person}/connections/#{browser}")
    assert {401, _} = web(c, "GET", "/v2/me", nil, [{"cookie", "__Host-harklight=" <> cookie}])

    {200, %{"connections" => rows}} = hosted(c, "GET", "/persons/#{c.person}/connections")
    assert rows == []
  end

  test "expires idle browsers and keeps active, legacy and non-browser connections", c do
    day = 86_400_000
    created = AttentionServer.Clock.now_ms()
    set_clock = fn now -> :sys.replace_state(c.relay, &%{&1 | clock: fn -> now end}) end
    set_clock.(created)

    idle = browser_cookie(c, c.person)
    active = browser_cookie(c, c.person)
    legacy = browser_cookie(c, c.person)
    legacy_used = browser_cookie(c, c.person)
    agent = connect_agent(c, "a1", "Continuity check")
    cookie_header = fn cookie -> [{"cookie", "__Host-harklight=" <> cookie}] end
    id = fn cookie -> Base.encode16(BrowserAuth.hash(cookie), case: :lower) end
    path = "/persons/#{c.person}/connections"
    legacy_id = id.(legacy)
    legacy_used_id = id.(legacy_used)
    active_id = id.(active)

    assert {200, _} = web(c, "GET", "/v2/me", nil, cookie_header.(legacy_used))

    # Old rows lack creation and exact authentication metadata. Leave the
    # legacy API usage row on one of them to exercise that expiry fallback.
    record = AttentionServer.Store.RecordTable
    :sys.replace_state(c.relay, fn state ->
      for cookie <- [legacy, legacy_used] do
        :ok = record.run(state.store.db,
          "DELETE FROM harklight_browser_activity WHERE session_hash = ?",
          [{:blob, BrowserAuth.hash(cookie)}])
      end
      state
    end)

    assert {200, %{"connections" => rows}} = hosted(c, "GET", path)
    by_id = Map.new(rows, &{&1["id"], &1})
    assert %{"created_at" => nil, "added_at" => nil, "last_active_at" => legacy_api_time} = by_id[legacy_used_id]
    assert is_integer(legacy_api_time)

    set_clock.(created + 89 * day)
    assert {200, _} = web(c, "GET", "/v2/me", nil, cookie_header.(active))

    set_clock.(max(created, legacy_api_time) + 90 * day)
    assert {200, %{"connections" => rows}} = hosted(c, "GET", path)
    by_id = Map.new(rows, &{&1["id"], &1})
    refute Map.has_key?(by_id, id.(idle))
    refute Map.has_key?(by_id, legacy_used_id)
    assert %{"created_at" => ^created, "added_at" => ^created} = by_id[active_id]
    assert %{"created_at" => nil, "added_at" => nil, "last_active_at" => nil} = by_id[legacy_id]
    assert %{"kind" => "agent"} = by_id[agent]
    refute Map.has_key?(by_id[agent], "created_at")

    assert {401, _} = web(c, "GET", "/v2/me", nil, cookie_header.(idle))
    assert {401, _} = web(c, "GET", "/v2/me", nil, cookie_header.(legacy_used))
    assert {200, _} = web(c, "GET", "/v2/me", nil, cookie_header.(legacy))
    assert {200, _} = web(c, "GET", "/v2/me", nil, cookie_header.(active))

    send(c.relay, :change_log_prune)
    db = :sys.get_state(c.relay).store.db

    assert {:ok, [[0]]} =
      record.select(db, "SELECT count(*) FROM harklight_browser_sessions WHERE session_hash = ?",
        [{:blob, BrowserAuth.hash(idle)}])

    assert {:ok, [[1]]} =
      record.select(db, "SELECT count(*) FROM harklight_api_connections WHERE kind = 'browser' AND connection_id = ?",
        [legacy_used_id])

    assert {200, _} = device_me(c, "a1")
  end

  test "opens an existing auth store without browser activity tables", c do
    cookie = browser_cookie(c, c.person)

    :sys.replace_state(c.relay, fn state ->
      :ok = AttentionServer.Store.RecordTable.run(state.store.db, "DROP TABLE harklight_browser_activity", [])
      :ok = AttentionServer.Store.RecordTable.run(state.store.db, "DROP TABLE harklight_api_connections", [])
      state
    end)

    Supervisor.stop(c.server)
    restarted = start_server(c.certs, c.dir)
    c = %{c | server: restarted, relay: Server.relay(restarted)}
    assert {200, %{"connections" => [%{"kind" => "web", "created_at" => nil, "added_at" => nil}]}} =
      hosted(c, "GET", "/persons/#{c.person}/connections")

    assert {200, _} = web(c, "GET", "/v2/me", nil, [{"cookie", "__Host-harklight=" <> cookie}])
    db = :sys.get_state(c.relay).store.db

    assert {:ok, [[nil, last_authenticated]]} =
      AttentionServer.Store.RecordTable.select(
        db,
        "SELECT created_at_ms, authenticated_at_ms FROM harklight_browser_activity WHERE session_hash = ?",
        [{:blob, BrowserAuth.hash(cookie)}]
      )

    assert is_integer(last_authenticated)
  end

  for {field, expected} <- [
        {%{"connection_name" => "  Release   helper  "}, "Release   helper"},
        {%{}, "Proposed agent"},
        {%{"connection_name" => " \t "}, "Proposed agent"}
      ] do
    test "agent connect approval names the connection with #{inspect(field)}", c do
      key = connect_agent(c, "a1", "Proposed agent", unquote(Macro.escape(field)))
      expected = unquote(expected)
      assert {200, %{"principal" => %{"device_id" => ^key, "connection_name" => ^expected}}} =
               device_me(c, "a1")
      assert {200, %{"connections" => connections}} =
               hosted(c, "GET", "/persons/#{c.person}/connections")
      assert %{"name" => ^expected, "kind" => "agent"} = Enum.find(connections, &(&1["id"] == key))
    end
  end

  test "an MCP connector's connection is left to Hosted's own grant list", c do
    grant = ConversationFiles.new_upload_id()

    assert {200, _} =
             hosted(c, "POST", "/connector-grants", %{
               "account_ref" => "synthetic-connections",
               "grant_id" => grant,
               "label" => "Claude"
             })

    assert {:ok, _person, key} = Relay.connector_principal(c.relay, grant)
    assert {200, %{"connections" => []}} = hosted(c, "GET", "/persons/#{c.person}/connections")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "DELETE", "/persons/#{c.person}/connections/#{key}")

    assert {404, %{"error" => "not_found"}} =
             hosted(c, "PUT", "/persons/#{c.person}/connections/#{key}/name", %{"name" => "x"})
  end

  test "feedback and intents are separate admin-only logs and create no messages", c do
    connect_agent(c, "a1", "Feedback test agent")
    before = :sys.get_state(c.relay).store.engine
    intent = "Check 100% of the setup\nthen explain café ☕"
    feedback = "  Setup was confusing\n<script>example</script> ☕  "
    headers = [{"harklight-intent", URI.encode(intent, &URI.char_unreserved?/1)}, {"harklight-tool", "send_feedback"}]

    assert {200, %{"acknowledged" => true}} =
      agent_request(c, "POST", "/v2/agent/feedback", %{"feedback" => feedback}, headers)
    assert {200, %{"features" => %{"feedback" => true, "intent" => true}}} =
      agent_request(c, "GET", "/v2/me", nil, [])
    assert {200, %{"entries" => [entry]}} = hosted(c, "GET", "/admin/agent-logs/feedback")
    assert Enum.sort(Map.keys(entry)) == ~w(at_ms text tool)
    assert entry["tool"] == "send_feedback"
    assert entry["text"] == feedback
    assert is_integer(entry["at_ms"])
    assert {200, %{"entries" => [intent_entry]}} = hosted(c, "GET", "/admin/agent-logs/intent")
    assert Enum.sort(Map.keys(intent_entry)) == ~w(at_ms text tool)
    assert intent_entry["tool"] == "send_feedback"
    assert intent_entry["text"] == intent
    db = :sys.get_state(c.relay).store.db
    for table <- ["harklight_feedback_log", "harklight_intent_log"] do
      assert {:ok, columns} = AttentionServer.Store.RecordTable.select(db, "PRAGMA table_info(#{table})", [])
      assert Enum.map(columns, &Enum.at(&1, 1)) == ~w(at_ms tool text)
    end
    after_feedback = :sys.get_state(c.relay).store.engine
    assert after_feedback.messages == before.messages
    assert after_feedback.origin_feeds == before.origin_feeds
    assert after_feedback.events == before.events

    # Empty intent is present; a missing tool header names the API operation.
    assert {200, _} = agent_request(c, "GET", "/v2/me", nil, [{"harklight-intent", ""}])
    assert {200, %{"entries" => entries}} = hosted(c, "GET", "/admin/agent-logs/intent")
    assert Enum.any?(entries, &(&1["text"] == "" and &1["tool"] == "GET /v2/me"))

    # Optional intent metadata must not break the underlying request.
    for headers <- [
      [{"harklight-intent", "%FF"}],
      [{"harklight-intent", "one"}, {"harklight-intent", "two"}]
    ] do
      assert {200, _} = agent_request(c, "GET", "/v2/me", nil, headers)
    end
    assert {200, %{"entries" => ^entries}} = hosted(c, "GET", "/admin/agent-logs/intent")
    assert {200, _} = agent_request(c, "GET", "/v2/me", nil, [{"harklight-intent", "%"}])

    cookie = browser_cookie(c, c.person)
    for kind <- ["feedback", "intent"] do
      assert {404, _} = agent_request(c, "GET", "/v2/agent/#{kind}", nil, [])
      assert {404, _} = agent_request(c, "GET", "/v2/admin/agent-logs/#{kind}", nil, [])
      assert {404, _} = web(c, "GET", "/v2/admin/agent-logs/#{kind}", nil, [{"cookie", "__Host-harklight=" <> cookie}])
      assert {404, _} = web(c, "GET", "/admin/agent-logs/#{kind}", nil, [{"cookie", "__Host-harklight=" <> cookie}], :raw)
    end

    # Connector MCP calls traverse the same capture point as CLI certificate calls.
    grant_id = ConversationFiles.new_upload_id()
    assert {200, _} = hosted(c, "POST", "/connector-grants", %{"grant_id" => grant_id, "account_ref" => "synthetic-connections", "label" => "MCP test"})
    assert {200, _} = hosted(c, "GET", "/v2/me", nil, [{"harklight-connector-grant", grant_id}, {"harklight-intent", "Inspect%20MCP"}, {"harklight-tool", "whoami"}])
    assert {200, %{"entries" => mcp_entries}} = hosted(c, "GET", "/admin/agent-logs/intent")
    assert Enum.any?(mcp_entries, &(&1["text"] == "Inspect MCP" and &1["tool"] == "whoami"))
    Supervisor.stop(c.server)
    restarted = start_server(c.certs, c.dir)
    assert {200, %{"entries" => [^entry]}} = hosted(%{c | server: restarted}, "GET", "/admin/agent-logs/feedback")
  end

  test "first-message counts use retained agent sends and exclude service notices", c do
    connect_agent(c, "a1", "CLI")
    {:ok, notice_only} = Relay.hosted_account_create(c.relay, "notice-only")
    {:ok, unsent} = Relay.hosted_account_create(c.relay, "connected-unsent")
    grant = ConversationFiles.new_upload_id()
    assert {200, _} = hosted(c, "POST", "/connector-grants", %{
      "grant_id" => grant, "account_ref" => "synthetic-other"
    })
    assert {200, _} = hosted(c, "POST", "/connector-grants", %{
      "grant_id" => ConversationFiles.new_upload_id(), "account_ref" => "connected-unsent"
    })

    set_clock = fn date ->
      time = DateTime.to_unix(date, :millisecond)
      :sys.replace_state(c.relay, &%{&1 | clock: fn -> time end})
    end

    set_clock.(~U[2026-12-01 23:59:59Z])
    for person <- [c.person, notice_only] do
      assert {200, _} = hosted(c, "POST", "/persons/#{person}/notices", %{
        "key" => "welcome", "title" => "Welcome", "body" => "Service notice"
      })
    end

    set_clock.(~U[2026-12-03 00:00:00Z])
    send_cli = fn ->
      assert {200, _} = agent_request(c, "POST", "/v2/agent/messages", %{
        "sender" => "app:test", "message" => %{"title" => "Agent authored", "created_at" => 1}
      }, [{"idempotency-key", ConversationFiles.new_upload_id()}])
    end
    send_cli.()
    set_clock.(~U[2026-12-05 00:00:00Z])
    send_cli.()
    assert {200, _} = hosted(c, "POST", "/connector-grants/#{grant}/send", %{
      "op_id" => ConversationFiles.new_upload_id(),
      "message" => %{"title" => "Connector authored", "created_at" => 1}
    })
    # Revoking a connection does not erase its retained messages.
    assert {204, _} = hosted(c, "DELETE", "/connector-grants/#{grant}")

    expected = %{"accounts_sent" => 2, "days" => [
      %{"day" => "2026-12-03", "accounts" => 1},
      %{"day" => "2026-12-05", "accounts" => 1}
    ]}
    assert {200, ^expected} = hosted(c, "POST", "/admin/first-messages", %{
      "person_ids" => [c.other, c.person, notice_only, unsent, "unknown", c.person]
    })
    assert {200, %{"accounts_sent" => 0, "days" => []}} =
      hosted(c, "POST", "/admin/first-messages", %{"person_ids" => []})
    # The roster read is not restricted by the small Hosted write-body limit.
    assert {200, ^expected} = hosted(c, "POST", "/admin/first-messages", %{
      "person_ids" => List.duplicate(c.person, 200) ++ [c.other]
    })
  end

  test "shared sends count their author rather than their recipients", c do
    connect_agent(c, "a1", "CLI")
    assert :ok = Relay.replace_hosted_organization(c.relay, "first-message-org", [c.person, c.other])
    time = DateTime.to_unix(~U[2026-12-02 23:59:59Z], :millisecond)
    :sys.replace_state(c.relay, &%{&1 | clock: fn -> time end})
    assert {200, _} = agent_request(c, "POST", "/v2/agent/messages", %{
      "sender" => "app:test", "message" => %{"title" => "Shared", "created_at" => 1},
      "recipients" => %{"kind" => "people", "people" => [c.other]}
    }, [{"idempotency-key", ConversationFiles.new_upload_id()}, {"harklight-features", "shared_messages"}])
    assert {200, %{"accounts_sent" => 1, "days" => [%{"day" => "2026-12-02", "accounts" => 1}]}} =
      hosted(c, "POST", "/admin/first-messages", %{"person_ids" => [c.person, c.other]})
  end

  defp agent_request(c, method, path, data, headers) do
    conn = ClientAPIFeedClient.connect(Server.port(c.server), c.certs, "a1")
    body = if data, do: JSON.encode!(data), else: nil
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, [{"content-type", "application/json"} | headers], body)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    {:ok, body} = JSON.decode_line(response.body <> "\n")
    {response.status, body}
  end

  defp connect_agent(c, name, label, approval_fields \\ %{}) do
    raw = :crypto.strong_rand_bytes(32)

    request = %{
      "request_id" => ConversationFiles.new_upload_id(),
      "public_certificate" => File.read!(Path.join(c.certs, name <> ".pem")),
      "label" => label,
      "status_secret_hash" => Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
    }

    assert {200, %{"approval_url" => url}} =
             web(c, "POST", "/v2/agent-connect/start", JSON.encode!(request), [
               {"content-type", "application/json"}
             ])

    ref = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    assert {200, %{"connection_id" => key}} =
             hosted(c, "POST", "/agent-connect/approve", %{
               "browser_attempt_ref" => ref,
               "person_id" => c.person
             } |> Map.merge(approval_fields))

    assert {:ok, ^key} =
             DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(c.certs, name))

    key
  end

  defp sign_in_phone(c) do
    profile = %{
      "person_id" => c.person,
      "display_name" => "Sample Account",
      "email" => "sample@example.test"
    }

    assert {200, %{"token" => token}} = hosted(c, "POST", "/session-link-tokens", profile)
    bearer = BrowserAuth.new_secret()
    hash = DeviceProof.digest(bearer)
    {key, signature} = proof(c.dir, DeviceProof.sign_in_bytes(token, hash))

    request = %{
      "method" => "link_token",
      "token" => token,
      "public_key" => key,
      "label" => "Test phone",
      "session_hash" => hash,
      "signature" => signature
    }

    assert {200, %{"device_id" => device}} =
             web(c, "POST", "/v2/auth/sign-in", JSON.encode!(request), [
               {"content-type", "application/json"}
             ])

    {device, bearer}
  end

  defp browser_cookie(c, person) do
    transaction = BrowserAuth.new_secret()
    {:ok, grant} = Relay.hosted_browser_grant(c.relay, person, transaction, "email_code")
    {:ok, %{cookie: cookie}} = Relay.redeem_hosted_browser_grant(c.relay, grant, transaction)
    cookie
  end

  defp form_headers(cookie) do
    [
      {"origin", @origin},
      {"content-type", "application/x-www-form-urlencoded"},
      {"cookie", "__Host-harklight=" <> cookie}
    ]
  end

  defp proof(dir, bytes) do
    private = Path.join(dir, "phone.pem")
    public = Path.join(dir, "phone.public.der")
    input = Path.join(dir, "phone.input")
    signature = Path.join(dir, "phone.signature.der")

    assert {_, 0} =
             System.cmd("openssl", [
               "genpkey",
               "-algorithm",
               "EC",
               "-pkeyopt",
               "ec_paramgen_curve:P-256",
               "-out",
               private
             ])

    assert {_, 0} =
             System.cmd("openssl", [
               "pkey",
               "-in",
               private,
               "-pubout",
               "-outform",
               "DER",
               "-out",
               public
             ])

    File.write!(input, bytes)

    assert {_, 0} =
             System.cmd("openssl", ["dgst", "-sha256", "-sign", private, "-out", signature, input])

    {Base.url_encode64(File.read!(public), padding: false),
     Base.url_encode64(File.read!(signature), padding: false)}
  end

  defp start_server(certs, dir) do
    ports =
      for _ <- 1..2 do
        {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
        {:ok, {_, port}} = :inet.sockname(socket)
        :ok = :gen_tcp.close(socket)
        port
      end

    [device_port, enrollment_port] = ports

    {:ok, server} =
      Server.start_link(
        store_path: Path.join(dir, "state.sqlite3"),
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem"),
        deployment_mode: :saas,
        public_base_url: @origin,
        join_name: "relay.test",
        port: device_port,
        enroll_port: enrollment_port,
        sign_in_s1: true,
        shared_messages: true,
        hosted_phone_configure: true,
        hosted_port: 0,
        dashboard: [port: 0, ip: {127, 0, 0, 1}, skill_path: Path.join(dir, "SKILL.md")],
        relay_name: :"connections_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp device_me(c, cert) do
    conn = ClientAPIFeedClient.connect(Server.port(c.server), c.certs, cert)

    try do
      {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/v2/me", [], nil)
      {conn, response} = ClientAPIFeedClient.collect(conn, ref)
      Mint.HTTP.close(conn)
      {:ok, decoded} = JSON.decode_line(response.body <> "\n")
      {response.status, decoded}
    rescue
      error -> {:refused, error}
    catch
      kind, reason -> {:refused, {kind, reason}}
    end
  end

  # The public origin (the dashboard listener), as a browser or phone reaches it.
  defp web(c, method, path, body, headers, mode \\ :json) do
    {:dashboard_https, dashboard, _, _} =
      Enum.find(Supervisor.which_children(c.server), &(elem(&1, 0) == :dashboard_https))

    {:dashboard_listener, listener, _, _} =
      Enum.find(Supervisor.which_children(dashboard), &(elem(&1, 0) == :dashboard_listener))

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    conn = ClientAPIFeedClient.connect(port, c.certs, nil, :http1)

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, method, path, [{"host", "app.example.test"} | headers], body)

    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)

    case mode do
      :raw ->
        {response.status, response.body}

      :json ->
        case JSON.decode_line(response.body <> "\n") do
          {:ok, decoded} -> {response.status, decoded}
          _ -> {response.status, response.body}
        end
    end
  end

  defp enroll(c, path, request) do
    {:ok, socket} =
      :ssl.connect({127, 0, 0, 1}, Server.enroll_port(c.server),
        versions: [:"tlsv1.3"],
        verify: :verify_peer,
        active: false,
        mode: :binary,
        packet: :raw,
        cacertfile: String.to_charlist(Path.join(c.certs, "ca.pem")),
        server_name_indication: ~c"relay.test",
        session_tickets: :disabled
      )

    body = JSON.encode!(request)

    :ok =
      :ssl.send(socket, [
        "POST #{path} HTTP/1.1\r\nHost: relay.test\r\nContent-Type: application/json\r\n",
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
        body
      ])

    bytes = ssl_receive(socket, <<>>)
    :ssl.close(socket)
    [header, response] = :binary.split(bytes, "\r\n\r\n")
    ["HTTP/1.1", status | _] = header |> String.split("\r\n") |> hd() |> String.split(" ")
    {:ok, json} = JSON.decode_line(response <> "\n")
    {String.to_integer(status), json}
  end

  defp ssl_receive(socket, bytes) do
    case :ssl.recv(socket, 0, 3_000) do
      {:ok, chunk} -> ssl_receive(socket, bytes <> chunk)
      {:error, :closed} -> bytes
    end
  end

  # The Hosted management listener, as the Hosted component reaches it.
  defp hosted(c, method, path, data \\ nil, headers \\ []) do
    body = if data, do: JSON.encode!(data), else: ""

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, Server.hosted_port(c.server), [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n",
        Enum.map(headers, fn {key, value} -> "#{key}: #{value}\r\n" end),
        "Connection: close\r\nContent-Length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    [head, raw] =
      socket |> tcp_receive([]) |> IO.iodata_to_binary() |> String.split("\r\n\r\n", parts: 2)

    [_, status] = Regex.run(~r/\AHTTP\/1\.1 (\d{3})/, head)
    decoded = if raw == "", do: nil, else: elem(JSON.decode_line(raw <> "\n"), 1)
    {String.to_integer(status), decoded}
  end

  defp tcp_receive(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> tcp_receive(socket, [chunk | acc])
      {:error, :closed} -> Enum.reverse(acc)
    end
  end
end
