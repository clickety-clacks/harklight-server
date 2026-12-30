defmodule AttentionServer.ClientAPIListenerTest do
  # Client API v2 listener, router and authenticators (spec §2 and §6).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AttentionServer.{
    APNS,
    ClientAPI,
    ClientAPIFeedClient,
    ClientAPISchema,
    DashboardBrowserSession,
    DashboardHTTPS,
    DeviceIdentity,
    GuidedJoin,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Idempotency

  @progress_t0 1_795_507_200_000
  @progress_session "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @day 86_400_000

  defmodule TestRoutes do
    @behaviour AttentionServer.ClientAPI.Routes

    alias AttentionServer.ClientAPI.{Context, Errors}

    @impl true
    def routes do
      [
        {"GET", ["whoami"], :whoami},
        {"GET", ["me"], :whoami},
        {"POST", ["echo", :id], :echo},
        {"GET", ["boom"], :boom},
        {"GET", ["bad", :thing], :bad_field},
        {"GET", ["held"], :held},
        {"GET", ["held-stream"], :held, stream: true},
        {"GET", ["closing"], :closing, stream: true}
      ]
    end

    # Waits for the change log's closing notice for this principal, as a feed does.
    def closing(conn, %Context{principal: principal}) do
      :ok = AttentionServer.ChangeLog.subscribe_closing(principal)
      send(:persistent_term.get({__MODULE__, :test}), {:closing_subscribed, self()})

      receive do
        {:client_closing, _scope, reason} ->
          Errors.send_json(conn, 200, %{"reason" => Atom.to_string(reason)})
      after
        3_000 -> Errors.send_json(conn, 200, %{"reason" => "none"})
      end
    end

    def whoami(conn, %Context{principal: principal, request_id: request_id}) do
      Errors.send_json(conn, 200, %{
        "person" => principal.person,
        "kind" => Atom.to_string(principal.kind),
        "request_id" => request_id
      })
    end

    def echo(conn, %Context{params: %{id: id}}), do: Errors.send_json(conn, 200, %{"id" => id})

    def boom(_conn, _ctx), do: raise("handler defect")

    # A handler naming the offending member by its route capture (an atom).
    def bad_field(conn, %Context{params: params}) do
      [field] = Map.keys(params)
      Errors.send_error(conn, "invalid_field", field: field)
    end

    # Holds its slot until the test releases it.
    def held(conn, _ctx) do
      send(:persistent_term.get({__MODULE__, :test}), {:held, self()})

      receive do
        :release -> Errors.send_json(conn, 200, %{})
      after
        5_000 -> Errors.send_json(conn, 200, %{})
      end
    end
  end

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir =
      Path.join(System.tmp_dir!(), "harklight-client-api-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    :persistent_term.put({TestRoutes, :test}, self())
    on_exit(fn -> :persistent_term.erase({TestRoutes, :test}) end)
    %{dir: dir, certs: certs}
  end

  defp device_relay(%{dir: dir, certs: certs}) do
    relay =
      start_supervised!(
        {Relay, store_path: Path.join(dir, "relay.sqlite3"), enrollment_fixture_mode: true},
        restart: :temporary
      )

    assert :ok = Relay.setup_person(relay, "A")
    assert :ok = Relay.setup_person(relay, "B")

    keys =
      Map.new(~w(a1 b1), fn name ->
        person = if name == "b1", do: "B", else: "A"

        assert {:ok, key} =
                 Relay.setup_device_certificate(
                   relay,
                   person,
                   TLSFixtures.certificate_der!(certs, name)
                 )

        {name, key}
      end)

    {relay, keys}
  end

  defp device_listener(relay, certs, extra \\ []) do
    listener =
      start_supervised!(
        {ClientAPI.Listener,
         [
           relay: relay,
           certfile: Path.join(certs, "server.pem"),
           keyfile: Path.join(certs, "server.key"),
           cacertfile: Path.join(certs, "ca.pem"),
           routes: [TestRoutes]
         ] ++ extra},
        id: make_ref()
      )

    ClientAPI.Listener.port(listener)
  end

  describe "device listener" do
    setup ctx do
      {relay, keys} = device_relay(ctx)
      %{relay: relay, keys: keys, port: device_listener(relay, ctx.certs)}
    end

    test "serves /v2 over HTTP/2 through ALPN and over HTTP/1.1 to an enrolled device", ctx do
      for protocol <- [:http2, :http1] do
        assert {:ok, conn} = device_connect(ctx, "a1", protocol)
        assert Mint.HTTP.protocol(conn) == protocol
        assert {:ok, conn, response} = request(conn, "GET", "/v2/whoami")
        assert response.status == 200
        body = json(response)
        assert body["person"] == "A"
        assert body["kind"] == "device"
        assert [request_id] = header(response, "request-id")
        assert body["request_id"] == request_id
        Mint.HTTP.close(conn)
      end

      assert {:ok, conn} = device_connect(ctx, "b1", :http2)
      assert {:ok, _conn, response} = request(conn, "GET", "/v2/whoami")
      assert json(response)["person"] == "B"
    end

    test "unknown and non-/v2 paths answer the not_found envelope with Request-Id", ctx do
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)

      paths = [{"GET", "/v2/nothing"}, {"POST", "/v2/whoami"}, {"GET", "/relay"}]

      conn =
        Enum.reduce(paths, conn, fn {method, path}, conn ->
          assert {:ok, conn, response} = request(conn, method, path)
          assert response.status == 404
          assert [request_id] = header(response, "request-id")

          assert json(response) == %{
                   "error" => "not_found",
                   "retryable" => false,
                   "request_id" => request_id
                 }

          conn
        end)

      assert {:ok, _conn, response} = request(conn, "POST", "/v2/echo/a%2Fb")
      assert json(response) == %{"id" => "a/b"}
    end

    test "every response carries a distinct Request-Id", ctx do
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      assert {:ok, conn, first} = request(conn, "GET", "/v2/whoami")
      assert {:ok, _conn, second} = request(conn, "GET", "/v2/nothing")
      assert [a] = header(first, "request-id")
      assert [b] = header(second, "request-id")
      assert a != b
      assert byte_size(a) <= 128
    end

    test "an unenrolled device certificate fails at the TLS handshake", ctx do
      TLSFixtures.make_self_signed_client!(ctx.certs, "never-enrolled")
      assert tls_refused?(ctx, "never-enrolled")
    end

    test "a CA-issued certificate with no enrollment gets 401 and no data", ctx do
      assert {:ok, conn} = device_connect(ctx, "unknown", :http1)
      assert {:ok, _conn, response} = request(conn, "GET", "/v2/whoami")
      assert response.status == 401
      assert %{"error" => "unauthorized", "retryable" => false} = json(response)
      assert header(response, "connection") == ["close"]
    end

    test "revoke ends requests: open connections are refused and new ones fail TLS", ctx do
      for protocol <- [:http2, :http1] do
        {relay, keys} = {ctx.relay, ctx.keys}
        assert :ok = Relay.setup_person(relay, "R#{protocol}")
        name = "revoked-#{protocol}"
        TLSFixtures.make_self_signed_client!(ctx.certs, name)

        assert {:ok, key} =
                 Relay.setup_device_certificate(
                   relay,
                   "R#{protocol}",
                   TLSFixtures.certificate_der!(ctx.certs, name)
                 )

        assert {:ok, conn} = device_connect(ctx, name, protocol)
        assert {:ok, conn, response} = request(conn, "GET", "/v2/whoami")
        assert response.status == 200

        assert :ok = Relay.revoke_device(relay, key)

        assert {:ok, _conn, response} = request(conn, "GET", "/v2/whoami")
        assert response.status == 401
        assert %{"error" => "unauthorized", "retryable" => false} = json(response)
        if protocol == :http1, do: assert(header(response, "connection") == ["close"])

        assert tls_refused?(ctx, name)
        # Another device of another person is unaffected.
        assert {:ok, other} = device_connect(ctx, "a1", protocol)
        assert {:ok, _other, %{status: 200}} = request(other, "GET", "/v2/whoami")
        assert keys["a1"] != key
      end
    end

    test "a paused account gets 403 account_paused on every request except GET /v2/me", ctx do
      assert {:ok, person} = Relay.hosted_account_create(ctx.relay, "acct-paused")
      TLSFixtures.make_self_signed_client!(ctx.certs, "paused-device")

      assert {:ok, _key} =
               Relay.setup_device_certificate(
                 ctx.relay,
                 person,
                 TLSFixtures.certificate_der!(ctx.certs, "paused-device")
               )

      assert {:ok, conn} = device_connect(ctx, "paused-device", :http2)
      assert {:ok, conn, %{status: 200}} = request(conn, "GET", "/v2/whoami")
      assert {:ok, _} = Relay.hosted_delivery_state(ctx.relay, person, "STOPPED")

      refused = [
        {"GET", "/v2/whoami"},
        {"POST", "/v2/echo/x"},
        {"GET", "/v2/nothing"},
        {"POST", "/v2/me"},
        {"GET", "/v2/me/more"}
      ]

      conn =
        Enum.reduce(refused, conn, fn {method, path}, conn ->
          assert {:ok, conn, response} = request(conn, method, path)
          assert response.status == 403
          assert [request_id] = header(response, "request-id")

          assert json(response) == %{
                   "error" => "account_paused",
                   "retryable" => false,
                   "request_id" => request_id
                 }

          conn
        end)

      assert {:ok, conn, response} = request(conn, "GET", "/v2/me")
      assert response.status == 200
      assert json(response)["person"] == person

      # Another account is unaffected.
      assert {:ok, other} = device_connect(ctx, "a1", :http2)
      assert {:ok, _other, %{status: 200}} = request(other, "GET", "/v2/whoami")

      assert {:ok, _} = Relay.hosted_delivery_state(ctx.relay, person, "RESTORED")
      assert {:ok, _conn, %{status: 200}} = request(conn, "GET", "/v2/whoami")
    end

    test "an error naming its field by atom answers 400 with that field", ctx do
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      assert {:ok, _conn, response} = request(conn, "GET", "/v2/bad/x")
      assert response.status == 400

      assert %{"error" => "invalid_field", "field" => "thing", "retryable" => false} =
               json(response)
    end

    test "a handler defect answers 500 with a non-retryable token", ctx do
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)

      log =
        capture_log(fn ->
          assert {:ok, _conn, response} = request(conn, "GET", "/v2/boom")
          send(self(), {:response, response})
        end)

      assert_received {:response, response}
      assert response.status == 500
      assert header(response, "retry-after") == []
      assert [request_id] = header(response, "request-id")

      assert %{"error" => "internal_error", "retryable" => false, "request_id" => ^request_id} =
               json(response)

      # One failure event names the exception and where it was raised, but not its message.
      assert [line] =
               log
               |> String.split("\n")
               |> Enum.filter(&(&1 =~ "event=harklight_projection_failure"))

      assert line =~ "event=harklight_projection_failure request_id=#{request_id}"
      assert line =~ "cause=runtime_error exception=RuntimeError stacktrace="
      assert line =~ "test/client_api_listener_test.exs:"
      assert line =~ "TestRoutes.boom/2"
      assert line =~ "lib/attention_server/client_api/router.ex:"
      refute log =~ "handler defect"
    end
  end

  test "under load the router answers 503 retry_later; streams are not counted", ctx do
    {relay, _keys} = device_relay(ctx)
    port = device_listener(relay, ctx.certs, max_in_flight: 1)
    ctx = Map.put(ctx, :port, port)

    assert {:ok, holder} = device_connect(ctx, "a1", :http2)
    assert {:ok, holder, held_ref} = Mint.HTTP.request(holder, "GET", "/v2/held", [], nil)
    assert_receive {:held, held}, 5_000

    assert {:ok, conn} = device_connect(ctx, "a1", :http2)
    assert {:ok, conn, response} = request(conn, "GET", "/v2/whoami")
    assert response.status == 503
    assert header(response, "retry-after") == ["1"]
    assert %{"error" => "retry_later", "retryable" => true} = json(response)

    # The limit is counted before authentication and routing, so a saturated
    # server sheds every request before it reaches the Relay: with the Relay
    # suspended, authenticating would block, so only an early limit answers.
    :ok = :sys.suspend(relay)

    conn =
      try do
        Enum.reduce(["/v2/whoami", "/v2/nothing"], conn, fn path, conn ->
          assert {:ok, conn, response} = request(conn, "GET", path)
          assert response.status == 503
          assert %{"error" => "retry_later"} = json(response)
          conn
        end)
      after
        :ok = :sys.resume(relay)
      end

    # A stream route does not take a slot.
    assert {:ok, conn, stream_ref} = Mint.HTTP.request(conn, "GET", "/v2/held-stream", [], nil)
    assert_receive {:held, stream}, 5_000
    send(stream, :release)
    assert {:ok, conn, %{status: 200}} = collect(conn, stream_ref, %{})

    send(held, :release)
    assert {:ok, _holder, %{status: 200}} = collect(holder, held_ref, %{})
    assert {:ok, _conn, %{status: 200}} = request(conn, "GET", "/v2/whoami")
  end

  describe "web origin" do
    setup ctx do
      web_origin(ctx, [])
    end

    test "browser and device resolve the same person for the same account", ctx do
      device_port = device_listener(ctx.relay, ctx.certs)
      assert {:ok, device} = device_connect(Map.put(ctx, :port, device_port), "a2", :http2)
      assert {:ok, _device, device_response} = request(device, "GET", "/v2/whoami")
      assert device_response.status == 200

      assert {:ok, browser} = browser_connect(ctx, :http2)
      assert Mint.HTTP.protocol(browser) == :http2

      assert {:ok, _browser, browser_response} =
               request(browser, "GET", "/v2/whoami", [{"cookie", cookie(ctx.cookie)}])

      assert browser_response.status == 200
      assert [_] = header(browser_response, "request-id")
      assert json(browser_response)["kind"] == "browser"
      assert json(device_response)["kind"] == "device"
      assert json(browser_response)["person"] == json(device_response)["person"]
      assert json(browser_response)["person"] == ctx.person
    end

    test "a signed-out browser gets 401 JSON on every /v2 path, never a redirect", ctx do
      assert {:ok, conn} = browser_connect(ctx, :http2)

      requests = [
        {"GET", "/v2/whoami", []},
        {"GET", "/v2/nothing", []},
        {"POST", "/v2/echo/x", [{"origin", ctx.origin}]},
        {"GET", "/v2/whoami", [{"cookie", cookie("not-a-session")}]},
        {"PUT", "/v2/settings/priority-levels", [{"cookie", cookie("not-a-session")}]}
      ]

      Enum.reduce(requests, conn, fn {method, path, headers}, conn ->
        assert {:ok, conn, response} = request(conn, method, path, headers)
        assert response.status == 401
        assert header(response, "location") == []
        assert [request_id] = header(response, "request-id")
        assert [content_type] = header(response, "content-type")
        assert content_type =~ "application/json"

        assert json(response) == %{
                 "error" => "unauthorized",
                 "retryable" => false,
                 "request_id" => request_id
               }

        conn
      end)
    end

    test "browser writes need the exact web origin", ctx do
      assert {:ok, conn} = browser_connect(ctx, :http2)
      cookie = {"cookie", cookie(ctx.cookie)}

      refused = [[], [{"origin", "https://evil.test"}], [{"origin", ctx.origin <> "/"}]]

      conn =
        Enum.reduce(refused, conn, fn headers, conn ->
          assert {:ok, conn, response} = request(conn, "POST", "/v2/echo/x", [cookie | headers])
          assert response.status == 403
          assert %{"error" => "forbidden", "retryable" => false} = json(response)
          conn
        end)

      assert {:ok, conn, response} =
               request(conn, "POST", "/v2/echo/x", [cookie, {"origin", ctx.origin}])

      assert response.status == 200
      # Reads carry no origin requirement.
      assert {:ok, _conn, %{status: 200}} = request(conn, "GET", "/v2/whoami", [cookie])
    end

    test "signing out sends the closing notice to that browser's open requests", ctx do
      assert {:ok, conn} = browser_connect(ctx, :http2)
      headers = [{"cookie", cookie(ctx.cookie)}]
      assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/v2/closing", headers, nil)
      assert_receive {:closing_subscribed, _pid}, 5_000

      DashboardBrowserSession.end_session(ctx.sessions, ctx.cookie)

      assert {:ok, _conn, response} = collect(conn, ref, %{headers: [], body: ""})
      assert response.status == 200
      assert json(response) == %{"reason" => "revoked"}
    end

    test "signing out ends the browser's /v2 access", ctx do
      assert {:ok, conn} = browser_connect(ctx, :http2)
      cookie = {"cookie", cookie(ctx.cookie)}
      assert {:ok, conn, %{status: 200}} = request(conn, "GET", "/v2/whoami", [cookie])
      DashboardBrowserSession.end_session(ctx.sessions, ctx.cookie)
      assert {:ok, _conn, response} = request(conn, "GET", "/v2/whoami", [cookie])
      assert response.status == 401
      assert %{"error" => "unauthorized"} = json(response)
    end

    test "the dashboard is still served beside /v2", ctx do
      assert {:ok, conn} = browser_connect(ctx, :http1)
      assert {:ok, _conn, response} = request(conn, "GET", "/sign-in")
      assert response.status == 200
      assert header(response, "request-id") == []
    end
  end

  describe "account search and retraction on the device port" do
    test "a historical registered-agent row cannot authenticate on /v2", ctx do
      server = start_supervised!({Server, Keyword.put(server_opts(ctx), :agent_fixture_mode, true)})
      relay = Server.relay(server)
      owner_der = TLSFixtures.certificate_der!(ctx.certs, "a1")
      assert {:ok, person} = Relay.operator_bootstrap(relay, owner_der)
      TLSFixtures.make_self_signed_client!(ctx.certs, "historical-agent")

      assert {:ok, agent} =
               DeviceIdentity.from_certificate(
                 TLSFixtures.certificate_der!(ctx.certs, "historical-agent")
               )

      assert :ok =
               Relay.setup_agent_fixture(
                 relay,
                 person,
                 "00000000-0000-4000-8000-000000000001",
                 agent,
                 ["app:example"]
               )

      assert tls_refused?(Map.put(ctx, :port, Server.port(server)), "historical-agent")
    end

    test "Hosted accounts isolate account search, item read and retraction", ctx do
      server = start_supervised!({Server, server_opts(ctx)})
      relay = Server.relay(server)
      assert {:ok, alpha} = Relay.hosted_account_create(relay, "synthetic-alpha")
      assert {:ok, beta} = Relay.hosted_account_create(relay, "synthetic-beta")
      assert :ok = Relay.setup_device(relay, alpha, "fixture-origin")
      forward_granted_fixture(relay, "app:example", "alpha-id", 1)

      for {name, person} <- [{"a2", alpha}, {"b1", beta}] do
        assert {:ok, _} =
                 Relay.setup_device_certificate(
                   relay,
                   person,
                   TLSFixtures.certificate_der!(ctx.certs, name)
                 )
      end

      ctx = Map.put(ctx, :port, Server.port(server))
      assert {:ok, reader} = device_connect(ctx, "a2", :http2)
      assert {:ok, stranger} = device_connect(ctx, "b1", :http2)
      search = "/v2/search?message_id=alpha-id"
      assert {:ok, reader, %{status: 200} = own} = request(reader, "GET", search)
      assert {"harklight-account-search", "1"} in own.headers
      assert %{"items" => [%{"item_id" => id, "seen" => false}]} = json(own)
      assert {:ok, stranger, %{status: 200} = empty} = request(stranger, "GET", search)
      assert %{"items" => []} = json(empty)
      assert {:ok, stranger, %{status: 404}} = request(stranger, "GET", "/v2/items/#{id}")

      retract = "/v2/agent/messages/#{id}/retract"
      headers = [{"idempotency-key", "00000000-0000-4000-8000-000000000002"}]
      assert {:ok, _stranger, %{status: 404}} = request(stranger, "POST", retract, headers)
      assert {:ok, _reader, %{status: 200}} = request(reader, "POST", retract, headers)
    end

    test "search keeps literal matching, exact filters, and newest-first paging", ctx do
      server = start_supervised!({Server, server_opts(ctx)})
      relay = Server.relay(server)
      owner_der = TLSFixtures.certificate_der!(ctx.certs, "a1")
      assert {:ok, person} = Relay.operator_bootstrap(relay, owner_der)

      assert {:ok, _reader} =
               Relay.setup_device_certificate(
                 relay,
                 person,
                 TLSFixtures.certificate_der!(ctx.certs, "a2")
               )

      assert :ok = Relay.setup_device(relay, person, "fixture-origin")
      number = %JSON.DecimalToken{raw: "0.12345678901234567890123456789"}
      needle = number.raw

      forward_granted_fixture(relay, "app:alpha", "first", 1, [%{"text" => needle}])
      forward_granted_fixture(relay, "app:beta", "numeric", 2, [%{needle => number}])
      forward_granted_fixture(relay, "app:beta", "last", 3, [%{"text" => needle}])

      assert {:ok, conn} = device_connect(Map.put(ctx, :port, Server.port(server)), "a2", :http2)
      path = "/v2/search?q=" <> needle
      assert {:ok, conn, %{status: 200} = first} = request(conn, "GET", path <> "&limit=1")

      assert %{
               "rev" => rev,
               "items" => [%{"sender" => "app:beta", "message" => %{"message_id" => "last"}}],
               "next_page" => page
             } = json(first)

      assert is_integer(rev) and rev > 0
      assert byte_size(page) <= 4_096
      forward_granted_fixture(relay, "app:beta", "new", 4, [%{"text" => needle}])

      assert {:ok, conn, %{status: 200} = second} =
               request(conn, "GET", path <> "&limit=4&page=" <> page)

      assert %{"items" => [%{"message" => %{"message_id" => "first"}}]} = json(second)
      refute Map.has_key?(json(second), "next_page")

      assert {:ok, conn, %{status: 200} = exact} =
               request(
                 conn,
                 "GET",
                 path <> "&sender=app:alpha&message_id=first&state=open&limit=500"
               )

      assert %{"items" => [%{"message" => %{"message_id" => "first"}}]} = json(exact)

      assert {:ok, conn, %{status: 404}} =
               request(conn, "GET", path <> "&sender=app:beta&message_id=numeric")

      assert {:ok, conn, %{status: 400} = invalid} =
               request(conn, "GET", "/v2/search?q=different&page=" <> page)

      assert %{"error" => "invalid_field", "field" => "page"} = json(invalid)

      oversized_page = "s" <> String.duplicate("a", 4_096)

      assert {:ok, _conn, %{status: 400} = oversized} =
               request(conn, "GET", path <> "&page=" <> oversized_page)

      assert %{"error" => "invalid_field", "field" => "page"} = json(oversized)
    end
  end

  defp forward_granted_fixture(relay, sender, id, n, nested \\ []) do
    assert :ok = Relay.setup_sender(relay, "fixture-origin", sender)

    frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => "00000000-0000-4000-8000-00000000000#{n}",
      "message" => %{
        "sender_id" => sender,
        "message_id" => id,
        "created_at" => n,
        "title" => id,
        "unknown" => %{"nested" => nested}
      }
    }

    assert {:ok, line} = Relay.request_line(relay, "fixture-origin", JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
  end

  describe "push matching on the enrolled device listener" do
    setup ctx do
      server = start_supervised!({Server, server_opts(ctx)})

      relay = Server.relay(server)
      assert :ok = Relay.enable_push(relay)
      assert :ok = Relay.setup_person(relay, "A")
      assert :ok = Relay.setup_person(relay, "B")

      for {person, name} <- [{"A", "a1"}, {"A", "a2"}, {"B", "b1"}] do
        assert {:ok, _} =
                 Relay.setup_device_certificate(
                   relay,
                   person,
                   TLSFixtures.certificate_der!(ctx.certs, name)
                 )
      end

      %{relay: relay, port: Server.port(server)}
    end

    test "me and settings expose exactly the application's push matching values", ctx do
      %{relay: relay} = ctx
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      assert {:ok, conn, %{status: 200} = me} = request(conn, "GET", "/v2/me")
      assert {:ok, conn, %{status: 200} = put} = register_push(conn, "ab", 1, push_key(1))
      assert {:ok, conn, %{status: 200} = settings} = request(conn, "GET", "/v2/settings")

      assert {:ok, origin} =
               DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))

      assert :ok = Relay.setup_sender(relay, origin, "app:push-match")

      frame = %{
        "v" => 1,
        "type" => "forward",
        "op_id" => push_key(2),
        "message" => %{
          "sender_id" => "app:push-match",
          "message_id" => "push-match",
          "title" => "A push to match",
          "created_at" => 1
        }
      }

      assert {:ok, line} = Relay.request_line(relay, origin, JSON.encode!(frame) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
      now = System.system_time(:millisecond) + 1_000
      assert {:ok, claim} = Relay.claim_push(relay, now)

      assert %{"server" => server, "locator" => locator} =
               APNS.request_payload(claim)["attention"]

      assert %{"person_id" => person, "device_id" => device, "binding_id" => binding} = locator

      assert %{
               "server" => %{"id" => ^server},
               "principal" => %{"person_id" => ^person, "device_id" => ^device}
             } = json(me)

      assert json(put)["settings"]["push"]["binding_id"] == binding
      assert json(settings)["settings"]["push"]["binding_id"] == binding

      for {cert, expected_person} <- [{"a2", person}, {"b1", "B"}] do
        assert {:ok, other} = device_connect(ctx, cert, :http2)
        assert {:ok, other, %{status: 200} = other_me} = request(other, "GET", "/v2/me")

        assert %{"person_id" => ^expected_person, "device_id" => other_device} =
                 json(other_me)["principal"]

        refute other_device == device

        assert {:ok, other, %{status: 200} = other_settings} =
                 request(other, "GET", "/v2/settings")

        refute Map.has_key?(json(other_settings)["settings"]["push"], "binding_id")
        Mint.HTTP.close(other)
      end

      assert :ok =
               Relay.finish_push(
                 relay,
                 claim,
                 %{state: "endpoint_invalid", invalidated_at_ms: now},
                 now
               )

      assert {:ok, conn, invalid} = request(conn, "GET", "/v2/settings")

      assert %{"state" => "endpoint_invalid"} = invalid_push = json(invalid)["settings"]["push"]
      refute Map.has_key?(invalid_push, "binding_id")

      assert {:ok, _conn, %{status: 200} = deleted} =
               request(conn, "DELETE", "/v2/devices/me/push")

      refute Map.has_key?(json(deleted)["settings"]["push"], "binding_id")
    end

    test "push receipts replay their original bytes after a rebind and stay device-scoped", ctx do
      key = push_key(3)
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      assert {:ok, conn, %{status: 200} = first} = register_push(conn, "ab", 1, key)
      assert {:ok, conn, %{status: 200} = second} = register_push(conn, "cd", 2, push_key(4))
      assert {:ok, conn, %{status: 200} = replay} = register_push(conn, "ab", 1, key)
      assert replay.body == first.body
      assert header(replay, "idempotent-replayed") == ["true"]
      assert %{"binding_id" => first_binding} = json(first)["settings"]["push"]
      assert %{"binding_id" => second_binding} = json(second)["settings"]["push"]
      refute first_binding == second_binding

      assert {:ok, conn, %{status: 200} = current} = request(conn, "GET", "/v2/settings")
      assert json(current)["settings"]["push"]["binding_id"] == second_binding
      assert {:ok, other} = device_connect(ctx, "a2", :http2)
      assert {:ok, other, %{status: 409} = conflict} = register_push(other, "ab", 1, key)
      assert json(conflict)["error"] == "idempotency_conflict"
      Mint.HTTP.close(other)

      assert {:ok, conn, %{status: 200} = deleted} =
               request(conn, "DELETE", "/v2/devices/me/push", [{"idempotency-key", push_key(5)}])

      refute Map.has_key?(json(deleted)["settings"]["push"], "binding_id")
      assert {:ok, conn, %{status: 200} = _third} = register_push(conn, "ef", 4, push_key(6))

      assert {:ok, _conn, %{status: 200} = replayed_delete} =
               request(conn, "DELETE", "/v2/devices/me/push", [{"idempotency-key", push_key(5)}])

      assert replayed_delete.body == deleted.body
      assert header(replayed_delete, "idempotent-replayed") == ["true"]
    end

    test "legacy compact push receipts cannot replay a replacement binding", ctx do
      path = ["devices", "me", "push"]

      old_put = %{
        "token" => String.duplicate("ab", 32),
        "environment" => "sandbox",
        "revision" => 1
      }

      put_key = push_key(7)
      delete_key = push_key(8)
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      assert {:ok, conn, %{status: 200}} = register_push(conn, "ab", 1, push_key(1))
      assert {:ok, conn, %{status: 200} = rebound} = register_push(conn, "cd", 2, push_key(2))

      :sys.replace_state(ctx.relay, fn state ->
        for {method, key, body} <- [{"PUT", put_key, old_put}, {"DELETE", delete_key, %{}}] do
          digest = Idempotency.digest(method, path, body)
          assert :ok = Idempotency.save(state.store, "A", key, digest, 200, %{"settings" => true})
        end

        state
      end)

      assert {:ok, conn, %{status: 409} = put} = register_push(conn, "ab", 1, put_key)

      assert {:ok, conn, %{status: 409} = delete} =
               request(conn, "DELETE", "/v2/devices/me/push", [{"idempotency-key", delete_key}])

      for refused <- [put, delete] do
        assert json(refused)["error"] == "idempotency_conflict"
        assert header(refused, "idempotent-replayed") == []
      end

      assert {:ok, _conn, current} = request(conn, "GET", "/v2/settings")
      assert current.body == rebound.body
    end
  end

  defp push_key(n), do: "00000000-0000-4000-8000-00000000000#{n}"

  defp register_push(conn, octet, revision, key) do
    body =
      JSON.encode!(%{
        "token" => String.duplicate(octet, 32),
        "environment" => "sandbox",
        "revision" => revision
      })

    request(
      conn,
      "PUT",
      "/v2/devices/me/push",
      [{"idempotency-key", key}, {"content-type", "application/json"}],
      body
    )
  end

  test "message file discovery is off by default and follows the operator flag over TLS", ctx do
    flags = Path.join(ctx.dir, "file-flags.json")
    File.write!(flags, "{}")
    server = start_supervised!({Server, Keyword.put(server_opts(ctx), :feature_flags_path, flags)})
    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "A")
    assert {:ok, _} = Relay.setup_device_certificate(relay, "A",
      TLSFixtures.certificate_der!(ctx.certs, "a1"))
    ctx = Map.put(ctx, :port, Server.port(server))
    for enabled <- [nil, true, false] do
      assert {:ok, conn} = device_connect(ctx, "a1", :http2)
      File.write!(flags, JSON.encode!(if is_nil(enabled), do: %{}, else: %{"message_files" => enabled}))
      assert {:ok, conn, %{status: 200} = me} = request(conn, "GET", "/v2/me")
      assert json(me)["features"]["message_files"] == (enabled == true)
      Mint.HTTP.close(conn)
    end
  end

  test "browser me identifies the person without a device or binding ID", ctx do
    ctx =
      Map.merge(
        ctx,
        web_origin(ctx, client_api_routes: [ClientAPI.Reads])
      )

    assert {:ok, conn} = browser_connect(ctx, :http1)
    headers = [{"cookie", cookie(ctx.cookie)}]
    assert {:ok, conn, %{status: 200} = me} = request(conn, "GET", "/v2/me", headers)
    assert %{"server" => %{"id" => server}, "principal" => principal} = json(me)
    assert is_binary(server) and server != ""
    assert principal == %{"person_id" => ctx.person}
    refute Map.has_key?(json(me)["features"], "bulk_seen")
    assert {:ok, _conn, %{status: 200} = settings} = request(conn, "GET", "/v2/settings", headers)
    refute Map.has_key?(json(settings)["settings"]["push"], "binding_id")
  end

  test "the web origin accepts a signed-in browser focus report until sign-out", ctx do
    ctx = Map.merge(ctx, web_origin(ctx, client_api_routes: [ClientAPI.Writes]))
    assert {:ok, conn} = browser_connect(ctx, :http2)
    headers = [{"cookie", cookie(ctx.cookie)}, {"origin", ctx.origin}]
    report = JSON.encode!(%{"screen" => "fyi", "device_name" => "Web, Safari", "ttl_s" => 120})
    route = "/v2/devices/me/focus"

    assert {:ok, conn, %{status: 200} = response} = request(conn, "PUT", route, headers, report)
    assert %{"rev" => _} = json(response)
    refute Map.has_key?(json(response), "show")

    {:ok, key} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))
    who = %{kind: :device, key: key, person: ctx.person}
    focus = AttentionServer.AgentAPI.Focus
    assert {:ok, %{"clients" => [%{"kind" => "browser", "screen" => "fyi"}]}} =
             focus.get(ctx.relay, who)

    assert :ok = DashboardBrowserSession.end_session(ctx.sessions, ctx.cookie)
    assert {:ok, %{"clients" => []}} = focus.get(ctx.relay, who)
    assert {:ok, _, %{status: 401}} = request(conn, "PUT", route, headers, report)
  end

  test "explicit Show reaches only the addressed browser session over HTTPS", ctx do
    Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)
    on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)
    ctx = progress_fixture(ctx, [])
    item = send_progress(ctx, progress_message())
    owner_cert = TLSFixtures.certificate_der!(ctx.certs, "a1")
    assert {:ok, owner} = DeviceIdentity.from_certificate(owner_cert)

    assert {:ok, invitation} =
             Relay.owner_browser_sign_in_create(ctx.relay, ctx.person, owner)

    assert {:ok, other_cookie, _} =
             DashboardBrowserSession.redeem(ctx.sessions, invitation["sign_in_token"])

    other = %{ctx | cookie: other_cookie}
    device_focus = %{"screen" => "inbox", "ttl_s" => 120}
    browser_focus = Map.put(device_focus, "device_name", "Browser A")
    other_focus = %{browser_focus | "device_name" => "Browser B"}

    assert %{"rev" => rev} = show_focus(ctx, :device, device_focus)
    assert %{"rev" => ^rev} = show_focus(other, :browser, other_focus)
    assert %{"rev" => ^rev} = show_focus(ctx, :browser, browser_focus)

    response = progress_request(ctx, :agent, "GET", "/v2/agent/focus")
    assert response.status == 200

    by_name = Map.new(json(response)["clients"], &{&1["device_name"], &1})
    assert %{"device_id" => browser_id, "kind" => "browser"} = by_name["Browser A"]
    assert %{"device_id" => other_id, "kind" => "browser"} = by_name["Browser B"]
    assert browser_id != other_id
    native = Enum.find(Map.values(by_name), &(&1["kind"] != "browser"))
    assert %{"device_id" => native_id, "device_name" => native_name} = native

    browser = %{"item_id" => item, "target" => "message", "device_id" => browser_id}
    for selector <- [%{}, %{"device_id" => native_id}, %{"device_name" => native_name}] do
      body = browser |> Map.delete("device_id") |> Map.merge(selector)
      assert %{status: 200} = accepted = show_request(ctx, body, progress_op())
      assert %{"device_id" => ^native_id, "state" => "held"} = json(accepted)
    end

    assert %{status: 404} =
             show_request(ctx, browser |> Map.delete("device_id") |> Map.put("device_name", "Browser A"),
               progress_op())

    assert %{"show" => %{"device_id" => ^native_id}, "rev" => ^rev} =
             show_focus(ctx, :device, device_focus)

    {other_conn, other_feed} = open_progress_feed(other, :browser, "/v2/changes?after=#{rev}")

    for target <- ["message", "chat"] do
      {conn, feed} = open_progress_feed(ctx, :browser, "/v2/changes?after=#{rev}")
      key = progress_op()
      body = %{browser | "target" => target}
      assert %{status: 200} = accepted = show_request(ctx, body, key)
      assert %{"show_id" => id, "device_id" => ^browser_id, "state" => "sent"} = json(accepted)
      {conn, feed, events} = ClientAPIFeedClient.events(conn, feed, 3)
      assert [%{event: "show", data: live} = event] = Enum.filter(events, &(&1.event == "show"))
      refute Map.has_key?(event, :id)

      assert %{status: 200} = replay = show_request(ctx, body, key)
      assert header(replay, "idempotent-replayed") == ["true"]
      assert json(replay) == json(accepted)

      assert %{status: 409} = conflict =
               show_request(ctx, %{body | "device_id" => other_id}, key)

      assert %{"error" => "idempotency_conflict"} = json(conflict)
      assert show_focus(other, :browser, other_focus) == %{"rev" => rev}

      # Reopen with Last-Event-ID while the focus fallback is still pending.
      {resume, resume_feed} =
        open_progress_feed(ctx, :browser, "/v2/changes", [{"last-event-id", "#{rev}"}])

      {_resume, _, resumed} = ClientAPIFeedClient.events(resume, resume_feed, 2)
      assert Enum.all?(resumed, &(&1.event == "heartbeat"))
      Mint.HTTP.close(resume)

      assert %{"rev" => ^rev, "show" => delivered} = show_focus(ctx, :browser, browser_focus)

      assert %{"show_id" => ^id, "device_id" => ^browser_id, "item_id" => ^item,
               "target" => ^target, "held_ms" => held_ms} = delivered

      assert Map.delete(live, "held_ms") == Map.delete(delivered, "held_ms")
      assert live["held_ms"] <= held_ms
      assert show_focus(ctx, :browser, browser_focus) == %{"rev" => rev}
      {conn, _feed, after_retry} = ClientAPIFeedClient.events(conn, feed, 2)
      assert Enum.all?(after_retry, &(&1.event == "heartbeat"))
      Mint.HTTP.close(conn)
    end

    {_other_conn, _, isolated} = ClientAPIFeedClient.events(other_conn, other_feed, 3)
    assert Enum.all?(isolated, &(&1.event == "heartbeat"))
    Mint.HTTP.close(other_conn)

    assert :ok = DashboardBrowserSession.end_session(ctx.sessions, ctx.cookie)
    assert %{status: 404} = show_request(ctx, browser, progress_op())
    assert show_focus(other, :browser, other_focus) == %{"rev" => rev}
  end

  defp show_focus(ctx, surface, report) do
    headers = [{"content-type", "application/json"}, {"origin", ctx.origin}]

    assert %{status: 200} = response =
             progress_request(ctx, surface, "PUT", "/v2/devices/me/focus", headers, JSON.encode!(report))

    json(response)
  end

  defp show_request(ctx, body, key) do
    headers = [{"content-type", "application/json"}, {"idempotency-key", key}]
    progress_request(ctx, :agent, "POST", "/v2/agent/show", headers, JSON.encode!(body))
  end

  test "browser shared replies retain a session-owned attachment with the same visibility as device replies", ctx do
    ctx =
      Map.merge(ctx, web_origin(ctx, [client_api_routes: [ClientAPI.Reads, ClientAPI.Writes]],
        shared_messages: true))

    listener =
      start_supervised!(
        {ClientAPI.Listener,
         relay: ctx.relay,
         certfile: Path.join(ctx.certs, "server.pem"),
         keyfile: Path.join(ctx.certs, "server.key"),
         cacertfile: Path.join(ctx.certs, "ca.pem")}
      )

    ctx = Map.put(ctx, :port, ClientAPI.Listener.port(listener))
    relay = ctx.relay
    person = ctx.person
    assert {:ok, sender} = Relay.operator_bootstrap(relay, TLSFixtures.certificate_der!(ctx.certs, "expired"))
    assert {:ok, sender_key} = Relay.setup_device_certificate(relay, sender, TLSFixtures.certificate_der!(ctx.certs, "b1"))
    assert :ok = Relay.setup_sender(relay, sender_key, "app:test")
    assert {:ok, device_key} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))
    assert :ok = Relay.setup_sender(relay, device_key, "app:test")

    outsider_cert = TLSFixtures.certificate_der!(ctx.certs, "unknown")
    assert {:ok, outsider} = Relay.operator_bootstrap(relay, outsider_cert)
    assert {:ok, outsider_owner} = DeviceIdentity.from_certificate(outsider_cert)
    assert {:ok, credential} = Relay.owner_browser_sign_in_create(relay, outsider, outsider_owner)
    assert {:ok, outsider_cookie, _} = DashboardBrowserSession.redeem(ctx.sessions, credential["sign_in_token"])

    assert {:ok, browser} = browser_connect(ctx, :http2)
    assert {:ok, device} = device_connect(ctx, "a2", :http2)
    assert {:ok, sender_conn} = device_connect(ctx, "b1", :http2)
    capability = [{"harklight-features", "shared_messages"}]
    browser_auth = [{"cookie", cookie(ctx.cookie)}]
    outsider_auth = [{"cookie", cookie(outsider_cookie)}]
    browser_write = [{"origin", ctx.origin} | browser_auth]

    send_body = %{
      "sender" => "app:test",
      "message" => %{"title" => "Shared conversation", "created_at" => 1},
      "recipients" => %{"kind" => "people", "people" => [person]}
    }

    assert {:ok, sender_conn, %{status: 200} = sent} =
             attachment_write(sender_conn, "/v2/agent/messages", send_body, capability)
    assert %{"message" => %{"item_id" => shared_id}} = json(sent)
    store = :sys.get_state(relay).store
    item = store.engine.shared_recipients[{shared_id, person}].item_id
    item_path = "/v2/items/#{item}"

    browser_bytes = "browser reply attachment"
    {browser, file} = stage_reply_attachment(browser, browser_write, "browser.txt", browser_bytes)
    reply_body = %{"text" => "From browser", "file_ids" => [file]}
    reply_path = item_path <> "/replies"
    reply_headers = browser_write ++ capability
    reply_key = AttentionServer.ConversationFiles.new_upload_id()

    assert {:ok, browser, %{status: 200} = replied} =
             attachment_write(browser, reply_path, reply_body, reply_headers, reply_key)

    assert {:ok, browser, %{status: 200} = replay} =
             attachment_write(browser, reply_path, reply_body, reply_headers, reply_key)

    assert replay.body == replied.body
    assert header(replay, "idempotent-replayed") == ["true"]
    assert %{"entry" => %{"shared_entry_id" => browser_entry, "files" => [browser_file]}} = json(replied)
    assert %{"file_id" => "shared-file_" <> upload_id, "name" => "browser.txt"} = browser_file

    assert {:ok, %{browser_session_id: session}} = DashboardBrowserSession.context(ctx.sessions, ctx.cookie)
    actor = ClientAPI.Writes.browser_actor_key(person, session)
    assert %{person: ^person, uploader: ^actor, shared_entry_id: ^browser_entry} =
             :sys.get_state(relay).store.engine.uploads[upload_id]

    device_bytes = "device reply attachment"
    {device, file} = stage_reply_attachment(device, [], "device.txt", device_bytes)
    assert {:ok, device, %{status: 200} = app_reply} =
             attachment_write(device, item_path <> "/replies", %{"text" => "From device", "file_ids" => [file]}, capability)
    assert %{"entry" => %{"files" => [app_file]}} = json(app_reply)

    assert {:ok, browser, %{status: 200} = entries} =
             request(browser, "GET", item_path <> "/entries", browser_auth ++ capability)
    assert %{"entries" => [%{"files" => [^browser_file]}, %{"files" => [^app_file]}]} = json(entries)

    {browser, _, _} =
      Enum.reduce(
        [{browser_file, browser_bytes}, {app_file, device_bytes}],
        {browser, device, sender_conn},
        fn {file, bytes}, {browser, device, sender_conn} ->
          path = "/v2/files/" <> file["file_id"]

          assert {:ok, browser, %{status: 200, body: ^bytes}} =
                   request(browser, "GET", path, browser_auth ++ capability)

          assert {:ok, device, %{status: 200, body: ^bytes}} = request(device, "GET", path, capability)

          assert {:ok, sender_conn, %{status: 200, body: ^bytes}} =
                   request(sender_conn, "GET", path, capability)

          assert {:ok, browser, %{status: 404}} =
                   request(browser, "GET", path, outsider_auth ++ capability)

          {browser, device, sender_conn}
        end
      )

    ordinary_id = send_progress(ctx, progress_message())
    ordinary_bytes = "ordinary reply attachment"
    {browser, file} = stage_reply_attachment(browser, browser_write, "ordinary.txt", ordinary_bytes)
    assert {:ok, browser, %{status: 200} = ordinary} =
             attachment_write(browser, "/v2/items/#{ordinary_id}/replies",
               %{"text" => "Ordinary browser reply", "file_ids" => [file]}, browser_write)
    assert %{"entry" => %{"files" => [%{"file_id" => ordinary_file, "name" => "ordinary.txt"}]}} = json(ordinary)
    assert {:ok, _, %{status: 200, body: ^ordinary_bytes}} =
             request(browser, "GET", "/v2/files/" <> ordinary_file, browser_auth)
  end

  defp stage_reply_attachment(conn, headers, name, bytes) do
    headers = [
      {"idempotency-key", AttentionServer.ConversationFiles.new_upload_id()},
      {"content-type", "text/plain"},
      {"content-disposition", "attachment; filename*=UTF-8''" <> name}
      | headers
    ]
    assert {:ok, conn, %{status: 201} = staged} = request(conn, "POST", "/v2/files", headers, bytes)
    assert %{"file_id" => file} = json(staged)
    {conn, file}
  end

  defp attachment_write(conn, path, body, headers, key \\ AttentionServer.ConversationFiles.new_upload_id()) do
    headers = [
      {"idempotency-key", key},
      {"content-type", "application/json"}
      | headers
    ]
    request(conn, "POST", path, headers, JSON.encode!(body))
  end

  test "the web origin serves /v2 over HTTP/2 and HTTP/1.1 with no flag option", ctx do
    ctx = Map.merge(ctx, web_origin(ctx, []))
    headers = [{"cookie", cookie(ctx.cookie)}]

    for protocol <- [:http2, :http1] do
      assert {:ok, conn} = browser_connect(ctx, protocol)
      assert Mint.HTTP.protocol(conn) == protocol
      assert {:ok, conn, response} = request(conn, "GET", "/v2/whoami", headers)
      assert response.status == 200
      assert json(response)["person"] == ctx.person
      assert [_] = header(response, "request-id")
      assert {:ok, _conn, %{status: 200}} = request(conn, "GET", "/sign-in")
    end
  end

  test "the device port serves /v2 only, with no /relay WebSocket", ctx do
    server = start_supervised!({Server, server_opts(ctx)})

    assert child?(server, :client_api)
    refute child?(server, :web_socket)

    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "A")

    assert {:ok, _} =
             Relay.setup_device_certificate(
               relay,
               "A",
               TLSFixtures.certificate_der!(ctx.certs, "a1")
             )

    ctx = Map.put(ctx, :port, Server.port(server))
    assert {:ok, conn} = device_connect(ctx, "a1", :http2)
    assert {:ok, _conn, response} = request(conn, "GET", "/v2/inbox")
    # The reads component serves /v2/inbox on the device port.
    assert response.status == 200
    assert [_] = header(response, "request-id")

    assert {:ok, socket} = raw_connect(ctx.certs, ctx.port, "a1")

    :ok =
      :ssl.send(socket, [
        "GET /relay HTTP/1.1\r\nHost: relay.test\r\nUpgrade: websocket\r\n",
        "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        "Sec-WebSocket-Protocol: attention-relay/1\r\n\r\n"
      ])

    reply = recv_until(socket, ~s("error":"not_found"), "")
    assert reply =~ "HTTP/1.1 404"
    :ssl.close(socket)
  end

  describe "Seen on Progress revisions" do
    @describetag :progress_seen

    setup ctx, do: progress_fixture(ctx, [])

    for surface <- [:device, :browser, :agent] do
      @tag surface: surface
      test "#{surface} reads and streams keep Seen for progress-only revisions", ctx do
        message = progress_message()
        id = send_progress(ctx, message)
        surface = ctx.surface

        {path, _changes, kind} = progress_paths(surface, id)
        assert %{status: 200} = before = progress_request(ctx, surface, "GET", path)
        assert json(before)[kind]["seen"] == false

        updates = [
          {Map.put(message, "progress", %{"completed" => 1}), false},
          {Map.put(message, "progress", %{"completed" => 2}), true},
          {Map.put(message, "progress", %{"completed" => 2}), true},
          {Map.merge(message, %{"created_at" => 2, "progress" => %{"completed" => 3}}), true},
          {Map.merge(message, %{
             "created_at" => 3,
             "title" => "Updated",
             "progress" => %{"completed" => 4}
           }), false},
          {Map.merge(message, %{
             "created_at" => 4,
             "title" => "Updated",
             "progress" => %{"completed" => 5}
           }), false}
        ]

        for {{update, seen}, revision} <- Enum.with_index(updates, 1) do
          if revision == 2 do
            seen_by = if surface == :browser, do: :browser, else: :device
            assert %{status: 200} = opened = mark_progress_seen(ctx, seen_by, id)
            assert json(opened)["item"]["seen"]
          end

          assert_progress_change(ctx, surface, id, revision + 1, seen, fn ->
            assert %{status: 200} = revised = revise_progress(ctx, id, revision, update)
            assert json(revised)["message"]["revision"] == revision + 1
          end)
        end
      end
    end

    for surface <- [:device, :browser] do
      @tag surface: surface
      test "#{surface} dismisses Progress at an exact revision and replay follows the current item", ctx do
        surface = ctx.surface
        other_surface = if surface == :device, do: :browser, else: :device
        message = %{progress_message() | "progress" => %{"percent" => 10}}
        id = send_progress(ctx, message)
        path = "/v2/items/#{id}"

        assert %{status: 200} = me = progress_request(ctx, surface, "GET", "/v2/me")
        assert json(me)["features"]["progress_dismissal"] == true
        assert %{status: 200} = detail = progress_request(ctx, other_surface, "GET", path)
        assert %{"item" => %{"request_revision" => 1, "seen" => false, "chat" => %{"available" => true}}} =
                 json(detail)

        assert %{status: 200} = origin_before =
                 progress_request(ctx, :agent, "GET", "/v2/agent/messages/#{id}")

        changes = "/v2/changes?after=#{json(detail)["rev"]}"
        {conn, feed} = open_progress_feed(ctx, other_surface, changes)
        key = progress_op()
        assert %{status: 200} = dismissed = dismiss_progress(ctx, surface, id, 1, key)
        assert %{"item" => %{"item_id" => ^id, "seen" => false, "progress_dismissed" => true}} =
                 json(dismissed)

        dismissed_item = json(dismissed)["item"]
        rev = dismissed_item["rev"]
        {conn, event} = progress_change_at(conn, feed, rev)
        assert %{event: "item", id: ^rev, data: ^dismissed_item} = event
        Mint.HTTP.close(conn)
        assert %{status: 200} = batch = progress_request(ctx, other_surface, "GET", changes)
        assert %{"changes" => [%{"kind" => "item", "data" => ^dismissed_item}]} = json(batch)
        assert %{status: 200} = origin_after =
                 progress_request(ctx, :agent, "GET", "/v2/agent/messages/#{id}")
        assert json(origin_before) == json(origin_after)

        assert %{status: 200} = repeat = dismiss_progress(ctx, other_surface, id, 1, progress_op())
        assert json(repeat) == json(dismissed)

        assert %{status: 200} = chat =
                 progress_request(
                   ctx,
                   other_surface,
                   "POST",
                   path <> "/replies",
                   [{"content-type", "application/json"}, {"idempotency-key", progress_op()},
                    {"origin", ctx.origin}],
                   JSON.encode!(%{"text" => "How is it going?"})
                 )
        assert %{"entry" => %{"request_revision" => 1}} = json(chat)
        assert %{status: 200} = still_dismissed = progress_request(ctx, surface, "GET", path)
        assert %{"item" => %{"request_revision" => 1, "progress_dismissed" => true}} =
                 json(still_dismissed)

        assert %{status: 200} = reply =
                 progress_write(ctx, "POST", "/v2/agent/messages/#{id}/replies",
                   %{"text" => "Still working."}, [])
        assert %{"entry" => %{"entry_id" => entry}} = json(reply)

        assert %{status: 200} = positioned =
                 progress_request(ctx, surface, "PUT", path <> "/read-position",
                   [{"content-type", "application/json"}, {"origin", ctx.origin}],
                   JSON.encode!(%{"entry_id" => entry}))
        assert %{"item" => %{"chat" => %{"read_position" => ^entry},
                            "request_revision" => 1, "progress_dismissed" => true}} = json(positioned)

        assert %{status: 200} = seen = mark_progress_seen(ctx, other_surface, id)
        assert %{"item" => %{"seen" => true, "progress_dismissed" => true}} = json(seen)

        same = Map.put(message, "created_at", 2)
        same_headers = [
          {"content-type", "application/json"},
          {"idempotency-key", progress_op()},
          {"if-match", "1"}
        ]
        same_body = JSON.encode!(%{"message" => same})

        for _ <- 1..2 do
          assert %{status: 200} = resent =
                   progress_request(ctx, :agent, "PUT", "/v2/agent/messages/#{id}", same_headers, same_body)
          assert json(resent)["message"]["revision"] == 2
        end
        assert %{status: 200} = unchanged = progress_request(ctx, other_surface, "GET", path)
        assert %{"item" => %{"request_revision" => 2, "progress_dismissed" => true}} =
                 json(unchanged)

        after_same = "/v2/changes?after=#{json(unchanged)["rev"]}"
        {conn, feed} = open_progress_feed(ctx, surface, after_same)
        newer = Map.merge(same, %{"progress" => %{"percent" => 100}, "title" => "Complete"})
        assert %{status: 200} = revise_progress(ctx, id, 2, newer)
        assert %{status: 409} = stale = dismiss_progress(ctx, surface, id, 2, progress_op())
        assert %{"error" => "stale_request", "field" => "request_revision"} = json(stale)

        assert %{status: 200} = replay = dismiss_progress(ctx, other_surface, id, 1, key)
        assert header(replay, "idempotent-replayed") == ["true"]
        assert %{"item" => %{"item_id" => ^id, "request_revision" => 3} = visible} = json(replay)
        refute visible["progress_dismissed"]

        {conn, event} = progress_change_at(conn, feed, visible["rev"])
        assert %{event: "item", data: ^visible} = event
        Mint.HTTP.close(conn)

        assert %{status: 200} = inbox = progress_request(ctx, surface, "GET", "/v2/inbox")
        assert [^visible] = Enum.filter(json(inbox)["items"], &(&1["item_id"] == id))

        assert %{status: 200} = finished = dismiss_progress(ctx, surface, id, 3, progress_op())
        assert json(finished)["item"]["progress_dismissed"]

        assert %{status: 409} = conflict = dismiss_progress(ctx, surface, id, 3, key)
        assert json(conflict)["error"] == "idempotency_conflict"
      end
    end

    test "dismiss validates intent and ordinary account ownership", ctx do
      message = %{progress_message() | "progress" => %{"percent" => 10}}
      id = send_progress(ctx, message)
      path = "/v2/items/#{id}/dismiss"
      key = progress_op()

      for {body, key_headers, field} <- [
            {%{}, [{"idempotency-key", key}], "request_revision"},
            {%{"request_revision" => "1"}, [{"idempotency-key", key}], "request_revision"},
            {%{"request_revision" => 0}, [{"idempotency-key", key}], "request_revision"},
            {%{"request_revision" => 1}, [], "Idempotency-Key"}
          ] do
        assert %{status: 400} = invalid =
                 progress_request(ctx, :device, "POST", path,
                   [{"content-type", "application/json"} | key_headers], JSON.encode!(body))

        assert %{"error" => "invalid_field", "field" => ^field} = json(invalid)
      end

      assert :ok = Relay.setup_person(ctx.relay, "other")
      assert {:ok, _} =
               Relay.setup_device_certificate(ctx.relay, "other",
                 TLSFixtures.certificate_der!(ctx.certs, "unknown"))

      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "unknown")
      headers = [{"content-type", "application/json"}, {"idempotency-key", key}]
      assert {:ok, conn, %{status: 404} = foreign} =
               request(conn, "POST", path, headers, JSON.encode!(%{"request_revision" => 1}))
      assert %{"error" => "not_found"} = json(foreign)
      Mint.HTTP.close(conn)

      assert %{status: 200} = visible = progress_request(ctx, :device, "GET", "/v2/items/#{id}")
      refute json(visible)["item"]["progress_dismissed"]
    end

    # Opt in with paths to checksum-verified releases or a local Agent build.
    for binary <-
          String.split(System.get_env("HARKLIGHT_PROGRESS_AGENT_BINARIES", ""), ":", trim: true),
        surface <- [:device, :browser, :agent] do
      @tag agent_binary: binary, surface: surface
      test "#{surface} reads and streams keep Seen with #{Path.basename(Path.dirname(binary))}",
           %{agent_binary: binary, surface: surface} = ctx do
        run = progress_agent(ctx, binary)
        file = Path.join(ctx.dir, "fixture.txt")
        File.write!(file, "Progress attachment")

        assert %{"item_id" => id, "session_handle" => session} =
                 run.(
                   ~w(send --session new --sender-id app:test --title Working --body Status
                          --display-name Builder --progress 10 --progress-stage Initial --file) ++
                     [file]
                 )

        assert %{status: 200} = opened = mark_progress_seen(ctx, :device, id)
        assert json(opened)["item"]["seen"]
        before = stored_progress(ctx)

        assert_progress_change(ctx, surface, id, 2, true, fn ->
          assert %{"op_id" => op, "response" => %{"message" => %{"revision" => 2}}} =
                   run.(
                     ~w(progress --session) ++
                       [session, "--request", id] ++
                       ~w(--percent 25 --stage Testing --note Passed)
                   )

          wire = progress_agent_wire(ctx, op)

          assert %{"if_match" => "1", "method" => "put", "path" => ["agent", "messages", ^id]} =
                   wire

          assert %{"message" => message} = body = json(%{body: wire["body"]})
          assert map_size(body) == 1
          assert message["created_at"] > before.message["created_at"]
          assert %{"percent" => 25, "stage" => "Testing"} = message["progress"]

          assert Map.drop(message, ~w(created_at progress)) ==
                   Map.drop(before.message, ~w(created_at progress sender_id message_id))

          after_update = stored_progress(ctx)
          assert after_update.message == Map.merge(before.message, message)
          assert before.files_by_revision[1] == after_update.files_by_revision[2]
          assert [%{}] = after_update.files_by_revision[2]
        end)
      end
    end

    test "a correlated progress revision clears Seen and acts on the reply", ctx do
      message = progress_message()
      id = send_progress(ctx, message)
      headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"}]

      assert %{status: 200} =
               reply =
               progress_request(
                 ctx,
                 :device,
                 "POST",
                 "/v2/items/#{id}/replies",
                 headers,
                 ~s({"text":"Please continue"})
               )

      entry = json(reply)["entry"]["entry_id"]
      assert %{status: 200} = opened = mark_progress_seen(ctx, :device, id)
      assert json(opened)["item"]["seen"]

      assert %{status: 200} =
               revised =
               revise_progress(ctx, id, 1, Map.put(message, "progress", 1), %{
                 "in_reply_to" => entry
               })

      assert %{
               "message" => %{"revision" => 2, "seen" => false},
               "entry" => %{"entry_id" => ^entry, "delivery" => %{"acted" => true}}
             } = json(revised)
    end

    test "carrying an attachment keeps Seen but replacing it with identical bytes clears Seen",
         ctx do
      message = progress_message()
      file = upload_progress_file(ctx)
      replacement = upload_progress_file(ctx)
      id = send_progress(ctx, message, %{"file_ids" => [file]})

      assert %{status: 200} = opened = mark_progress_seen(ctx, :device, id)
      assert json(opened)["item"]["seen"]

      assert %{status: 200} =
               carried = revise_progress(ctx, id, 1, Map.put(message, "progress", 1))

      assert %{"message" => %{"revision" => 2, "seen" => true}} = json(carried)

      assert %{status: 200} =
               revised =
               revise_progress(ctx, id, 2, Map.put(message, "progress", 2), %{
                 "file_ids" => [replacement]
               })

      assert %{"message" => %{"revision" => 3, "seen" => false}} = json(revised)
    end

    test "adding or removing progress, editing other content or files, and answering keep their existing effects",
         ctx do
      progress = progress_message()
      fyi = Map.delete(progress, "progress")

      file = upload_progress_file(ctx)

      updated = Map.merge(progress, %{"created_at" => 2, "progress" => 1})

      request = %{
        "message_type" => "request",
        "answer_ui" => %{
          "schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
        }
      }

      for {initial, revised, extra} <- [
            {fyi, updated, %{}},
            {progress, Map.delete(updated, "progress"), %{}},
            {progress, Map.put(updated, "body", "New text"), %{}},
            {progress, Map.put(updated, "display_name", "New sender name"), %{}},
            {progress, Map.put(updated, "stake", "New stakes"), %{}},
            {progress, Map.merge(updated, request), %{}},
            {progress, updated, %{"file_ids" => [file]}},
            {fyi, Map.put(fyi, "created_at", 2), %{}},
            {progress, Map.put(progress, "created_at", 2), %{}},
            {Map.put(progress, "progress", 1),
             Map.put(updated, "progress", %JSON.DecimalToken{raw: "1.0"}), %{}}
          ] do
        id = send_progress(ctx, initial)
        path = "/v2/items/#{id}"
        assert %{status: 200} = seen = mark_progress_seen(ctx, :device, id)
        assert json(seen)["item"]["seen"]
        assert %{status: 200} = revise_progress(ctx, id, 1, revised, extra)
        assert %{status: 200} = read = progress_request(ctx, :device, "GET", path)
        assert json(read)["item"]["seen"] == false
      end

      id = send_progress(ctx, progress)
      headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"}]

      assert %{status: 200} =
               progress_request(
                 ctx,
                 :device,
                 "POST",
                 "/v2/items/#{id}/answer",
                 headers,
                 ~s({"request_revision":1,"choice":"seen"})
               )

      assert %{status: 409} =
               refused = revise_progress(ctx, id, 1, Map.put(progress, "progress", 1))

      assert json(refused)["error"] == "already_closed"
    end

    test "without the progress_seen flag there is no due time, reminder or Clear completed", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)

      for surface <- [:device, :browser, :agent] do
        assert %{status: 200} = me = progress_request(ctx, surface, "GET", "/v2/me")
        features = json(me)["features"]
        refute Map.has_key?(features, "progress_reminders")
        refute Map.has_key?(features, "bulk_progress_dismissal")
      end

      message = %{progress_message() | "progress" => %{"percent" => 10}}
      id = send_progress(ctx, message)
      body = %{"sender" => "app:test", "session" => @progress_session, "message" => message}

      assert %{status: 400} = refused =
               progress_write(ctx, "POST", "/v2/agent/messages",
                 Map.put(body, "next_update_due_at_ms", t0), [])
      assert %{"error" => "invalid_field", "field" => "next_update_due_at_ms"} = json(refused)

      assert %{status: 400} = refused =
               revise_progress(ctx, id, 1, message, %{"next_update_due_at_ms" => t0})
      assert %{"error" => "invalid_field", "field" => "next_update_due_at_ms"} = json(refused)

      for surface <- [:device, :browser] do
        item = person_item(ctx, surface, id)
        refute Map.has_key?(item, "next_update_due_at_ms")
        refute Map.has_key?(item, "progress_updated_at_ms")

        for snapshot <- [%{"items" => [%{"item_id" => id, "request_revision" => 1}]}, %{}] do
          assert %{status: 404} = unknown = bulk_dismiss(ctx, surface, snapshot)
          assert json(unknown)["error"] == "not_found"
        end
      end

      sweep_at(ctx, t0 + 3 * @day)
      sent = sent_message(ctx, id)
      refute Map.has_key?(sent, "next_update_due_at_ms")
      refute Map.has_key?(sent, "progress_updated_at_ms")
      assert Map.get(sent, "advisories", []) == []
      assert next_reminder(ctx) == nil
      refute person_item(ctx, :device, id)["progress_dismissed"]
    end
  end

  describe "Progress due times, reminders and Clear completed" do
    @describetag :progress_seen

    setup ctx, do: progress_fixture(ctx, progress_seen: true)

    test "/v2/me advertises the reminders and bulk Clear", ctx do
      for surface <- [:device, :browser, :agent] do
        assert %{status: 200} = me = progress_request(ctx, surface, "GET", "/v2/me")
        assert %{"progress_reminders" => true, "progress_dismissal" => true,
                 "bulk_progress_dismissal" => true} = json(me)["features"]
      end
    end

    test "a due time is given or defaulted, set afresh by each revision, and is not message content",
         ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      message = %{progress_message() | "progress" => %{"percent" => 10}}
      id = send_progress(ctx, message, %{"next_update_due_at_ms" => t0 + 7_200_000})

      for surface <- [:device, :browser] do
        assert %{"next_update_due_at_ms" => due, "progress_updated_at_ms" => ^t0} =
                 person_item(ctx, surface, id)
        assert due == t0 + 7_200_000
      end

      assert %{"next_update_due_at_ms" => due, "progress_updated_at_ms" => ^t0} = sent = sent_message(ctx, id)
      assert due == t0 + 7_200_000
      assert ClientAPISchema.errors(schema_defs(), "SentMessage", sent) == []
      refute Map.has_key?(sent["message"], "next_update_due_at_ms")

      # A revision without the member resets the due time to one day after it.
      t1 = t0 + 60_000
      at_clock(ctx, t1)
      assert %{status: 200} = revised = revise_progress(ctx, id, 1, %{message | "progress" => %{"percent" => 20}})
      assert %{"next_update_due_at_ms" => due, "progress_updated_at_ms" => ^t1} = json(revised)["message"]
      assert due == t1 + @day
      assert %{"next_update_due_at_ms" => ^due, "progress_updated_at_ms" => ^t1} = person_item(ctx, :device, id)

      # Only the due time changes: no progress change, so the dismissal stays.
      assert %{status: 200} = dismiss_progress(ctx, :device, id, 2, progress_op())
      t2 = t1 + 60_000
      at_clock(ctx, t2)
      assert %{status: 200} =
               revise_progress(ctx, id, 2, %{message | "progress" => %{"percent" => 20}},
                 %{"next_update_due_at_ms" => 0})
      assert %{"request_revision" => 3, "progress_dismissed" => true, "next_update_due_at_ms" => 0,
               "progress_updated_at_ms" => ^t2} = person_item(ctx, :device, id)
      assert %{status: 200} = history = progress_request(ctx, :device, "GET", "/v2/items/#{id}/revisions/3")
      refute json(history) |> inspect() |> String.contains?("next_update_due_at_ms")

      for bad <- [-1, "soon", 1.5, nil] do
        assert %{status: 400} = refused = revise_progress(ctx, id, 3, message, %{"next_update_due_at_ms" => bad})
        assert %{"error" => "invalid_field", "field" => "next_update_due_at_ms"} = json(refused)
      end

      # Other kinds ignore it.
      fyi = send_progress(ctx, Map.delete(progress_message(), "progress"), %{"next_update_due_at_ms" => t0})
      refute Map.has_key?(person_item(ctx, :device, fyi), "next_update_due_at_ms")
      refute Map.has_key?(sent_message(ctx, fyi), "next_update_due_at_ms")
    end

    test "blocked Progress keeps its reason per revision and still sends due reminders", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)

      for surface <- [:agent, :device, :browser] do
        assert %{status: 200} = me = progress_request(ctx, surface, "GET", "/v2/me")
        assert json(me)["features"]["progress_blocked"]
      end

      progress = %{"percent" => 40, "stage" => "Import", "segments" => [%{"reported_percent" => 40}]}
      blocked = Map.put(progress, "blocked", "Waiting for the export")
      message = %{progress_message() | "progress" => progress}
      due = t0 + 3_600_000
      id = send_progress(ctx, %{message | "progress" => blocked}, %{"next_update_due_at_ms" => due})

      assert %{"message" => %{"progress" => ^blocked}, "next_update_due_at_ms" => ^due} =
               sent_message(ctx, id)

      updated = Map.put(blocked, "blocked", "Waiting for review")
      later_due = due + 1_800_000
      assert %{status: 200} =
               revise_progress(ctx, id, 1, %{message | "progress" => updated},
                 %{"next_update_due_at_ms" => later_due})

      for surface <- [:device, :browser] do
        assert %{"message" => %{"progress" => ^updated}, "next_update_due_at_ms" => ^later_due} =
                 person_item(ctx, surface, id)
      end

      assert next_reminder(ctx) == later_due
      sweep_at(ctx, later_due)
      assert [%{"request_revision" => 2, "due_at_ms" => ^later_due, "reminder" => 1}] =
               reminders(ctx, id)

      assert %{status: 400} =
               revise_progress(ctx, id, 2, %{message | "progress" => Map.put(progress, "blocked", nil)})

      assert %{status: 200} = revise_progress(ctx, id, 2, message)
      assert %{"message" => %{"progress" => ^progress}, "request_revision" => 3} =
               person_item(ctx, :browser, id)
      assert %{"message" => %{"progress" => ^progress}} = sent_message(ctx, id)

      assert %{status: 200} =
               prior = progress_request(ctx, :device, "GET", "/v2/items/#{id}/revisions/1")
      assert %{"revision" => %{"message" => %{"progress" => ^blocked}}} = json(prior)

      legacy = Map.delete(message, "message_type")
      invalid = %{legacy | "progress" => Map.put(progress, "blocked", nil)}
      body = %{"sender" => "app:test", "session" => @progress_session, "message" => invalid}
      assert %{status: 400} = progress_write(ctx, "POST", "/v2/agent/messages", body, [])

      legacy_id = send_progress(ctx, legacy)
      assert %{"message" => %{"progress" => ^progress}} = person_item(ctx, :browser, legacy_id)
    end

    test "reminders come at max(due, update + 30 minutes) and 24 hours later, reach only the agent, and reset on update",
         ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      message = %{progress_message() | "progress" => %{"percent" => 40}, "title" => "Index rebuild"}
      id = send_progress(ctx, message, %{"next_update_due_at_ms" => t0 + 60_000})
      first = t0 + 1_800_000

      # The 30-minute floor applies to an earlier due time, and the Relay's timer is armed.
      assert next_reminder(ctx) == first
      state = :sys.get_state(ctx.relay)
      assert Process.read_timer(state.bounce_deadline_timer) in (1_800_000 - 5_000)..1_800_000

      # Reading the agent feed marks the session listening, a person item change.
      agent_rev = json(progress_request(ctx, :agent, "GET", "/v2/agent/changes"))["rev"]
      person_rev = json(progress_request(ctx, :device, "GET", "/v2/changes"))["rev"]

      sweep_at(ctx, first - 1)
      assert reminders(ctx, id) == []

      sweep_at(ctx, first)
      assert [%{"advisory_id" => first_id} = reminder] = reminders(ctx, id)

      assert %{"author" => "server", "request_revision" => 1, "reminder" => 1, "percent" => 40,
               "updated_at_ms" => ^t0, "evaluated_at_ms" => ^first, "delivered" => false,
               "moot" => false} = reminder
      assert reminder["due_at_ms"] == t0 + 60_000
      assert reminder["text"] ==
               "Your Progress message “Index rebuild” is at 40% and was due for an update at " <>
                 "#{iso(t0 + 60_000)}. Send a progress update, or finish or retract it."
      assert ClientAPISchema.errors(schema_defs(), "AgentAdvisory", reminder) == []

      assert %{status: 200} = changes = progress_request(ctx, :agent, "GET", "/v2/agent/changes?after=#{agent_rev}")
      assert Enum.any?(json(changes)["changes"], &match?(
               %{"kind" => "advisory", "data" => %{"item_id" => ^id, "advisory" => %{"advisory_id" => ^first_id}}}, &1))

      # Person clients never see it, and the reminder is no item change for them.
      for surface <- [:device, :browser] do
        assert %{status: 200} = person = progress_request(ctx, surface, "GET", "/v2/changes?after=#{person_rev}")
        assert json(person)["changes"] == []
        refute person_item(ctx, surface, id) |> inspect() |> String.contains?(first_id)
      end

      second = first + @day
      assert next_reminder(ctx) == second
      sweep_at(ctx, second - 1)
      assert [_] = reminders(ctx, id)
      sweep_at(ctx, second)
      assert [%{"reminder" => 1}, %{"reminder" => 2, "evaluated_at_ms" => ^second, "request_revision" => 1}] =
               reminders(ctx, id)

      # No third reminder until the next update.
      assert next_reminder(ctx) == nil
      sweep_at(ctx, second + 10 * @day)
      assert [_, _] = reminders(ctx, id)

      assert %{status: 200} = acked =
               progress_write(ctx, "POST", "/v2/agent/messages/#{id}/advisories/ack", %{"advisory_id" => first_id}, [])
      assert %{"advisory_id" => ^first_id, "delivered" => true} = json(acked)
      assert [%{"delivered" => true}, %{"delivered" => false}] = reminders(ctx, id)

      update_at = second + 11 * @day
      at_clock(ctx, update_at)
      agent_rev = json(progress_request(ctx, :agent, "GET", "/v2/agent/changes"))["rev"]
      assert %{status: 200} = revise_progress(ctx, id, 1, %{message | "progress" => %{"percent" => 50}})
      assert [%{"moot" => true}, %{"moot" => true}] = reminders(ctx, id)

      assert %{status: 200} = changes = progress_request(ctx, :agent, "GET", "/v2/agent/changes?after=#{agent_rev}")
      mooted = for %{"kind" => "advisory", "data" => %{"advisory" => %{"moot" => true} = a}} <- json(changes)["changes"],
                   do: a["advisory_id"]
      assert first_id in mooted

      assert next_reminder(ctx) == update_at + @day
      sweep_at(ctx, update_at + @day)
      assert [_, _, %{"request_revision" => 2, "reminder" => 1, "percent" => 50, "moot" => false}] =
               reminders(ctx, id)
    end

    test "cleared and Seen bars are reminded; finished, retracted and answered ones are not", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      running = %{progress_message() | "progress" => %{"percent" => 10}}

      cleared = send_progress(ctx, running)
      assert %{status: 200} = dismiss_progress(ctx, :device, cleared, 1, progress_op())
      assert %{status: 200} = mark_progress_seen(ctx, :device, cleared)

      finished = send_progress(ctx, %{running | "progress" => %{"percent" => 100}})

      retracted = send_progress(ctx, running)
      assert %{status: 200} = progress_write(ctx, "POST", "/v2/agent/messages/#{retracted}/retract", %{}, [])

      answered = send_progress(ctx, running)
      headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"}]
      assert %{status: 200} =
               progress_request(ctx, :device, "POST", "/v2/items/#{answered}/answer", headers,
                 ~s({"request_revision":1,"choice":"seen"}))

      sweep_at(ctx, t0 + 2 * @day)
      assert [%{"reminder" => 1}] = reminders(ctx, cleared)
      assert person_item(ctx, :device, cleared)["progress_dismissed"]

      for id <- [finished, retracted, answered], do: assert(reminders(ctx, id) == [])
    end

    test "Progress is never bounced, running or finished", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      levels = [%{"name" => "Urgent", "lower_bound" => 0, "bounce_after_days" => 0.5}]
      headers = [{"content-type", "application/json"}, {"if-match", "*"}, {"idempotency-key", progress_op()}]
      assert %{status: 200} =
               progress_request(ctx, :device, "PUT", "/v2/settings/priority-levels", headers,
                 JSON.encode!(%{"levels" => levels}))

      running = send_progress(ctx, %{progress_message() | "progress" => %{"percent" => 10}})
      finished = send_progress(ctx, %{progress_message() | "progress" => %{"percent" => 100}})
      control = send_progress(ctx, Map.delete(progress_message(), "progress"))

      sweep_at(ctx, t0 + 43_200_001)
      sweep_at(ctx, t0 + 2 * @day)

      # The same interval bounces an ordinary FYI.
      assert [%{"advisory_type" => "unseen_interval_elapsed"}] = sent_message(ctx, control)["advisories"]

      for id <- [running, finished] do
        types = Enum.map(Map.get(sent_message(ctx, id), "advisories", []), & &1["advisory_type"])
        assert Enum.all?(types, &(&1 == "progress_update_due"))
        refute Map.has_key?(person_item(ctx, :device, id), "bounced")
      end

      assert %{status: 200} = inbox = progress_request(ctx, :device, "GET", "/v2/inbox")
      ids = Enum.map(json(inbox)["items"], & &1["item_id"])
      assert running in ids and finished in ids
    end

    test "planned Progress edits preserve the reported update and survive ordinary replacements", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      due = t0 + 3_600_000

      ordinary = %{
        "percent" => 40,
        "stage" => "Import",
        "note" => "Batch one is done",
        "segments" => [%{"reported_percent" => 40}],
        "blocked" => "Waiting for the export"
      }

      message = %{progress_message() | "progress" => ordinary}
      steps = ["Import", "Verify"]
      id =
        send_progress(ctx, message, %{
          "progress_plan" => %{"steps" => steps},
          "next_update_due_at_ms" => due
        })

      assert %{"message" => %{"progress" => %{"plan" => %{"steps" => ^steps}}}} =
               sent_message(ctx, id)

      sweep_at(ctx, due)
      assert [%{"reminder" => 1, "moot" => false}] = reminders(ctx, id)

      edit = fn revision, fields ->
        progress_write(
          ctx,
          "PUT",
          "/v2/agent/messages/#{id}",
          %{"progress_plan" => fields},
          [{"if-match", Integer.to_string(revision)}]
        )
      end

      assert %{status: 200} = edit.(1, %{"current_step" => "Import"})
      plan = %{"steps" => steps, "current_step" => "Import"}
      expected = Map.put(ordinary, "plan", plan)

      for surface <- [:device, :browser] do
        assert %{"message" => %{"progress" => ^expected}, "next_update_due_at_ms" => ^due,
                 "progress_updated_at_ms" => ^t0} =
                 person_item(ctx, surface, id)
      end

      assert [%{"reminder" => 1, "moot" => false}] = reminders(ctx, id)
      assert next_reminder(ctx) == due + @day
      assert %{status: 200} = edit.(2, %{"steps" => ["Import", "Verify", "Ship"]})
      advanced = Map.delete(ordinary, "blocked")
      assert %{status: 200} = revise_progress(ctx, id, 3, %{message | "progress" => advanced})
      sent = sent_message(ctx, id)
      assert sent["message"]["progress"] ==
               Map.put(advanced, "plan", %{"steps" => ["Import", "Verify", "Ship"], "current_step" => "Import"})
      assert [%{"reminder" => 1, "moot" => true}] = reminders(ctx, id)

      done = ["Ship", "Import"]
      assert %{status: 200} = edit.(4, %{"done_steps" => done})
      planned = %{"steps" => ["Import", "Verify", "Ship"], "current_step" => "Import"}
      assert %{"message" => %{"progress" => %{"plan" => plan_with_done}}} = person_item(ctx, :device, id)
      assert plan_with_done == Map.put(planned, "done_steps", done)
      assert %{status: 200} = edit.(5, %{"current_step" => "Verify"})
      assert %{"message" => %{"progress" => %{"plan" => %{"done_steps" => ^done, "current_step" => "Verify"}}}} =
               sent_message(ctx, id)
      assert %{status: 200} = edit.(6, %{"done_steps" => nil, "current_step" => "Import"})
      assert sent_message(ctx, id)["message"]["progress"]["plan"] == planned

      assert %{status: 200} = edit.(7, %{"steps" => nil})
      assert %{"message" => %{"progress" => %{"plan" => %{"current_step" => "Import"}}}} =
               person_item(ctx, :browser, id)
      assert %{status: 200} = edit.(8, %{"current_step" => nil})
      assert %{"message" => %{"progress" => ^advanced}} = sent_message(ctx, id)

      assert %{status: 200} =
               previous = progress_request(ctx, :device, "GET", "/v2/items/#{id}/revisions/2")

      assert %{"revision" => %{"message" => %{"progress" => ^expected}}} = json(previous)
    end

    test "Progress plan current_steps marks several active steps and stays in sync with current_step", ctx do
      message = %{progress_message() | "progress" => %{"percent" => 20, "segments" => [%{"reported_percent" => 20}]}}
      body = %{"sender" => "app:test", "session" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "message" => message,
        "progress_plan" => %{"steps" => ["A", "B", "C"], "current_steps" => ["B", "C"]}}
      headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"}]
      assert %{status: 200} = sent = progress_request(ctx, :agent, "POST", "/v2/agent/messages", headers, JSON.encode!(body))
      id = json(sent)["message"]["item_id"]
      plan = fn -> sent_message(ctx, id)["message"]["progress"]["plan"] end
      edit = fn revision, fields ->
        progress_write(ctx, "PUT", "/v2/agent/messages/#{id}", %{"progress_plan" => fields},
          [{"if-match", Integer.to_string(revision)}])
      end

      assert plan.() == %{"steps" => ["A", "B", "C"], "current_steps" => ["B", "C"], "current_step" => "B"}
      # A plan-only edit that omits both keeps them.
      assert %{status: 200} = edit.(1, %{"done_steps" => ["A"]})
      assert %{"current_steps" => ["B", "C"], "current_step" => "B"} = plan.()
      # current_steps wins over current_step when both are sent.
      assert %{status: 200} = edit.(2, %{"current_steps" => ["C", "A"], "current_step" => "B"})
      assert %{"current_steps" => ["C", "A"], "current_step" => "C"} = plan.()
      # A lone current_step replaces the set, so the two never drift.
      assert %{status: 200} = edit.(3, %{"current_step" => "A"})
      assert %{"current_step" => "A"} = p = plan.()
      refute Map.has_key?(p, "current_steps")
      assert %{status: 200} = edit.(4, %{"current_steps" => ["B", "C"]})
      assert %{status: 200} = edit.(5, %{"current_steps" => []})
      assert %{"current_steps" => []} = p = plan.()
      refute Map.has_key?(p, "current_step")
      assert %{status: 200} = edit.(6, %{"current_steps" => ["B"]})
      assert %{status: 200} = edit.(7, %{"current_steps" => nil})
      p = plan.()
      refute Map.has_key?(p, "current_steps")
      refute Map.has_key?(p, "current_step")
      assert %{status: 400} = edit.(8, %{"current_steps" => ["B", 1]})
    end

    test "Progress reports snapshot the merged step and preserve carried stamps", ctx do
      report = fn percent, visit ->
        %{"stage" => "Work", "width" => 1, "visit_at" => visit, "reported_percent" => percent}
      end
      first = report.(20, "2026-12-25T12:00:00Z")
      second = report.(40, "2026-12-25T12:01:00Z")
      message = %{progress_message() | "progress" => %{"percent" => 20, "segments" => [first]}}
      plan = %{"steps" => ["Import", "Verify"], "current_step" => "Import"}
      body = %{"sender" => "app:test", "session" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "message" => message, "progress_plan" => plan}
      headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"}]
      assert %{status: 200} = sent = progress_request(ctx, :agent, "POST", "/v2/agent/messages", headers, JSON.encode!(body))
      id = json(sent)["message"]["item_id"]
      assert json(sent)["message"]["message"]["progress"] == Map.put(message["progress"], "plan", plan)
      assert %{status: 200} = replay = progress_request(ctx, :agent, "POST", "/v2/agent/messages", headers, JSON.encode!(body))
      assert json(replay) == json(sent)
      snapshot = Map.merge(first, %{"step" => "Import", "plan_revision" => 1})
      assert sent_message(ctx, id)["message"]["progress"]["segments"] == [snapshot]

      # The client carries old reports without Server fields and rescales widths.
      first = Map.put(first, "width", %JSON.DecimalToken{raw: "0.5"})
      message = put_in(message["progress"], %{"percent" => 40, "segments" => [first, second]})
      assert %{status: 200} = revise_progress(ctx, id, 1, message,
        %{"progress_plan" => %{"current_step" => "Verify"}})
      expected = [Map.put(snapshot, "width", %JSON.DecimalToken{raw: "0.5"}), Map.merge(second, %{"step" => "Verify", "plan_revision" => 2})]
      assert sent_message(ctx, id)["message"]["progress"]["segments"] == expected
      assert %{status: 200} = progress_write(ctx, "PUT", "/v2/agent/messages/#{id}",
        %{"progress_plan" => %{"current_step" => "Ship"}}, [{"if-match", "2"}])
      assert sent_message(ctx, id)["message"]["progress"]["segments"] == expected

      third = report.(60, "2026-12-25T12:02:00Z")
      message = put_in(message["progress"], %{"percent" => 60, "segments" => [first, second, third]})
      assert %{status: 200} = revise_progress(ctx, id, 3, message)
      assert sent_message(ctx, id)["message"]["progress"]["segments"] ==
        expected ++ [Map.merge(third, %{"step" => "Ship", "plan_revision" => 4})]

      fourth = report.(80, "2026-12-25T12:03:00Z")
      message = put_in(message["progress"], %{"percent" => 80, "segments" => [first, second, third, fourth]})
      assert %{status: 200} = revise_progress(ctx, id, 4, message,
        %{"progress_plan" => %{"current_step" => nil}})
      segments = sent_message(ctx, id)["message"]["progress"]["segments"]
      assert Enum.take(segments, 2) == expected
      assert List.last(segments) == fourth
      assert %{status: 200} = history = progress_request(ctx, :device, "GET", "/v2/items/#{id}/revisions/1")
      assert json(history)["revision"]["message"]["progress"]["segments"] == [snapshot]
    end

    test "a restarted Server sends overdue reminders, then keeps 24-hour spacing", ctx do
      t0 = @progress_t0
      at_clock(ctx, t0)
      id = send_progress(ctx, %{progress_message() | "progress" => %{"percent" => 20}},
             %{"next_update_due_at_ms" => t0 + 60_000})

      for child <- [:progress_listener, :web_origin, :web_relay], do: :ok = stop_supervised(child)

      restart_at = t0 + 5 * @day
      relay =
        start_supervised!(
          {Relay,
           store_path: Path.join(ctx.dir, "web.sqlite3"),
           enrollment_fixture_mode: true,
           progress_seen: true,
           clock: fn -> restart_at end},
          restart: :temporary,
          id: :restarted_relay
        )

      :sys.get_state(relay)
      ctx = %{ctx | relay: relay, port: ClientAPI.Listener.port(progress_listener(relay, ctx.certs))}

      assert [%{"reminder" => 1, "evaluated_at_ms" => ^restart_at}] = reminders(ctx, id)
      assert next_reminder(ctx) == restart_at + @day
    end

    test "Clear completed dismisses a displayed snapshot row by row", ctx do
      progress = progress_message()
      done = send_progress(ctx, %{progress | "progress" => %{"percent" => 100}})
      running = send_progress(ctx, %{progress | "progress" => %{"percent" => 30}})
      fyi = send_progress(ctx, Map.delete(progress, "progress"))
      assert %{status: 200} = revise_progress(ctx, running, 1, %{progress | "progress" => %{"percent" => 40}})

      person_rev = json(progress_request(ctx, :device, "GET", "/v2/changes"))["rev"]
      agent_before = sent_message(ctx, done)

      rows = [
        {done, 1, "dismissed"},
        {running, 1, "stale"},
        {fyi, 1, "ineligible"},
        {"i999999", 1, "ineligible"},
        {done, 1, "already_dismissed"}
      ]

      snapshot = %{"items" => Enum.map(rows, fn {id, n, _} -> %{"item_id" => id, "request_revision" => n} end)}
      assert %{status: 200} = cleared = bulk_dismiss(ctx, :device, snapshot)

      assert json(cleared) == %{
               "results" =>
                 Enum.map(rows, fn {id, n, outcome} ->
                   %{"item_id" => id, "request_revision" => n, "outcome" => outcome}
                 end)
             }

      assert person_item(ctx, :browser, done)["progress_dismissed"]
      refute person_item(ctx, :browser, running)["progress_dismissed"]
      assert %{status: 200} = feed = progress_request(ctx, :browser, "GET", "/v2/changes?after=#{person_rev}")
      assert [%{"kind" => "item", "data" => %{"item_id" => ^done, "progress_dismissed" => true}}] =
               json(feed)["changes"]
      assert sent_message(ctx, done) == agent_before

      row = %{"items" => [%{"item_id" => running, "request_revision" => 2}]}
      assert %{status: 200} = browser = bulk_dismiss(ctx, :browser, row)
      assert [%{"outcome" => "dismissed"}] = json(browser)["results"]
      assert %{status: 200} = again = bulk_dismiss(ctx, :browser, row)
      assert [%{"outcome" => "already_dismissed"}] = json(again)["results"]

      assert %{status: 403} =
               bulk_dismiss(ctx, :browser, row, [{"content-type", "application/json"}])

      assert %{status: 200} = empty = bulk_dismiss(ctx, :device, %{"items" => []})
      assert json(empty) == %{"results" => []}

      undone = send_progress(ctx, %{progress | "progress" => %{"percent" => 100}})

      for malformed <- [
            %{},
            %{"items" => %{}},
            %{"items" => [%{"item_id" => undone}]},
            %{"items" => [%{"item_id" => undone, "request_revision" => 0}]},
            %{"items" => [%{"item_id" => undone, "request_revision" => 1}], "extra" => true}
          ] do
        assert %{status: 400} = refused = bulk_dismiss(ctx, :device, malformed)
        assert %{"error" => "invalid_field", "field" => "items"} = json(refused)
      end

      refute person_item(ctx, :device, undone)["progress_dismissed"]
    end
  end

  defp progress_fixture(ctx, relay_options) do
    ctx =
      Map.merge(
        ctx,
        web_origin(
          ctx,
          [client_api_routes: [ClientAPI.Reads, ClientAPI.Writes, ClientAPI.Feed]],
          relay_options
        )
      )

    {:ok, origin} =
      DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))

    assert :ok = Relay.setup_sender(ctx.relay, origin, "app:test")

    assert {:ok, _} =
             Relay.setup_device_certificate(
               ctx.relay,
               ctx.person,
               TLSFixtures.certificate_der!(ctx.certs, "b1")
             )

    Map.put(ctx, :port, ClientAPI.Listener.port(progress_listener(ctx.relay, ctx.certs)))
  end

  defp progress_listener(relay, certs) do
    start_supervised!(
      {ClientAPI.Listener,
       relay: relay,
       certfile: Path.join(certs, "server.pem"),
       keyfile: Path.join(certs, "server.key"),
       cacertfile: Path.join(certs, "ca.pem")},
      id: :progress_listener
    )
  end

  defp at_clock(ctx, at), do: :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> at end})

  # Runs the Relay's bounce and reminder sweep as its timer does, at `at`.
  defp sweep_at(ctx, at) do
    state = at_clock(ctx, at)
    send(ctx.relay, {:bounce_due, state.bounce_deadline_generation})
    :sys.get_state(ctx.relay)
  end

  defp next_reminder(ctx),
    do: AttentionServer.ProgressReminders.next_deadline(:sys.get_state(ctx.relay).store.engine)

  defp sent_message(ctx, id) do
    assert %{status: 200} = read = progress_request(ctx, :agent, "GET", "/v2/agent/messages/#{id}")
    json(read)["message"]
  end

  defp person_item(ctx, surface, id) do
    assert %{status: 200} = read = progress_request(ctx, surface, "GET", "/v2/items/#{id}")
    json(read)["item"]
  end

  defp reminders(ctx, id) do
    ctx
    |> sent_message(id)
    |> Map.get("advisories", [])
    |> Enum.filter(&(&1["advisory_type"] == "progress_update_due"))
  end

  defp bulk_dismiss(ctx, surface, body, headers \\ nil) do
    headers = headers || [{"content-type", "application/json"}, {"origin", ctx.origin}]
    progress_request(ctx, surface, "POST", "/v2/items/dismiss", headers, JSON.encode!(body))
  end

  defp iso(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp schema_defs,
    do: ClientAPISchema.contract_defs(Path.expand("../docs/client-api-v2.md", __DIR__))

  @split "2026-12-12"

  describe "Seen and Acknowledged (API version 2026-12-12)" do
    @describetag :viewed

    setup ctx do
      flag = Map.get(ctx, :flag, true)

      ctx =
        Map.merge(
          ctx,
          web_origin(ctx, [client_api_routes: [ClientAPI.Reads, ClientAPI.Writes, ClientAPI.Feed]],
            progress_seen: flag)
        )

      listener =
        start_supervised!(
          {ClientAPI.Listener,
           relay: ctx.relay,
           certfile: Path.join(ctx.certs, "server.pem"),
           keyfile: Path.join(ctx.certs, "server.key"),
           cacertfile: Path.join(ctx.certs, "ca.pem")}
        )

      {:ok, origin} =
        DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))

      assert :ok = Relay.setup_sender(ctx.relay, origin, "app:test")

      assert {:ok, device} =
               Relay.setup_device_certificate(
                 ctx.relay,
                 ctx.person,
                 TLSFixtures.certificate_der!(ctx.certs, "b1")
               )

      # A second device of the same person.
      assert {:ok, _} =
               Relay.setup_device_certificate(
                 ctx.relay,
                 ctx.person,
                 TLSFixtures.certificate_der!(ctx.certs, "unknown")
               )

      Map.merge(ctx, %{port: ClientAPI.Listener.port(listener), device: device})
    end

    @tag flag: false
    test "without the flag the new version renames Acknowledged and nothing else changes", ctx do
      id = send_progress(ctx, viewed_request())

      for surface <- [:device, :browser] do
        assert %{status: 200} = me = split_request(ctx, surface, "GET", "/v2/me")
        features = json(me)["features"]
        refute Map.has_key?(features, "seen")
        refute Map.has_key?(features, "viewed")
        refute Map.has_key?(features, "unseen")
        refute Map.has_key?(features, "bulk_seen")
        assert Map.get(features, "bulk_acknowledge") == if(surface == :device, do: true)

        assert %{status: 200} = baseline_me = progress_request(ctx, surface, "GET", "/v2/me")
        assert json(baseline_me)["features"] == baseline_features(features)

        assert %{status: 200} = item = split_request(ctx, surface, "GET", "/v2/items/#{id}")
        assert %{"acknowledged" => false} = new_item = json(item)["item"]
        refute Map.has_key?(new_item, "seen")

        assert %{status: 200} = baseline = progress_request(ctx, surface, "GET", "/v2/items/#{id}")
        assert baseline.body == JSON.encode!(%{json(item) | "item" => baseline_item(new_item)})

        assert %{status: 200} = inbox = split_request(ctx, surface, "GET", "/v2/inbox")
        assert [listed] = json(inbox)["items"]
        refute Map.has_key?(listed, "seen")
        assert json(inbox)["counts"] == %{"unresolved" => 1}

        assert %{status: 404} = unknown =
                 seen_write(ctx, surface, "/v2/items/#{id}/unknown", %{"request_revision" => 1})

        for path <- ["/v2/items/#{id}/unseen", "/v2/items/#{id}/seen", "/v2/items/seen", "/v2/items/#{id}/viewed", "/v2/items/viewed"] do
          # Even a malformed body: the route is unknown, as it is today.
          assert %{status: 404} = refused = seen_write(ctx, surface, path, %{"x" => 1})
          assert Map.delete(json(refused), "request_id") == Map.delete(json(unknown), "request_id")
        end
      end

      # The interim badge member is refused as any unknown member is.
      assert %{status: 400} = push =
               split_request(ctx, :device, "PUT", "/v2/devices/me/push",
                 [{"content-type", "application/json"}],
                 JSON.encode!(%{"token" => String.duplicate("ab", 32), "environment" => "sandbox",
                                "revision" => 1, "badge" => "unviewed"}))
      assert %{"error" => "invalid_field", "field" => "badge"} = json(push)

      # Acknowledge works at both versions, under each version's path.
      assert %{status: 200} = acknowledged = acknowledge(ctx, :device, id, [{"harklight-api-version", @split}])
      assert %{"item" => %{"acknowledged" => true} = item} = json(acknowledged)
      refute Map.has_key?(item, "seen")
      other = send_progress(ctx, viewed_request())
      assert %{status: 200} = flagged = acknowledge_baseline(ctx, :device, other)
      assert %{"item" => %{"seen" => true} = item} = json(flagged)
      refute Map.has_key?(item, "acknowledged")
    end

    for surface <- [:device, :browser] do
      @tag surface: surface
      test "#{surface} marks an item Seen at its revision and the other client converges", ctx do
        surface = ctx.surface
        other = if surface == :device, do: :browser, else: :device
        id = send_progress(ctx, seen_request())
        path = "/v2/items/#{id}"

        for client <- [:device, :browser] do
          assert %{status: 200} = me = split_request(ctx, client, "GET", "/v2/me")
          assert json(me)["features"]["seen"] == true
          refute Map.has_key?(json(me)["features"], "viewed")
          assert %{status: 200} = baseline_me = progress_request(ctx, client, "GET", "/v2/me")
          assert json(baseline_me)["features"] == baseline_features(json(me)["features"])
        end

        assert %{status: 200} = detail = split_request(ctx, other, "GET", path)
        assert %{"item" => %{"request_revision" => 1, "seen" => false, "acknowledged" => false}} = json(detail)
        assert %{status: 200} = inbox = split_request(ctx, other, "GET", "/v2/inbox")
        assert json(inbox)["counts"] == %{"unresolved" => 1, "unseen" => 1}

        sent_before = agent_reads(ctx, id)
        agent_changes = agent_feed_after(ctx)

        changes = "/v2/changes?after=#{json(detail)["rev"]}"
        {conn, feed} = open_progress_feed(ctx, other, changes, [{"harklight-api-version", @split}])

        assert %{status: 200} = seen = mark_seen(ctx, surface, id, 1)
        assert %{"item" => %{"item_id" => ^id, "seen" => true, "acknowledged" => false} = item} = json(seen)

        # The other client of the same person receives the change, and the
        # unseen count moves.
        rev = item["rev"]
        {conn, event} = progress_change_at(conn, feed, rev)
        assert %{event: "item", id: ^rev, data: ^item} = event
        Mint.HTTP.close(conn)

        for client <- [other, :second_device] do
          assert %{status: 200} = batch = split_request(ctx, client, "GET", changes)
          assert [%{"kind" => "item", "data" => ^item}, %{"kind" => "counts", "data" => counts}] =
                   json(batch)["changes"]
          assert counts == %{"unresolved" => 1, "unseen" => 0}

          # A baseline client gets the same changes, without Seen.
          assert %{status: 200} = baseline = progress_request(ctx, client, "GET", changes)
          [item_change, counts_change] = json(batch)["changes"]
          expected = %{json(batch) | "changes" => [%{item_change | "data" => baseline_item(item)}, counts_change]}
          assert baseline.body == JSON.encode!(expected)
        end

        # Already seen: the current item, and no new change.
        assert %{status: 200} = repeat = mark_seen(ctx, other, id, 1)
        assert json(repeat)["item"] == item
        assert %{status: 200} = after_repeat =
                 split_request(ctx, other, "GET", "/v2/changes?after=#{json(seen)["rev"]}")
        assert json(after_repeat)["changes"] == []

        # Agents never observe it, on any version, and Acknowledged is unchanged.
        assert agent_reads(ctx, id) == sent_before
        assert agent_feed_after(ctx, agent_changes) == []

        assert %{status: 200} = listed = split_request(ctx, other, "GET", "/v2/inbox")
        assert [%{"item_id" => ^id, "seen" => true}] = json(listed)["items"]
        assert json(listed)["counts"] == %{"unresolved" => 1, "unseen" => 0}

        # A baseline client's inbox has no Seen, and keeps the added count.
        assert %{status: 200} = baseline_inbox = progress_request(ctx, other, "GET", "/v2/inbox")
        assert baseline_inbox.body ==
                 JSON.encode!(Map.update!(json(listed), "items", &Enum.map(&1, fn i -> baseline_item(i) end)))

        # Only the current revision can be marked; a new revision is unseen.
        assert %{status: 409} = stale = mark_seen(ctx, surface, id, 2)
        assert %{"error" => "stale_request", "field" => "request_revision"} = json(stale)

        assert %{status: 200} =
                 revise_progress(ctx, id, 1, Map.put(seen_request(), "title", "Revised"))
        assert %{status: 200} = revised = split_request(ctx, other, "GET", path)
        assert %{"item" => %{"request_revision" => 2, "seen" => false}} = json(revised)
        assert %{status: 409} = mark_seen(ctx, other, id, 1)
        assert %{status: 200} = again = mark_seen(ctx, other, id, 2)
        assert %{"item" => %{"request_revision" => 2, "seen" => true}} = json(again)

        for {body, field} <- [
              {%{}, "request_revision"},
              {%{"request_revision" => "2"}, "request_revision"},
              {%{"request_revision" => 0}, "request_revision"},
              {%{"request_revision" => 2, "extra" => true}, "extra"}
            ] do
          assert %{status: 400} = invalid = seen_write(ctx, surface, path <> "/seen", body)
          assert %{"error" => "invalid_field", "field" => ^field} = json(invalid)
        end

        assert %{status: 404} = missing = mark_seen(ctx, surface, "i999", 1)
        assert json(missing)["error"] == "not_found"
        assert %{status: 400} = shared = mark_seen(ctx, surface, "shared_abc", 1)
        assert json(shared)["error"] == "unsupported"

        # The interim paths are gone.
        assert %{status: 404} = seen_write(ctx, surface, path <> "/viewed", %{"request_revision" => 2})
      end
    end

    for surface <- [:device, :browser], kind <- [:request, :digest_fyi] do
      @tag surface: surface, unseen_kind: kind
      test "#{surface} reverses Seen for #{kind} without changing sender or acknowledgment", ctx do
        message = if ctx.unseen_kind == :request, do: seen_request(),
          else: progress_message() |> Map.delete("progress") |> Map.put("title", "Digest")
        id = send_progress(ctx, message)
        path = "/v2/items/#{id}"
        assert %{status: 200} = me = split_request(ctx, ctx.surface, "GET", "/v2/me")
        assert json(me)["features"]["unseen"] == true
        assert %{status: 200} = initial = split_request(ctx, :device, "GET", path)
        # Already Unseen is a no-op, including the projection revision.
        assert %{status: 200} = repeat = mark_unseen(ctx, ctx.surface, id, 1)
        assert json(repeat) == json(initial)
        assert %{status: 200} = mark_seen(ctx, ctx.surface, id, 1)
        assert %{status: 200} = before = split_request(ctx, :device, "GET", path)
        sent_before = agent_reads(ctx, id)
        agent_changes = agent_feed_after(ctx)
        changes = "/v2/changes?after=#{json(before)["rev"]}"
        {conn, feed} = open_progress_feed(ctx, :second_device, changes, [{"harklight-api-version", @split}])
        assert %{status: 200} = unseen = mark_unseen(ctx, ctx.surface, id, 1)
        assert %{"item" => %{"seen" => false, "acknowledged" => false} = item} = json(unseen)
        assert Map.drop(item, ["seen", "rev", "availability"]) == Map.drop(json(before)["item"], ["seen", "rev", "availability"])
        rev = item["rev"]
        {conn, event} = progress_change_at(conn, feed, rev)
        assert %{event: "item", id: ^rev, data: ^item} = event
        for client <- [:device, :browser, :second_device] do
          assert %{status: 200} = batch = split_request(ctx, client, "GET", changes)
          assert [%{"kind" => "item", "data" => ^item}, %{"kind" => "counts", "data" => counts}] = json(batch)["changes"]
          assert counts == %{"unresolved" => 1, "unseen" => 1}
          assert %{status: 200} = inbox = split_request(ctx, client, "GET", "/v2/inbox")
          assert json(inbox)["counts"] == counts
        end
        assert %{status: 200} = repeat = mark_unseen(ctx, :second_device, id, 1)
        assert json(repeat) == json(unseen)
        assert %{status: 200} = batch = split_request(ctx, :device, "GET", "/v2/changes?after=#{json(unseen)["rev"]}")
        assert json(batch)["changes"] == []
        Mint.HTTP.close(conn)
        assert agent_reads(ctx, id) == sent_before
        assert agent_feed_after(ctx, agent_changes) == []
        assert %{status: 409} = stale = mark_unseen(ctx, ctx.surface, id, 2)
        assert %{"error" => "stale_request", "field" => "request_revision"} = json(stale)
        assert %{status: 200} = mark_seen(ctx, :second_device, id, 1)
        assert %{status: 200} = mark_unseen(ctx, ctx.surface, id, 1)
        assert %{status: 404} = progress_request(ctx, ctx.surface, "POST", path <> "/unseen",
          [{"origin", ctx.origin}, {"content-type", "application/json"}], ~s({"request_revision":1}))
        assert %{status: 400} = shared = mark_unseen(ctx, ctx.surface, "shared_abc", 1)
        assert json(shared)["error"] == "unsupported"
        assert %{status: 404} = mark_unseen(ctx, ctx.surface, "i999", 1)
      end
    end

    test "Unseen preserves acknowledgment and is isolated from another person", ctx do
      id = send_progress(ctx, Map.delete(progress_message(), "progress"))
      assert %{status: 200} = acknowledge(ctx, :device, id, [{"harklight-api-version", @split}])
      sent_before = agent_reads(ctx, id)
      agent_changes = agent_feed_after(ctx)
      assert :ok = Relay.setup_person(ctx.relay, "other-unseen-person")
      assert {:ok, stranger} = Relay.setup_device_certificate(ctx.relay, "other-unseen-person",
        TLSFixtures.certificate_der!(ctx.certs, "future"))
      assert {:error, :not_found} = GenServer.call(ctx.relay, {:client_api, ClientAPI.Writes, {:unviewed, stranger, id, 1}})
      assert %{status: 200} = still = split_request(ctx, :device, "GET", "/v2/items/#{id}")
      assert %{"seen" => true, "acknowledged" => true} = json(still)["item"]
      assert %{status: 200} = unseen = mark_unseen(ctx, :browser, id, 1)
      assert %{"seen" => false, "acknowledged" => true} = item = json(unseen)["item"]
      assert item["terminal"] == json(still)["item"]["terminal"]
      assert agent_reads(ctx, id) == sent_before
      assert agent_feed_after(ctx, agent_changes) == []
      # A fresh acknowledgment still sets Seen on its own operation.
      fresh = send_progress(ctx, Map.delete(progress_message(), "progress"))
      assert %{status: 200} = acknowledged = acknowledge(ctx, :device, fresh, [{"harklight-api-version", @split}])
      assert %{"seen" => true, "acknowledged" => true} = json(acknowledged)["item"]
    end

    test "Unseen retains browser origin, body and revision boundaries", ctx do
      id = send_progress(ctx, seen_request())
      path = "/v2/items/#{id}/unseen"
      for origin <- [[], [{"origin", "https://other.test"}]] do
        assert %{status: 403} = split_request(ctx, :browser, "POST", path,
          [{"content-type", "application/json"} | origin], ~s({"request_revision":1}))
      end
      conn = ClientAPIFeedClient.connect(ctx.web_port, ctx.certs)
      assert {:ok, conn, response} = request(conn, "POST", path,
        [{"origin", ctx.origin}, {"harklight-api-version", @split}], ~s({"request_revision":1}))
      assert response.status == 401
      Mint.HTTP.close(conn)
      for body <- [%{}, %{"request_revision" => 0}, %{"request_revision" => "1"}, %{"request_revision" => 1, "extra" => true}] do
        assert %{status: 400} = seen_write(ctx, :device, path, body)
      end
      assert %{status: 200} = mark_seen(ctx, :device, id, 1)
      assert %{status: 200} = revise_progress(ctx, id, 1, Map.put(seen_request(), "title", "Revision two"))
      assert %{status: 409} = mark_unseen(ctx, :browser, id, 1)
      assert %{status: 200} = current = mark_unseen(ctx, :browser, id, 2)
      assert %{"seen" => false, "request_revision" => 2} = json(current)["item"]
    end

    test "bulk Seen reports one outcome per row in order", ctx do
      request = send_progress(ctx, seen_request())
      fyi = send_progress(ctx, progress_message())
      bar = send_progress(ctx, %{progress_message() | "progress" => %{"percent" => 40}})
      settled = send_progress(ctx, seen_request())
      stale = send_progress(ctx, progress_message())

      assert %{status: 200} =
               progress_request(ctx, :device, "POST", "/v2/items/#{settled}/answer",
                 [{"content-type", "application/json"}, {"idempotency-key", progress_op()}],
                 ~s({"request_revision":1,"choice":"later"}))

      assert %{status: 200} = mark_seen(ctx, :browser, request, 1)
      assert %{status: 200} = revise_progress(ctx, stale, 1, Map.put(progress_message(), "title", "New"))

      rows = [
        {fyi, 1, "seen"},
        {request, 1, "already_seen"},
        {bar, 1, "seen"},
        {settled, 1, "seen"},
        {stale, 1, "stale"},
        {"shared_0000", 1, "ineligible"},
        {"i999", 1, "ineligible"}
      ]

      snapshot = for {item, revision, _} <- rows, do: %{"item_id" => item, "request_revision" => revision}

      assert %{status: 200} = bulk =
               seen_write(ctx, :device, "/v2/items/seen", %{"items" => snapshot})

      assert json(bulk)["results"] ==
               for({item, revision, outcome} <- rows,
                   do: %{"item_id" => item, "request_revision" => revision, "outcome" => outcome})

      assert %{status: 200} = inbox = split_request(ctx, :browser, "GET", "/v2/inbox")
      seen = Map.new(json(inbox)["items"], &{&1["item_id"], &1["seen"]})
      assert %{^fyi => true, ^request => true, ^bar => true, ^stale => false} = seen

      assert %{status: 200} = repeat =
               seen_write(ctx, :browser, "/v2/items/seen", %{"items" => Enum.take(snapshot, 1)})
      assert [%{"outcome" => "already_seen"}] = json(repeat)["results"]

      assert %{status: 200} = empty = seen_write(ctx, :device, "/v2/items/seen", %{"items" => []})
      assert json(empty) == %{"results" => []}

      for body <- [%{}, %{"items" => [%{"item_id" => stale}]}, %{"items" => snapshot, "x" => 1},
                   %{"items" => [%{"item_id" => stale, "request_revision" => 2}, %{"item_id" => ""}]}] do
        assert %{status: 400} = invalid = seen_write(ctx, :device, "/v2/items/seen", body)
        assert %{"error" => "invalid_field", "field" => "items"} = json(invalid)
      end

      # The malformed snapshot wrote nothing.
      assert %{status: 200} = still = split_request(ctx, :device, "GET", "/v2/items/#{stale}")
      assert json(still)["item"]["seen"] == false
    end

    test "Seen survives a store restart", ctx do
      id = send_progress(ctx, seen_request())
      assert %{status: 200} = mark_seen(ctx, :device, id, 1)

      stop_supervised!(:web_origin)
      stop_supervised!(:web_relay)

      relay =
        start_supervised!(
          {Relay,
           store_path: Path.join(ctx.dir, "web.sqlite3"), enrollment_fixture_mode: true,
           progress_seen: true},
          restart: :temporary,
          id: :restarted_relay
        )

      assert {:ok, %{"item" => %{"item_id" => ^id, "seen" => true, "acknowledged" => false}}} =
               ClientAPI.Reads.item(relay, ctx.device, id)
      assert {:ok, 200, %{"item" => %{"seen" => false}}} =
        GenServer.call(relay, {:client_api, ClientAPI.Writes, {:unviewed, ctx.device, id, 1}})
      stop_supervised!(:restarted_relay)
      restored = start_supervised!({Relay, store_path: Path.join(ctx.dir, "web.sqlite3"),
        enrollment_fixture_mode: true, progress_seen: true}, id: :unseen_restarted_relay)
      assert {:ok, %{"item" => %{"seen" => false, "acknowledged" => false}}} =
        ClientAPI.Reads.item(restored, ctx.device, id)
    end

    test "an old app's Seen acknowledges and also marks Seen; each version reads its own names",
         ctx do
      id = send_progress(ctx, seen_request())
      sent_before = agent_reads(ctx, id)
      agent_changes = agent_feed_after(ctx)
      split_changes = "/v2/changes?after=#{json(split_request(ctx, :second_device, "GET", "/v2/inbox"))["rev"]}"

      # The old app (no version) taps its Seen checkmark: today's path and
      # today's reply.
      key = progress_op()
      assert %{status: 200} = flagged = acknowledge_baseline(ctx, :device, id, key)
      assert %{"item" => %{"seen" => true} = old_item} = json(flagged)
      refute Map.has_key?(old_item, "acknowledged")

      # A new client of the same person reads both states.
      assert %{status: 200} = read = split_request(ctx, :second_device, "GET", "/v2/items/#{id}")
      assert %{"item" => %{"acknowledged" => true, "seen" => true} = new_item} = json(read)
      assert baseline_item(new_item) == old_item
      assert %{status: 200} = batch = split_request(ctx, :second_device, "GET", split_changes)
      assert [%{"kind" => "item", "data" => ^new_item}, %{"kind" => "counts", "data" => counts}] =
               json(batch)["changes"]
      assert counts == %{"unresolved" => 1, "unseen" => 0}

      # The stored reply replays byte for byte to the old app, and in the
      # new shape to a new client repeating the same write.
      assert %{status: 200} = replay = acknowledge_baseline(ctx, :device, id, key)
      assert replay.body == flagged.body
      assert header(replay, "idempotent-replayed") == ["true"]
      assert %{status: 200} = new_replay = acknowledge(ctx, :second_device, id, [{"harklight-api-version", @split}], key)
      assert header(new_replay, "idempotent-replayed") == ["true"]
      assert json(new_replay) == %{json(flagged) | "item" => new_item}

      # Agents: today's names before the version, the new ones at it, and
      # never the viewed state.
      {baseline_sent, split_sent} = agent_reads(ctx, id)
      assert baseline_sent["message"]["seen"] == true
      refute Map.has_key?(baseline_sent["message"], "acknowledged")
      assert split_sent["message"]["acknowledged"] == true
      refute Map.has_key?(split_sent["message"], "seen")
      assert baseline_sent == Map.update!(split_sent, "message", &agent_baseline/1)
      assert elem(sent_before, 0)["message"]["seen"] == false

      [{baseline_feed, baseline_body}, {split_feed, _split_body}] = agent_feed_after(ctx, agent_changes, :bodies)
      assert [%{"kind" => "message", "data" => %{"seen" => true}}] = baseline_feed["changes"]
      assert [%{"kind" => "message", "data" => %{"acknowledged" => true} = data} = row] = split_feed["changes"]
      refute Map.has_key?(data, "seen")
      assert baseline_body == JSON.encode!(%{split_feed | "changes" => [%{row | "data" => agent_baseline(data)}]})
    end

    test "answering with the Seen action acknowledges and marks Seen; outcome kinds follow the version",
         ctx do
      id = send_progress(ctx, Map.delete(progress_message(), "progress"))
      agent_changes = agent_feed_after(ctx)

      # The old app answers its FYI with the stored Seen action.
      assert %{status: 200} = answered =
               progress_request(ctx, :device, "POST", "/v2/items/#{id}/answer",
                 [{"content-type", "application/json"}, {"idempotency-key", progress_op()}],
                 ~s({"request_revision":1,"choice":"seen"}))

      assert %{"item" => %{"terminal" => %{"answer" => %{"kind" => "seen"}}} = old_item} = json(answered)
      refute Map.has_key?(old_item, "acknowledged")

      assert %{status: 200} = read = split_request(ctx, :browser, "GET", "/v2/items/#{id}")
      assert %{"item" => %{"seen" => true, "terminal" => %{"answer" => %{"kind" => "acknowledged"}}} = new_item} =
               json(read)
      assert baseline_item(new_item) == old_item

      {baseline_sent, split_sent} = agent_reads(ctx, id)
      assert %{"outcome" => %{"kind" => "seen"}, "answer" => %{"acknowledgment" => "seen"}} =
               baseline_sent["message"]["terminal"]
      assert %{"outcome" => %{"kind" => "acknowledged"}, "answer" => %{"acknowledgment" => "seen"}} =
               split_sent["message"]["terminal"]
      assert baseline_sent == Map.update!(split_sent, "message", &agent_baseline/1)

      [{baseline_feed, _}, {split_feed, _}] = agent_feed_after(ctx, agent_changes, :bodies)
      assert Enum.any?(baseline_feed["changes"], &match?(%{"data" => %{"terminal" => %{"outcome" => %{"kind" => "seen"}}}}, &1))
      assert Enum.any?(split_feed["changes"], &match?(%{"data" => %{"terminal" => %{"outcome" => %{"kind" => "acknowledged"}}}}, &1))
      refute agent_feed_after(ctx, agent_changes) |> JSON.encode!() |> String.contains?("viewed")
    end

    test "bulk acknowledge keeps today's path and outcomes before the version and renames them at it",
         ctx do
      first = send_progress(ctx, Map.delete(progress_message(), "progress"))
      second = send_progress(ctx, Map.delete(progress_message(), "progress"))
      snapshot = fn id -> JSON.encode!(%{"items" => [%{"item_id" => id, "request_revision" => 1}]}) end
      headers = [{"content-type", "application/json"}, {"idempotency-key", progress_op()}]

      assert %{status: 200} = old = progress_request(ctx, :device, "POST", "/v2/items/seen", headers, snapshot.(first))
      assert [%{"outcome" => "marked"}] = json(old)["results"]
      assert %{status: 200} = old = progress_request(ctx, :device, "POST", "/v2/items/seen", headers, snapshot.(first))
      assert [%{"outcome" => "already_seen"}] = json(old)["results"]

      split = [{"harklight-api-version", @split} | headers]
      assert %{status: 200} = new = progress_request(ctx, :device, "POST", "/v2/items/acknowledge", split, snapshot.(second))
      assert [%{"outcome" => "marked"}] = json(new)["results"]
      assert %{status: 200} = new = progress_request(ctx, :device, "POST", "/v2/items/acknowledge", split, snapshot.(first))
      assert [%{"outcome" => "already_acknowledged"}] = json(new)["results"]

      # Both acknowledged items are Seen too.
      assert %{status: 200} = inbox = split_request(ctx, :device, "GET", "/v2/inbox")
      assert Enum.all?(json(inbox)["items"], &(&1["seen"] and &1["terminal"]["answer"]["kind"] == "acknowledged"))
    end
  end

  defp progress_paths(:agent, id),
    do: {"/v2/agent/messages/#{id}", "/v2/agent/changes", "message"}

  defp progress_paths(_, id), do: {"/v2/items/#{id}", "/v2/changes", "item"}

  defp assert_progress_change(ctx, surface, id, revision, seen, update) do
    {path, changes, kind} = progress_paths(surface, id)
    assert %{status: 200} = initial = progress_request(ctx, surface, "GET", changes)
    cursor = json(initial)["rev"]
    after_cursor = changes <> "?after=#{cursor}"

    live = open_progress_feed(ctx, surface, after_cursor)
    update.()

    assert %{status: 200} = batch = progress_request(ctx, surface, "GET", after_cursor)
    assert %{"changes" => rows, "more" => false} = json(batch)

    assert Enum.any?(rows, fn row ->
             match?(
               %{
                 "kind" => "entry",
                 "data" => %{
                   "kind" => "revision",
                   "item_id" => ^id,
                   "request_revision" => ^revision
                 }
               },
               row
             )
           end)

    assert %{"rev" => rev, "data" => projected} =
             Enum.find(rows, &(&1["kind"] == kind and &1["data"]["item_id"] == id))

    for {conn, feed} <- [live, open_progress_feed(ctx, surface, after_cursor)] do
      {conn, event} = progress_change_at(conn, feed, rev)
      assert %{event: ^kind, id: ^rev, data: ^projected} = event
      Mint.HTTP.close(conn)
    end

    assert %{status: 200} = item = progress_request(ctx, surface, "GET", path)
    assert [projected["seen"], json(item)[kind]["seen"]] == [seen, seen]

    if kind == "item" do
      assert %{status: 200} = inbox = progress_request(ctx, surface, "GET", "/v2/inbox")
      assert %{"items" => [%{"item_id" => ^id, "seen" => ^seen}]} = json(inbox)
    end
  end

  defp progress_agent(ctx, binary) do
    identity = Path.join(ctx.dir, "agent-identity")
    File.mkdir!(identity)
    File.chmod!(identity, 0o700)
    File.cp!(Path.join(ctx.certs, "a2.pem"), Path.join(identity, "identity.pem"))
    File.cp!(Path.join(ctx.certs, "a2.key"), Path.join(identity, "identity.key"))
    File.chmod!(Path.join(identity, "identity.key"), 0o600)

    ca = Path.join(ctx.certs, "ca.pem")
    ca_hash = Base.encode16(:crypto.hash(:sha256, File.read!(ca)), case: :lower)

    File.write!(
      Path.join(identity, "server.json"),
      JSON.encode!(%{
        "address" => "127.0.0.1",
        "name" => "relay.test",
        "port" => ctx.port,
        "ca_sha256" => ca_hash
      })
    )

    File.write!(Path.join(identity, "enrollment.json"), ~s({"device_id":"fixture-agent"}))

    args = [
      "--identity-dir",
      identity,
      "--ca-file",
      ca,
      "--device-port",
      "#{ctx.port}",
      "--state-dir",
      Path.join(ctx.dir, "agent-state")
    ]

    fn command ->
      assert {output, 0} =
               System.cmd(binary, args ++ command,
                 env: [{"NO_PROXY", "*"}, {"no_proxy", "*"}],
                 stderr_to_stdout: true
               )

      json(%{body: output})
    end
  end

  defp progress_agent_wire(ctx, op) do
    alias Exqlite.Sqlite3
    [path] = Path.wildcard(Path.join(ctx.dir, "agent-state/*/origin-feed.sqlite3"))
    assert {:ok, db} = Sqlite3.open(path)
    on_exit(fn -> Sqlite3.close(db) end)

    assert {:ok, statement} =
             Sqlite3.prepare(db, "SELECT payload FROM operations WHERE op_id = ?")

    assert :ok = Sqlite3.bind(statement, [op])
    assert {:row, [payload]} = Sqlite3.step(db, statement)
    :ok = Sqlite3.release(db, statement)
    json(%{body: payload})["prepared_request"]
  end

  defp stored_progress(ctx) do
    [record] = Map.values(:sys.get_state(ctx.relay).store.engine.messages)
    record
  end

  defp progress_message do
    %{
      "title" => "Working",
      "created_at" => 1,
      "message_type" => "fyi",
      "progress" => nil,
      "answer_ui" => %{
        "schema" => "attention-client.actions/1",
        "actions" => [
          %{
            "id" => "seen",
            "label" => "Seen",
            "kind" => "value",
            "value" => %{"acknowledgment" => "seen"}
          }
        ]
      }
    }
  end

  defp upload_progress_file(ctx) do
    file_headers = [
      {"idempotency-key", progress_op()},
      {"content-type", "text/plain"},
      {"content-length", "4"},
      {"content-disposition", "attachment; filename*=UTF-8''fixture.txt"}
    ]

    assert %{status: 201} =
             upload =
             progress_request(ctx, :agent, "POST", "/v2/files", file_headers, "file")

    json(upload)["file_id"]
  end

  defp send_progress(ctx, message, extra \\ %{}) do
    body = %{
      "sender" => "app:test",
      "session" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "message" => message
    }

    assert %{status: 200} =
             sent =
             progress_write(ctx, "POST", "/v2/agent/messages", Map.merge(body, extra), [])

    json(sent)["message"]["item_id"]
  end

  defp revise_progress(ctx, id, revision, message, extra \\ %{}) do
    progress_write(ctx, "PUT", "/v2/agent/messages/#{id}", Map.put(extra, "message", message), [
      {"if-match", Integer.to_string(revision)}
    ])
  end

  defp progress_write(ctx, method, path, body, headers) do
    headers = [{"idempotency-key", progress_op()}, {"content-type", "application/json"} | headers]
    progress_request(ctx, :agent, method, path, headers, JSON.encode!(body))
  end

  defp dismiss_progress(ctx, surface, id, revision, key) do
    headers = [
      {"content-type", "application/json"},
      {"idempotency-key", key},
      {"origin", ctx.origin}
    ]

    progress_request(
      ctx, surface, "POST", "/v2/items/#{id}/dismiss", headers,
      JSON.encode!(%{"request_revision" => revision})
    )
  end

  defp mark_progress_seen(ctx, surface, id) do
    headers = [
      {"content-type", "application/json"},
      {"idempotency-key", progress_op()},
      {"origin", ctx.origin}
    ]

    progress_request(ctx, surface, "POST", "/v2/items/#{id}/seen", headers)
  end

  defp progress_request(ctx, surface, method, path, headers \\ [], body \\ nil) do
    {conn, auth} = progress_connection(ctx, surface)
    assert {:ok, conn, response} = request(conn, method, path, auth ++ headers, body)
    Mint.HTTP.close(conn)
    response
  end

  defp progress_connection(ctx, :browser),
    do: {ClientAPIFeedClient.connect(ctx.web_port, ctx.certs), [{"cookie", cookie(ctx.cookie)}]}

  defp progress_connection(ctx, :device),
    do: {ClientAPIFeedClient.connect(ctx.port, ctx.certs, "b1"), []}

  defp progress_connection(ctx, :second_device),
    do: {ClientAPIFeedClient.connect(ctx.port, ctx.certs, "unknown"), []}

  defp progress_connection(ctx, :agent),
    do: {ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2"), []}

  defp open_progress_feed(ctx, surface, path, extra \\ []) do
    {conn, headers} = progress_connection(ctx, surface)
    headers = extra ++ headers

    assert {:ok, conn, ref} =
             Mint.HTTP.request(
               conn,
               "GET",
               path,
               [{"accept", "text/event-stream"} | headers],
               nil
             )

    {conn, feed} =
      ClientAPIFeedClient.await_open(conn, %{
        ref: ref,
        buffer: "",
        status: nil,
        headers: [],
        done: false
      })

    assert feed.status == 200
    {conn, feed}
  end

  defp progress_change_at(conn, feed, rev) do
    case ClientAPIFeedClient.events(conn, feed, 1) do
      {conn, _feed, [%{id: id} = event]} when id >= rev -> {conn, event}
      {conn, feed, [_]} -> progress_change_at(conn, feed, rev)
    end
  end

  defp progress_op, do: AttentionServer.ConversationFiles.new_upload_id()

  defp viewed_request do
    %{
      "title" => "Review",
      "created_at" => 1,
      "message_type" => "request",
      "answer_ui" => %{
        "schema" => "attention-client.actions/1",
        "actions" => [
          %{"id" => "later", "label" => "Later", "kind" => "value", "value" => %{"choice" => "later"}}
        ]
      }
    }
  end

  defp seen_request, do: viewed_request()

  defp split_request(ctx, surface, method, path, headers \\ [], body \\ nil),
    do: progress_request(ctx, surface, method, path, [{"harklight-api-version", @split} | headers], body)

  defp mark_seen(ctx, surface, id, revision),
    do: seen_write(ctx, surface, "/v2/items/#{id}/seen", %{"request_revision" => revision})

  defp mark_unseen(ctx, surface, id, revision),
    do: seen_write(ctx, surface, "/v2/items/#{id}/unseen", %{"request_revision" => revision})

  defp seen_write(ctx, surface, path, body) do
    headers = [{"content-type", "application/json"}, {"origin", ctx.origin}]
    split_request(ctx, surface, "POST", path, headers, JSON.encode!(body))
  end

  defp acknowledge(ctx, surface, id, version, key \\ progress_op()) do
    headers = [{"content-type", "application/json"}, {"idempotency-key", key}, {"origin", ctx.origin}]
    progress_request(ctx, surface, "POST", "/v2/items/#{id}/acknowledge", version ++ headers, "{}")
  end

  defp acknowledge_baseline(ctx, surface, id, key \\ progress_op()) do
    headers = [{"content-type", "application/json"}, {"idempotency-key", key}, {"origin", ctx.origin}]
    progress_request(ctx, surface, "POST", "/v2/items/#{id}/seen", headers, "{}")
  end

  # The baseline shape of a 2026-12-12 Item, written out independently of the
  # Server's translation: `acknowledged` was `seen`, Seen did not exist, and
  # the Seen action's answer kind was `seen`.
  defp baseline_item(item) do
    item
    |> Map.delete("seen")
    |> Map.delete("acknowledged")
    |> Map.put("seen", item["acknowledged"])
    |> then(fn
      %{"terminal" => %{"answer" => %{"kind" => "acknowledged"}}} = i -> put_in(i, ["terminal", "answer", "kind"], "seen")
      i -> i
    end)
  end

  defp agent_baseline(message) do
    message
    |> Map.delete("acknowledged")
    |> Map.put("seen", message["acknowledged"])
    |> then(fn
      %{"terminal" => %{"outcome" => %{"kind" => "acknowledged"}}} = m -> put_in(m, ["terminal", "outcome", "kind"], "seen")
      m -> m
    end)
  end

  defp baseline_features(features) do
    features
    |> Map.delete("seen")
    |> Map.delete("unseen")
    |> then(fn f ->
      case Map.pop(f, "bulk_acknowledge") do
        {nil, f} -> f
        {value, f} -> Map.put(f, "bulk_seen", value)
      end
    end)
  end

  # The Agent's reads of a sent message, before and at 2026-12-12.
  defp agent_reads(ctx, id) do
    path = "/v2/agent/messages/#{id}"
    assert %{status: 200} = baseline = progress_request(ctx, :agent, "GET", path)
    assert %{status: 200} = split = split_request(ctx, :agent, "GET", path)
    refute split.body |> String.contains?("viewed")
    {json(baseline), json(split)}
  end

  defp agent_feed_after(ctx) do
    assert %{status: 200} = head = progress_request(ctx, :agent, "GET", "/v2/agent/changes?after=0")
    json(head)["rev"]
  end

  defp agent_feed_after(ctx, rev, form \\ :changes) do
    path = "/v2/agent/changes?after=#{rev}"
    assert %{status: 200} = baseline = progress_request(ctx, :agent, "GET", path)
    assert %{status: 200} = split = split_request(ctx, :agent, "GET", path)

    case form do
      :changes -> json(baseline)["changes"] ++ json(split)["changes"]
      :bodies -> [{json(baseline), baseline.body}, {json(split), split.body}]
    end
  end

  # -- web origin fixture ---------------------------------------------------

  defp web_origin(%{dir: dir, certs: certs}, extra, relay_options \\ []) do
    skill_path = Path.join(dir, "skills/harklight-agent/SKILL.md")
    File.mkdir_p!(Path.dirname(skill_path))
    File.write!(skill_path, "---\nname: harklight-agent\nversion: \"0.1.0\"\n---\n\n# Agent")
    port = available_port()
    origin = "https://relay.test:#{port}"

    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    relay =
      start_supervised!(
        {Relay,
         [
           store_path: Path.join(dir, "web.sqlite3"),
           join_configuration: join,
           dashboard_origin: origin,
           enrollment_fixture_mode: true
         ] ++ relay_options},
        restart: :temporary,
        id: :web_relay
      )

    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, owner_key} = DeviceIdentity.from_certificate(owner_cert)

    assert {:ok, _} =
             Relay.setup_device_certificate(
               relay,
               person,
               TLSFixtures.certificate_der!(certs, "a2")
             )

    start_supervised!(
      {DashboardHTTPS,
       [
         relay: relay,
         owner_person: person,
         port: port,
         ip: {127, 0, 0, 1},
         certfile: Path.join(certs, "server.pem"),
         keyfile: Path.join(certs, "server.key"),
         skill_path: skill_path,
         client_api_routes: Keyword.get(extra, :client_api_routes, [TestRoutes])
       ] ++ extra},
      id: :web_origin
    )

    sessions = {:global, {DashboardHTTPS, relay}}
    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, owner_key)
    {:ok, cookie, _} = DashboardBrowserSession.redeem(sessions, credential["sign_in_token"])

    %{
      relay: relay,
      person: person,
      web_port: port,
      origin: origin,
      cookie: cookie,
      sessions: sessions
    }
  end

  defp server_opts(%{dir: dir, certs: certs}) do
    [
      store_path: Path.join(dir, "server.sqlite3"),
      certfile: Path.join(certs, "server.pem"),
      keyfile: Path.join(certs, "server.key"),
      cacertfile: Path.join(certs, "ca.pem"),
      enrollment_enabled: false
    ]
  end

  defp child?(server, id),
    do:
      Enum.any?(Supervisor.which_children(server), &match?({^id, pid, _, _} when is_pid(pid), &1))

  # -- HTTP client ------------------------------------------------------------

  defp device_connect(%{port: port, certs: certs}, name, protocol) do
    Mint.HTTP.connect(:https, "127.0.0.1", port,
      hostname: "relay.test",
      protocols: [protocol],
      mode: :passive,
      transport_opts: [
        versions: [:"tlsv1.3"],
        cacertfile: Path.join(certs, "ca.pem"),
        certfile: Path.join(certs, "#{name}.pem"),
        keyfile: Path.join(certs, "#{name}.key"),
        server_name_indication: ~c"relay.test",
        timeout: 5_000
      ]
    )
  end

  defp browser_connect(%{web_port: port, certs: certs}, protocol) do
    Mint.HTTP.connect(:https, "127.0.0.1", port,
      hostname: "relay.test",
      protocols: [protocol],
      mode: :passive,
      transport_opts: [
        versions: [:"tlsv1.3"],
        cacertfile: Path.join(certs, "ca.pem"),
        server_name_indication: ~c"relay.test",
        timeout: 5_000
      ]
    )
  end

  defp raw_connect(certs, port, name) do
    :ssl.connect({127, 0, 0, 1}, port,
      versions: [:"tlsv1.3"],
      verify: :verify_peer,
      cacertfile: String.to_charlist(Path.join(certs, "ca.pem")),
      certfile: String.to_charlist(Path.join(certs, "#{name}.pem")),
      keyfile: String.to_charlist(Path.join(certs, "#{name}.key")),
      server_name_indication: ~c"relay.test",
      active: false,
      mode: :binary,
      packet: :raw
    )
  end

  defp recv_until(socket, pattern, buffer) do
    if String.contains?(buffer, pattern) do
      buffer
    else
      assert {:ok, data} = :ssl.recv(socket, 0, 5_000)
      recv_until(socket, pattern, buffer <> data)
    end
  end

  # A TLS 1.3 client may finish its side of the handshake before the server
  # rejects the certificate, so refusal shows on connect or on the first read.
  defp tls_refused?(ctx, name) do
    capture_log(fn ->
      result =
        case device_connect(ctx, name, :http2) do
          {:error, _} ->
            true

          {:ok, conn} ->
            match?({:error, _, _}, request(conn, "GET", "/v2/whoami"))
        end

      send(self(), {:tls_refused, result})
    end)

    assert_received {:tls_refused, result}
    result
  end

  defp request(conn, method, path, headers \\ [], body \\ nil) do
    case Mint.HTTP.request(
           conn,
           method,
           path,
           headers,
           body || if(method in ~w(POST PUT), do: "{}")
         ) do
      {:ok, conn, ref} -> collect(conn, ref, %{headers: [], body: ""})
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp collect(conn, ref, acc) do
    case Mint.HTTP.recv(conn, 0, 5_000) do
      {:ok, conn, responses} ->
        acc =
          Enum.reduce(responses, acc, fn
            {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
            {:headers, ^ref, headers}, acc -> Map.update(acc, :headers, headers, &(&1 ++ headers))
            {:data, ^ref, data}, acc -> Map.update(acc, :body, data, &(&1 <> data))
            {:done, ^ref}, acc -> Map.put(acc, :done, true)
            _other, acc -> acc
          end)

        if acc[:done], do: {:ok, conn, acc}, else: collect(conn, ref, acc)

      {:error, conn, reason, _responses} ->
        {:error, conn, reason}
    end
  end

  defp header(response, name),
    do: for({key, value} <- Map.get(response, :headers, []), key == name, do: value)

  defp json(response) do
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    body
  end

  defp cookie(value), do: "__Host-harklight=#{value}"

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
