defmodule AttentionServer.APNSPushTest.Provider do
  @moduledoc false

  def init(opts), do: opts

  def call(conn, {test_pid, response_agent}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    send(test_pid, {:apns_request, conn.method, conn.request_path, conn.req_headers, body})

    response = Agent.get(response_agent, & &1)
    response = if is_function(response, 1), do: response.(conn.request_path), else: response

    case response do
      {status, response_body} ->
        Plug.Conn.send_resp(conn, status, response_body)

      {status, response_headers, response_body} ->
        conn =
          Enum.reduce(response_headers, conn, fn {name, value}, conn ->
            Plug.Conn.put_resp_header(conn, name, value)
          end)

        Plug.Conn.send_resp(conn, status, response_body)
    end
  end
end

defmodule AttentionServer.APNSPushTest.Relay do
  @moduledoc false

  use GenServer

  def start_link(owner, enable_responses, claim_responses) do
    GenServer.start_link(__MODULE__, {owner, enable_responses, claim_responses})
  end

  @impl true
  def init({owner, enable_responses, claim_responses}) do
    {:ok,
     %{
       owner: owner,
       enable_responses: enable_responses,
       claim_responses: claim_responses
     }}
  end

  @impl true
  def handle_call(:enable_push, _from, state) do
    {response, responses} = take_response(state.enable_responses, :ok)
    send(state.owner, {:apns_relay_enable, response, System.monotonic_time(:millisecond)})
    {:reply, response, %{state | enable_responses: responses}}
  end

  def handle_call({:claim_push, _now_ms}, _from, state) do
    {claim_response, responses} = take_response(state.claim_responses, :empty)
    send(state.owner, {:apns_relay_claim, claim_response})

    reply =
      case claim_response do
        :empty -> {:ok, nil}
        claim -> {:ok, claim}
      end

    {:reply, reply, %{state | claim_responses: responses}}
  end

  def handle_call({:finish_push, _claim, outcome, _now_ms}, _from, state) do
    send(state.owner, {:apns_relay_finish, outcome})
    {:reply, :ok, state}
  end

  defp take_response([response | rest], _default), do: {response, rest}
  defp take_response([], default), do: {default, []}
end

defmodule AttentionServer.APNSPushTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AttentionServer.{
    APNS,
    ChangeLog,
    ClientAPIFeedClient,
    DeviceIdentity,
    Engine,
    JSON,
    PushHTTP,
    PushRelayClient,
    Relay,
    RelayReaders,
    Server,
    TLSFixtures
  }

  alias AttentionServer.PushDispatcher.Worker

  @provider_profile "harklight-sandbox"
  @production_profile "harklight-production"
  @device_token String.duplicate("ab", 32)
  @test_server String.duplicate("a1", 16)

  setup_all do
    certs = TLSFixtures.create!(server_san: "DNS:relay.test,IP:127.0.0.1")
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "attention-apns-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    key_path = Path.join(dir, "AuthKey_TESTKEYID1.p8")
    production_key_path = Path.join(dir, "AuthKey_TESTKEYID2.p8")

    for path <- [key_path, production_key_path] do
      {_output, 0} =
        System.cmd("openssl", [
          "genpkey",
          "-algorithm",
          "EC",
          "-pkeyopt",
          "ec_paramgen_curve:P-256",
          "-out",
          path
        ])

      assert :ok = File.chmod(path, 0o600)
    end

    {:ok, response_agent} = Agent.start_link(fn -> {200, ""} end)
    on_exit(fn -> if Process.alive?(response_agent), do: Agent.stop(response_agent) end)

    port = available_port()

    {:ok, provider} =
      Bandit.start_link(
        plug: {AttentionServer.APNSPushTest.Provider, {self(), response_agent}},
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: port,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        startup_log: false
      )

    Process.unlink(provider)
    on_exit(fn -> if Process.alive?(provider), do: Supervisor.stop(provider) end)

    %{
      certs: certs,
      dir: dir,
      key_path: key_path,
      production_key_path: production_key_path,
      provider_port: port,
      provider_response: response_agent
    }
  end

  for flags <- [:default, :stale_off] do
    test "v2 (#{flags}) bounds a stalled first push, dispatches to another device and retries after restart",
         ctx do
      log = capture_log(fn -> assert_bounded_push_and_restart(ctx, unquote(flags)) end)
      assert_bounded_push_log(log)
    end
  end

  test "one APNs endpoint delivers for both accounts and removes only the signed-out binding", ctx do
    store_path = Path.join(ctx.dir, "multi-account-push.sqlite3")
    server = start_apns_server(ctx, store_path)
    relay = Server.relay(server)
    {sender_a, _device_a} = setup_test_devices(relay, ctx.certs)

    assert :ok = Relay.setup_person(relay, "person-b")

    assert {:ok, device_b} =
             Relay.setup_device_certificate(
               relay,
               "person-b",
               TLSFixtures.certificate_der!(ctx.certs, "b1")
             )

    assert :ok = Relay.setup_sender(relay, device_b, "app:test")

    assert register_push(server, ctx.certs, "a1", @device_token, 1, op(1)).status == 200
    assert register_push(server, ctx.certs, "a2", @device_token, 1, op(2)).status == 200
    assert register_push(server, ctx.certs, "b1", @device_token, 1, op(4)).status == 200
    assert %{"state" => "canceled", "revision" => 1} = push_settings(server, ctx.certs, "a1")

    assert :ok = Supervisor.stop(server)
    server = start_apns_server(ctx, store_path)
    relay = Server.relay(server)

    # The canceled row persists across restart, like a binding canceled by
    # the former cross-account rule. An authenticated fresh PUT recovers it.
    assert %{"state" => "canceled", "revision" => 1} = push_settings(server, ctx.certs, "a1")

    assert %{"state" => "ready", "binding_id" => binding_b} =
             push_settings(server, ctx.certs, "b1")

    assert register_push(server, ctx.certs, "a1", @device_token, 1, op(6)).status == 412
    restored = register_push(server, ctx.certs, "a1", @device_token, 2, op(7))
    assert restored.status == 200

    assert %{"revision" => 2, "binding_id" => binding_a} =
             json(restored)["settings"]["push"]

    assert :ok = Supervisor.stop(server)
    server = start_apns_server(ctx, store_path)
    relay = Server.relay(server)

    assert %{"state" => "ready", "binding_id" => ^binding_a} =
             push_settings(server, ctx.certs, "a1")

    assert %{"state" => "ready", "binding_id" => ^binding_b} =
             push_settings(server, ctx.certs, "b1")

    forward_test_message(relay, sender_a)
    forward_test_message(relay, device_b)

    notifications =
      for _ <- 1..2, into: %{} do
        assert_receive {:apns_request, "POST", path, headers, body}, 12_000
        assert path == "/3/device/#{@device_token}"

        assert {:ok, %{"attention" => %{"locator" => locator}}} =
                 JSON.decode_line(body <> "\n")

        {locator["person_id"], {locator["binding_id"], Map.new(headers)["apns-collapse-id"]}}
      end

    assert %{"person-a" => {^binding_a, collapse_a}, "person-b" => {^binding_b, collapse_b}} =
             notifications

    assert is_binary(collapse_a) and is_binary(collapse_b)
    refute collapse_a == collapse_b

    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)

    removed =
      v2(server, ctx.certs, "a1", "DELETE", "/v2/devices/me/push", nil, [
        {"idempotency-key", op(5)}
      ])

    assert removed.status == 200
    assert %{"state" => "canceled", "revision" => 3} = json(removed)["settings"]["push"]
    assert %{"revision" => 1, "binding_id" => ^binding_b} = push_settings(server, ctx.certs, "b1")
  end

  defp assert_bounded_push_log(log) do
    assert log =~ ~r/event=harklight_apns_attempt duration_ms=\d+ outcome=timeout\b/

    assert length(
             Regex.scan(
               ~r/event=harklight_apns_attempt duration_ms=\d+ outcome=provider_accepted\b/,
               log
             )
           ) == 2

    refute log =~ @device_token
    refute log =~ "First push"
  end

  test "a provider transport failure keeps retry identity and emits retrievable safe cause",
       ctx do
    %{certs: certs, key_path: key_path} = ctx
    claim_id = op(98)
    now = System.system_time(:millisecond)
    refused_port = available_port()

    config =
      APNS.prepare!(
        key_path: key_path,
        key_id: "TESTKEYID1",
        team_id: "TESTTEAMID",
        endpoint: %{
          address: {127, 0, 0, 1},
          hostname: "relay.test",
          port: refused_port,
          cacerts: [ca_der(certs)]
        }
      )

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: claim_id,
      profile_id: @provider_profile,
      address: @device_token,
      registered_at: now,
      presentation: :alert
    }

    log =
      capture_log(fn ->
        case APNS.send(config, claim, nil) do
          {%{state: "retry", reason: nil}, _token_cache} -> :ok
          _ -> flunk("expected provider retry outcome")
        end
      end)

    assert log =~ "event=harklight_failure"
    assert log =~ "operation=apns_dispatch"
    assert log =~ "phase=push_request"
    assert log =~ "cause=connection_refused"
    assert log =~ "outcome=retry"
    assert log =~ "operation_id=#{claim_id}"
    refute log =~ @device_token
    refute log =~ "AuthKey_TESTKEYID1"
  end

  test "APNs honors a Retry-After value beyond one day", ctx do
    Agent.update(ctx.provider_response, fn _ ->
      {503, [{"retry-after", "86401"}], ""}
    end)

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(97),
      profile_id: @provider_profile,
      address: @device_token,
      registered_at: System.system_time(:millisecond),
      presentation: :background
    }

    {outcome, _cached_token} = APNS.send(APNS.prepare!(apns_options(ctx)), claim, nil)

    assert outcome.state == "retry"
    assert outcome.retry_after_ms == 86_401_000
  end

  test "APNs Unregistered 410 invalidates the registered endpoint", ctx do
    registered_at = System.system_time(:millisecond)

    Agent.update(ctx.provider_response, fn _ ->
      {410,
       JSON.encode!(%{
         "reason" => "Unregistered",
         "timestamp" => registered_at
       })}
    end)

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(98),
      profile_id: @provider_profile,
      address: @device_token,
      registered_at: registered_at,
      presentation: :background
    }

    {outcome, _token_cache} = APNS.send(APNS.prepare!(apns_options(ctx)), claim, nil)

    assert outcome.state == "endpoint_invalid"
    assert outcome.http_status == 410
    assert outcome.reason == "Unregistered"
    assert outcome.invalidated_at_ms == registered_at
  end

  test "a dispatcher started without options bounds a stalled provider attempt", ctx do
    claim = dispatcher_claim()
    relay = start_dispatcher_test_relay(self(), [:ok], [claim])
    owner = self()

    stalled_send = fn _config, _claim, _cached_token ->
      send(owner, {:stalled_attempt, self()})

      receive do
        :release_stalled_attempt -> {%{state: "provider_accepted"}, nil}
      end
    end

    {:ok, dispatcher} =
      AttentionServer.PushDispatcher.start_link(
        relay: relay,
        apns: apns_options(ctx) ++ [attempt_timeout_ms: 200],
        apns_send: stalled_send
      )

    Process.unlink(dispatcher)
    on_exit(fn -> if Process.alive?(dispatcher), do: GenServer.stop(dispatcher) end)

    log =
      capture_log(fn ->
        assert_receive {:stalled_attempt, attempt}, 2_000
        monitor = Process.monitor(attempt)
        assert_receive {:apns_relay_finish, %{state: "retry"}}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^attempt, _reason}, 2_000
      end)

    assert log =~ ~r/event=harklight_apns_attempt duration_ms=\d+ outcome=timeout\b/
  end

  test "a configured dispatcher recovers after its initial start fails with backoff", ctx do
    claim = dispatcher_claim()
    relay = start_dispatcher_test_relay(self(), [{:error, :not_ready}, :ok], [claim])
    dispatcher = start_dispatcher(relay, ctx)

    assert_receive {:apns_relay_enable, {:error, :not_ready}, first_attempt}, 1_000
    assert Process.alive?(dispatcher)
    assert_receive {:apns_relay_enable, :ok, recovered_attempt}, 3_000
    assert recovered_attempt - first_attempt >= 200

    assert_receive {:fake_apns_sink, ^claim}, 1_000
    assert_receive {:apns_relay_finish, %{state: "provider_accepted"}}, 1_000
  end

  test "a configured dispatcher retries a failed restart and sends through the fake APNs sink",
       ctx do
    claim = dispatcher_claim()
    relay = start_dispatcher_test_relay(self(), [:ok, {:error, :not_ready}, :ok], [:empty, claim])
    dispatcher = start_dispatcher(relay, ctx)

    assert_receive {:apns_relay_enable, :ok, first_attempt}, 1_000
    assert_receive {:apns_relay_claim, :empty}, 1_000
    worker = :sys.get_state(dispatcher).child
    assert is_pid(worker)
    Process.exit(worker, :kill)

    assert_receive {:apns_relay_enable, {:error, :not_ready}, failed_restart}, 3_000
    assert failed_restart - first_attempt >= 200
    assert_receive {:apns_relay_enable, :ok, recovered_restart}, 3_000
    assert recovered_restart - failed_restart >= 400

    assert_receive {:fake_apns_sink, ^claim}, 1_000
    assert_receive {:apns_relay_finish, %{state: "provider_accepted"}}, 1_000
  end

  test "alert payload fitting respects APNs byte limits for long alert titles", ctx do
    %{certs: certs, key_path: key_path, provider_port: provider_port} = ctx
    now = System.system_time(:millisecond)

    config =
      APNS.prepare!(
        key_path: key_path,
        key_id: "TESTKEYID1",
        team_id: "TESTTEAMID",
        endpoint: %{
          address: {127, 0, 0, 1},
          hostname: "relay.test",
          port: provider_port,
          cacerts: [ca_der(certs)]
        }
      )

    locator = %{
      "v" => 2,
      "binding_id" => op(94),
      "person_id" => "person-a",
      "device_id" => String.duplicate("a", 64),
      "item_id" => "i7",
      "rev" => 21
    }

    body_preview = String.duplicate("名", 160)

    claim = %{
      server: @test_server,
      claim_id: op(97),
      profile_id: @provider_profile,
      address: @device_token,
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert,
      quiet: true,
      alert: %{
        "title" => String.duplicate("名", 5_000),
        "body" => body_preview,
        "body_truncated" => false
      },
      locator: locator
    }

    {outcome, _cached_token} = APNS.send(config, claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert byte_size(body) <= 4_096

    assert {:ok, %{"aps" => %{"alert" => %{"body" => ^body_preview, "title" => title}}} = payload} =
             JSON.decode_line(body <> "\n")

    assert payload["aps"]["interruption-level"] == "passive"
    refute Map.has_key?(payload["aps"], "sound")
    assert String.ends_with?(title, "…")
    assert payload["attention"]["server"] == @test_server
    assert payload["attention"]["locator"] == locator

    loud_claim = Map.delete(claim, :quiet)
    {loud_outcome, _cached_token} = APNS.send(config, loud_claim, nil)
    assert loud_outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, loud_body}, 12_000
    assert byte_size(loud_body) <= 4_096
    assert {:ok, loud_payload} = JSON.decode_line(loud_body <> "\n")
    assert loud_payload["aps"]["sound"] == "default"
    refute Map.has_key?(loud_payload["aps"], "interruption-level")
  end

  test "chat alerts preserve their target through fitting and use a separate collapse id", ctx do
    config = chat_provider_config(ctx)
    claim = chat_claim()
    {outcome, _} = APNS.send(config, claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, headers, body}, 12_000
    assert {"apns-collapse-id", "attention-chat-sync-" <> @test_server} in headers
    assert byte_size(body) <= 4_096
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["attention"]["server"] == @test_server
    assert payload["attention"]["locator"] == claim.locator
    assert payload["aps"]["content-available"] == 1
    assert payload["aps"]["badge"] == 2
    assert payload["aps"]["sound"] == "default"
    refute Map.has_key?(payload["aps"], "interruption-level")
    assert String.ends_with?(payload["aps"]["alert"]["title"], "…")

    ordinary = %{claim | locator: Map.delete(claim.locator, "target")}
    {outcome, _} = APNS.send(config, ordinary, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, headers, body}, 12_000
    assert {"apns-collapse-id", "attention-sync-" <> @test_server} in headers
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["attention"]["server"] == @test_server
    assert payload["attention"]["locator"] == ordinary.locator
  end

  test "APNs requests leave expiration to provider policy when a push has no deadline", ctx do
    now = System.system_time(:millisecond)

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(91),
      profile_id: @provider_profile,
      address: @device_token,
      registered_at: now,
      presentation: :alert
    }

    {outcome, _cached_token} = APNS.send(APNS.prepare!(apns_options(ctx)), claim, nil)

    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, headers, _body}, 12_000
    refute Enum.any?(headers, fn {name, _value} -> String.downcase(name) == "apns-expiration" end)
  end

  test "a chat locator that cannot fit or fails identity validation is never sent without its target",
       ctx do
    config = chat_provider_config(ctx)
    claim = chat_claim()

    for locator <- [
          Map.put(claim.locator, "item_id", String.duplicate("x", 5_000)),
          Map.put(claim.locator, "binding_id", "invalid"),
          Map.put(claim.locator, "extra", "invalid")
        ] do
      {outcome, _} = APNS.send(config, %{claim | locator: locator}, nil)
      assert outcome.state == "blocked_configuration"
      refute_receive {:apns_request, _, _, _, _}
    end
  end

  test "chat preview is shortened before dropping any destination field", ctx do
    claim = chat_claim()
    claim = %{claim | alert: %{"title" => "Agent", "body" => String.duplicate("名", 5_000)}}
    {outcome, _} = APNS.send(chat_provider_config(ctx), claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _, _, body}, 12_000
    assert byte_size(body) <= 4_096
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["attention"]["server"] == @test_server
    assert payload["attention"]["locator"] == claim.locator
    assert payload["aps"]["alert"]["title"] == "Agent"
    assert String.ends_with?(payload["aps"]["alert"]["body"], "…")
  end

  defp chat_provider_config(ctx) do
    APNS.prepare!(
      key_path: ctx.key_path,
      key_id: "TESTKEYID1",
      team_id: "TESTTEAMID",
      endpoint: %{
        address: {127, 0, 0, 1},
        hostname: "relay.test",
        port: ctx.provider_port,
        cacerts: [ca_der(ctx.certs)]
      }
    )
  end

  defp test_locator do
    %{
      "v" => 2,
      "binding_id" => op(95),
      "person_id" => "person-a",
      "device_id" => String.duplicate("a", 64),
      "item_id" => "i7",
      "rev" => 21
    }
  end

  defp chat_claim do
    now = System.system_time(:millisecond)

    %{
      server: @test_server,
      claim_id: op(96),
      profile_id: @provider_profile,
      address: @device_token,
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert,
      badge: 2,
      alert: %{"title" => String.duplicate("名", 5_000), "body" => "Reply preview"},
      locator: Map.put(test_locator(), "target", "chat")
    }
  end

  test "grouped names stay exact and oversized groups report the remaining count", ctx do
    %{certs: certs, key_path: key_path, provider_port: provider_port} = ctx
    now = System.system_time(:millisecond)

    config =
      APNS.prepare!(
        key_path: key_path,
        key_id: "TESTKEYID1",
        team_id: "TESTTEAMID",
        endpoint: %{
          address: {127, 0, 0, 1},
          hostname: "relay.test",
          port: provider_port,
          cacerts: [ca_der(certs)]
        }
      )

    exact_names = String.duplicate("名", 90) <> "A, " <> String.duplicate("界", 90) <> "B"

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(92),
      profile_id: @provider_profile,
      address: @device_token,
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert,
      alert: %{"title" => "2 new requests", "body" => exact_names},
      preserve_alert_body: true
    }

    {outcome, _cached_token} = APNS.send(config, claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert byte_size(body) <= 4_096

    assert {:ok, %{"aps" => %{"alert" => %{"body" => ^exact_names}}}} =
             JSON.decode_line(body <> "\n")

    first_name = String.duplicate("first-name-", 200)
    second_name = String.duplicate("second-name-", 240)
    third_name = "Third name"
    oversized_names = Enum.join([first_name, second_name, third_name], ", ")

    oversized_claim =
      Map.merge(claim, %{
        claim_id: op(91),
        alert: %{"title" => "3 new requests", "body" => oversized_names},
        grouped_alert_names: [first_name, second_name, third_name]
      })

    {oversized_outcome, _cached_token} = APNS.send(config, oversized_claim, nil)
    assert oversized_outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, oversized_body}, 12_000
    assert byte_size(oversized_body) <= 4_096

    assert {:ok, %{"aps" => %{"alert" => %{"body" => oversized_alert_body}}}} =
             JSON.decode_line(oversized_body <> "\n")

    assert oversized_alert_body == first_name <> ", and 2 more"
    refute oversized_alert_body =~ second_name
    refute oversized_alert_body =~ third_name
  end

  test "a single oversized display name uses a neutral sender label", ctx do
    %{certs: certs, key_path: key_path, provider_port: provider_port} = ctx

    config =
      APNS.prepare!(
        key_path: key_path,
        key_id: "TESTKEYID1",
        team_id: "TESTTEAMID",
        endpoint: %{
          address: {127, 0, 0, 1},
          hostname: "relay.test",
          port: provider_port,
          cacerts: [ca_der(certs)]
        }
      )

    oversized_name = String.duplicate("private-name-", 400)
    now = System.system_time(:millisecond)

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(90),
      profile_id: @provider_profile,
      address: @device_token,
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert,
      alert: %{"title" => oversized_name, "body" => "New attention is ready."},
      preserve_alert_title: true
    }

    {outcome, _cached_token} = APNS.send(config, claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert byte_size(body) <= 4_096

    assert {:ok, %{"aps" => %{"alert" => %{"title" => "Sender", "body" => preview}}}} =
             JSON.decode_line(body <> "\n")

    assert preview == "New attention is ready."
    refute body =~ oversized_name
  end

  test "a long legacy message ID still yields a compact opaque locator", ctx do
    %{certs: certs, key_path: key_path, provider_port: provider_port} = ctx

    config =
      APNS.prepare!(
        key_path: key_path,
        key_id: "TESTKEYID1",
        team_id: "TESTTEAMID",
        endpoint: %{
          address: {127, 0, 0, 1},
          hostname: "relay.test",
          port: provider_port,
          cacerts: [ca_der(certs)]
        }
      )

    person = "person-a"
    device = String.duplicate("b", 64)
    origin = String.duplicate("a", 64)
    message_id = String.duplicate("m", 5_000)

    {:ok, engine} = Engine.setup_person(Engine.new(), person)
    {:ok, engine} = Engine.setup_device(engine, person, device)
    {:ok, engine} = Engine.setup_device(engine, person, origin)
    {:ok, engine} = Engine.setup_sender(engine, origin, "app:test")

    register = %{
      "v" => 1,
      "type" => "push_register",
      "op_id" => op(96),
      "revision" => 1,
      "profile_id" => @provider_profile,
      "address_kind" => "apns_token",
      "address" => @device_token
    }

    {engine, {:ok, register_reply}} =
      Engine.request_line(engine, device, JSON.encode!(register) <> "\n")

    assert {:ok, %{"binding_id" => binding_id}} = JSON.decode_line(register_reply)

    forward = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => op(95),
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => message_id,
        "created_at" => 1,
        "title" => "Long identity fixture"
      }
    }

    {engine, {:ok, forward_reply}} =
      Engine.request_line(engine, origin, JSON.encode!(forward) <> "\n")

    assert {:ok, %{"seq" => 1}} = JSON.decode_line(forward_reply)

    assert {:ok, engine, claim} =
             Engine.claim_push(engine, System.system_time(:millisecond) + 300_001)

    assert claim.binding_id == binding_id
    assert claim.locator["person_id"] == person
    assert claim.locator["device_id"] == device
    assert claim.locator["item_id"] == "i1"
    claim = put_in(claim.locator["rev"], 3)

    {outcome, _cached_token} = APNS.send(config, claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert byte_size(body) <= 4_096
    refute body =~ message_id
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["aps"]["alert"]["body"] == "Long identity fixture"
    assert payload["aps"]["badge"] == 1

    assert payload["attention"] == %{
             "v" => 2,
             "type" => "sync",
             "server" => engine.relay_instance_id,
             "locator" => claim.locator
           }

    assert {:ok, engine} =
             Engine.finish_push(engine, claim, outcome, System.system_time(:millisecond) + 1)

    {_engine, {:ok, status_reply}} =
      Engine.request_line(
        engine,
        device,
        JSON.encode!(%{"v" => 1, "type" => "push_status"}) <> "\n"
      )

    assert {:ok, status} = JSON.decode_line(status_reply)
    assert status["push"]["state"] == "ready"
  end

  test "a push is shaped for the API version its binding's registering build declared", ctx do
    %{certs: certs, dir: dir} = ctx
    store_path = Path.join(dir, "relay.sqlite3")

    {:ok, first_server} =
      Server.start_link(server_options(certs, store_path) ++ [apns: apns_options(ctx)])

    Process.unlink(first_server)
    on_exit(fn -> if Process.alive?(first_server), do: Supervisor.stop(first_server) end)
    assert :ok = Supervisor.terminate_child(first_server, :push_dispatcher)

    relay = Server.relay(first_server)
    assert :ok = Relay.setup_person(relay, "person-a")

    assert {:ok, a1_key} =
             Relay.setup_device_certificate(relay, "person-a", TLSFixtures.certificate_der!(certs, "a1"))

    assert {:ok, _a2_key} =
             Relay.setup_device_certificate(relay, "person-a", TLSFixtures.certificate_der!(certs, "a2"))

    assert :ok = Relay.setup_sender(relay, a1_key, "app:test")

    # A build declaring 2026-12-10 is older than the test build's test-only
    # change (2099-01-01), so its request is read through that change too.
    registered =
      v2(
        first_server,
        certs,
        "a2",
        "PUT",
        "/v2/devices/me/push",
        %{"api_version_test_token" => @device_token, "environment" => "sandbox", "revision" => 1},
        [{"idempotency-key", op(1)}, {"harklight-api-version", "2026-12-10"}]
      )

    assert registered.status == 200, registered.body

    # Kept under a string key, so an older Server can still open the store.
    assert [binding] = Map.values(:sys.get_state(relay).store.engine.push_bindings)
    assert binding["api_version"] == "2026-12-10"
    refute Map.has_key?(binding, :api_version)

    accept_test_delivery(relay, a1_key, 3, "versioned-push", %{
      "display_name" => "api-version-test",
      "body" => "current body"
    })

    assert :ok = Supervisor.stop(first_server)
    make_queued_push_eligible(store_path)

    {:ok, server} = Server.start_link(server_options(certs, store_path) ++ [apns: apns_options(ctx)])
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)

    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert {:ok, payload} = JSON.decode_line(body <> "\n")

    assert payload["aps"]["alert"] == %{
             "title" => "api-version-test",
             "body" => "shaped for an older build"
           }
  end

  test "authenticated token registration survives restart and alerts with sender identity and locator",
       ctx do
    %{certs: certs, dir: dir, key_path: key_path, provider_port: provider_port} = ctx
    store_path = Path.join(dir, "relay.sqlite3")

    endpoint = %{
      address: {127, 0, 0, 1},
      hostname: "relay.test",
      port: provider_port,
      cacerts: [ca_der(certs)]
    }

    apns = [key_path: key_path, key_id: "TESTKEYID1", team_id: "TESTTEAMID", endpoint: endpoint]
    assert %{profiles: %{@provider_profile => %{private_key: _}}} = APNS.prepare!(apns)
    assert APNS.profile_id?(@provider_profile)
    assert APNS.profile_id?(@production_profile)
    refute APNS.profile_id?("harklight-unknown")

    {:ok, first_server} =
      Server.start_link(server_options(certs, store_path) ++ [apns: apns])

    Process.unlink(first_server)
    on_exit(fn -> if Process.alive?(first_server), do: Supervisor.stop(first_server) end)
    assert :ok = Supervisor.terminate_child(first_server, :push_dispatcher)

    relay = Server.relay(first_server)
    assert :ok = Relay.setup_person(relay, "person-a")

    assert {:ok, a1_key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a1")
             )

    assert {:ok, a2_key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a2")
             )

    assert :ok = Relay.setup_sender(relay, a1_key, "app:test")
    persisted_server = :sys.get_state(relay).store.engine.relay_instance_id
    assert persisted_server =~ ~r/\A[0-9a-f]{32}\z/

    assert {:ok, unknown_key} =
             DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, "unknown"))

    assert {:error, :forbidden} =
             Relay.request_line(
               relay,
               unknown_key,
               JSON.encode!(%{
                 "v" => 1,
                 "type" => "push_register",
                 "op_id" => op(90),
                 "revision" => 1,
                 "profile_id" => @provider_profile,
                 "address_kind" => "apns_token",
                 "address" => @device_token
               }) <> "\n"
             )

    # The app device reads the persisted server identity and registers over v2.
    me = v2(first_server, certs, "a2", "GET", "/v2/me")
    assert me.status == 200
    assert json(me)["server"]["id"] == persisted_server

    registered =
      register_push(first_server, certs, "a2", String.upcase(@device_token), 1, op(1))

    assert registered.status == 200

    assert %{
             "state" => "ready",
             "revision" => 1,
             "binding_id" => binding_id,
             "environment" => "sandbox"
           } = json(registered)["settings"]["push"]

    assert AttentionServer.Message.uuid_v4?(binding_id)
    refute String.downcase(registered.body) =~ @device_token
    assert push_settings(first_server, certs, "a2") == json(registered)["settings"]["push"]

    accept_test_delivery(
      relay,
      a1_key,
      3,
      "apns-delivery",
      %{
        "body" => "  bounded   preview\nfrom sender  ",
        "display_name" => "  Agent\nλ / name  ",
        "answer_ui" => %{
          "schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
        }
      }
    )

    assert {:ok, pre_restart_rev} = ChangeLog.head(:sys.get_state(relay).store, "person-a")
    assert pre_restart_rev > json(registered)["rev"]
    refute_receive {:apns_request, _, _, _}, 100

    assert :ok = Supervisor.stop(first_server)
    make_queued_push_eligible(store_path)

    {:ok, server} = Server.start_link(server_options(certs, store_path) ++ [apns: apns])
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)

    assert_receive {:apns_request, method, path, headers, body}, 12_000
    assert method == "POST"
    assert path == "/3/device/#{@device_token}"
    headers = Map.new(headers)
    assert headers["apns-topic"] == "co.clicketyclacks.Harklight"
    assert headers["apns-push-type"] == "alert"
    assert headers["apns-priority"] == "10"
    assert headers["apns-collapse-id"] =~ ~r/\Aattention-sync-[0-9a-f]{32}\z/
    assert String.starts_with?(headers["authorization"], "bearer ")
    assert {:ok, payload} = JSON.decode_line(body <> "\n")

    relay = Server.relay(server)
    assert {:ok, current_rev} = ChangeLog.head(:sys.get_state(relay).store, "person-a")
    alert_rev = get_in(payload, ["attention", "locator", "rev"])
    assert is_integer(alert_rev) and pre_restart_rev <= alert_rev and alert_rev <= current_rev
    assert :sys.get_state(relay).store.engine.relay_instance_id == persisted_server

    assert payload == %{
             "aps" => %{
               "alert" => %{
                 "title" => "  Agent\nλ / name  ",
                 "body" => "bounded preview from sender"
               },
               "category" => "harklight.expanded.single.v1",
               "badge" => 1,
               "content-available" => 1,
               "sound" => "default"
             },
             "attention" => %{
               "v" => 2,
               "type" => "sync",
               "server" => persisted_server,
               "locator" => %{
                 "v" => 2,
                 "binding_id" => binding_id,
                 "person_id" => "person-a",
                 "device_id" => a2_key,
                 "item_id" => "i1",
                 "rev" => alert_rev
               }
             }
           }

    refute body =~ "private title"
    refute body =~ @device_token

    jwt = String.replace_prefix(headers["authorization"], "bearer ", "")
    [header64, claims64, signature64] = String.split(jwt, ".")
    assert {:ok, header_json} = Base.url_decode64(header64, padding: false)
    assert {:ok, claims_json} = Base.url_decode64(claims64, padding: false)
    assert {:ok, signature} = Base.url_decode64(signature64, padding: false)

    assert {:ok, %{"alg" => "ES256", "kid" => "TESTKEYID1"}} =
             JSON.decode_line(header_json <> "\n")

    assert {:ok, %{"iss" => "TESTTEAMID", "iat" => iat}} = JSON.decode_line(claims_json <> "\n")
    assert is_integer(iat)
    assert byte_size(signature) == 64
    assert_jwt_signature(key_path, dir, header64 <> "." <> claims64, signature)

    assert json(v2(server, certs, "a2", "GET", "/v2/me"))["server"]["id"] == persisted_server
    inbox = v2(server, certs, "a2", "GET", "/v2/inbox")
    assert inbox.status == 200

    assert [%{"item_id" => item_id}] =
             Enum.filter(
               json(inbox)["items"],
               &(&1["message"]["message_id"] == "apns-delivery")
             )

    assert item_id == payload["attention"]["locator"]["item_id"]
    assert_push_settings_state(server, certs, "a2", "ready")

    # The same request again is its stored response; the key cannot name another token.
    retry = register_push(server, certs, "a2", String.upcase(@device_token), 1, op(1))
    assert retry.status == 200
    assert {"idempotent-replayed", "true"} in retry.headers
    assert json(retry)["settings"]["push"]["binding_id"] == binding_id

    conflict = register_push(server, certs, "a2", String.duplicate("cd", 32), 1, op(1))
    assert conflict.status == 409
    assert json(conflict)["error"] == "idempotency_conflict"

    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)

    answered =
      v2(
        server,
        certs,
        "a2",
        "POST",
        "/v2/items/#{item_id}/answer",
        %{"request_revision" => 1, "comment" => "received"},
        [{"idempotency-key", op(4)}]
      )

    assert answered.status == 200
    assert json(answered)["item"]["terminal"]["state"] == "answered"

    assert {:ok, terminal_rev} = ChangeLog.head(:sys.get_state(relay).store, "person-a")
    assert {:ok, nil} = Relay.claim_push(relay, System.system_time(:millisecond) + 1_000)
    assert {:ok, claim} = Relay.claim_push(relay, System.system_time(:millisecond) + 300_001)
    assert claim.high == 2
    assert claim.address == @device_token
    assert claim.presentation == :background
    assert claim.badge == 0

    {outcome, _token} = APNS.send(APNS.prepare!(apns), claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, quiet_headers, quiet_body}, 12_000
    quiet_headers = Map.new(quiet_headers)
    assert quiet_headers["apns-push-type"] == "alert"
    assert quiet_headers["apns-priority"] == "10"
    assert quiet_headers["apns-collapse-id"] =~ ~r/\Aattention-terminal-sync-[0-9a-f]{32}\z/
    assert {:ok, quiet_payload} = JSON.decode_line(quiet_body <> "\n")

    assert quiet_payload == %{
             "aps" => %{"badge" => 0, "content-available" => 1},
             "attention" =>
               put_in(payload["attention"]["locator"]["rev"], terminal_rev)["attention"]
           }

    assert terminal_rev > alert_rev
    batch = v2(server, certs, "a2", "GET", "/v2/changes?after=#{alert_rev}")
    assert batch.status == 200

    assert Enum.any?(json(batch)["changes"], fn row ->
             row["kind"] == "item" and row["data"]["item_id"] == item_id and
               row["data"]["terminal"]["state"] == "answered" and row["rev"] <= terminal_rev
           end)

    assert :ok =
             Relay.finish_push(
               relay,
               claim,
               outcome,
               System.system_time(:millisecond) + 300_002
             )

    removed =
      v2(server, certs, "a2", "DELETE", "/v2/devices/me/push", nil, [
        {"idempotency-key", op(5)}
      ])

    assert removed.status == 200
    assert %{"state" => "canceled", "revision" => 2} = json(removed)["settings"]["push"]
    assert push_settings(server, certs, "a2")["state"] == "canceled"
  end

  test "each registered profile persists and routes its push to the matching APNs environment",
       ctx do
    %{
      certs: certs,
      dir: dir,
      key_path: key_path,
      production_key_path: production_key_path,
      provider_port: sandbox_port
    } = ctx

    production_port = available_port()
    parent = self()

    production_receiver =
      spawn(fn ->
        receive do
          request -> send(parent, {:production_apns_request, request})
        end
      end)

    on_exit(fn ->
      if Process.alive?(production_receiver), do: Process.exit(production_receiver, :kill)
    end)

    {:ok, production_provider} =
      Bandit.start_link(
        plug:
          {AttentionServer.APNSPushTest.Provider, {production_receiver, ctx.provider_response}},
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: production_port,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        startup_log: false
      )

    Process.unlink(production_provider)

    on_exit(fn ->
      if Process.alive?(production_provider), do: Supervisor.stop(production_provider)
    end)

    endpoint = fn port ->
      %{address: {127, 0, 0, 1}, hostname: "relay.test", port: port, cacerts: [ca_der(certs)]}
    end

    apns = [
      team_id: "TESTTEAMID",
      profiles: %{
        @provider_profile => [key_path: key_path, key_id: "TESTKEYID1"],
        @production_profile => [key_path: production_key_path, key_id: "TESTKEYID2"]
      },
      endpoint: %{
        @provider_profile => endpoint.(sandbox_port),
        @production_profile => endpoint.(production_port)
      }
    ]

    store_path = Path.join(dir, "profile-routing.sqlite3")
    {:ok, server} = Server.start_link(server_options(certs, store_path) ++ [apns: apns])
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)

    relay = Server.relay(server)
    {sender_key, sandbox_key} = setup_test_devices(relay, certs)

    assert {:ok, production_key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "unknown")
             )

    sandbox_register =
      request_frame(relay, sandbox_key, %{
        "type" => "push_register",
        "op_id" => op(81),
        "revision" => 1,
        "profile_id" => @provider_profile,
        "address_kind" => "apns_token",
        "address" => @device_token
      })

    production_register =
      request_frame(relay, production_key, %{
        "type" => "push_register",
        "op_id" => op(82),
        "revision" => 1,
        "profile_id" => @production_profile,
        "address_kind" => "apns_token",
        "address" => String.duplicate("cd", 32)
      })

    assert %{
             "type" => "ok",
             "revision" => 1,
             "profile_id" => @provider_profile,
             "binding_id" => sandbox_binding
           } = sandbox_register

    assert %{
             "type" => "ok",
             "revision" => 1,
             "profile_id" => @production_profile,
             "binding_id" => production_binding
           } = production_register

    assert %{"push" => %{"profile_id" => @provider_profile, "binding_id" => ^sandbox_binding}} =
             request_frame(relay, sandbox_key, %{"type" => "push_status"})

    assert %{
             "push" => %{"profile_id" => @production_profile, "binding_id" => ^production_binding}
           } =
             request_frame(relay, production_key, %{"type" => "push_status"})

    assert %{"type" => "error", "reason" => "invalid_field", "field" => "profile_id"} =
             request_frame(relay, production_key, %{
               "type" => "push_register",
               "op_id" => op(83),
               "revision" => 2,
               "profile_id" => "harklight-unknown",
               "address_kind" => "apns_token",
               "address" => String.duplicate("ef", 32)
             })

    assert %{"type" => "ok", "seq" => 1} =
             request_frame(relay, sender_key, %{
               "type" => "forward",
               "op_id" => op(84),
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "per-device-apns-environment",
                 "created_at" => 1,
                 "title" => "Environment routing"
               }
             })

    config = APNS.prepare!(apns)
    send_at = System.system_time(:millisecond) + 300_001

    for _binding <- [sandbox_binding, production_binding] do
      assert {:ok, claim} = Relay.claim_push(relay, send_at)
      {outcome, _token} = APNS.send(config, claim, nil)
      assert outcome.state == "provider_accepted"
      assert :ok = Relay.finish_push(relay, claim, outcome, send_at + 1)
    end

    assert {:ok, nil} = Relay.claim_push(relay, send_at + 2)

    assert_receive {:apns_request, "POST", "/3/device/#{@device_token}", sandbox_headers, _body},
                   12_000

    assert_receive {:production_apns_request,
                    {:apns_request, "POST", "/3/device/" <> production_token, production_headers,
                     _body}},
                   12_000

    assert production_token == String.duplicate("cd", 32)
    assert jwt_key_id(sandbox_headers) == "TESTKEYID1"
    assert jwt_key_id(production_headers) == "TESTKEYID2"

    assert :ok = Supervisor.stop(server)
    {:ok, restarted} = Server.start_link(server_options(certs, store_path) ++ [apns: apns])
    Process.unlink(restarted)
    on_exit(fn -> if Process.alive?(restarted), do: Supervisor.stop(restarted) end)

    restarted_relay = Server.relay(restarted)

    assert %{"push" => %{"profile_id" => @provider_profile, "binding_id" => ^sandbox_binding}} =
             request_frame(restarted_relay, sandbox_key, %{"type" => "push_status"})

    assert %{
             "push" => %{"profile_id" => @production_profile, "binding_id" => ^production_binding}
           } =
             request_frame(restarted_relay, production_key, %{"type" => "push_status"})
  end

  test "a production binding never falls back to the sandbox key", ctx do
    config = APNS.prepare!(apns_options(ctx))
    now = System.system_time(:millisecond)

    claim = %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(85),
      profile_id: @production_profile,
      address: String.duplicate("cd", 32),
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert
    }

    capture_log(fn ->
      assert {%{state: "blocked_configuration", http_status: nil, request_id: nil}, nil} =
               APNS.send(config, claim, nil)
    end)

    refute_receive {:apns_request, _, _, _, _}, 100
  end

  test "provider error text cannot echo the token through durable status", ctx do
    %{certs: certs, dir: dir, provider_response: response_agent} = ctx
    Agent.update(response_agent, fn _ -> {400, JSON.encode!(%{"reason" => @device_token})} end)

    store_path = Path.join(dir, "reason-redaction.sqlite3")
    server = start_apns_server(ctx, store_path)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender_key, app_key} = setup_test_devices(relay, certs)

    assert register_push(server, certs, "a2", @device_token, 1, op(21)).status == 200
    accept_test_delivery(relay, sender_key, 40, "reason-redaction")
    send_queued_push(ctx, relay)

    assert_receive {:apns_request, "POST", _path, _headers, _body}, 12_000
    assert_push_settings_state(server, certs, "a2", "blocked_configuration")

    binding = stored_binding(relay, app_key)
    refute Map.has_key?(binding.last_outcome, "reason")
    refute inspect(binding.last_outcome) =~ @device_token
    refute v2(server, certs, "a2", "GET", "/v2/settings").body =~ @device_token

    assert :ok = Supervisor.stop(server)
  end

  test "coalesced and retried hints alert only for newly unresolved attention", ctx do
    store_path = Path.join(ctx.dir, "presentation.sqlite3")
    server = start_apns_server(ctx, store_path)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender, recipient} = setup_test_devices(relay, ctx.certs)

    forward = fn relay, id, operation ->
      request_frame(relay, sender, %{
        "type" => "forward",
        "op_id" => op(operation),
        "message" => %{
          "sender_id" => "app:test",
          "message_id" => id,
          "created_at" => 1,
          "title" => "private title"
        }
      })
    end

    answer = fn relay, id, operation ->
      request_frame(relay, recipient, %{
        "type" => "answer",
        "op_id" => op(operation),
        "sender_id" => "app:test",
        "message_id" => id,
        "answer" => "done"
      })
    end

    accepted = %{
      state: "provider_accepted",
      http_status: 200,
      request_id: nil,
      reason: nil,
      retry_after_ms: 0,
      invalidated_at_ms: nil
    }

    retry = %{accepted | state: "retry", http_status: nil}

    assert %{"type" => "ok", "revision" => 1} =
             request_frame(relay, recipient, %{
               "type" => "push_register",
               "op_id" => op(60),
               "revision" => 1,
               "profile_id" => @provider_profile,
               "address_kind" => "apns_token",
               "address" => @device_token
             })

    assert %{"seq" => 1} = forward.(relay, "first", 61)
    assert %{"seq" => 2} = answer.(relay, "first", 62)
    now = System.system_time(:millisecond) + 300_001

    assert {:ok, quiet} = Relay.claim_push(relay, now)
    assert quiet.high == 2
    assert quiet.presentation == :background
    assert :ok = Relay.finish_push(relay, quiet, retry, now + 1)

    assert :ok = Supervisor.stop(server)
    server = start_apns_server(ctx, store_path)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)

    assert %{"seq" => 3} = forward.(relay, "second", 63)
    assert {:ok, mixed} = Relay.claim_push(relay, now + 300_001)
    assert mixed.high == 3
    assert mixed.presentation == :alert
    assert :ok = Relay.finish_push(relay, mixed, retry, now + 300_002)

    assert %{"seq" => 4} = answer.(relay, "second", 64)
    assert {:ok, answered} = Relay.claim_push(relay, now + 600_003)
    assert answered.high == 4
    assert answered.presentation == :background
    assert :ok = Relay.finish_push(relay, answered, accepted, now + 600_004)
  end

  test "terminal sync does not re-alert an older unresolved delivery", ctx do
    server = start_apns_server(ctx, Path.join(ctx.dir, "older-unresolved.sqlite3"))
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender, recipient} = setup_test_devices(relay, ctx.certs)

    assert %{"type" => "ok"} =
             request_frame(relay, recipient, %{
               "type" => "push_register",
               "op_id" => op(70),
               "revision" => 1,
               "profile_id" => @provider_profile,
               "address_kind" => "apns_token",
               "address" => @device_token
             })

    message = fn id, operation ->
      request_frame(relay, sender, %{
        "type" => "forward",
        "op_id" => op(operation),
        "message" => %{
          "sender_id" => "app:test",
          "message_id" => id,
          "created_at" => 1,
          "title" => "private title"
        }
      })
    end

    assert %{"seq" => 1} = message.("older", 71)
    now = System.system_time(:millisecond) + 300_001
    assert {:ok, first} = Relay.claim_push(relay, now)
    assert first.presentation == :alert

    assert :ok =
             Relay.finish_push(
               relay,
               first,
               %{state: "provider_accepted", http_status: 200},
               now + 1
             )

    assert %{"seq" => 2} = message.("already-answered", 72)

    assert %{"seq" => 3} =
             request_frame(relay, recipient, %{
               "type" => "answer",
               "op_id" => op(73),
               "sender_id" => "app:test",
               "message_id" => "already-answered",
               "answer" => "done"
             })

    assert {:ok, terminal} = Relay.claim_push(relay, now + 300_001)
    assert terminal.high == 3
    assert terminal.presentation == :background
    assert terminal.badge == 1
    assert APNS.request_payload(terminal)["aps"] == %{"content-available" => 1, "badge" => 1}
  end

  test "Progress is omitted from the existing APNs badge but ordinary progress fields count",
       ctx do
    server = start_apns_server(ctx, Path.join(ctx.dir, "progress-badge.sqlite3"))
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender, recipient} = setup_test_devices(relay, ctx.certs)

    assert %{"type" => "ok"} =
             request_frame(relay, recipient, %{
               "type" => "push_register",
               "op_id" => op(4_100),
               "revision" => 1,
               "profile_id" => @provider_profile,
               "address_kind" => "apns_token",
               "address" => @device_token
             })

    seen = %{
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

    progress_message = fn id, progress ->
      %{
        "sender_id" => "app:test",
        "message_id" => id,
        "created_at" => 1,
        "title" => "Build the inbox update",
        "answer_ui" => seen,
        "message_type" => "fyi",
        "progress" => progress
      }
    end

    for {id, progress, operation} <- [
          {"progress-complete", %{"percent" => 100, "segments" => []}, 4_101},
          {"progress-malformed", nil, 4_102}
        ] do
      assert %{"type" => "ok"} =
               request_frame(relay, sender, %{
                 "type" => "forward",
                 "op_id" => op(operation),
                 "message" => progress_message.(id, progress)
               })
    end

    request_with_progress = %{
      "sender_id" => "app:test",
      "message_id" => "ordinary-request",
      "created_at" => 1,
      "title" => "Review the change",
      "message_type" => "request",
      "progress" => %{"percent" => 50},
      "answer_ui" => %{
        "schema" => "attention-client.actions/1",
        "actions" => [
          %{
            "id" => "later",
            "label" => "Later",
            "kind" => "value",
            "value" => %{"choice" => "later"}
          }
        ]
      }
    }

    assert %{"type" => "ok", "seq" => 3} =
             request_frame(relay, sender, %{
               "type" => "forward",
               "op_id" => op(4_103),
               "message" => request_with_progress
             })

    send_at = System.system_time(:millisecond) + 300_001
    assert {:ok, claim} = Relay.claim_push(relay, send_at)
    assert claim.high == 3
    assert claim.badge == 1

    {outcome, _cached_token} = APNS.send(APNS.prepare!(apns_options(ctx)), claim, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["aps"]["badge"] == 1

    assert :ok = Relay.finish_push(relay, claim, outcome, send_at + 1)
  end

  # docs/progress-seen.md "Badges and counts": a binding registered by a build
  # at 2026-12-12 or later counts unseen items, and Seen on any client sends it
  # a badge-only push; a binding registered by an earlier build keeps today's
  # badge and is never sent one.
  test "a 2026-12-12 binding's badge counts unseen items and follows Seen; an earlier binding's does not",
       ctx do
    store_path = Path.join(ctx.dir, "unseen-badge.sqlite3")

    server =
      start_test_server(
        server_options(ctx.certs, store_path) ++ [apns: apns_options(ctx), progress_seen: true]
      )

    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender, app} = setup_test_devices(relay, ctx.certs)
    split = [{"harklight-api-version", "2026-12-12"}]

    assert json(v2(server, ctx.certs, "a2", "GET", "/v2/me", nil, split))["features"]["seen"] == true
    refute Map.has_key?(json(v2(server, ctx.certs, "a2", "GET", "/v2/me"))["features"], "seen")

    register = fn revision, headers, operation ->
      body = %{"token" => @device_token, "environment" => "sandbox", "revision" => revision}
      response = v2(server, ctx.certs, "a2", "PUT", "/v2/devices/me/push", body, [{"idempotency-key", op(operation)} | headers])
      assert response.status == 200
      refute Map.has_key?(json(response)["settings"]["push"], "badge")
    end

    # The interim badge member is gone: refused as any unknown member is.
    refused =
      v2(server, ctx.certs, "a2", "PUT", "/v2/devices/me/push",
        %{"token" => @device_token, "environment" => "sandbox", "revision" => 1, "badge" => "unviewed"},
        [{"idempotency-key", op(4_199)} | split])

    assert refused.status == 400
    assert %{"error" => "invalid_field", "field" => "badge"} = json(refused)

    register.(1, split, 4_200)

    forward = fn id, operation ->
      assert %{"type" => "ok"} =
               request_frame(relay, sender, %{
                 "type" => "forward",
                 "op_id" => op(operation),
                 "message" => %{"sender_id" => "app:test", "message_id" => id, "created_at" => 1, "title" => id}
               })
    end

    forward.("first", 4_201)
    forward.("second", 4_202)

    send_at = System.system_time(:millisecond) + 300_001
    accepted = %{state: "provider_accepted", http_status: 200}
    assert {:ok, alert} = Relay.claim_push(relay, send_at)
    assert alert.badge_counts == %{unresolved: 2, unseen: 2}
    assert sent(alert).badge == 2
    assert :ok = Relay.finish_push(relay, alert, accepted, send_at + 1)
    assert {:ok, nil} = Relay.claim_push(relay, send_at + 2)

    inbox = json(v2(server, ctx.certs, "a2", "GET", "/v2/inbox", nil, split))["items"]
    [first, second] = Enum.map(inbox, &(&1["item_id"]))

    see = fn item ->
      v2(server, ctx.certs, "a2", "POST", "/v2/items/#{item}/seen", %{"request_revision" => 1}, split)
    end

    assert see.(first).status == 200
    assert %{state: "queued", pending_badge: _} = stored_binding(relay, app)

    assert {:ok, badge} = Relay.claim_push(relay, send_at + 3)
    assert %{stream: :badge, presentation: :background, locator: nil} = badge
    assert badge.badge_counts == %{unresolved: 2, unseen: 1}
    assert {:send, shaped} = Worker.shape(badge)
    assert shaped.badge == 1

    {outcome, _cached_token} = APNS.send(APNS.prepare!(apns_options(ctx)), shaped, nil)
    assert outcome.state == "provider_accepted"
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["aps"] == %{"content-available" => 1, "badge" => 1}
    assert :ok = Relay.finish_push(relay, badge, outcome, send_at + 4)

    refute Map.has_key?(stored_binding(relay, app), :pending_badge)
    assert {:ok, nil} = Relay.claim_push(relay, send_at + 5)

    # Seeing it again changes no count and queues nothing.
    assert see.(first).status == 200
    assert {:ok, nil} = Relay.claim_push(relay, send_at + 6)

    # Reversing Seen reuses the same badge-only pipeline, increasing unseen
    # without reopening or changing unresolved work.
    assert v2(server, ctx.certs, "a2", "POST", "/v2/items/#{first}/unseen",
      %{"request_revision" => 1}, split).status == 200
    assert {:ok, reversal} = Relay.claim_push(relay, send_at + 6)
    assert reversal.badge_counts == %{unresolved: 2, unseen: 2}
    assert {:send, shaped_reversal} = Worker.shape(reversal)
    assert shaped_reversal.badge == 2
    assert :ok = Relay.finish_push(relay, reversal, accepted, send_at + 6)
    assert see.(first).status == 200
    assert {:ok, restored} = Relay.claim_push(relay, send_at + 6)
    assert restored.badge_counts == %{unresolved: 2, unseen: 1}
    assert :ok = Relay.finish_push(relay, restored, accepted, send_at + 6)

    # A binding registered without a version keeps today's badge: every open
    # item counts, so the badge-only work Seen queues for it is dropped
    # unsent and settled.
    register.(2, [], 4_203)
    assert see.(second).status == 200
    assert {:ok, %{stream: :badge} = unchanged} = Relay.claim_push(relay, send_at + 7)
    assert unchanged.badge_counts == %{unresolved: 2, unseen: 0}
    assert Worker.shape(unchanged) == :unchanged
    assert :ok = Relay.finish_push(relay, unchanged, %{state: "suppressed"}, send_at + 8)
    refute Map.has_key?(stored_binding(relay, app), :pending_badge)
    refute Map.has_key?(stored_binding(relay, app), "pending_badge_before")
    assert {:ok, nil} = Relay.claim_push(relay, send_at + 9)

    forward.("third", 4_204)
    assert {:ok, today} = Relay.claim_push(relay, send_at + 600_000)
    assert today.badge_counts == %{unresolved: 3, unseen: 1}
    assert sent(today).badge == 3

    {outcome, _cached_token} = APNS.send(APNS.prepare!(apns_options(ctx)), sent(today), nil)
    assert_receive {:apns_request, "POST", _path, _headers, body}, 12_000
    assert {:ok, payload} = JSON.decode_line(body <> "\n")
    assert payload["aps"]["badge"] == 3
    assert :ok = Relay.finish_push(relay, today, outcome, send_at + 600_001)

    register.(3, split, 4_205)
    forward.("fourth", 4_206)
    assert {:ok, unseen} = Relay.claim_push(relay, send_at + 1_200_000)
    assert sent(unseen).badge == 2
  end

  # Shapes a claim for its binding, as the dispatcher does before sending.
  defp sent(claim), do: AttentionServer.ApiVersions.push(Map.get(claim, :api_version), claim)

  test "BadDeviceToken clears the durable binding, stops retrying, and releases its address",
       ctx do
    %{certs: certs, dir: dir, provider_response: response_agent} = ctx

    Agent.update(response_agent, fn _ ->
      {400, JSON.encode!(%{"reason" => "BadDeviceToken"})}
    end)

    store_path = Path.join(dir, "invalid-token.sqlite3")
    server = start_apns_server(ctx, store_path)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)
    {sender_key, app_key} = setup_test_devices(relay, certs)

    assert register_push(server, certs, "a2", @device_token, 1, op(31)).status == 200
    accept_test_delivery(relay, sender_key, 40, "bad-device-token")
    send_queued_push(ctx, relay)

    assert_receive {:apns_request, "POST", _path, _headers, _body}, 12_000
    assert_push_settings_state(server, certs, "a2", "endpoint_invalid")

    settings = v2(server, certs, "a2", "GET", "/v2/settings")
    refute Map.has_key?(json(settings)["settings"]["push"], "binding_id")
    refute settings.body =~ @device_token
    assert stored_binding(relay, app_key).last_outcome["reason"] == "BadDeviceToken"
    assert {:ok, nil} = Relay.claim_push(relay, System.system_time(:millisecond) + 86_400_000)
    refute_receive {:apns_request, _, _, _, _}, 1_100

    assert :ok = Supervisor.stop(server)

    server = start_apns_server(ctx, store_path)
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)
    relay = Server.relay(server)

    assert push_settings(server, certs, "a2")["state"] == "endpoint_invalid"
    assert stored_binding(relay, app_key).last_outcome["reason"] == "BadDeviceToken"
    assert {:ok, nil} = Relay.claim_push(relay, System.system_time(:millisecond) + 86_400_000)

    # The released address can be registered by another device.
    assert register_push(server, certs, "a1", @device_token, 1, op(32)).status == 200
    refute_receive {:apns_request, _, _, _, _}, 1_100

    assert :ok = Supervisor.stop(server)
  end

  test "an unconfigured relay refuses app token registration", %{certs: certs, dir: dir} do
    {:ok, server} = Server.start_link(server_options(certs, Path.join(dir, "disabled.sqlite3")))
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)

    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "person-a")

    assert {:ok, _key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a1")
             )

    assert {:ok, key} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, "a1"))

    frame = %{
      "v" => 1,
      "type" => "push_register",
      "op_id" => op(11),
      "revision" => 1,
      "profile_id" => @provider_profile,
      "address_kind" => "apns_token",
      "address" => @device_token
    }

    assert {:ok, response} = Relay.request_line(relay, key, JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "error", "reason" => "forbidden"}} = JSON.decode_line(response)
  end

  test "self-hosted push registration, dispatch and retry use the hosted relay", ctx do
    hosted = start_push_relay_server(ctx, "hosted", :saas, relay_apns_options(ctx))
    url = "https://127.0.0.1:#{dashboard_port(hosted)}"

    self_hosted =
      start_test_server(
        server_options(ctx.certs, Path.join(ctx.dir, "self-hosted.sqlite3")) ++
          [
            relay_name: :push_relay_self_hosted,
            push_relay_url: url,
            push_relay_cacerts: [ca_der(ctx.certs)]
          ]
      )

    relay = Server.relay(self_hosted)
    {sender_key, app_key} = setup_test_devices(relay, ctx.certs)

    assert register_push(self_hosted, ctx.certs, "a2", @device_token, 1, op(31)).status == 200
    Agent.update(ctx.provider_response, fn _ -> {429, [{"retry-after", "60"}], ""} end)

    accept_test_delivery(relay, sender_key, 40, "relay-test-message", %{
      "message_type" => "fyi",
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
    })

    assert_receive {:apns_request, "POST", path, headers, body}, 8_000
    assert path == "/3/device/" <> @device_token
    assert List.keyfind(headers, "apns-topic", 0) == {"apns-topic", "co.clicketyclacks.Harklight"}

    assert {:ok, %{"aps" => aps, "attention" => attention}} = JSON.decode_line(body <> "\n")
    assert aps["alert"] == %{"body" => "New message in Harklight"}
    assert aps["mutable-content"] == 1
    assert aps["badge"] == 1
    assert aps["interruption-level"] == "passive"
    refute Map.has_key?(aps, "sound")
    assert attention == %{"v" => 2, "type" => "sync", "server" => Relay.push_server_id(relay)}

    assert_push_settings_state(self_hosted, ctx.certs, "a2", "waiting_retry")
    binding = stored_binding(relay, app_key)
    assert binding.last_outcome["http_status"] == 429
    assert binding.next_at >= binding.last_attempt_at + 60_000

    # Move the retry clock forward through the same durable claim/finish path.
    assert :ok = Supervisor.terminate_child(self_hosted, :push_dispatcher)
    assert {:ok, claim} = Relay.claim_push(relay, binding.next_at)
    client = PushRelayClient.prepare!(url, claim.server, [ca_der(ctx.certs)])
    Agent.update(ctx.provider_response, fn _ -> {400, ~s({"reason":"BadDeviceToken"})} end)

    {outcome, _key} = PushRelayClient.send(client, claim, nil)
    assert outcome.state == "endpoint_invalid"
    assert :ok = Relay.finish_push(relay, claim, outcome, binding.next_at)
    assert_push_settings_state(self_hosted, ctx.certs, "a2", "endpoint_invalid")
    refute Map.has_key?(push_settings(self_hosted, ctx.certs, "a2"), "binding_id")
    assert stored_binding(relay, app_key).last_outcome["reason"] == "BadDeviceToken"
  end

  test "configured Apple keys take precedence over the push relay URL", ctx do
    hosted = start_push_relay_server(ctx, "hosted", :saas, relay_apns_options(ctx))

    log =
      capture_log(fn ->
        server =
          start_test_server(
            server_options(ctx.certs, Path.join(ctx.dir, "direct.sqlite3")) ++
              [
                relay_name: :push_relay_direct,
                deployment_mode: :saas,
                apns: apns_options(ctx),
                push_relay_url: "https://127.0.0.1:#{dashboard_port(hosted)}",
                push_relay_cacerts: [ca_der(ctx.certs)]
              ]
          )

        relay = Server.relay(server)
        {sender_key, app_key} = setup_test_devices(relay, ctx.certs)

        assert register_push(server, ctx.certs, "a2", @device_token, 1, op(31)).status == 200
        accept_test_delivery(relay, sender_key, 40, "direct-test-message")

        assert_receive {:apns_request, "POST", _, _, body}, 8_000
        assert {:ok, %{"aps" => %{"alert" => %{"title" => _}}}} = JSON.decode_line(body <> "\n")
        refute body =~ "New message in Harklight"
        assert_push_accepted(relay, app_key, 1)
      end)

    assert log =~ "feature=push_relay reason=direct_apns_configured"
    refute log =~ "event=harklight_push_relay_registration"
    refute log =~ @device_token
  end

  test "the relay routes bypass browser authentication, require a relay key and validate fields",
       ctx do
    no_keys = start_push_relay_server(ctx, "no-keys", :saas, nil)
    self_hosted = start_push_relay_server(ctx, "direct", :self_hosted, apns_options(ctx))

    for server <- [no_keys, self_hosted] do
      assert {404, _} = relay_post(ctx, server, "servers", %{"server" => @test_server})
    end

    hosted = start_push_relay_server(ctx, "hosted", :saas, relay_apns_options(ctx))
    browser = [{"origin", "https://other.example"}, {"cookie", "harklight_session=browser"}]

    assert {201, %{"key" => key}} =
             relay_post(ctx, hosted, "servers", %{"server" => @test_server}, browser)

    push = %{"token" => @device_token, "environment" => "production", "kind" => "alert"}
    assert {401, %{"error" => "unknown_key"}} = relay_post(ctx, hosted, "pushes", push, browser)

    headers = [{"authorization", "Bearer " <> key} | browser]

    for unsupported <- [
          %{"body" => "private message text"},
          %{"server" => String.duplicate("0", 32)},
          %{"interruption_level" => "critical"},
          %{"interruption_level" => "passive", "sound" => "default"},
          %{"sound" => "custom"},
          %{"badge" => -1}
        ] do
      assert {400, %{"error" => "unsupported"}} =
               relay_post(ctx, hosted, "pushes", Map.merge(push, unsupported), headers)
    end

    assert {413, _} =
             relay_post(
               ctx,
               hosted,
               "pushes",
               Map.put(push, "extra", String.duplicate("x", 4096)),
               headers
             )

    refute_received {:apns_request, _, _, _, _}

    for {options, expected_aps, expected_type} <- [
          {%{"interruption_level" => "passive", "badge" => 2},
           %{"interruption-level" => "passive", "badge" => 2}, "alert"},
          {%{"sound" => "default"}, %{"sound" => "default"}, "alert"},
          {%{"kind" => "background", "badge" => 0}, %{"badge" => 0}, "alert"},
          {%{"kind" => "background"}, %{}, "background"}
        ] do
      assert {200, %{"apns_status" => 200}} =
               relay_post(ctx, hosted, "pushes", Map.merge(push, options), headers)

      assert_receive {:apns_request, "POST", _path, sent_headers, body}
      assert jwt_key_id(sent_headers) == "TESTKEYID2"
      request_headers = Map.new(sent_headers)
      assert request_headers["apns-push-type"] == expected_type
      assert request_headers["apns-priority"] == if(expected_type == "alert", do: "10", else: "5")

      expected_collapse =
        if options["kind"] == "background", do: "attention-terminal-sync", else: "attention-sync"

      assert String.starts_with?(request_headers["apns-collapse-id"], expected_collapse <> "-")

      assert {:ok, %{"aps" => aps, "attention" => %{"server" => @test_server}}} =
               JSON.decode_line(body <> "\n")

      assert Map.take(aps, ["badge", "interruption-level", "sound"]) == expected_aps

      if options["kind"] == "background" do
        assert aps == Map.put(expected_aps, "content-available", 1)
      else
        assert aps["alert"] == %{"body" => "New message in Harklight"}
      end
    end
  end

  test "the push relay keeps each account's Apple collapse ID distinct", ctx do
    hosted = start_push_relay_server(ctx, "account_collapse", :saas, relay_apns_options(ctx))

    config =
      PushRelayClient.prepare!(
        "https://127.0.0.1:#{dashboard_port(hosted)}",
        @test_server,
        [ca_der(ctx.certs)]
      )

    assert {:ok, key} = PushRelayClient.register(config)

    collapse_ids =
      for person <- ["person-a", "person-b", "person-a"] do
        claim = Map.put(dispatcher_claim(), :person, person)
        assert {%{state: "provider_accepted"}, ^key} = PushRelayClient.send(config, claim, key)

        assert_receive {:apns_request, "POST", path, headers, body}
        assert path == "/3/device/#{@device_token}"
        refute body =~ person
        assert {"apns-collapse-id", collapse_id} = List.keyfind(headers, "apns-collapse-id", 0)
        assert byte_size(collapse_id) <= 64
        collapse_id
      end

    assert [first, second, first] = collapse_ids
    refute first == second
  end

  test "a stale relay key is re-registered and a 410 preserves Apple's invalidation timestamp",
       ctx do
    first = start_push_relay_server(ctx, "first", :saas, relay_apns_options(ctx))
    second = start_push_relay_server(ctx, "second", :saas, relay_apns_options(ctx))

    assert {201, %{"key" => stale_key}} =
             relay_post(ctx, first, "servers", %{"server" => @test_server})

    config =
      PushRelayClient.prepare!(
        "https://127.0.0.1:#{dashboard_port(second)}",
        @test_server,
        [ca_der(ctx.certs)]
      )

    timestamp = System.system_time(:millisecond)
    claim = Map.merge(dispatcher_claim(), %{server: @test_server, registered_at: timestamp})

    Agent.update(ctx.provider_response, fn _ ->
      {410, JSON.encode!(%{"reason" => "Unregistered", "timestamp" => timestamp})}
    end)

    {result, next_key} = PushRelayClient.send(config, claim, stale_key)
    assert result.state == "endpoint_invalid"
    assert result.invalidated_at_ms == timestamp
    assert next_key != stale_key
    assert String.starts_with?(next_key, "v1." <> @test_server <> ".")
    assert_receive {:apns_request, "POST", _, _, _}
    refute_received {:apns_request, _, _, _, _}
  end

  test "relay transport preserves quiet, audible and silent dispatcher claims", ctx do
    hosted = start_push_relay_server(ctx, "options", :saas, relay_apns_options(ctx))

    config =
      PushRelayClient.prepare!(
        "https://127.0.0.1:#{dashboard_port(hosted)}",
        @test_server,
        [ca_der(ctx.certs)]
      )

    assert {:ok, key} = PushRelayClient.register(config)

    tokens =
      for {overrides, expected} <- [
            {%{quiet: true}, %{"interruption-level" => "passive"}},
            {%{quiet: false}, %{"sound" => "default"}},
            {%{presentation: :background}, %{}}
          ] do
        claim = Map.merge(dispatcher_claim(), overrides)
        assert {%{state: "provider_accepted"}, ^key} = PushRelayClient.send(config, claim, key)
        assert_receive {:apns_request, "POST", _, headers, body}
        assert {:ok, %{"aps" => aps}} = JSON.decode_line(body <> "\n")
        assert Map.take(aps, ["interruption-level", "sound"]) == expected
        List.keyfind(headers, "authorization", 0)
      end

    assert [original] = Enum.uniq(tokens)

    sends = :atomics.new(1, [])

    Agent.update(ctx.provider_response, fn _ ->
      fn _path ->
        case :atomics.add_get(sends, 1, 1) do
          1 -> {403, ~s({"reason":"ExpiredProviderToken"})}
          2 -> {200, ""}
        end
      end
    end)

    assert {%{state: "provider_accepted"}, ^key} =
             PushRelayClient.send(config, dispatcher_claim(), key)

    assert_receive {:apns_request, "POST", _, first_headers, _}
    assert_receive {:apns_request, "POST", _, next_headers, _}
    assert List.keyfind(first_headers, "authorization", 0) == original
    refute List.keyfind(next_headers, "authorization", 0) == original
  end

  defp start_push_relay_server(ctx, name, mode, apns) do
    opts =
      server_options(ctx.certs, Path.join(ctx.dir, name <> ".sqlite3")) ++
        [
          relay_name: String.to_atom("push_relay_" <> name),
          deployment_mode: mode,
          public_base_url: "https://hosted.example",
          dashboard: [port: 0, ip: {127, 0, 0, 1}, owner_person: "owner", skill_path: "unused"]
        ]

    start_test_server(if(apns, do: Keyword.put(opts, :apns, apns), else: opts))
  end

  defp relay_apns_options(ctx) do
    opts = apns_options(ctx)

    Keyword.put(opts, :profiles, %{
      @provider_profile => Keyword.take(opts, [:key_path, :key_id]),
      @production_profile => [key_path: ctx.production_key_path, key_id: "TESTKEYID2"]
    })
  end

  defp dashboard_port(server) do
    {_, dashboard, _, _} = List.keyfind(Supervisor.which_children(server), :dashboard_https, 0)
    {_, bandit, _, _} = List.keyfind(Supervisor.which_children(dashboard), :dashboard_listener, 0)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  defp relay_post(ctx, server, route, body, headers \\ []) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", dashboard_port(server),
        mode: :passive,
        transport_opts: [cacerts: [ca_der(ctx.certs)]]
      )

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/push-relay/v1/" <> route,
        [{"content-type", "application/json"} | headers],
        JSON.encode!(body)
      )

    {:ok, conn, status, _headers, response} = PushHTTP.receive_response(conn, ref, 5_000)
    Mint.HTTP.close(conn)
    assert {:ok, value} = JSON.decode_line(response <> "\n")
    {status, value}
  end

  defp assert_jwt_signature(key_path, dir, signing_input, signature) do
    public_path = Path.join(dir, "AuthKey_TESTKEYID1.pub")
    input_path = Path.join(dir, "provider-token-input")
    signature_path = Path.join(dir, "provider-token-signature.der")

    {output, 0} = System.cmd("openssl", ["pkey", "-in", key_path, "-pubout", "-out", public_path])
    assert output == ""

    <<r::unsigned-big-integer-size(256), s::unsigned-big-integer-size(256)>> = signature
    assert :ok = File.write(input_path, signing_input)
    der_signature = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    assert :ok = File.write(signature_path, der_signature)

    {verification, 0} =
      System.cmd("openssl", [
        "dgst",
        "-sha256",
        "-verify",
        public_path,
        "-signature",
        signature_path,
        input_path
      ])

    assert String.trim(verification) == "Verified OK"
  end

  defp server_options(certs, store_path) do
    [
      store_path: store_path,
      certfile: Path.join(certs, "server.pem"),
      keyfile: Path.join(certs, "server.key"),
      cacertfile: Path.join(certs, "ca.pem"),
      port: 0,
      ip: {127, 0, 0, 1},
      enroll_port: 0,
      enroll_ip: {127, 0, 0, 1},
      owner_port: 0,
      owner_ip: {127, 0, 0, 1}
    ]
  end

  defp apns_options(ctx) do
    endpoint = %{
      address: {127, 0, 0, 1},
      hostname: "relay.test",
      port: ctx.provider_port,
      cacerts: [ca_der(ctx.certs)]
    }

    [
      key_path: ctx.key_path,
      key_id: "TESTKEYID1",
      team_id: "TESTTEAMID",
      endpoint: endpoint
    ]
  end

  defp start_dispatcher_test_relay(owner, enable_responses, claim_responses) do
    {:ok, relay} =
      AttentionServer.APNSPushTest.Relay.start_link(owner, enable_responses, claim_responses)

    Process.unlink(relay)
    on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)
    relay
  end

  defp start_dispatcher(relay, ctx) do
    owner = self()

    apns_send = fn _config, claim, cached_token ->
      send(owner, {:fake_apns_sink, claim})
      {%{state: "provider_accepted", status: 200, reason: nil}, cached_token}
    end

    {:ok, dispatcher} =
      AttentionServer.PushDispatcher.start_link(
        relay: relay,
        apns: apns_options(ctx),
        apns_send: apns_send
      )

    Process.unlink(dispatcher)
    on_exit(fn -> if Process.alive?(dispatcher), do: GenServer.stop(dispatcher) end)
    dispatcher
  end

  defp dispatcher_claim do
    now = System.system_time(:millisecond)

    %{
      server: @test_server,
      locator: test_locator(),
      claim_id: op(70),
      profile_id: @provider_profile,
      address: @device_token,
      deadline_at: now + 60_000,
      registered_at: now,
      presentation: :alert,
      alert: %{"title" => "Harklight", "body" => "New attention is ready."}
    }
  end

  defp jwt_key_id(headers) do
    authorization = Map.new(headers) |> Map.fetch!("authorization")
    "bearer " <> jwt = authorization
    [header64, _claims64, _signature64] = String.split(jwt, ".")
    {:ok, header_json} = Base.url_decode64(header64, padding: false)
    {:ok, %{"kid" => key_id}} = JSON.decode_line(header_json <> "\n")
    key_id
  end

  defp start_apns_server(ctx, store_path) do
    start_test_server(server_options(ctx.certs, store_path) ++ [apns: apns_options(ctx)])
  end

  defp start_test_server(options) do
    {:ok, server} = Server.start_link(options)
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp assert_bounded_push_and_restart(ctx, flags) do
    store_path = Path.join(ctx.dir, "bounded-push.sqlite3")

    flag_options =
      case flags do
        :default ->
          []

        :stale_off ->
          # A file left from an earlier release is ignored: attempts stay bounded.
          path = Path.join(ctx.dir, "flags.json")
          File.write!(path, ~s({"client_api_v2":false}))
          [feature_flags_path: path]
      end

    options =
      server_options(ctx.certs, store_path) ++
        [apns: apns_options(ctx) ++ [attempt_timeout_ms: 10_000]] ++ flag_options

    server = start_test_server(options)
    relay = Server.relay(server)
    {sender_key, app_key} = setup_test_devices(relay, ctx.certs)
    # A single send queues both devices at the same instant. The worker
    # claims the lower device key first when the due times are equal.
    [slow_key, fast_key] = Enum.sort([sender_key, app_key])

    # Use the real worker state and advance one dispatch at a time so we can
    # inspect its durable retry before the next poll can claim it again.
    state = :sys.get_state(push_worker(server))
    assert %{attempt_timeout_ms: 10_000} = state
    assert :ok = Supervisor.terminate_child(server, :push_dispatcher)

    slow_path = "/3/device/" <> @device_token
    fast_token = String.duplicate("cd", 32)
    fast_path = "/3/device/" <> fast_token

    register_test_binding(relay, slow_key, @device_token, 1)
    register_test_binding(relay, fast_key, fast_token, 2)
    forward_test_message(relay, sender_key)

    state_after_timeout = dispatch_stalled_attempt(state)

    assert %{
             "push" => %{
               "state" => "waiting_retry",
               "attempt_count" => 1,
               "last_outcome" => %{"state" => "retry"}
             }
           } = request_frame(relay, slow_key, %{"type" => "push_status"})

    assert {:noreply, _state} =
             Worker.handle_info(:dispatch, %{
               state_after_timeout
               | apns_send: state.apns_send,
                 attempt_timeout_ms: state.attempt_timeout_ms
             })

    assert_received :dispatch
    assert_received {:apns_request, "POST", ^fast_path, headers, body}
    assert Map.new(headers)["apns-push-type"] == "alert"
    assert {:ok, %{"aps" => %{"alert" => %{}}}} = JSON.decode_line(body <> "\n")
    assert_push_accepted(relay, fast_key, 1)
    assert :ok = Supervisor.stop(server)

    restarted = start_test_server(options)
    restarted_relay = Server.relay(restarted)
    assert_receive {:apns_request, "POST", ^slow_path, _, _}, 10_000
    # The worker answers the system request after it persists the outcome.
    _ = :sys.get_state(push_worker(restarted), 10_000)
    assert_push_accepted(restarted_relay, slow_key, 2)

    assert {:ok, [%{"message_id" => "first-push"}], 1} =
             RelayReaders.events(restarted_relay, slow_key, 0)
  end

  defp dispatch_stalled_attempt(state) do
    stalled_send = fn _config, _claim, _cached_token ->
      receive do
        :release_stalled_attempt -> flunk("the stalled attempt must be canceled")
      end
    end

    dispatch =
      Task.async(fn ->
        receive do
          :dispatch ->
            # A sender that cannot complete makes a zero-length yield deterministic.
            result =
              Worker.handle_info(:dispatch, %{
                state
                | apns_send: stalled_send,
                  attempt_timeout_ms: 0
              })

            assert_received :dispatch
            result
        end
      end)

    dispatcher = dispatch.pid
    trace = :trace.session_create(:stalled_apns_attempt, self(), [])

    try do
      # The zero-length yield can cancel the task before the sender starts.
      assert :trace.process(trace, dispatcher, true, [:procs]) == 1
      send(dispatcher, :dispatch)
      assert_receive {:trace, ^dispatcher, :spawn, attempt, _mfa}, 5_000
      monitor = Process.monitor(attempt)

      try do
        result = Task.yield(dispatch, 5_000)
        if is_nil(result), do: Task.shutdown(dispatch, :brutal_kill)
        assert {:ok, {:noreply, state_after_timeout}} = result
        assert_receive {:DOWN, ^monitor, :process, ^attempt, _reason}, 5_000
        state_after_timeout
      after
        Process.demonitor(monitor, [:flush])
        Process.exit(attempt, :kill)
      end
    after
      :trace.session_destroy(trace)
    end
  end

  defp push_worker(server) do
    assert {:push_dispatcher, dispatcher, :worker, _} =
             List.keyfind(Supervisor.which_children(server), :push_dispatcher, 0)

    %{child: worker} = :sys.get_state(dispatcher)
    worker
  end

  defp register_test_binding(relay, key, token, operation) do
    assert %{"type" => "ok"} =
             request_frame(relay, key, %{
               "type" => "push_register",
               "op_id" => op(operation),
               "revision" => 1,
               "profile_id" => @provider_profile,
               "address_kind" => "apns_token",
               "address" => token
             })
  end

  defp forward_test_message(relay, sender_key) do
    assert %{"type" => "ok", "seq" => 1} =
             request_frame(relay, sender_key, %{
               "type" => "forward",
               "op_id" => op(3),
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "first-push",
                 "created_at" => 1,
                 "title" => "First push"
               }
             })
  end

  defp assert_push_accepted(relay, key, attempts) do
    assert Enum.any?(1..100, fn _ ->
             case request_frame(relay, key, %{"type" => "push_status"}) do
               %{
                 "push" => %{
                   "state" => "ready",
                   "attempt_count" => ^attempts,
                   "last_outcome" => %{"state" => "provider_accepted"}
                 }
               } ->
                 true

               _ ->
                 Process.sleep(10)
                 false
             end
           end)
  end

  defp setup_test_devices(relay, certs) do
    assert :ok = Relay.setup_person(relay, "person-a")

    assert {:ok, sender_key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a1")
             )

    assert {:ok, app_key} =
             Relay.setup_device_certificate(
               relay,
               "person-a",
               TLSFixtures.certificate_der!(certs, "a2")
             )

    assert :ok = Relay.setup_sender(relay, sender_key, "app:test")
    {sender_key, app_key}
  end

  # Client API v2 on the device port, as the app registers and reads push.
  defp v2(server, certs, name, method, path, body \\ nil, headers \\ []) do
    conn = ClientAPIFeedClient.connect(Server.port(server), certs, name)

    {body, headers} =
      if body,
        do: {JSON.encode!(body), [{"content-type", "application/json"} | headers]},
        else: {nil, headers}

    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp json(response) do
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    body
  end

  defp register_push(server, certs, name, token, revision, key) do
    v2(
      server,
      certs,
      name,
      "PUT",
      "/v2/devices/me/push",
      %{"token" => token, "environment" => "sandbox", "revision" => revision},
      [{"idempotency-key", key}]
    )
  end

  defp push_settings(server, certs, name) do
    response = v2(server, certs, name, "GET", "/v2/settings")
    assert response.status == 200
    json(response)["settings"]["push"]
  end

  defp assert_push_settings_state(server, certs, name, expected, attempts \\ 50)

  defp assert_push_settings_state(_server, _certs, _name, _expected, 0),
    do: flunk("push state did not settle")

  defp assert_push_settings_state(server, certs, name, expected, attempts) do
    if push_settings(server, certs, name)["state"] != expected do
      Process.sleep(20)
      assert_push_settings_state(server, certs, name, expected, attempts - 1)
    end
  end

  defp stored_binding(relay, key) do
    {_key, binding} =
      Enum.find(:sys.get_state(relay).store.engine.push_bindings, fn {{_person, device}, _} ->
        device == key
      end)

    binding
  end

  defp request_frame(relay, key, frame) do
    assert {:ok, line} =
             Relay.request_line(relay, key, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")

    assert {:ok, reply} = JSON.decode_line(line)
    reply
  end

  defp accept_test_delivery(relay, sender_key, operation, message_id, extra_fields \\ %{}) do
    message =
      %{
        "sender_id" => "app:test",
        "message_id" => message_id,
        "created_at" => 1,
        "title" => "private title"
      }
      |> Map.merge(extra_fields)

    assert %{"type" => "ok", "seq" => 1} =
             request_frame(relay, sender_key, %{
               "type" => "forward",
               "op_id" => op(operation),
               "message" => message
             })
  end

  # Drives one already-eligible push the way the dispatcher would.
  defp send_queued_push(ctx, relay) do
    send_at = System.system_time(:millisecond) + 300_001
    assert {:ok, claim} = Relay.claim_push(relay, send_at)
    {outcome, _token} = APNS.send(APNS.prepare!(apns_options(ctx)), claim, nil)
    assert :ok = Relay.finish_push(relay, claim, outcome, send_at + 1)
    outcome
  end

  # Make the queued push eligible immediately on a cold restart.
  defp make_queued_push_eligible(path) do
    assert :ok = AttentionServer.PreChangeLogStore.snapshot_fixture(path, 30, fn engine ->
      past = System.system_time(:millisecond) - 1

      bindings =
        Map.new(engine.push_bindings, fn {key, binding} ->
          next_at = if is_integer(binding.next_at), do: past, else: nil
          {key, %{binding | next_at: next_at}}
        end)

      %{engine | push_bindings: bindings}
    end)

    assert :ok = AttentionServer.PreChangeLogStore.convert_fixture(path)
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp ca_der(certs) do
    [{:Certificate, der, :not_encrypted}] =
      certs
      |> Path.join("ca.pem")
      |> File.read!()
      |> :public_key.pem_decode()

    der
  end

  defp op(number), do: "00000000-0000-4000-8000-" <> String.pad_leading("#{number}", 12, "0")
end
