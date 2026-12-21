defmodule AttentionServer.CompanyMembersTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    BrowserAuth,
    CompanyMembers,
    ConversationFiles,
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    DeviceProof,
    GuidedJoin,
    JSON,
    Relay,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Store.RecordTable
  @moduletag :tmp_dir
  @origin "https://local.example.test"
  @client_ip {192, 0, 2, 77}
  @owner_key String.duplicate("a", 64)
  @second_key String.duplicate("b", 64)

  setup_all do
    certs = TLSFixtures.create!(server_san: "DNS:localhost")
    :ok = :public_key.cacerts_load(Path.join(certs, "ca.pem"))
    key = JOSE.JWK.generate_key({:rsa, 2048})

    on_exit(fn ->
      :public_key.cacerts_clear()
      File.rm_rf!(certs)
    end)

    %{certs: certs, provider_key: key}
  end

  setup c do
    path = Path.join(c.tmp_dir, "state.sqlite3")
    {:ok, seed} = Relay.start_link(store_path: path)
    {:ok, owner} = GenServer.call(seed, {:operator_bootstrap, @owner_key})
    {:ok, second} = GenServer.call(seed, {:operator_bootstrap, @second_key})
    :ok = GenServer.stop(seed)

    {:ok, join} =
      GuidedJoin.configuration(
        "relay.test",
        18444,
        18443,
        File.read!(Path.join(c.certs, "ca.pem"))
      )

    {:ok, relay} =
      Relay.start_link(
        store_path: path,
        sign_in_s1: true,
        dashboard_origin: @origin,
        join_configuration: join
      )

    {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: owner,
      origin: @origin,
      people: true
    }

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: __ENV__.file,
        expected_origin: @origin
      )

    server = %{relay: relay, sessions: sessions, backend: backend, opts: opts}

    {:ok, provider} =
      Agent.start_link(fn ->
        %{
          issuer: nil,
          key: c.provider_key,
          codes: %{},
          refuse: false,
          public: false,
          subject: "fixture-subject"
        }
      end)

    listener =
      start_supervised!(
        {Bandit,
         plug: {AttentionServer.CompanySetupTest.Provider, provider},
         scheme: :https,
         port: 0,
         ip: {127, 0, 0, 1},
         certfile: Path.join(c.certs, "server.pem"),
         keyfile: Path.join(c.certs, "server.key")}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    issuer = "https://localhost:#{port}"
    Agent.update(provider, &%{&1 | issuer: issuer})
    owner_cookie = sign_in(server, owner, @owner_key)
    second_cookie = sign_in(server, second, @second_key)

    fields = %{
      "issuer" => issuer,
      "client_id" => "fixture-client",
      "client_secret" => "invented-secret",
      "contact_name" => "Morgan Example",
      "contact_email" => "help@example.test"
    }

    assert form(server, "/company-sign-in", fields, auth(owner_cookie)).status == 200

    %{
      server: server,
      owner: owner,
      second: second,
      owner_cookie: owner_cookie,
      second_cookie: second_cookie,
      provider: provider,
      issuer: issuer
    }
  end

  test "invitation parsing keeps the existing 400 and gone responses", c do
    enable(c)

    for body <- ["{broken", "{}", "[]", "null", ~s({"unexpected":"value"})] do
      for path <- ["/invitation/open", "/invitation/company"] do
        response = raw_json(c.server, path, body)
        assert response.status == 400
        assert decode(response) == %{"error" => "invalid_request"}
      end
    end

    for value <- [nil, 12, "not-an-invitation"] do
      for path <- ["/invitation/open", "/invitation/company"] do
        response = json(c.server, path, %{"token" => value}, %{})
        assert response.status == 410
        assert decode(response) == %{"error" => "invitation_gone"}
      end
    end
  end

  test "company Activity keeps request addresses and ordinary sign-in outcomes", c do
    enable(c)
    link(c, c.second_cookie)
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 303
    Agent.update(c.provider, &%{&1 | refuse: true})
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 401
    Agent.update(c.provider, &%{&1 | refuse: false, subject: "invited-subject"})

    assert {:ok, invitation} =
             DashboardBackend.invite_person(
               c.server.backend,
               {%{person_id: c.owner}, "Activity Example"}
             )

    {path, jar} =
      provider_return(
        json(c.server, "/invitation/company", %{"token" => invitation.token}, %{}),
        %{}
      )

    assert get(c.server, path, jar).status == 303
    assert :ok = Relay.people(c.server.relay, :lock, {c.second, "company", c.owner})
    Agent.update(c.provider, &%{&1 | subject: "fixture-subject"})
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 303
    db = :sys.get_state(c.server.relay).store.db

    assert {:ok, rows} =
             RecordTable.select(
               db,
               "SELECT kind, actor_person_id, target_person_id, method, address FROM harklight_activity WHERE method = 'company' OR kind = 'person_let_back_in'"
             )

    assert Enum.any?(rows, fn [kind, actor, _, method, address] ->
             kind == "sign_in" and actor == c.second and method == "company" and
               address == "192.0.2.77"
           end)

    assert Enum.any?(rows, fn [kind, _, _, method, address] ->
             kind == "sign_in_failed" and method == "company" and address == "192.0.2.77"
           end)

    assert Enum.any?(rows, fn [kind, actor, _, method, address] ->
             kind == "person_joined" and actor == invitation.person_id and method == "company" and
               address == "192.0.2.77"
           end)

    assert Enum.any?(rows, fn [kind, _, target, _, address] ->
             kind == "person_let_back_in" and target == c.second and address == "192.0.2.77"
           end)
  end

  test "off/on preserves ordinary options and setup testing does not bind", c do
    s = c.server
    refute get(s, "/sign-in", %{}).resp_body =~ "use-company"
    refute get(s, "/invitation", %{}).resp_body =~ "join-company"
    assert get(s, "/sign-in/company", %{}).status == 404
    refute "company" in methods(s)
    enable(c)

    for text <- ["use-company", "owner-code", "use-passkey", "remember-method"] do
      assert get(s, "/sign-in", %{}).resp_body =~ text
    end

    assert get(s, "/invitation", %{}).resp_body =~ "join-company"
    assert "owner_code" in methods(s) and "company" in methods(s)
    assert get(s, "/connections", auth(c.second_cookie)).resp_body =~ "/connections/company"

    test_start =
      form(s, "/company-sign-in/test", %{"test" => "own_sign_in"}, auth(c.owner_cookie))

    {path, jar} = provider_return(test_start, auth(c.owner_cookie))
    assert get(s, path, jar).resp_body =~ "test succeeded"
    {member_path, member_jar} = provider_return(get(s, "/sign-in/company", %{}), %{})
    assert get(s, member_path, member_jar).status == 401
    assert {:error, :not_linked} = binding(c, "fixture-subject")

    assert {:ok, %{person_id: person}} =
             DashboardBackend.resolve_session(s.backend, c.second_cookie)

    assert person == c.second

    assert form(s, "/company-sign-in/enabled", %{"enabled" => "no"}, auth(c.owner_cookie)).status ==
             200

    refute "company" in methods(s)
    assert get(s, "/sign-in", %{}).resp_body =~ "owner-code"
  end

  test "explicit account link and bound return never select by shared email", c do
    enable(c)
    link(c, c.second_cookie)
    c = %{c | server: restart(c)}
    assert {:ok, person} = binding(c, "fixture-subject")
    assert person == c.second
    start = get(c.server, "/sign-in/company?return=connections", %{})
    {path, jar} = provider_return(start, %{})
    response = get(c.server, path, jar)
    assert response.status == 303
    assert Plug.Conn.get_resp_header(response, "location") == ["/connections"]

    assert {:ok, %{person_id: ^person}} =
             DashboardBackend.resolve_session(
               c.server.backend,
               response.resp_cookies["__Host-harklight"].value
             )

    # Same verified email, a different subject: no account lookup or new person.
    Agent.update(c.provider, &%{&1 | subject: "different-subject"})
    before = :sys.get_state(c.server.relay).store.engine
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 401
    assert :sys.get_state(c.server.relay).store.engine == before
    # An already bound identity cannot replace a different signed-in account.
    Agent.update(c.provider, &%{&1 | subject: "fixture-subject"})
    started = form(c.server, "/connections/company", %{"confirm" => "link"}, auth(c.owner_cookie))
    {path, jar} = provider_return(started, auth(c.owner_cookie))
    assert get(c.server, path, jar).status == 401
    assert {:ok, ^person} = binding(c, "fixture-subject")
  end

  test "invitation company proof joins the intended person in the existing transaction", c do
    enable(c)

    assert {:ok, invitation} =
             DashboardBackend.invite_person(
               c.server.backend,
               {%{person_id: c.owner}, "Dana Example"}
             )

    before = map_size(:sys.get_state(c.server.relay).store.engine.persons)
    start = json(c.server, "/invitation/company", %{"token" => invitation.token}, %{})
    {path, jar} = provider_return(start, %{})
    response = get(c.server, path, jar)
    assert response.status == 303
    assert map_size(:sys.get_state(c.server.relay).store.engine.persons) == before + 1

    assert {:ok, %{person_id: person}} =
             DashboardBackend.resolve_session(
               c.server.backend,
               response.resp_cookies["__Host-harklight"].value
             )

    assert person == invitation.person_id
    assert {:ok, ^person} = binding(c, "fixture-subject")

    assert {:error, :not_found} =
             Relay.people(c.server.relay, :invitation, {:token, invitation.token})

    assert get(c.server, path, jar).status != 303
  end

  test "failed binding or cancelled invitation keeps other people and proofs unchanged", c do
    enable(c)
    link(c, c.second_cookie)

    assert {:ok, invitation} =
             DashboardBackend.invite_person(
               c.server.backend,
               {%{person_id: c.owner}, "Dana Example"}
             )

    before = :sys.get_state(c.server.relay).store.engine
    start = json(c.server, "/invitation/company", %{"token" => invitation.token}, %{})
    {path, jar} = provider_return(start, %{})
    assert get(c.server, path, jar).status == 401
    assert :sys.get_state(c.server.relay).store.engine == before
    assert {:ok, _} = Relay.people(c.server.relay, :invitation, {:token, invitation.token})

    assert :ok =
             DashboardBackend.cancel_person_invitation(
               c.server.backend,
               {%{person_id: c.owner}, invitation.id}
             )

    Agent.update(c.provider, &%{&1 | subject: "new-subject"})

    assert json(c.server, "/invitation/company", %{"token" => invitation.token}, %{}).status ==
             410
  end

  test "fresh company proof clears only company locks; off preserves held reasons", c do
    enable(c)
    link(c, c.second_cookie)
    assert :ok = Relay.people(c.server.relay, :lock, {c.second, "company", c.owner})
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 303
    assert {:ok, []} = Relay.people(c.server.relay, :locks, c.second)
    assert :ok = Relay.people(c.server.relay, :lock, {c.second, "company", c.owner})
    assert :ok = Relay.people(c.server.relay, :lock, {c.second, "administrator", c.owner})
    {path, jar} = provider_return(get(c.server, "/sign-in/company", %{}), %{})
    assert get(c.server, path, jar).status == 401
    assert {:ok, [%{source: "administrator"}]} = Relay.people(c.server.relay, :locks, c.second)
    assert :ok = Relay.people(c.server.relay, :lock, {c.second, "company", c.owner})

    assert form(c.server, "/company-sign-in/enabled", %{"enabled" => "no"}, auth(c.owner_cookie)).status ==
             200

    assert {:ok, reasons} = Relay.people(c.server.relay, :locks, c.second)
    assert Enum.sort(Enum.map(reasons, & &1.source)) == ~w(administrator company)
  end

  test "native company completion preserves the transaction and proof redemption", c do
    enable(c)
    link(c, c.second_cookie)
    verifier = BrowserAuth.new_secret()

    begun =
      api(c.server, :post, "/v2/auth/transactions", %{
        "verifier_hash" => DeviceProof.digest(verifier)
      })

    transaction = decode(begun)["transaction"]
    assert is_binary(transaction)

    {path, jar} =
      provider_return(
        get(
          c.server,
          "/sign-in/company?" <>
            URI.encode_query(%{"return" => "app", "transaction" => transaction}),
          %{}
        ),
        %{}
      )

    completed = get(c.server, path, jar)

    assert Plug.Conn.get_resp_header(completed, "location") == [
             "harklight://sign-in?transaction=" <> transaction
           ]

    bearer = BrowserAuth.new_secret()
    hash = DeviceProof.digest(bearer)
    {public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    prefix = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

    request = %{
      "transaction" => transaction,
      "verifier" => verifier,
      "public_key" => encode(prefix <> public),
      "session_hash" => hash,
      "signature" =>
        encode(
          :crypto.sign(:ecdsa, :sha256, DeviceProof.sign_in_bytes(transaction, hash), [
            private,
            :secp256r1
          ])
        ),
      "label" => "Fixture phone"
    }

    signed_in = api(c.server, :post, "/v2/auth/sign-in", request)
    assert signed_in.status == 200

    assert %{
             "person_id" => person,
             "method" => "company",
             "duplicate" => false,
             "device_id" => device
           } = decode(signed_in)

    assert person == c.second

    assert %{"device_id" => ^device, "method" => "company", "duplicate" => true} =
             decode(api(c.server, :post, "/v2/auth/sign-in", request))
  end

  test "company login returns to and completes the existing agent approval", c do
    enable(c)
    link(c, c.second_cookie)
    secret = :crypto.strong_rand_bytes(32)

    start_request = %{
      "request_id" => ConversationFiles.new_upload_id(),
      "public_certificate" => File.read!(Path.join(c.certs, "a1.pem")),
      "label" => "Fixture agent",
      "status_secret_hash" => Base.encode16(:crypto.hash(:sha256, secret), case: :lower)
    }

    started = api(c.server, :post, "/v2/agent-connect/start", start_request)
    assert started.status == 200
    data = decode(started)
    back = URI.parse(data["approval_url"]).path

    {path, jar} =
      provider_return(
        get(c.server, "/sign-in/company?" <> URI.encode_query(%{"return" => back}), %{}),
        %{}
      )

    response = get(c.server, path, jar)
    assert Plug.Conn.get_resp_header(response, "location") == [back]
    cookie = response.resp_cookies["__Host-harklight"].value
    assert get(c.server, back, auth(cookie)).resp_body =~ "Connect this agent?"

    assert form(c.server, back, %{"decision" => "approve"}, auth(cookie)).resp_body =~
             "Agent connected"

    status =
      api(c.server, :post, "/v2/agent-connect/status", %{
        "attempt_id" => data["attempt_id"],
        "status_secret" => Base.encode16(secret, case: :lower)
      })

    assert %{"state" => "approved", "person_id" => person} = decode(status)
    assert person == c.second
  end

  test "deletion removes member binding and person-owned flow, leaving settings", c do
    enable(c)
    link(c, c.second_cookie)
    browser = BrowserAuth.new_secret()

    assert {:ok, flow} =
             Relay.company_member(
               c.server.relay,
               :begin,
               {%{"purpose" => "link"}, browser, c.second_cookie}
             )

    assert :ok = DashboardBackend.lock_person(c.server.backend, {%{person_id: c.owner}, c.second})

    assert :ok =
             DashboardBackend.delete_person(c.server.backend, {%{person_id: c.owner}, c.second})

    assert {:error, :not_linked} = binding(c, "fixture-subject")
    refute Relay.company_member(c.server.relay, :pending?, flow["state"])
    assert Relay.company_enabled?(c.server.relay)
  end

  defp restart(c) do
    :ok = GenServer.stop(c.server.sessions)
    :ok = GenServer.stop(c.server.relay)

    {:ok, join} =
      GuidedJoin.configuration(
        "relay.test",
        18444,
        18443,
        File.read!(Path.join(c.certs, "ca.pem"))
      )

    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(c.tmp_dir, "state.sqlite3"),
        sign_in_s1: true,
        dashboard_origin: @origin,
        join_configuration: join
      )

    {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: c.owner,
      origin: @origin,
      people: true
    }

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: __ENV__.file,
        expected_origin: @origin
      )

    %{relay: relay, sessions: sessions, backend: backend, opts: opts}
  end

  defp enable(c),
    do:
      assert(
        form(c.server, "/company-sign-in/enabled", %{"enabled" => "yes"}, auth(c.owner_cookie)).status ==
          200
      )

  defp link(c, cookie) do
    start = form(c.server, "/connections/company", %{"confirm" => "link"}, auth(cookie))
    assert start.status == 303
    {path, jar} = provider_return(start, auth(cookie))
    assert get(c.server, path, jar).status == 303
  end

  defp binding(c, subject),
    do:
      CompanyMembers.person(:sys.get_state(c.server.relay).store.db, %{
        issuer: c.issuer,
        subject: subject
      })

  defp methods(s), do: api(s, :get, "/v2/auth/methods", nil) |> decode() |> Map.fetch!("methods")
  defp auth(cookie), do: %{"__Host-harklight" => cookie}
  defp encode(value), do: Base.url_encode64(value, padding: false)

  defp decode(response) do
    {:ok, result} = JSON.decode_line(response.resp_body <> "\n")
    result
  end

  defp provider_return(response, jar) do
    url =
      case Plug.Conn.get_resp_header(response, "location") do
        [url] -> url
        [] -> decode(response)["url"]
      end

    result = Req.get!(url, redirect: false)
    callback = result.headers["location"] |> hd() |> URI.parse()

    jar =
      Map.merge(
        jar,
        Map.new(response.resp_cookies, fn {name, cookie} -> {name, cookie.value} end)
      )

    {callback.path <> "?" <> callback.query, jar}
  end

  defp sign_in(s, person, key) do
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(s.relay, person, key)
    response = json(s, "/sign-in/code", %{"code" => code}, %{})
    assert response.status == 200
    response.resp_cookies["__Host-harklight"].value
  end

  defp get(s, path, jar), do: call(s, Plug.Test.conn(:get, path), jar)

  defp form(s, path, fields, jar) do
    conn =
      Plug.Test.conn(:post, path, URI.encode_query(fields))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")

    call(s, conn, jar)
  end

  defp raw_json(s, path, body) do
    conn =
      Plug.Test.conn(:post, path, body)
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    call(s, conn, %{})
  end

  defp json(s, path, fields, jar) do
    conn =
      Plug.Test.conn(:post, path, JSON.encode!(fields))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    call(s, conn, jar)
  end

  defp call(s, conn, jar) do
    conn =
      if map_size(jar) > 0,
        do:
          Plug.Conn.put_req_header(
            conn,
            "cookie",
            Enum.map_join(jar, "; ", fn {key, value} -> key <> "=" <> value end)
          ),
        else: conn

    conn
    |> Map.merge(%{scheme: :https, port: 443, host: "local.example.test", remote_ip: @client_ip})
    |> DashboardReadHTTP.call(s.opts)
  end

  defp api(s, method, path, fields) do
    conn =
      Plug.Test.conn(method, path, if(fields, do: JSON.encode!(fields), else: ""))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Map.merge(%{
        scheme: :https,
        port: 443,
        host: "local.example.test",
        remote_ip: @client_ip
      })

    Router.call(
      conn,
      Router.init(
        relay: s.relay,
        auth: {:browser, {DashboardBackend, s.backend}, @origin},
        agent_connect: {:self_hosted, @origin}
      )
    )
  end
end
