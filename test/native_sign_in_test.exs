defmodule AttentionServer.NativeSignInTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{BrowserAuth, DashboardBackend, DashboardBrowserSession, DashboardReadHTTP, DeviceProof, Engine, HostedRequests, JSON, Relay, Store}
  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Store.AuthSchema
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir

  @first_agent "/v2/onboarding/first-agent"

  test "Hosted first-agent binds a current native bearer and exchanges exact DTOs outside Relay",
       %{tmp_dir: dir} do
    socket_dir = Path.join(System.tmp_dir!(), "hl-first-agent-#{System.unique_integer([:positive])}")
    File.mkdir!(socket_dir)
    on_exit(fn -> File.rm_rf!(socket_dir) end)
    socket_path = Path.join(socket_dir, "receiver.sock")
    certs = AttentionServer.TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, join} =
      AttentionServer.GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(dir, "first-agent.sqlite3"),
        deployment_mode: :saas,
        sign_in_s1: true,
        dashboard_origin: "https://example.test",
        hosted_agent_connect_origin: "https://example.test",
        join_configuration: join,
        first_agent_socket: socket_path
      )

    {:ok, person} = Relay.hosted_account_create(relay, "fixture-account")
    {:ok, other} = Relay.hosted_account_create(relay, "other-fixture")
    origin = "https://example.test"
    {_browser, _dashboard, router} = local_routes(relay, nil, origin)
    issuer = HostedRequests.init(relay: relay)
    {bearer, device} = first_agent_bearer(dir, relay, person, router)
    {other_bearer, _} = first_agent_bearer(dir, relay, other, router)

    assert %{status: 401} = Router.call(Plug.Test.conn(:get, @first_agent), router)
    assert %{status: 401} = first_agent_request(router, :get, @first_agent, BrowserAuth.new_secret())
    assert %{status: 503} = first_agent_request(router, :get, @first_agent, bearer)

    for {method, path, body} <- [
          {:get, @first_agent <> "?account_ref=another", ""},
          {:get, @first_agent, ~s({"person_id":"other"})},
          {:post, @first_agent, ~s({"action":"dismissed","person_id":"other"})},
          {:post, @first_agent, ~s({"action":"opened","device_id":"other"})},
          {:post, @first_agent, ~s({"action":"opened","account_ref":"other"})},
          {:post, @first_agent, ~s({"action":"opened","action":"dismissed"})},
          {:post, @first_agent, ~s({"action":"ignored"})},
          {:post, @first_agent <> "?account_ref=other", ~s({"action":"opened"})}
        ] do
      assert %{status: 400} = first_agent_request(router, method, path, bearer, body)
    end

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :http_bin, ifaddr: {:local, socket_path}])

    read_binding = %{"operation" => "read", "account_ref" => "fixture-account", "person_id" => person}
    other_binding = %{read_binding | "account_ref" => "other-fixture", "person_id" => other}

    for {method, token, body, request, {private_status, response}, public_status} <- [
          {:get, bearer, "", read_binding, {200, ~s({"eligible":true})}, 200},
          {:get, other_bearer, "", other_binding, {200, ~s({"eligible":false})}, 200},
          {:post, bearer, ~s({"action":"opened"}),
           %{read_binding | "operation" => "record"} |> Map.put("action", "opened"), {204, ""}, 204},
          {:post, bearer, ~s({"action":"dismissed"}),
           %{read_binding | "operation" => "record"} |> Map.put("action", "dismissed"), {204, ""}, 204},
          {:get, bearer, "", read_binding, {403, ~s({"error":"forbidden"})}, 403},
          {:get, bearer, "", read_binding, {404, ~s({"error":"unsupported"})}, 404},
          {:get, bearer, "", read_binding, {503, ~s({"error":"unavailable"})}, 503},
          {:get, bearer, "", read_binding, {200, ~s({"eligible":"unknown"})}, 503},
          {:get, bearer, "", read_binding, {200, ~s({"eligible":true,"person_id":"extra"})}, 503}
        ] do
      receiver = Task.async(fn -> first_agent_receiver(listener, issuer, request, private_status, response) end)
      reply = first_agent_request(router, method, @first_agent, token, body)
      Task.await(receiver)
      assert reply.status == public_status
      assert Plug.Conn.get_resp_header(reply, "cache-control") == ["no-store"]
      if public_status in [200, 204], do: assert(reply.resp_body == response)
    end

    grant = post("/session-grants", %{
      "person_id" => person, "purpose" => "browser", "transaction" => "browser-transaction", "method" => "apple"
    }) |> HostedRequests.call(issuer)
    redeemed = post("/session-grants/redeem", Map.put(json(grant), "transaction", "browser-transaction"))
               |> HostedRequests.call(issuer)
    assert redeemed.status == 200
    [cookie_header] = Plug.Conn.get_resp_header(redeemed, "set-cookie")
    ["__Host-harklight=" <> cookie | _] = String.split(cookie_header, ";")

    assert %{status: 403} =
             Plug.Test.conn(:get, @first_agent)
             |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
             |> Router.call(router)

    ambiguous = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
    agent = AttentionServer.TLSFixtures.certificate_der!(certs, "a2")
    assert {:ok, _} = Relay.setup_device_certificate(relay, person, ambiguous)
    # The agent connects through Hosted's web sign-in.
    start = %{
      "request_id" => "00000000-0000-4000-8000-000000000002",
      "public_certificate" => :public_key.pem_encode([{:Certificate, agent, :not_encrypted}]),
      "label" => "Fixture Agent",
      "status_secret_hash" =>
        Base.encode16(:crypto.hash(:sha256, :crypto.strong_rand_bytes(32)), case: :lower)
    }

    assert {:ok, %{"approval_url" => url}} = Relay.hosted_agent_connect(relay, :start, start)
    ref = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    assert {:ok, %{"connection_id" => _}} =
             Relay.hosted_agent_connect(relay, :approve, %{
               "browser_attempt_ref" => ref,
               "person_id" => person
             })
    device_router = Router.init(relay: relay)

    for {der, status} <- [{ambiguous, 401}, {agent, 403}] do
      assert %{status: ^status} =
        Plug.Test.conn(:get, @first_agent)
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})
        |> Router.call(device_router)
    end

    grant = "00000000-0000-4000-8000-000000000001"
    provisioned = post("/connector-grants", %{"account_ref" => "fixture-account", "grant_id" => grant,
      "label" => "Fixture Connector"}) |> HostedRequests.call(issuer)
    assert provisioned.status == 200

    assert %{status: 403} =
             Plug.Test.conn(:get, @first_agent)
             |> Plug.Conn.put_req_header("harklight-connector-grant", grant)
             |> HostedRequests.call(issuer)

    assert :ok = Relay.revoke_device(relay, device)
    assert %{status: 401} = first_agent_request(router, :get, @first_agent, bearer)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
    :gen_tcp.close(listener)
  end

  test "standalone and unconfigured Hosted leave the first-agent route unsupported", %{tmp_dir: dir} do
    for mode <- [:self_hosted, :saas] do
      socket = if mode == :self_hosted, do: "/unused/first-agent.sock"
      {:ok, relay} =
        Relay.start_link(
          store_path: Path.join(dir, "#{mode}.sqlite3"),
          deployment_mode: mode,
          first_agent_socket: socket
        )

      certs = AttentionServer.TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      der = AttentionServer.TLSFixtures.certificate_der!(certs, "a1")
      {:ok, person} = Relay.operator_bootstrap(relay, AttentionServer.TLSFixtures.certificate_der!(certs, "a2"))
      assert {:ok, _} = Relay.setup_device_certificate(relay, person, der)

      assert %{status: 404} =
               Plug.Test.conn(:get, @first_agent)
               |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})
               |> Router.call(Router.init(relay: relay))
    end
  end

  defp first_agent_bearer(dir, relay, person, router) do
    verifier = BrowserAuth.new_secret()
    bearer = BrowserAuth.new_secret()
    session_hash = DeviceProof.digest(bearer)
    assert {:ok, transaction} = Relay.create_native_transaction(relay, DeviceProof.digest(verifier))
    assert {:ok, _} = Relay.authorize_hosted_native_transaction(relay, person, transaction, "google")
    {key, signature} = proof(dir, DeviceProof.sign_in_bytes(transaction, session_hash), transaction)

    signed_in =
      post("/v2/auth/sign-in", %{"transaction" => transaction, "verifier" => verifier,
        "public_key" => key, "session_hash" => session_hash, "signature" => signature, "label" => "Fixture phone"})
      |> Router.call(router)

    assert signed_in.status == 200
    assert %{"device_id" => device, "person_id" => ^person} = json(signed_in)
    {bearer, device}
  end

  defp first_agent_request(router, method, path, bearer, body \\ "") do
    Plug.Test.conn(method, path, body)
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Router.call(router)
  end

  defp first_agent_receiver(listener, issuer, binding, status, response) do
    {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    assert {:ok, {:http_request, :POST, {:abs_path, "/internal/first-agent/v1"}, {1, 1}}} =
             :gen_tcp.recv(socket, 0, 2_000)
    headers = first_agent_headers(socket, %{})
    assert %{"host" => "localhost", "content-type" => "application/json", "connection" => "close",
             "content-length" => length} = headers
    assert map_size(headers) == 5 and Map.has_key?(headers, "user-agent")
    :ok = :inet.setopts(socket, packet: :raw)
    assert {:ok, raw} = :gen_tcp.recv(socket, String.to_integer(length), 2_000)
    assert {:ok, ^binding} = JSON.decode_line(raw <> "\n")

    # Exercise the same Relay read that the Hosted receiver can call while
    # handling the native request. Doing the socket call in Relay would hang.
    history = Plug.Test.conn(:get, "/persons/#{binding["person_id"]}/agent-connected")
              |> HostedRequests.call(issuer)
    assert history.status == 200
    payload =
      if status == 204 do
        "HTTP/1.0 204 No Content\r\nConnection: close\r\n\r\n"
      else
        [
          "HTTP/1.0 #{status} Reply\r\nContent-Type: application/json\r\n",
          "Content-Length: #{byte_size(response)}\r\nConnection: close\r\n\r\n", response
        ]
      end

    assert :ok = :gen_tcp.send(socket, payload)
    :gen_tcp.close(socket)
  end

  defp first_agent_headers(socket, headers) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, {:http_header, _, name, _, value}} ->
        first_agent_headers(socket, Map.put(headers, String.downcase(to_string(name)), value))

      {:ok, :http_eoh} ->
        headers
    end
  end

  test "active self-hosted sign-in displays the signed-out status only on the signed-out landing",
       %{tmp_dir: dir} do
    origin = "https://local.example.test"
    path = Path.join(dir, "signed-out.sqlite3")
    {:ok, store} = Store.open_relay(path)
    assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(store.db)
    :ok = Store.close(store)

    {:ok, relay} = Relay.start_link(store_path: path, dashboard_origin: origin)
    {_browser, dashboard, _router} = local_routes(relay, nil, origin)

    for {path, status} <- [
          {"/sign-in", ""},
          {"/sign-in?signed_out=1", "You are signed out."}
        ] do
      request = %{Plug.Test.conn(:get, path) | scheme: :https, port: 443}
      response = DashboardReadHTTP.call(request, dashboard)

      assert response.status == 200
      assert response.resp_body =~ ~s(<p id="sign-in-status" role="status">#{status}</p>)
      assert response.resp_body =~ ~s(id="owner-code")
    end
  end

  test "Hosted native sign-in forwards the transaction to the issuer and keeps the browser overlap",
       %{tmp_dir: dir} do
    path = Path.join(dir, "hosted-entry.sqlite3")
    opts = [store_path: path, deployment_mode: :saas]
    issuer = "https://example.test/account/sign-in?source=server"
    {:ok, relay} = Relay.start_link(opts)
    transaction = BrowserAuth.new_secret()

    assert DashboardReadHTTP.call(hosted_entry(transaction), hosted_dashboard(relay, issuer)).status == 200
    :ok = GenServer.stop(relay)

    {:ok, db} = Sqlite3.open(path)
    assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(db)
    :ok = Sqlite3.close(db)

    {:ok, relay} = Relay.start_link(opts)
    {:ok, transaction} = Relay.create_native_transaction(relay, DeviceProof.digest(BrowserAuth.new_secret()))
    dashboard = hosted_dashboard(relay, issuer)
    redirect = DashboardReadHTTP.call(hosted_entry(transaction), dashboard)
    assert redirect.status == 303
    assert [location] = Plug.Conn.get_resp_header(redirect, "location")
    uri = URI.parse(location)
    assert uri.host == "example.test"
    assert uri.path == "/account/sign-in"

    assert URI.decode_query(uri.query) == %{
             "source" => "server",
             "return" => "app",
             "transaction" => transaction,
             "method" => "apple"
           }

    invalid = DashboardReadHTTP.call(hosted_entry("invalid"), dashboard)
    assert invalid.status == 200
    assert Plug.Conn.get_resp_header(invalid, "location") == []

    plain = %{Plug.Test.conn(:get, "/sign-in") | scheme: :https, port: 443}
    fragment_page = DashboardReadHTTP.call(plain, dashboard)
    assert fragment_page.status == 200
    assert fragment_page.resp_body =~ ~s(src="/sign-in.js")
  end

  test "Hosted phone links require SaaS, active S1 and their own flag", %{tmp_dir: dir} do
    for {mode, active, enabled} <- [
          {:saas, true, false},
          {:saas, false, true},
          {:self_hosted, true, true}
        ] do
      path = Path.join(dir, "#{mode}-#{active}.sqlite3")

      {:ok, relay} =
        Relay.start_link(
          store_path: path,
          deployment_mode: mode,
          sign_in_s1: active,
          hosted_phone_configure: enabled
        )

      issuer = HostedRequests.init(relay: relay)
      router = Router.init(relay: relay, auth: {:browser, nil, "https://example.test"})

      issued = post("/session-link-tokens", phone_profile("synthetic")) |> HostedRequests.call(issuer)
      assert issued.status == 404
      assert json(issued) == %{"error" => "not_found"}

      redeemed =
        post("/v2/auth/sign-in", %{"method" => "link_token", "token" => BrowserAuth.new_secret()})
        |> Router.call(router)
      assert redeemed.status == 404
      assert %{"error" => "not_found"} = json(redeemed)

      methods = Plug.Test.conn(:get, "/v2/auth/methods") |> Router.call(router)
      refute "link_token" in Map.get(json(methods), "methods", [])
    end
  end

  test "Hosted sign-in methods follow the configured list", %{tmp_dir: dir} do
    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(dir, "methods.sqlite3"),
        deployment_mode: :saas,
        sign_in_s1: true,
        hosted_phone_configure: true,
        hosted_sign_in_methods: ~w(apple email_code)
      )

    router = Router.init(relay: relay, auth: {:browser, nil, "https://example.test"})
    methods = Plug.Test.conn(:get, "/v2/auth/methods") |> Router.call(router)
    assert json(methods) == %{"methods" => ~w(apple email_code link_token)}
  end

  test "Hosted phone link proof creates one account-bound device and the session survives restart",
       %{tmp_dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, System.system_time(:millisecond))

    opts = [
      store_path: Path.join(dir, "phone-link.sqlite3"),
      deployment_mode: :saas,
      sign_in_s1: true,
      hosted_phone_configure: true,
      clock: fn -> :atomics.get(clock, 1) end
    ]

    {:ok, relay} = Relay.start_link(opts)
    {:ok, person} = Relay.hosted_account_create(relay, "phone-link-account")
    {:ok, other} = Relay.hosted_account_create(relay, "different-account")
    issuer = HostedRequests.init(relay: relay)
    router = Router.init(relay: relay, auth: {:browser, nil, "https://example.test"})
    methods = Plug.Test.conn(:get, "/v2/auth/methods") |> Router.call(router)
    assert json(methods) == %{"methods" => ~w(google apple email_code link_token)}

    denied = post("/session-link-tokens", phone_profile("unknown")) |> HostedRequests.call(issuer)
    assert denied.status == 404
    assert json(denied) == %{"error" => "unknown_person"}

    expired = phone_link_token(issuer, other)
    expired_request = phone_link_request(dir, expired, BrowserAuth.new_secret())
    :atomics.add(clock, 1, 600_000)
    assert_phone_error(router, expired_request, 401, "link_expired")

    token = phone_link_token(issuer, person)
    bearer = BrowserAuth.new_secret()
    request = phone_link_request(dir, token, bearer)

    assert_phone_error(router, Map.put(request, "verifier", BrowserAuth.new_secret()), 400, "invalid_field")
    assert_phone_error(router, %{request | "token" => BrowserAuth.new_secret()}, 401, "link_invalid")
    assert_phone_error(router, %{request | "session_hash" => DeviceProof.digest(BrowserAuth.new_secret())}, 401, "unauthorized")

    responses =
      1..2
      |> Task.async_stream(fn _ -> post("/v2/auth/sign-in", request) |> Router.call(router) end)
      |> Enum.map(fn {:ok, conn} -> conn end)
      |> Enum.sort_by(& &1.status)

    assert [success, replay] = responses
    assert success.status == 200

    assert %{
             "person_id" => ^person,
             "device_id" => device,
             "method" => "link_token",
             "duplicate" => false,
             "display_name" => "Sample Account",
             "email" => "sample@example.test"
           } = json(success)

    assert replay.status == 409
    assert %{"error" => "link_used", "retryable" => false} = json(replay)
    assert {:ok, %{device_id: ^device, person_id: ^person}} = Relay.native_session(relay, bearer)

    outstanding = phone_link_request(dir, phone_link_token(issuer, person), BrowserAuth.new_secret())
    :ok = GenServer.stop(relay)

    {:ok, restarted} = Relay.start_link(opts)
    router = Router.init(relay: restarted, auth: {:browser, nil, "https://example.test"})
    assert_phone_error(router, outstanding, 401, "link_invalid")
    assert_phone_error(router, request, 401, "link_invalid")
    assert {:ok, %{device_id: ^device, person_id: ^person}} = Relay.native_session(restarted, bearer)
  end

  test "native HTTP sign-in gives Hosted an hour pending and keeps authorization at ten minutes",
       %{tmp_dir: dir} do
    certs = AttentionServer.TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)

    for {mode, pending_minutes, authorization_status} <- [
          {:saas, 59, 200}, {:saas, 60, 401},
          {:self_hosted, 9, 200}, {:self_hosted, 11, 401}
        ] do
      clock = :atomics.new(1, [])
      :atomics.put(clock, 1, System.system_time(:millisecond))
      {:ok, relay} = Relay.start_link(
        store_path: Path.join(dir, "#{mode}-#{pending_minutes}.sqlite3"),
        deployment_mode: mode,
        sign_in_s1: true,
        clock: fn -> :atomics.get(clock, 1) end
      )

      {:ok, person} =
        if mode == :saas,
          do: Relay.hosted_account_create(relay, "native-window-fixture"),
          else: Relay.operator_bootstrap(relay, AttentionServer.TLSFixtures.certificate_der!(certs, "a1"))

      {_browser, dashboard, router} = local_routes(relay, person, "https://example.test")
      verifier = BrowserAuth.new_secret()
      transactions = for _ <- 1..2 do
        response = post("/v2/auth/transactions", %{"verifier_hash" => DeviceProof.digest(verifier)})
                   |> Router.call(router)
        assert response.status == 200
        json(response)["transaction"]
      end

      :atomics.add(clock, 1, pending_minutes * 60_000)
      for transaction <- transactions do
        authorized =
          if mode == :saas do
            post("/session-grants", %{"person_id" => person, "purpose" => "app",
              "transaction" => transaction, "method" => "google"})
            |> HostedRequests.call(HostedRequests.init(relay: relay))
          else
            owner = :sys.get_state(relay).store.engine.owners[person].key
            # Issue a fresh code so this checks the transaction's expiry, not the code's.
            assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(relay, person, owner)
            local_code_post(%{"code" => code, "transaction" => transaction})
            |> DashboardReadHTTP.call(dashboard)
          end
        assert authorized.status == authorization_status
      end

      for {transaction, elapsed, status} <- Enum.zip([transactions, [9, 1], [200, 401]]) do
        if authorization_status == 200, do: :atomics.add(clock, 1, elapsed * 60_000)
        hash = DeviceProof.digest(BrowserAuth.new_secret())
        {key, signature} = proof(dir, DeviceProof.sign_in_bytes(transaction, hash), transaction)
        redeemed = post("/v2/auth/sign-in", %{"transaction" => transaction, "verifier" => verifier,
          "public_key" => key, "session_hash" => hash, "signature" => signature, "label" => "Test phone"})
          |> Router.call(router)
        assert redeemed.status == if(authorization_status == 200, do: status, else: 401)
      end
      :ok = GenServer.stop(relay)
    end
  end

  for method <- ~w(google apple email_code passkey company) do
    test "native #{method} redemption binds verifier and proof and resumes the same device after restart",
         %{tmp_dir: dir} do
      method = unquote(method)
      path = Path.join(dir, "relay.sqlite3")
      opts = [store_path: path, deployment_mode: :saas]
      {:ok, relay} = Relay.start_link(opts)
      {:ok, person} = Relay.hosted_account_create(relay, "native-fixture")
      :ok = GenServer.stop(relay)

      {:ok, db} = Sqlite3.open(path)
      assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(db)
      :ok = Sqlite3.close(db)

      {:ok, relay} = Relay.start_link(opts)
      router = Router.init(relay: relay, auth: {:browser, nil, "https://example.test"})
      discovery = Plug.Test.conn(:get, "/v2/auth/methods") |> Router.call(router)
      assert discovery.status == 200
      assert json(discovery) == %{"methods" => ~w(google apple email_code)}

      verifier = BrowserAuth.new_secret()
      bearer = BrowserAuth.new_secret()

      started =
        post("/v2/auth/transactions", %{"verifier_hash" => DeviceProof.digest(verifier)})
        |> Router.call(router)

      assert started.status == 200
      assert %{"transaction" => transaction} = json(started)
      assert Plug.Conn.get_resp_header(started, "request-id") != []

      authorized =
        post("/session-grants", %{
          "person_id" => person,
          "purpose" => "app",
          "transaction" => transaction,
          "method" => method
        })
        |> HostedRequests.call(HostedRequests.init(relay: relay))

      assert authorized.status == 200
      assert json(authorized) == %{"transaction" => transaction}

      session_hash = DeviceProof.digest(bearer)
      {key, signature} = proof(dir, DeviceProof.sign_in_bytes(transaction, session_hash))

      request = %{
        "transaction" => transaction,
        "verifier" => verifier,
        "public_key" => key,
        "label" => "Test phone",
        "session_hash" => session_hash,
        "signature" => signature
      }

      assert post("/v2/auth/sign-in", %{request | "verifier" => BrowserAuth.new_secret()})
             |> Router.call(router)
             |> Map.fetch!(:status) == 401

      wrong_session = %{request | "session_hash" => DeviceProof.digest(BrowserAuth.new_secret())}
      refused = post("/v2/auth/sign-in", wrong_session) |> Router.call(router)
      assert refused.status == 401
      assert %{"error" => "unauthorized"} = json(refused)

      signed_in = post("/v2/auth/sign-in", request) |> Router.call(router)
      assert signed_in.status == 200
      assert %{"device_id" => device, "duplicate" => false, "person_id" => ^person, "method" => ^method} =
               json(signed_in)

      :ok = GenServer.stop(relay)
      {:ok, restarted} = Relay.start_link(opts)
      router = Router.init(relay: restarted, auth: {:browser, nil, "https://example.test"})
      replay = post("/v2/auth/sign-in", request) |> Router.call(router)
      assert replay.status == 200
      assert %{"device_id" => ^device, "duplicate" => true, "method" => ^method} = json(replay)

      request =
        Plug.Test.conn(:get, "/v2/me")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)

      assert Router.call(request, router).status == 200

      :sys.replace_state(restarted, fn state ->
        :ok = Sqlite3.execute(state.store.db, "ALTER TABLE harklight_device_sessions RENAME TO temporarily_hidden")
        state
      end)

      unavailable = Router.call(request, router)
      assert unavailable.status == 503
      assert %{"error" => "retry_later", "retryable" => true} = json(unavailable)

      :sys.replace_state(restarted, fn state ->
        :ok = Sqlite3.execute(state.store.db, "ALTER TABLE temporarily_hidden RENAME TO harklight_device_sessions")
        state
      end)

      assert Router.call(request, router).status == 200

      assert request
             |> Plug.Conn.put_req_header("cookie", "__Host-harklight=ambiguous")
             |> Router.call(router)
             |> Map.fetch!(:status) == 401

      devices =
        Plug.Test.conn(:get, "/v2/devices")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
        |> Router.call(router)

      assert %{"devices" => [%{"device_id" => ^device, "current" => true, "signed_in_at" => time}]} =
               json(devices)
      assert is_integer(time) and time > 0

      sign_out =
        Plug.Test.conn(:post, "/v2/auth/sign-out")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
        |> Router.call(router)

      assert sign_out.status == 204
      assert Router.call(request, router).status == 401
    end
  end


  test "pending replacement preserves its recipient and activation permanently ends certificate access",
       %{tmp_dir: dir} do
    path = Path.join(dir, "overlap.sqlite3")
    origin = "https://phone.example.test"
    opts = [store_path: path, deployment_mode: :self_hosted, dashboard_origin: origin]
    person = "operator-person"
    device = String.duplicate("a", 64)

    {:ok, initial} = Relay.start_link(opts)
    assert :ok = Relay.setup_person(initial, person)
    assert :ok = Relay.setup_device(initial, person, device)
    :ok = GenServer.stop(initial)

    {:ok, store} = Store.open_relay(path)
    assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(store.db, store.engine, [device])
    :ok = Store.close(store)

    {:ok, relay} = Relay.start_link(opts)
    legacy = %AttentionServer.ClientAPI.Principal{person: person, key: device, kind: :device}
    assert {:ok, ^person} = Relay.certificate_device_person(relay, device)
    assert {:ok, %{"features" => %{"auth_migration" => true}}} =
             AttentionServer.ClientAPI.Reads.me(relay, legacy)

    assert {:ok, %{"origin" => ^origin, "token" => first}} = Relay.migration_grant(relay, legacy)
    assert {:ok, %{"token" => replacement}} = Relay.migration_grant(relay, legacy)
    assert {:ok, %{"token" => unused}} = Relay.migration_grant(relay, legacy)

    bearer = BrowserAuth.new_secret()
    initial_hash = DeviceProof.digest(bearer)
    initial_request = migration_request(dir, first, initial_hash)
    assert {:ok, %{"device_id" => ^device, "duplicate" => false, "method" => nil}} =
             Relay.redeem_native_transaction(relay, initial_request)
    assert {:ok, %{pending: true}} = Relay.native_session(relay, bearer)
    assert {:ok, ^person} = Relay.certificate_device_person(relay, device)

    new_bearer = BrowserAuth.new_secret()
    new_hash = DeviceProof.digest(new_bearer)
    replacement_request = migration_request(dir, replacement, new_hash)
    unused_request = migration_request(dir, unused, DeviceProof.digest(BrowserAuth.new_secret()))
    assert {:ok, %{"device_id" => ^device, "duplicate" => false}} =
             Relay.redeem_native_transaction(relay, replacement_request)
    assert {:error, :unauthorized} = Relay.native_session(relay, bearer)
    assert {:ok, %{"device_id" => ^device, "duplicate" => true}} =
             Relay.redeem_native_transaction(relay, initial_request)

    router = Router.init(relay: relay, auth: {:browser, nil, origin})
    authenticated = fn conn -> Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> new_bearer) end
    assert post("/v2/auth/sign-out", %{}) |> authenticated.() |> Router.call(router) |> Map.fetch!(:status) == 403

    wrong_signature = sign(dir, DeviceProof.activation_bytes(initial_hash), replacement)
    refused = post("/v2/auth/migration-complete", %{"signature" => wrong_signature}) |> authenticated.()
    refused_log = ExUnit.CaptureLog.capture_log(fn -> send(self(), {:refused, Router.call(refused, router)}) end)
    assert_receive {:refused, %{status: 401} = refused_response}
    assert [line] = auth_log_lines(refused_log)
    assert line =~ "cause=migration_activation_unauthorized outcome=unauthorized"
    assert line =~ "device_key_fingerprint=#{String.slice(device, 0, 12)}"
    assert line =~ "request_id=#{refused_response.assigns.client_api_request_id}"
    refute refused_log =~ device
    refute refused_log =~ new_bearer
    refute refused_log =~ wrong_signature
    assert {:ok, %{pending: true}} = Relay.native_session(relay, new_bearer)

    signature = sign(dir, DeviceProof.activation_bytes(new_hash), replacement)
    complete = post("/v2/auth/migration-complete", %{"signature" => signature}) |> authenticated.()
    complete_log = ExUnit.CaptureLog.capture_log(fn -> send(self(), {:complete, Router.call(complete, router)}) end)
    assert_receive {:complete, %{status: 204}}
    assert auth_log_lines(complete_log) == []
    assert Router.call(complete, router).status == 204
    assert {:ok, %{pending: false}} = Relay.native_session(relay, new_bearer)
    assert {:error, :unauthorized} = Relay.certificate_device_person(relay, device)
    assert {:error, :already_migrated} = Relay.redeem_native_transaction(relay, unused_request)
  end

  test "late RSA proof replaces the certificate of an off-roster recipient with sender grants",
       %{tmp_dir: dir} do
    origin = "https://local.example.test"
    path = Path.join(dir, "local.sqlite3")
    opts = [store_path: path, deployment_mode: :self_hosted, dashboard_origin: origin]
    person = "00000000-0000-4000-8000-000000000001"
    owner = String.duplicate("a", 64)
    other_sender = String.duplicate("f", 64)
    private = Path.join(dir, "legacy.pem")
    public = Path.join(dir, "legacy.der")
    assert {_, 0} = System.cmd("openssl", ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", private], stderr_to_stdout: true)
    assert {_, 0} = System.cmd("openssl", ["pkey", "-in", private, "-pubout", "-outform", "DER", "-out", public])
    der = File.read!(public)
    device = DeviceProof.digest(der)

    {:ok, store} = Store.open_relay(path)
    store = Store.track_relay_writes(store)
    {:ok, engine} = Engine.operator_bootstrap(store.engine, person, owner)
    {:ok, engine} = Engine.setup_device(engine, person, device)
    {:ok, engine} = Engine.setup_device(engine, person, other_sender)
    {:ok, engine} = Engine.setup_sender(engine, device, "app:fixture")
    {:ok, engine} = Engine.setup_sender(engine, other_sender, "app:fixture")
    {:ok, store} = Store.commit(store, engine, %{person: person, actor: owner, action: "fixture"})
    assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(store.db, store.engine, [])
    :ok = Store.close(store)

    {:ok, relay} = Relay.start_link(opts)
    {browser, dashboard, router} = local_routes(relay, person, origin)
    assert {:ok, ^person} = Relay.certificate_device_person(relay, device)

    assert {:ok, %{"code" => browser_code}} = Relay.owner_sign_in_code(relay, person, owner)
    browser_request =
      local_code_post(%{"code" => browser_code})
      |> Plug.Conn.put_req_header("origin", origin)

    signed_in = DashboardReadHTTP.call(browser_request, dashboard)
    assert signed_in.status == 200
    assert json(signed_in) == %{"method" => "owner_code"}
    assert signed_in.resp_cookies["__Host-harklight"].http_only
    assert DashboardReadHTTP.call(browser_request, dashboard).status == 401

    {request, bearer} = late_request(relay, dashboard, dir, person, owner, device, der)
    result = post("/v2/auth/sign-in", request) |> Router.call(router)
    assert result.status == 200
    assert %{"old_device" => "attached", "device_id" => ^device, "duplicate" => false} = json(result)
    retry = post("/v2/auth/sign-in", request) |> Router.call(router)
    assert %{"old_device" => "attached", "device_id" => ^device, "duplicate" => true} = json(retry)
    assert {:error, :unauthorized} = Relay.certificate_device_person(relay, device)

    :ok = GenServer.stop(browser)
    :ok = GenServer.stop(relay)
    {:ok, relay} = Relay.start_link(opts)
    {_browser, dashboard, router} = local_routes(relay, person, origin)
    assert {:error, :unauthorized} = Relay.certificate_device_person(relay, device)
    assert {:ok, ^person} = Relay.certificate_device_person(relay, other_sender)

    device_request =
      Plug.Test.conn(:get, "/v2/me")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)

    assert Router.call(device_request, router).status == 200
    cookie = signed_in.resp_cookies["__Host-harklight"].value

    remove =
      Plug.Test.conn(:post, "/devices/remove/" <> device, "confirm=remove")
      |> Map.put(:scheme, :https)
      |> Map.put(:port, 443)
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> Plug.Conn.put_req_header("origin", origin)
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=" <> cookie)
      |> DashboardReadHTTP.call(dashboard)

    assert remove.status == 303
    assert Router.call(device_request, router).status == 401
    assert {:error, :unauthorized} = Relay.certificate_device_person(relay, device)

    {removed, _bearer} = late_request(relay, dashboard, dir, person, owner, device, der)
    response = post("/v2/auth/sign-in", removed) |> Router.call(router)
    assert %{"old_device" => "removed", "device_id" => replacement} = json(response)
    refute replacement == device

    {unknown, _bearer} = late_request(relay, dashboard, dir, person, owner, device, der)
    unknown = put_in(unknown["old_proof"]["signature"], BrowserAuth.new_secret())
    response = post("/v2/auth/sign-in", unknown) |> Router.call(router)
    assert %{"old_device" => "unknown", "device_id" => fresh} = json(response)
    refute fresh in [device, replacement]
  end

  defp local_routes(relay, person, origin) do
    {:ok, browser} = DashboardBrowserSession.start_link(relay: relay)
    backend = {DashboardBackend, %DashboardBackend{relay: relay, sessions: browser, configured_owner_person: person}}

    dashboard =
      DashboardReadHTTP.init(backend: backend, skill_path: __ENV__.file, expected_origin: origin)

    {browser, dashboard, Router.init(relay: relay, auth: {:browser, backend, origin})}
  end

  defp hosted_dashboard(relay, issuer) do
    DashboardReadHTTP.init(
      backend: {DashboardBackend, %DashboardBackend{relay: relay}},
      skill_path: __ENV__.file,
      expected_origin: "https://example.test",
      hosted: true,
      hosted_addresses: %{sign_in: issuer}
    )
  end

  defp hosted_entry(transaction) do
    query = URI.encode_query(%{"return" => "app", "transaction" => transaction, "method" => "apple"})
    %{Plug.Test.conn(:get, "/sign-in?" <> query) | scheme: :https, port: 443}
  end

  defp late_request(relay, dashboard, dir, person, owner, device, der) do
    verifier = BrowserAuth.new_secret()
    bearer = BrowserAuth.new_secret()
    hash = DeviceProof.digest(bearer)
    assert {:ok, transaction} = Relay.create_native_transaction(relay, DeviceProof.digest(verifier))
    assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(relay, person, owner)
    direct = local_code_post(%{"code" => code, "transaction" => transaction})
    assert DashboardReadHTTP.call(direct, dashboard).status == 200
    assert DashboardReadHTTP.call(direct, dashboard).status == 401

    bytes = DeviceProof.sign_in_bytes(transaction, hash)
    {key, signature} = proof(dir, bytes)
    old = %{"device_id" => device, "public_key" => Base.url_encode64(der, padding: false),
            "signature" => sign(dir, bytes, "legacy")}
    {%{"transaction" => transaction, "verifier" => verifier, "public_key" => key,
       "session_hash" => hash, "signature" => signature, "label" => "Test phone",
       "old_proof" => old}, bearer}
  end

  defp local_code_post(body) do
    post("/sign-in/code", body)
    |> Map.put(:scheme, :https)
    |> Map.put(:port, 443)
    |> Plug.Conn.put_req_header("content-type", "application/json")
  end

  defp phone_profile(person),
    do: %{"person_id" => person, "display_name" => "Sample Account", "email" => "sample@example.test"}

  defp phone_link_token(issuer, person) do
    response = post("/session-link-tokens", phone_profile(person)) |> HostedRequests.call(issuer)
    assert response.status == 200
    assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
    assert %{"token" => token} = json(response)
    assert DeviceProof.secret?(token)
    token
  end

  defp phone_link_request(dir, token, bearer) do
    request = migration_request(dir, token, DeviceProof.digest(bearer))
    Map.put(request, "method", "link_token")
  end

  defp assert_phone_error(router, request, status, token) do
    response = post("/v2/auth/sign-in", request) |> Router.call(router)
    assert response.status == status
    assert %{"error" => ^token, "retryable" => false} = json(response)
  end

  defp migration_request(dir, token, hash) do
    {key, signature} = proof(dir, DeviceProof.sign_in_bytes(token, hash), token)

    %{
      "token" => token,
      "public_key" => key,
      "label" => "Test phone",
      "session_hash" => hash,
      "signature" => signature
    }
  end

  defp proof(dir, bytes, id \\ "native") do
    private = Path.join(dir, id <> ".pem")
    public = Path.join(dir, id <> ".public.der")
    assert {_, 0} = System.cmd("openssl", ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", private])
    assert {_, 0} = System.cmd("openssl", ["pkey", "-in", private, "-pubout", "-outform", "DER", "-out", public])
    {Base.url_encode64(File.read!(public), padding: false), sign(dir, bytes, id)}
  end

  defp sign(dir, bytes, id) do
    private = Path.join(dir, id <> ".pem")
    input = Path.join(dir, id <> ".input")
    signature = Path.join(dir, id <> ".signature.der")
    File.write!(input, bytes)
    assert {_, 0} = System.cmd("openssl", ["dgst", "-sha256", "-sign", private, "-out", signature, input])
    Base.url_encode64(File.read!(signature), padding: false)
  end

  defp post(path, body), do: Plug.Test.conn(:post, path, JSON.encode!(body))

  defp auth_log_lines(log) do
    log
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "event=harklight_failure operation=client_api_auth"))
  end

  defp json(conn) do
    {:ok, value} = JSON.decode_line(conn.resp_body <> "\n")
    value
  end
end
