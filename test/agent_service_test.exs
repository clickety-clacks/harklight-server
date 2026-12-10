defmodule AttentionServer.AgentServiceTest do
  # Legacy owner-registered agent operations are removed; account search and
  # answers run on /v2 for enrolled devices and browsers.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AttentionServer.{
    DeviceIdentity,
    HeadlessTLS,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  @agent_id "00000000-0000-4000-8000-0000000000a1"
  @handle "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

  setup_all do
    certs = TLSFixtures.create!()
    TLSFixtures.make_self_signed_client!(certs, "b2")
    TLSFixtures.make_self_signed_client!(certs, "agent")
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "attention-agent-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "state.sqlite3")
    server = start_server(path, certs)
    %{certs: certs, path: path, server: server, relay: Server.relay(server)}
  end

  test "owner TLS rejects retired registered-agent frames", ctx do
    {person, _device_key} = person_with_device(ctx)
    {:ok, agent_key} = DeviceIdentity.from_certificate(der(ctx, "agent"))

    for frame <- [
          %{
            "type" => "agent_register",
            "agent_id" => @agent_id,
            "key_fingerprint" => agent_key
          },
          %{
            "type" => "agent_grants_replace",
            "key_fingerprint" => agent_key,
            "expected_revision" => 1,
            "read_grants" => [],
            "respond_grants" => []
          },
          %{"type" => "agent_revoke", "key_fingerprint" => agent_key},
          %{"type" => "agent_list"}
        ] do
      assert %{"error" => "invalid_request"} = owner_request(ctx, "a1", person, frame)
    end
  end

  test "a historical registered-agent row survives restart but cannot authenticate on /v2", ctx do
    {person, device_key} = person_with_device(ctx)
    {:ok, agent_key} = DeviceIdentity.from_certificate(der(ctx, "agent"))
    assert :ok = Relay.setup_agent_fixture(ctx.relay, person, @agent_id, agent_key, ["app:test"])
    assert %{"type" => "ok", "seq" => seq} = forward(ctx.relay, device_key, "app:test", "hist", "old")

    assert {:ok, _} =
             Relay.fixture_agent_answer(ctx.relay, agent_key, %{
               "type" => "answer",
               "op_id" => unique_op(),
               "sender_id" => "app:test",
               "message_id" => "hist",
               "acceptance_seq" => seq,
               "answer" => "historical answer"
             })

    assert {:error, _} = quietly(fn -> get(ctx, "agent", "/v2/search") end)

    server = restart(ctx)
    restarted = %{ctx | server: server, relay: Server.relay(server)}
    assert {:error, _} = quietly(fn -> get(restarted, "agent", "/v2/search") end)

    assert {:ok, 200, %{"items" => [item]}} =
             get(restarted, "a2", "/v2/search?sender=app:test&message_id=hist")

    assert %{"state" => "answered", "answer" => %{"text" => "historical answer"}} = item["terminal"]
  end

  test "literal search visits JSON string values but not nested decimal or integer tokens",
       ctx do
    {_person, device_key} = person_with_device(ctx)
    decimal = %JSON.DecimalToken{raw: "0.123456789012345678901234567890"}
    large = 9_007_199_254_740_993

    for {id, nested} <- [
          {"numbers", [%{"amount" => decimal, "integer" => large}]},
          {"string", [%{"description" => decimal.raw}]}
        ] do
      assert %{"type" => "ok"} = forward_message(ctx.relay, device_key, message(id, nested))
    end

    assert {:ok, 200, %{"items" => [%{"message" => %{"message_id" => "string"}}]}} =
             get(ctx, "a2", "/v2/search?q=" <> decimal.raw)

    assert {:ok, 200, %{"items" => []}} =
             get(ctx, "a2", "/v2/search?q=" <> Integer.to_string(large))
  end

  test "a search page continues across restart while its item's state advances and the message stays exact",
       ctx do
    {_person, device_key} = person_with_device(ctx)
    decimal = %JSON.DecimalToken{raw: "0.123456789012345678901234567890"}
    original = message("first", [%{"amount" => decimal, "integer" => 9_007_199_254_740_993}])
    assert %{"seq" => 1} = forward_message(ctx.relay, device_key, original)
    assert %{"seq" => 2} = forward(ctx.relay, device_key, "app:test", "second", "later")

    assert {:ok, 200, %{"items" => [%{"message" => %{"message_id" => "second"}}]} = first} =
             get(ctx, "a2", "/v2/search?limit=1")

    page = first["next_page"]
    assert is_binary(page) and not String.contains?(page, "app:test")
    id = item_id(ctx, "a2", "app:test", "first")

    assert {:ok, 200, _} =
             answer(ctx, "a2", id, %{"request_revision" => 1, "comment" => "settled"}, key(1))

    server = restart(ctx)
    restarted = %{ctx | server: server, relay: Server.relay(server)}

    assert {:ok, 200, %{"items" => [item]} = next} =
             get(restarted, "a2", "/v2/search?limit=1&page=" <> page)

    refute Map.has_key?(next, "next_page")
    assert item["item_id"] == id
    assert %{"state" => "answered", "answer" => %{"text" => "settled"}} = item["terminal"]
    assert item["message"] == original
  end

  test "search pages and detail preserve the immutable message beside current retracted state",
       ctx do
    {_person, device_key} = person_with_device(ctx)

    original = %{
      "sender_id" => "app:test",
      "message_id" => "retracted",
      "created_at" => 1,
      "title" => "title",
      "unknown" => %{"text" => "original"}
    }

    assert %{"type" => "ok", "seq" => 1} =
             device_request(ctx.relay, device_key, %{
               "v" => 1,
               "type" => "forward",
               "op_id" => unique_op(),
               "session_handle" => @handle,
               "message" => original
             })

    assert %{"seq" => 2} = forward(ctx.relay, device_key, "app:test", "later", "later")

    assert {:ok, 200, %{"items" => [%{"message" => %{"message_id" => "later"}}]} = first} =
             get(ctx, "a2", "/v2/search?limit=1")

    assert %{"type" => "ok", "state" => "retracted"} =
             device_request(ctx.relay, device_key, %{
               "v" => 1,
               "type" => "conversation_withdraw",
               "op_id" => unique_op(),
               "sender_id" => "app:test",
               "message_id" => "retracted"
             })

    assert {:ok, 200, %{"items" => [page_item]}} =
             get(ctx, "a2", "/v2/search?limit=1&page=" <> first["next_page"])

    assert %{"state" => "retracted"} = page_item["terminal"]
    assert page_item["message"] == original

    assert {:ok, 200, %{"item" => detail}} =
             get(ctx, "a2", "/v2/items/" <> page_item["item_id"])

    assert detail["message"] == original
    assert detail["terminal"] == page_item["terminal"]
  end

  test "non-object answer bodies are refused without restarting Relay or changing the item",
       ctx do
    {_person, device_key} = person_with_device(ctx)
    assert %{"type" => "ok"} = forward(ctx.relay, device_key, "app:test", "kept", "open")
    id = item_id(ctx, "a2", "app:test", "kept")
    relay = ctx.relay
    version = :sys.get_state(relay).store.version

    for {body, n} <- Enum.with_index(~w(1.25 1.25e7 [] 1 "value" null false), 1) do
      assert {:ok, 400, %{"error" => "invalid_field"}} =
               raw_answer(ctx, "a2", id, body, key(n))
    end

    assert Server.relay(ctx.server) == relay
    assert Process.alive?(relay)
    assert :sys.get_state(relay).store.version == version
    assert {:ok, 200, %{"item" => %{"terminal" => nil}}} = get(ctx, "a2", "/v2/items/" <> id)
  end

  test "an answer whose reply is never read commits once and replays on retry", ctx do
    {person, device_key} = person_with_device(ctx)
    assert %{"type" => "ok"} = forward(ctx.relay, device_key, "app:test", "lost", "question")
    id = item_id(ctx, "a2", "app:test", "lost")
    fields = %{"request_revision" => 1, "comment" => "sent once"}
    body = JSON.encode!(fields)

    {:ok, socket} =
      HeadlessTLS.connect(endpoint(ctx), {cert(ctx, "a2"), private(ctx, "a2")})

    :ok =
      :ssl.send(socket, [
        "POST /v2/items/#{id}/answer HTTP/1.1\r\nHost: relay.test\r\n",
        "Content-Type: application/json\r\nIdempotency-Key: #{key(1)}\r\n",
        "Content-Length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    :ssl.close(socket)
    terminal = await_terminal(ctx, id, 50)
    assert %{"state" => "answered", "answer" => %{"text" => "sent once"}} = terminal

    assert {:ok, 200, %{"item" => %{"terminal" => ^terminal}}, true} =
             answer_with_replay(ctx, "a2", id, fields, key(1))

    assert :sys.get_state(ctx.relay).store.engine.persons[person] == 2
  end

  # -- Fixtures -----------------------------------------------------------------

  defp start_server(path, certs) do
    {:ok, server} =
      Server.start_link(
        store_path: path,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem"),
        port: 0,
        owner_port: 0,
        enrollment_enabled: false,
        agent_fixture_mode: true,
        relay_name: :"agent_service_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp restart(ctx) do
    Supervisor.stop(ctx.server)
    start_server(ctx.path, ctx.certs)
  end

  defp person_with_device(ctx) do
    {:ok, person} = Relay.operator_bootstrap(ctx.relay, der(ctx, "a1"))
    {:ok, device_key} = Relay.setup_device_certificate(ctx.relay, person, der(ctx, "a2"))
    assert :ok = Relay.setup_sender(ctx.relay, device_key, "app:test")
    {person, device_key}
  end

  defp owner_request(ctx, identity, person, fields) do
    {:ok, reply} =
      HeadlessTLS.owner_request(
        endpoint(ctx, Server.owner_port(ctx.server)),
        cert(ctx, identity),
        private(ctx, identity),
        Map.merge(fields, %{"v" => 1, "person_id" => person})
      )

    reply
  end

  defp forward(relay, key, sender, id, text) do
    forward_message(relay, key, %{
      "sender_id" => sender,
      "message_id" => id,
      "created_at" => 1,
      "title" => "title",
      "unknown" => %{"text" => text}
    })
  end

  defp forward_message(relay, key, message),
    do:
      device_request(relay, key, %{
        "v" => 1,
        "type" => "forward",
        "op_id" => unique_op(),
        "message" => message
      })

  defp message(id, nested),
    do: %{
      "sender_id" => "app:test",
      "message_id" => id,
      "created_at" => 1,
      "title" => "item",
      "unknown" => %{"nested" => nested}
    }

  defp device_request(relay, key, frame) do
    {:ok, line} = Relay.request_line(relay, key, JSON.encode!(frame) <> "\n")
    {:ok, reply} = JSON.decode_line(line)
    reply
  end

  defp unique_op do
    suffix =
      System.unique_integer([:positive])
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(12, "0")

    "00000000-0000-4000-8000-" <> suffix
  end

  defp key(n), do: "00000000-0000-4000-8000-0000000001" <> String.pad_leading("#{n}", 2, "0")

  # -- Client API v2 over the device port --------------------------------------

  defp get(ctx, name, path), do: HeadlessTLS.v2_get(endpoint(ctx), identity(ctx, name), path)

  defp answer(ctx, name, id, body, idempotency_key) do
    with {:ok, status, value, _replayed} <-
           answer_with_replay(ctx, name, id, body, idempotency_key),
         do: {:ok, status, value}
  end

  defp answer_with_replay(ctx, name, id, body, idempotency_key) do
    with {:ok, status, headers, value} <-
           raw_answer_request(ctx, name, id, JSON.encode!(body), idempotency_key),
         do: {:ok, status, value, {"idempotent-replayed", "true"} in headers}
  end

  defp raw_answer(ctx, name, id, body, idempotency_key) do
    with {:ok, status, _headers, value} <-
           raw_answer_request(ctx, name, id, body, idempotency_key),
         do: {:ok, status, value}
  end

  defp raw_answer_request(ctx, name, id, body, idempotency_key) do
    HeadlessTLS.v2_request(
      endpoint(ctx),
      identity(ctx, name),
      "POST",
      "/v2/items/" <> id <> "/answer",
      [{"content-type", "application/json"}, {"idempotency-key", idempotency_key}],
      body
    )
  end

  defp item_id(ctx, name, sender, message_id) do
    assert {:ok, 200, %{"items" => [%{"item_id" => id}]}} =
             get(ctx, name, "/v2/search?sender=#{sender}&message_id=#{message_id}")

    id
  end

  defp await_terminal(_ctx, _id, 0), do: flunk("the unread answer was not committed")

  defp await_terminal(ctx, id, attempts) do
    case get(ctx, "a2", "/v2/items/" <> id) do
      {:ok, 200, %{"item" => %{"terminal" => %{} = terminal}}} ->
        terminal

      _ ->
        Process.sleep(20)
        await_terminal(ctx, id, attempts - 1)
    end
  end

  # A refused TLS 1.3 client certificate can surface as a logged alert.
  defp quietly(fun) do
    capture_log(fn -> send(self(), {:quiet, fun.()}) end)
    assert_received {:quiet, result}
    result
  end

  defp endpoint(ctx, port \\ nil),
    do: %{
      address: {127, 0, 0, 1},
      name: "relay.test",
      ca_file: Path.join(ctx.certs, "ca.pem"),
      port: port || Server.port(ctx.server)
    }

  defp identity(ctx, name), do: {cert(ctx, name), private(ctx, name)}
  defp cert(ctx, name), do: Path.join(ctx.certs, "#{name}.pem")
  defp private(ctx, name), do: Path.join(ctx.certs, "#{name}.key")
  defp der(ctx, name), do: TLSFixtures.certificate_der!(ctx.certs, name)
end
