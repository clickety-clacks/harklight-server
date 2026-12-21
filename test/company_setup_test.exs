defmodule AttentionServer.CompanySetupTest.Provider do
  import Plug.Conn
  alias AttentionServer.JSON
  def init(opts), do: opts

  def call(conn, store) do
    conn = fetch_query_params(conn)
    provider = Agent.get(store, & &1)

    case conn.request_path do
      "/.well-known/openid-configuration" ->
        json(conn, %{
          "issuer" => provider.issuer,
          "authorization_endpoint" => provider.issuer <> "/authorize",
          "token_endpoint" => provider.issuer <> "/token",
          "jwks_uri" => provider.issuer <> "/keys",
          "scopes_supported" => ["openid"],
          "response_types_supported" => ["code"],
          "subject_types_supported" => ["public"],
          "id_token_signing_alg_values_supported" => ["RS256"],
          "token_endpoint_auth_methods_supported" =>
            if(provider.public, do: ["none"], else: ["client_secret_basic"]),
          "code_challenge_methods_supported" => ["S256"]
        })

      "/keys" ->
        {_, key} = JOSE.JWK.to_public_map(provider.key)
        json(conn, %{"keys" => [key]})

      "/authorize" ->
        code = AttentionServer.BrowserAuth.new_secret()
        Agent.update(store, &put_in(&1, [:codes, code], conn.query_params))

        location =
          conn.query_params["redirect_uri"] <>
            "?" <> URI.encode_query(%{"code" => code, "state" => conn.query_params["state"]})

        conn |> put_resp_header("location", location) |> send_resp(303, "")

      "/token" ->
        {:ok, body, conn} = read_body(conn)
        fields = URI.decode_query(body)
        query = provider.codes[fields["code"]]

        authenticated =
          if provider.public do
            get_req_header(conn, "authorization") == [] and
              fields["client_id"] == "fixture-client" and
              not Map.has_key?(fields, "client_secret")
          else
            get_req_header(conn, "authorization") == [
              "Basic " <> Base.encode64("fixture-client:invented-secret")
            ]
          end

        if authenticated and query do
          claims = %{
            "iss" => provider.issuer,
            "sub" => "invented-admin",
            "aud" => "fixture-client",
            "iat" => System.os_time(:second),
            "exp" => System.os_time(:second) + 300,
            "nonce" => if(provider.refuse, do: "different-fixture-nonce", else: query["nonce"])
          }

          {_, token} =
            provider.key |> JOSE.JWT.sign(%{"alg" => "RS256"}, claims) |> JOSE.JWS.compact()

          json(conn, %{
            "access_token" => "invented-access",
            "token_type" => "Bearer",
            "id_token" => token
          })
        else
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(400, JSON.encode!(%{"error" => "invalid_client"}))
        end

      _ ->
        send_resp(conn, 404, "")
    end
  end

  defp json(conn, value),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(value))
end

defmodule AttentionServer.CompanySetupTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    BrowserAuth,
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    JSON,
    Relay,
    TLSFixtures
  }

  alias AttentionServer.Store.RecordTable
  @moduletag :tmp_dir
  @origin "https://local.example.test"
  @key String.duplicate("a", 64)
  @other_key String.duplicate("b", 64)

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "state.sqlite3")
    {:ok, seed} = Relay.start_link(store_path: path)
    {:ok, person} = GenServer.call(seed, {:operator_bootstrap, @key})
    {:ok, other} = GenServer.call(seed, {:operator_bootstrap, @other_key})
    :ok = GenServer.stop(seed)
    server = start(path, person)
    on_exit(fn -> stop(server) end)
    %{server: server, path: path, person: person, other: other}
  end

  test "administrator enablement defaults off and ordinary saves preserve it", c do
    cookie = sign_in(c.server, c.person, @key)
    other_cookie = sign_in(c.server, c.other, @other_key)
    refute Relay.company_enabled?(c.server.relay)

    assert submit(c.server, "/company-sign-in", cookie, fields("https://provider.example.test")).status ==
             200

    refute Relay.company_enabled?(c.server.relay)

    assert submit(c.server, "/company-sign-in/enabled", other_cookie, %{"enabled" => "yes"}).status ==
             403

    assert submit(c.server, "/company-sign-in/enabled", cookie, %{"enabled" => "yes"}).status ==
             200

    assert Relay.company_enabled?(c.server.relay)

    assert submit(c.server, "/company-sign-in", cookie, %{
             fields("https://provider.example.test")
             | "client_secret" => ""
           }).status == 200

    assert Relay.company_enabled?(c.server.relay)
    stop(c.server)
    restarted = start(c.path, c.person)
    on_exit(fn -> stop(restarted) end)
    assert Relay.company_enabled?(restarted.relay)
    cookie = sign_in(restarted, c.person, @key)

    assert submit(restarted, "/company-sign-in/enabled", cookie, %{"enabled" => "no"}).status ==
             200

    refute Relay.company_enabled?(restarted.relay)
  end

  test "settings reuse People administration, hide secrets and survive restart", c do
    %{server: server, person: person, other: other} = c
    cookie = sign_in(server, person, @key)
    other_cookie = sign_in(server, other, @other_key)
    assert call(server, :get, "/company-sign-in", cookie).status == 200
    assert call(server, :get, "/company-sign-in", other_cookie).status == 403
    assert call(server, :get, "/company-sign-in", nil).status == 303
    fields = fields("https://provider.example.test")
    assert submit(server, "/company-sign-in", cookie, fields).status == 200
    page = call(server, :get, "/company-sign-in", cookie).resp_body
    assert page =~ @origin <> "/company-sign-in/callback"
    assert page =~ "Morgan Example"
    assert page =~ "help@example.test"
    assert page =~ "A client secret is saved"
    refute page =~ "invented-secret"
    assert submit(server, "/company-sign-in", other_cookie, fields).status == 403

    assert :ok =
             DashboardBackend.set_administrator(
               server.backend,
               {%{person_id: person}, other, true}
             )

    assert call(server, :get, "/company-sign-in", other_cookie).status == 200

    assert :ok =
             DashboardBackend.set_administrator(
               server.backend,
               {%{person_id: person}, other, false}
             )

    assert call(server, :get, "/company-sign-in", other_cookie).status == 403

    assert {:ok, _} =
             DashboardBackend.company_save(
               server.backend,
               {%{person_id: person}, %{fields | "client_secret" => ""}}
             )

    assert {:ok, true} = Relay.people(server.relay, :administrator?, {person, person})
    stop(server)
    restarted = start(c.path, person)

    assert {:ok, saved} =
             DashboardBackend.company_settings(restarted.backend, %{person_id: person})

    assert saved["issuer"] == fields["issuer"] and saved["secret_saved"]
    refute Map.has_key?(saved, "client_secret")
    stop(restarted)
  end

  for public <- [false, true] do
    test "own provider test public=#{public} while off changes no person, binding, session or lock",
         c do
      public = unquote(public)
      certs = TLSFixtures.create!(server_san: "DNS:localhost")

      on_exit(fn ->
        File.rm_rf!(certs)
        :public_key.cacerts_clear()
      end)

      :ok = :public_key.cacerts_load(Path.join(certs, "ca.pem"))

      {:ok, provider} =
        Agent.start_link(fn ->
          %{
            issuer: nil,
            key: JOSE.JWK.generate_key({:rsa, 2048}),
            codes: %{},
            refuse: false,
            public: public
          }
        end)

      listener =
        start_supervised!(
          {Bandit,
           plug: {AttentionServer.CompanySetupTest.Provider, provider},
           scheme: :https,
           port: 0,
           ip: {127, 0, 0, 1},
           certfile: Path.join(certs, "server.pem"),
           keyfile: Path.join(certs, "server.key")}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(listener)
      issuer = "https://localhost:#{port}"
      Agent.update(provider, &%{&1 | issuer: issuer})
      assert {:ok, _} = Oidcc.ProviderConfiguration.load_configuration(issuer)
      cookie = sign_in(c.server, c.person, @key)
      settings = if public, do: %{fields(issuer) | "client_secret" => ""}, else: fields(issuer)
      assert submit(c.server, "/company-sign-in", cookie, settings).status == 200
      other_browser = sign_in(c.server, c.person, @key)

      assert :ok =
               DashboardBackend.set_administrator(
                 c.server.backend,
                 {%{person_id: c.person}, c.other, true}
               )

      other_admin_browser = sign_in(c.server, c.other, @other_key)
      before = account_state(c.server)

      for refused <- [false, true] do
        Agent.update(provider, &%{&1 | refuse: refused})
        response = submit(c.server, "/company-sign-in/test", cookie, %{"test" => "own_sign_in"})
        assert response.status == 303
        [url] = Plug.Conn.get_resp_header(response, "location")
        assert URI.parse(url).host == "localhost"
        authorize = Req.get!(url, redirect: false)
        callback = authorize.headers["location"] |> hd() |> URI.parse()

        for wrong_cookie <- [other_browser, other_admin_browser] do
          wrong_browser =
            call(c.server, :get, callback.path <> "?" <> callback.query, wrong_cookie)

          assert wrong_browser.resp_body =~ "did not succeed"
        end

        result = call(c.server, :get, callback.path <> "?" <> callback.query, cookie)
        assert result.status == 200
        assert result.resp_body =~ if(refused, do: "did not succeed", else: "test succeeded")
        refute result.resp_body =~ "invented-secret"
        assert account_state(c.server) == before
        replay = call(c.server, :get, callback.path <> "?" <> callback.query, cookie)
        assert replay.resp_body =~ "did not succeed"
      end

      # A designated administrator uses the actual action and completes only
      # their own test; the configured owner's session cannot take it over.
      Agent.update(provider, &%{&1 | refuse: false})

      started =
        submit(c.server, "/company-sign-in/test", other_admin_browser, %{"test" => "own_sign_in"})

      assert started.status == 303
      [url] = Plug.Conn.get_resp_header(started, "location")
      authorize = Req.get!(url, redirect: false)
      callback = authorize.headers["location"] |> hd() |> URI.parse()
      callback_path = callback.path <> "?" <> callback.query
      assert call(c.server, :get, callback_path, cookie).resp_body =~ "did not succeed"
      completed = call(c.server, :get, callback_path, other_admin_browser)
      assert completed.status == 200
      assert completed.resp_body =~ "test succeeded"
      assert account_state(c.server) == before

      assert call(c.server, :get, "/sign-in", nil).resp_body =~ "passkey"
      assert {:ok, methods} = Relay.native_sign_in_methods(c.server.relay)
      refute "company" in methods
      assert account_state(c.server) == before
    end
  end

  test "configured owner has optional setup with People off, Hosted gains no route", c do
    cookie = sign_in(c.server, c.person, @key)
    backend = %{c.server.backend | people: false}

    off = %{
      c.server
      | dashboard:
          DashboardReadHTTP.init(
            backend: {DashboardBackend, backend},
            skill_path: __ENV__.file,
            expected_origin: @origin
          )
    }

    assert call(off, :get, "/company-sign-in", cookie).status == 200
    assert call(off, :get, "/connections", cookie).resp_body =~ "/company-sign-in"

    hosted = %{
      c.server
      | dashboard:
          DashboardReadHTTP.init(
            backend: {DashboardBackend, c.server.backend},
            skill_path: __ENV__.file,
            expected_origin: @origin,
            hosted: true
          )
    }

    assert call(hosted, :get, "/company-sign-in", cookie).status == 404
    assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(c.server.relay, c.person, @key)
    assert is_binary(code)
  end

  test "a callback cannot resume where the pending test row is absent", c do
    cookie = sign_in(c.server, c.person, @key)
    owner = %{person_id: c.person}

    assert {:ok, _} =
             DashboardBackend.company_save(
               c.server.backend,
               {owner, fields("https://provider.example.test")}
             )

    stop(c.server)
    other_path = c.path <> ".other"
    File.cp!(c.path, other_path)
    original = start(c.path, c.person)
    other = start(other_path, c.person)

    on_exit(fn ->
      stop(original)
      stop(other)
    end)

    assert {:ok, pending} =
             Relay.company_setup(original.relay, {c.person, c.person}, :begin_test, cookie)

    before = account_state(other)

    callback =
      "/company-sign-in/callback?" <>
        URI.encode_query(%{"state" => pending["state"], "code" => "invented-code"})

    response = call(other, :get, callback, cookie)
    assert response.status == 200
    assert response.resp_body =~ "did not succeed"
    assert account_state(other) == before

    assert {:ok, _} =
             Relay.company_setup(
               original.relay,
               {c.person, c.person},
               :take_test,
               {cookie, pending["state"]}
             )
  end

  test "deleting an initiating administrator removes only their pending tests", c do
    owner = %{person_id: c.person}
    assert :ok = DashboardBackend.set_administrator(c.server.backend, {owner, c.other, true})
    other_cookie = sign_in(c.server, c.other, @other_key)
    owner_cookie = sign_in(c.server, c.person, @key)

    assert {:ok, _} =
             DashboardBackend.company_save(
               c.server.backend,
               {owner, fields("https://provider.example.test")}
             )

    assert {:ok, other_test} =
             Relay.company_setup(c.server.relay, {c.person, c.other}, :begin_test, other_cookie)

    assert {:ok, own_test} =
             Relay.company_setup(c.server.relay, {c.person, c.person}, :begin_test, owner_cookie)

    assert :ok = DashboardBackend.lock_person(c.server.backend, {owner, c.other})
    assert :ok = DashboardBackend.delete_person(c.server.backend, {owner, c.other})
    state = :sys.get_state(c.server.relay)

    assert {:ok, [[0]]} =
             RecordTable.select(
               state.store.db,
               "SELECT count(*) FROM harklight_company_tests WHERE state = ?",
               [other_test["state"]]
             )

    assert {:ok, [[1]]} =
             RecordTable.select(
               state.store.db,
               "SELECT count(*) FROM harklight_company_tests WHERE state = ?",
               [own_test["state"]]
             )

    assert {:ok, settings} = DashboardBackend.company_settings(c.server.backend, owner)
    assert settings["secret_saved"]
  end

  defp account_state(server) do
    state = :sys.get_state(server.relay)

    {state.store.engine,
     Enum.map(~w(harklight_people harklight_person_locks harklight_browser_sessions), fn table ->
       {:ok, rows} = RecordTable.select(state.store.db, "SELECT * FROM " <> table)
       rows
     end)}
  end

  defp fields(issuer),
    do: %{
      "issuer" => issuer,
      "client_id" => "fixture-client",
      "client_secret" => "invented-secret",
      "contact_name" => "Morgan Example",
      "contact_email" => "help@example.test"
    }

  defp start(path, person) do
    {:ok, relay} = Relay.start_link(store_path: path, sign_in_s1: true, dashboard_origin: @origin)
    {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: person,
      origin: @origin,
      people: true
    }

    dashboard =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: __ENV__.file,
        expected_origin: @origin
      )

    %{relay: relay, sessions: sessions, backend: backend, dashboard: dashboard}
  end

  defp stop(server) do
    if Process.alive?(server.sessions), do: GenServer.stop(server.sessions)
    if Process.alive?(server.relay), do: GenServer.stop(server.relay)
  end

  defp sign_in(server, person, key) do
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(server.relay, person, key)

    conn =
      Plug.Test.conn(:post, "/sign-in/code", JSON.encode!(%{"code" => code}))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    response = serve(server, conn)
    assert response.status == 200
    response.resp_cookies["__Host-harklight"].value
  end

  defp submit(server, path, cookie, fields) do
    conn =
      Plug.Test.conn(:post, path, URI.encode_query(fields))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=" <> cookie)

    serve(server, conn)
  end

  defp call(server, method, path, cookie) do
    conn = Plug.Test.conn(method, path)

    conn =
      if cookie,
        do: Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=" <> cookie),
        else: conn

    serve(server, conn)
  end

  defp serve(server, conn),
    do:
      conn |> Map.merge(%{scheme: :https, port: 443}) |> DashboardReadHTTP.call(server.dashboard)
end
