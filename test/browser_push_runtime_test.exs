Code.require_file("../support/migration_fixtures.ex", __DIR__)

defmodule AttentionServer.BrowserPushRuntimeTest do
  # Starts the real Server from config/runtime.exs with and without the browser
  # push deployment settings and sends to a local fake push provider over HTTPS.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AttentionServer.{
    BrowserAuth,
    DeviceIdentity,
    JSON,
    Relay,
    Server,
    Store,
    TLSFixtures
  }

  alias AttentionServer.Migration.Format32
  alias AttentionServer.Store.AuthSchema
  @moduletag :tmp_dir

  @config Path.expand("../config/runtime.exs", __DIR__)
  @browser_push_vars [
    "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PUBLIC_KEY",
    "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PRIVATE_KEY_PATH",
    "ATTENTION_SERVER_BROWSER_PUSH_VAPID_SUBJECT",
    "ATTENTION_SERVER_BROWSER_PUSH_PROVIDER_ORIGINS"
  ]

  defmodule Provider do
    @behaviour Plug
    def init(receiver), do: receiver

    def call(conn, receiver) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(receiver, {:provider, conn.request_path, conn.req_headers, body})
      Plug.Conn.send_resp(conn, 201, "")
    end
  end

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!(server_san: "DNS:localhost")
    on_exit(fn -> File.rm_rf!(certs) end)

    port = available_port()

    {:ok, provider} =
      Bandit.start_link(
        plug: {Provider, self()},
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: port,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        startup_log: false
      )

    Process.unlink(provider)
    on_exit(fn -> if Process.alive?(provider), do: Supervisor.stop(provider) end)

    prior_vapid = Application.get_env(:web_push, :vapid)

    on_exit(fn ->
      if prior_vapid,
        do: Application.put_env(:web_push, :vapid, prior_vapid),
        else: Application.delete_env(:web_push, :vapid)
    end)

    {vapid_public, vapid_private} = :crypto.generate_key(:ecdh, :prime256v1)
    key_path = Path.join(dir, "web-push-private-key")
    File.write!(key_path, b64(vapid_private) <> "\n")
    File.chmod!(key_path, 0o600)

    store_path = Path.join(dir, "relay.sqlite3")
    principal = prepare_store(store_path, certs)

    %{
      certs: certs,
      dir: dir,
      origin: "https://localhost:#{port}",
      key_path: key_path,
      vapid_public: vapid_public,
      store_path: store_path,
      principal: principal
    }
  end

  defp settings(c) do
    %{
      "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PUBLIC_KEY" => b64(c.vapid_public),
      "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PRIVATE_KEY_PATH" => c.key_path,
      "ATTENTION_SERVER_BROWSER_PUSH_VAPID_SUBJECT" => "mailto:operator@example.test",
      "ATTENTION_SERVER_BROWSER_PUSH_PROVIDER_ORIGINS" =>
        " https://web.push.example.test , #{c.origin}"
    }
  end

  test "configured: a subscribed browser receives the encrypted phone notification text",
       c do
    opts = with_env(settings(c), fn -> runtime_server_opts(c) end)

    assert opts[:browser_push] == %{
             public_key: b64(c.vapid_public),
             private_key_path: c.key_path,
             subject: "mailto:operator@example.test",
             provider_origins: ["https://web.push.example.test", c.origin]
           }

    # The only test seam: trust the local fake provider's certificate.
    opts = put_in(opts, [:browser_push, :cacerts], [ca_der(c.certs)])
    relay = Server.relay(start_server(opts))
    provision_origin(relay, c.principal.person)

    assert {:ok, %{"supported" => true, "public_key" => public, "session_guard" => guard}} =
             Relay.browser_push(relay, c.principal, :get)

    assert public == b64(c.vapid_public)
    receiver = receiver_keys()
    subscription = subscription("#{c.origin}/push/opaque-endpoint", receiver)

    assert {:ok, %{"subscription_id" => id}} =
             Relay.browser_push(relay, c.principal, {:put, subscription, [guard], []})

    assert is_binary(id)

    question(relay, "first")

    assert_receive {:provider, "/push/opaque-endpoint", headers, body}, 5_000
    headers = Map.new(headers)
    assert headers["ttl"] == "86400"
    assert headers["content-encoding"] == "aes128gcm"

    ["vapid t=" <> jwt, "k=" <> key] = String.split(headers["authorization"], ", ")
    assert key == b64(c.vapid_public)
    [jwt_header, claims, signature] = String.split(jwt, ".")

    assert {:ok, %{"aud" => aud, "sub" => "mailto:operator@example.test"}} =
             JSON.decode_line(unb64(claims) <> "\n")

    assert aud == c.origin
    <<r::256, s::256>> = unb64(signature)
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})

    assert :crypto.verify(:ecdsa, :sha256, jwt_header <> "." <> claims, der, [
             c.vapid_public,
             :secp256r1
           ])

    payload = decrypt(body, receiver)
    assert Enum.sort(Map.keys(payload)) == ["body", "intent_id", "person_id", "title"]
    assert is_binary(payload["intent_id"])
    refute body =~ "Private question"

    assert {:ok, %{"item_id" => item}} =
             Relay.browser_push(relay, c.principal, {:intent, payload["intent_id"]})

    assert is_binary(item)
    refute_receive {:provider, _, _, _}, 300

    assert Map.take(payload, ["title", "body"]) == %{
             "title" => "app:test",
             "body" => "Private question body"
           }
  end

  test "the browser push text equals the iPhone notification for the same message", c do
    opts = with_env(settings(c), fn -> runtime_server_opts(c) end)
    opts = put_in(opts, [:browser_push, :cacerts], [ca_der(c.certs)])
    relay = Server.relay(start_server(opts))
    provision_origin(relay, c.principal.person)
    :ok = Relay.enable_push(relay)
    register_phone(relay, c.principal.person)
    assert {:ok, %{"session_guard" => guard}} = Relay.browser_push(relay, c.principal, :get)
    receiver = receiver_keys()
    subscription = subscription("#{c.origin}/push/opaque-endpoint", receiver)
    assert {:ok, _} = Relay.browser_push(relay, c.principal, {:put, subscription, [guard], []})
    long = String.duplicate("word\n\t", 60)

    cases = [
      {%{"display_name" => "Build agent", "body" => "  Ship\n it?  "}, "Build agent", "Ship it?"},
      {%{"body" => " \n "}, "app:test", "Private question title"},
      {%{"display_name" => "Long", "body" => long}, "Long",
       String.slice(String.duplicate("word ", 60), 0, 159) <> "…"}
    ]

    for {{fields, title, body}, index} <- Enum.with_index(cases) do
      question(relay, "text-#{index}", fields)
      assert_receive {:provider, "/push/opaque-endpoint", _, encrypted}, 5_000
      browser = Map.take(decrypt(encrypted, receiver), ["title", "body"])
      assert browser == %{"title" => title, "body" => body}

      now = System.system_time(:millisecond) + 3_600_000 * (index + 1)
      assert {:ok, claim} = Relay.claim_push(relay, now)
      assert AttentionServer.APNS.request_payload(claim)["aps"]["alert"] == browser
      :ok = Relay.finish_push(relay, claim, %{state: "provider_accepted"}, now)
    end
  end

  test "text too large for a push service is left out, never shortened", c do
    opts = with_env(settings(c), fn -> runtime_server_opts(c) end)
    opts = put_in(opts, [:browser_push, :cacerts], [ca_der(c.certs)])
    relay = Server.relay(start_server(opts))
    provision_origin(relay, c.principal.person)
    assert {:ok, %{"session_guard" => guard}} = Relay.browser_push(relay, c.principal, :get)
    receiver = receiver_keys()
    subscription = subscription("#{c.origin}/push/opaque-endpoint", receiver)
    assert {:ok, _} = Relay.browser_push(relay, c.principal, {:put, subscription, [guard], []})

    push = fn id, name ->
      question(relay, id, %{"display_name" => name, "body" => "b"})
      assert_receive {:provider, "/push/opaque-endpoint", _, encrypted}, 5_000
      {byte_size(encrypted), decrypt(encrypted, receiver)}
    end

    {size, %{"title" => "n"}} = push.("probe", "n")
    # The longest name whose request body is exactly the 4096 bytes accepted.
    longest = String.duplicate("n", 4096 - size + 1)

    assert {4096, %{"title" => ^longest, "body" => "b"}} = push.("fits", longest)
    {_, over} = push.("over", longest <> "n")
    assert Enum.sort(Map.keys(over)) == ["intent_id", "person_id"]
  end

  test "unset: no browser push settings leave the feature off and send nothing", c do
    log =
      capture_log(fn ->
        opts = with_env(Map.new(@browser_push_vars, &{&1, ""}), fn -> runtime_server_opts(c) end)
        refute Keyword.has_key?(opts, :browser_push)
      end)

    refute log =~ "feature=browser_push"

    opts = with_env(Map.new(@browser_push_vars, &{&1, nil}), fn -> runtime_server_opts(c) end)
    refute Keyword.has_key?(opts, :browser_push)
    server = start_server(opts)
    relay = Server.relay(server)
    provision_origin(relay, c.principal.person)

    assert {:ok,
            %{
              "supported" => false,
              "public_key" => nil,
              "subscription_id" => nil,
              "session_guard" => nil
            }} = Relay.browser_push(relay, c.principal, :get)

    subscription = subscription("#{c.origin}/push/opaque-endpoint", receiver_keys())

    assert {:error, :not_found} =
             Relay.browser_push(relay, c.principal, {:put, subscription, ["any"], []})

    assert {:error, :not_found} = Relay.browser_push(relay, c.principal, {:delete, ["any"]})
    question(relay, "unconfigured")
    refute_receive {:provider, _, _, _}, 1_000

    Supervisor.stop(server)
    {:ok, store} = Store.open_relay(c.store_path)

    {:ok, tables} =
      Store.RecordTable.select(
        store.db,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'harklight_browser_push%'"
      )

    :ok = Store.close(store)
    assert tables == []
  end

  test "configured once, then off: the store still passes migration preflight", c do
    opts = with_env(settings(c), fn -> runtime_server_opts(c) end)
    opts = put_in(opts, [:browser_push, :cacerts], [ca_der(c.certs)])
    server = start_server(opts)
    relay = Server.relay(server)
    provision_origin(relay, c.principal.person)
    assert {:ok, %{"session_guard" => guard}} = Relay.browser_push(relay, c.principal, :get)
    subscription = subscription("#{c.origin}/push/opaque-endpoint", receiver_keys())
    assert {:ok, _} = Relay.browser_push(relay, c.principal, {:put, subscription, [guard], []})
    question(relay, "before-off")
    assert_receive {:provider, "/push/opaque-endpoint", _, _}, 5_000
    Supervisor.stop(server)

    # An attempted delivery is not kept.
    {:ok, store} = Store.open_relay(c.store_path)

    {:ok, [[deliveries]]} =
      Store.RecordTable.select(store.db, "SELECT COUNT(*) FROM harklight_browser_push_deliveries")

    :ok = Store.close(store)
    assert deliveries == 0

    opts = with_env(Map.new(@browser_push_vars, &{&1, nil}), fn -> runtime_server_opts(c) end)
    refute Keyword.has_key?(opts, :browser_push)
    Supervisor.stop(start_server(opts))

    # Checkpoint the stopped store, as a normal Server stop does before migration.
    {:ok, store} = Store.open_relay(c.store_path)
    :ok = Store.close(store)

    scratch = Path.join(c.dir, "preflight")
    File.mkdir!(scratch)
    File.chmod!(scratch, 0o700)

    assert {:ok, manifest} =
             Format32.preflight(c.store_path,
               provenance: AttentionServer.MigrationFixtures.provenance(c.store_path),
               scratch_root: scratch
             )

    assert Map.has_key?(manifest.tables, "harklight_browser_push_bindings")
  end

  test "partial settings or an unusable key leave it off with a warning", c do
    for missing <- @browser_push_vars do
      log =
        capture_log(fn ->
          opts =
            with_env(Map.put(settings(c), missing, nil), fn -> runtime_server_opts(c) end)

          refute Keyword.has_key?(opts, :browser_push)
        end)

      assert log =~ "feature=browser_push reason=incomplete_configuration"
    end

    {other_public, _} = :crypto.generate_key(:ecdh, :prime256v1)

    env =
      Map.put(settings(c), "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PUBLIC_KEY", b64(other_public))

    opts = with_env(env, fn -> runtime_server_opts(c) end)

    log =
      capture_log(fn ->
        relay = Server.relay(start_server(opts))

        assert {:ok, %{"supported" => false}} =
                 Relay.browser_push(relay, c.principal, :get)
      end)

    assert log =~ "feature=browser_push reason=invalid_configuration"
  end

  defp prepare_store(path, certs) do
    {:ok, relay} = Relay.start_link(store_path: path)
    cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, cert)
    {:ok, key} = DeviceIdentity.from_certificate(cert)
    {:ok, revision} = Relay.owner_revision(relay, person, key)
    :ok = GenServer.stop(relay)
    {:ok, store} = Store.open_relay(path)
    {:ok, _} = AuthSchema.initialize(store.db, store.engine)
    hash = BrowserAuth.hash("browser-session")
    :ok = BrowserAuth.add_session(store.db, hash, person, key, revision, "hosted")
    :ok = Store.close(store)

    %{kind: :browser, person: person, key: key, owner_revision: revision, session_id: hash}
  end

  defp provision_origin(relay, person) do
    assert :ok = Relay.setup_device(relay, person, "origin")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")
  end

  defp register_phone(relay, person) do
    assert :ok = Relay.setup_device(relay, person, "phone")

    frame = %{
      "v" => 1,
      "type" => "push_register",
      "op_id" => "00000000-0000-4000-8000-000000000f01",
      "revision" => 1,
      "profile_id" => "harklight-sandbox",
      "address_kind" => "apns_token",
      "address" => String.duplicate("ab", 32)
    }

    assert {:ok, line} = Relay.request_line(relay, "phone", JSON.encode!(frame) <> "\n")
    refute line =~ ~s("error")
  end

  defp question(relay, id, fields \\ %{}) do
    frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" =>
        "00000000-0000-4000-8000-" <>
          String.pad_leading(Integer.to_string(System.unique_integer([:positive])), 12, "0"),
      "message" =>
        Map.merge(
          %{
            "sender_id" => "app:test",
            "message_id" => id,
            "created_at" => 1,
            "title" => "Private question title",
            "body" => "Private question body",
            "message_type" => "request",
            "answer_ui" => %{
              "schema" => "attention-client.actions/1",
              "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
            }
          },
          fields
        )
    }

    assert {:ok, line} = Relay.request_line(relay, "origin", JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
  end

  defp receiver_keys do
    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    %{public: public, private: private, auth: :crypto.strong_rand_bytes(16)}
  end

  defp subscription(endpoint, receiver) do
    %{
      "endpoint" => endpoint,
      "expirationTime" => nil,
      "keys" => %{"p256dh" => b64(receiver.public), "auth" => b64(receiver.auth)}
    }
  end

  # RFC 8291 aes128gcm decryption with the browser's private key.
  defp decrypt(body, receiver) do
    <<salt::binary-size(16), _rs::32, 65, ephemeral::binary-size(65), encrypted::binary>> = body
    size = byte_size(encrypted) - 16
    <<ciphertext::binary-size(size), tag::binary-size(16)>> = encrypted
    shared = :crypto.compute_key(:ecdh, ephemeral, receiver.private, :prime256v1)

    ikm =
      hmac(
        hmac(receiver.auth, shared),
        "WebPush: info" <> <<0>> <> receiver.public <> ephemeral <> <<1>>
      )

    prk = hmac(salt, ikm)
    cek = binary_part(hmac(prk, "Content-Encoding: aes128gcm" <> <<0, 1>>), 0, 16)
    nonce = binary_part(hmac(prk, "Content-Encoding: nonce" <> <<0, 1>>), 0, 12)

    plain = :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)
    {:ok, payload} = JSON.decode_line(binary_part(plain, 0, byte_size(plain) - 1) <> "\n")
    payload
  end

  defp runtime_server_opts(c) do
    env = %{
      "ATTENTION_SERVER_ENABLE" => "1",
      "ATTENTION_SERVER_STORE_PATH" => c.store_path,
      "ATTENTION_SERVER_CERTFILE" => Path.join(c.certs, "server.pem"),
      "ATTENTION_SERVER_KEYFILE" => Path.join(c.certs, "server.key"),
      "ATTENTION_SERVER_CACERTFILE" => Path.join(c.certs, "ca.pem"),
      "ATTENTION_SERVER_PORT" => "0",
      "ATTENTION_SERVER_OWNER_PORT" => "0",
      "ATTENTION_SERVER_ENROLL_PORT" => "0"
    }

    with_env(env, fn ->
      config = Config.Reader.read!(@config, env: :test)
      server = config |> Keyword.fetch!(:attention_server) |> Keyword.fetch!(:server)

      Keyword.merge(server,
        relay_name: String.to_atom("browser_push_runtime_#{System.unique_integer([:positive])}"),
        agent_fixture_mode: true
      )
    end)
  end

  defp start_server(opts) do
    {:ok, server} = Server.start_link(opts)
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp with_env(values, fun) do
    previous = Map.new(values, fn {key, _value} -> {key, System.get_env(key)} end)

    Enum.each(values, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)

    try do
      fun.()
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp ca_der(certs) do
    [{:Certificate, der, :not_encrypted}] =
      :public_key.pem_decode(File.read!(Path.join(certs, "ca.pem")))

    der
  end

  defp b64(value), do: Base.url_encode64(value, padding: false)
  defp unb64(value), do: Base.url_decode64!(value, padding: false)
  defp hmac(key, value), do: :crypto.mac(:hmac, :sha256, key, value)
end
