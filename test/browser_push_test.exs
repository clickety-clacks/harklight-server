defmodule AttentionServer.BrowserPushTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{
    BrowserAuth,
    DashboardBrowserSession,
    DeviceIdentity,
    JSON,
    Relay,
    Store,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Store.AuthSchema
  @moduletag :tmp_dir

  defmodule Backend do
    def browser_context(browser, cookie), do: DashboardBrowserSession.context(browser, cookie)
  end

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    path = Path.join(dir, "browser-push.sqlite3")
    {:ok, relay} = Relay.start_link(store_path: path)
    cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, cert)
    {:ok, key} = DeviceIdentity.from_certificate(cert)
    {:ok, revision} = Relay.owner_revision(relay, person, key)
    second_cert = TLSFixtures.certificate_der!(certs, "a2")
    {:ok, second_person} = Relay.operator_bootstrap(relay, second_cert)
    {:ok, second_key} = DeviceIdentity.from_certificate(second_cert)
    {:ok, second_revision} = Relay.owner_revision(relay, second_person, second_key)
    :ok = GenServer.stop(relay)
    {:ok, store} = Store.open_relay(path)
    {:ok, _} = AuthSchema.initialize(store.db, store.engine)

    for cookie <- ["session-one", "session-two"] do
      :ok =
        BrowserAuth.add_session(
          store.db,
          BrowserAuth.hash(cookie),
          person,
          key,
          revision,
          "hosted"
        )
    end

    :ok =
      BrowserAuth.add_session(
        store.db,
        BrowserAuth.hash("other-person"),
        second_person,
        second_key,
        second_revision,
        "hosted"
      )

    :ok = Store.close(store)

    %{
      path: path,
      person: person,
      key: key,
      revision: revision,
      certs: certs,
      second_person: second_person
    }
  end

  defp start(path, config, extra \\ []) do
    {:ok, relay} =
      Relay.start_link(
        [store_path: path, agent_fixture_mode: true, browser_push: config] ++ extra
      )

    {:ok, browser} = DashboardBrowserSession.start_link(relay: relay)

    router =
      Router.init(relay: relay, auth: {:browser, {Backend, browser}, "https://example.test"})

    {relay, router}
  end

  defp call(router, method, cookie, body \\ nil, origin \\ "https://example.test") do
    conn =
      Plug.Test.conn(
        method,
        "/v2/browser-push/subscription",
        if(body, do: JSON.encode!(body), else: "")
      )

    conn = Plug.Conn.put_req_header(conn, "origin", origin)
    conn = if cookie, do: Plug.Test.put_req_cookie(conn, "__Host-harklight", cookie), else: conn

    conn =
      if method in [:put, :delete] and cookie do
        guard = json(call(router, :get, cookie))["session_guard"]
        if guard, do: Plug.Conn.put_req_header(conn, "harklight-push-session", guard), else: conn
      else
        conn
      end

    Router.call(conn, router)
  end

  defp subscription(endpoint \\ "https://push.example.test/one") do
    %{
      "endpoint" => endpoint,
      "expirationTime" => nil,
      "keys" => %{
        "p256dh" => Base.url_encode64(<<4>> <> :binary.copy(<<1>>, 64), padding: false),
        "auth" => Base.url_encode64(:binary.copy(<<2>>, 16), padding: false)
      }
    }
  end

  defp json(conn) do
    {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
    body
  end

  test "unconfigured routes advertise disabled and refuse mutation", %{path: path} do
    {_relay, router} = start(path, nil)

    assert %{
             "supported" => false,
             "public_key" => nil,
             "subscription_id" => nil,
             "session_guard" => nil
           } =
             json(call(router, :get, "session-one"))

    assert call(router, :put, "session-one", subscription()).status == 404
    assert call(router, :delete, "session-one").status == 404
    assert call(router, :get, nil).status == 401
  end

  test "explicit opt-in is stable, rebinds atomically and survives restart", %{path: path} do
    config = %{public_key: "fixture-public-key"}
    {relay, router} = start(path, config)
    assert %{"subscription_id" => nil} = json(call(router, :get, "session-one"))
    response = call(router, :put, "session-one", subscription())
    assert response.status == 200
    assert ["no-store"] = Plug.Conn.get_resp_header(response, "cache-control")
    %{"subscription_id" => first} = json(response)
    assert is_binary(first)
    refute response.resp_body =~ "push.example.test"
    assert json(call(router, :put, "session-one", subscription()))["subscription_id"] == first
    %{"subscription_id" => second} = json(call(router, :put, "session-two", subscription()))
    refute first == second
    assert json(call(router, :get, "session-one"))["subscription_id"] == nil
    assert :ok = Relay.end_browser_session(relay, BrowserAuth.hash("session-one"))
    assert json(call(router, :get, "session-two"))["subscription_id"] == second
    :ok = GenServer.stop(relay)
    {relay, router} = start(path, config)
    assert json(call(router, :get, "session-two"))["subscription_id"] == second

    assert call(router, :put, "session-two", subscription(), "https://elsewhere.test").status ==
             403

    assert call(router, :put, "session-two", %{"endpoint" => "invalid"}).status == 400
    assert call(router, :delete, "session-two").status == 204
    assert call(router, :delete, "session-two").status == 204
    assert json(call(router, :get, "session-two"))["subscription_id"] == nil
    assert call(router, :put, "session-two", subscription()).status == 200
    assert :ok = Relay.end_browser_session(relay, BrowserAuth.hash("session-two"))
    assert call(router, :get, "session-two").status == 401
  end

  defp frame(relay, origin, "retract", fields) do
    engine = :sys.get_state(relay).store.engine
    {:ok, person} = AttentionServer.Engine.authorized_person(engine, origin)

    item =
      AttentionServer.AgentAPIInProcess.item_id(
        relay,
        person,
        fields["sender_id"],
        fields["message_id"]
      )

    assert {:ok, 200, _, _} =
             AttentionServer.AgentAPIInProcess.write(
               relay,
               person,
               origin,
               :retract,
               %{item_id: item},
               %{}
             )
  end

  defp frame(relay, origin, type, fields) do
    op =
      "00000000-0000-4000-8000-" <>
        String.pad_leading(Integer.to_string(System.unique_integer([:positive])), 12, "0")

    frame = Map.merge(%{"v" => 1, "type" => type, "op_id" => op}, fields)
    assert {:ok, line} = Relay.request_line(relay, origin, JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"} = result} = JSON.decode_line(line)
    result
  end

  defp question(relay, id) do
    frame(relay, "origin", "forward", %{
      "message" => %{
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
      }
    })
  end

  defp provision_origin(relay, person) do
    assert :ok = Relay.setup_device(relay, person, "origin")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")
  end

  defp intent(router, cookie, id) do
    Plug.Test.conn(:get, "/v2/browser-push/intents/" <> id)
    |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
    |> Router.call(router)
  end

  test "committed question dispatch is independent of a recent native push and click rechecks state",
       c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    provision_origin(relay, c.person)
    assert call(router, :put, "session-one", subscription()).status == 200
    assert json(call(router, :get, "session-two"))["subscription_id"] == nil
    assert :ok = Relay.setup_device(relay, c.person, "native-reader")
    assert :ok = Relay.enable_push(relay)

    frame(relay, "native-reader", "push_register", %{
      "revision" => 1,
      "profile_id" => "harklight-sandbox",
      "address_kind" => "apns_token",
      "address" => String.duplicate("ab", 32)
    })

    assert :ok = Relay.enable_push(relay)
    question(relay, "first")
    assert {:ok, native} = Relay.claim_push(relay, AttentionServer.Clock.now_ms())

    assert :ok =
             Relay.finish_push(
               relay,
               native,
               %{state: "provider_accepted"},
               AttentionServer.Clock.now_ms()
             )

    question(relay, "second")
    receiver = self()

    transport = %{
      send: fn sub, payload ->
        send(receiver, {:push, sub, payload})
        :ok
      end
    }

    assert :ok = AttentionServer.BrowserPush.drain(relay, transport)
    assert_receive {:push, _, first}
    assert_receive {:push, _, second}
    refute_receive {:push, _, _}
    refute first["intent_id"] == second["intent_id"]
    assert Enum.sort(Map.keys(first)) == ["body", "intent_id", "person_id", "title"]
    assert first["title"] == "app:test"
    first_item = json(intent(router, "session-one", first["intent_id"]))["item_id"]
    assert is_binary(first_item)
    assert intent(router, "other-person", first["intent_id"]).status == 404
    assert intent(router, "session-one", "missing").status == 404
    assert json(intent(router, "session-two", first["intent_id"]))["item_id"] == first_item
    frame(relay, "origin", "retract", %{"sender_id" => "app:test", "message_id" => "first"})
    assert intent(router, "session-two", first["intent_id"]).status == 404
    assert :ok = AttentionServer.BrowserPush.drain(relay, transport)
    refute_receive {:push, _, _}
  end

  test "closed questions and signed-out or rebound sessions cannot dispatch", c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())
    question(relay, "closed")
    frame(relay, "origin", "retract", %{"sender_id" => "app:test", "message_id" => "closed"})
    receiver = self()

    transport = %{
      send: fn _, payload ->
        send(receiver, {:push, payload})
        :ok
      end
    }

    assert :ok = AttentionServer.BrowserPush.drain(relay, transport)
    refute_receive {:push, _}
    question(relay, "before-logout")
    assert :ok = Relay.end_browser_session(relay, BrowserAuth.hash("session-one"))
    question(relay, "after-logout")
    assert :ok = AttentionServer.BrowserPush.drain(relay, transport)
    refute_receive {:push, _}
    call(router, :put, "session-two", subscription())
    question(relay, "after-explicit-enable")
    assert :ok = AttentionServer.BrowserPush.drain(relay, transport)
    assert_receive {:push, _}
    refute_receive {:push, _}
  end

  test "automatic commit dispatch sends only new questions and stale binding claims cannot send",
       c do
    receiver = self()

    {relay, router} =
      start(c.path, %{
        public_key: "fixture-public-key",
        send: fn _, payload ->
          send(receiver, {:automatic, payload})
          :ok
        end
      })

    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())

    who = %{
      kind: :browser,
      person: c.person,
      key: c.key,
      owner_revision: c.revision,
      session_id: BrowserAuth.hash("session-one")
    }

    for choice <- ["all", "important"] do
      {:ok, settings} = AttentionServer.ClientAPI.Reads.settings(relay, who)
      etag = AttentionServer.ClientAPI.Reads.etag(settings["settings"])

      assert {:ok, 200, _, false} =
               AttentionServer.ClientAPI.Writes.alerts(relay, who, choice, etag)
    end

    question(relay, "automatic")
    assert_receive {:automatic, payload}, 2_000
    assert is_binary(payload["intent_id"])

    frame(relay, "origin", "forward", %{
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => "fyi",
        "created_at" => 1,
        "title" => "FYI",
        "message_type" => "fyi",
        "answer_ui" => AttentionServer.Message.seen_descriptor()
      }
    })

    refute_receive {:automatic, _}
    # No replay when a person explicitly enables a second session after commit.
    call(router, :put, "session-two", subscription())

    assert :ok =
             AttentionServer.BrowserPush.drain(relay, %{
               send: fn _, _ -> flunk("old question replayed") end
             })
  end

  test "replacement binding and owner revocation suppress already queued deliveries", c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())
    question(relay, "old-binding")
    assert {:ok, old_claim} = GenServer.call(relay, :browser_push_next)
    call(router, :put, "session-two", subscription())
    assert :skip = GenServer.call(relay, {:browser_push_claim, old_claim})
    question(relay, "new-binding")
    assert {:ok, new_claim} = GenServer.call(relay, :browser_push_next)
    assert :ok = Relay.end_browser_session(relay, BrowserAuth.hash("session-two"))
    assert :skip = GenServer.call(relay, {:browser_push_claim, new_claim})
  end

  test "dispatch rechecks owner authority without relying on cookie access or unsubscribe", c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())
    question(relay, "revoked-owner")
    assert {:ok, claim} = GenServer.call(relay, :browser_push_next)

    assert :ok =
             Relay.operator_recover(relay, c.person, TLSFixtures.certificate_der!(c.certs, "b1"))

    assert :skip = GenServer.call(relay, {:browser_push_claim, claim})
    assert call(router, :get, "session-one").status == 401
  end

  test "named shared questions use ordinary recipient authorization and current answer state",
       c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"}, shared_messages: true)
    der = TLSFixtures.certificate_der!(c.certs, "b1")
    {:ok, origin} = Relay.setup_device_certificate(relay, c.person, der)
    assert :ok = Relay.setup_sender(relay, origin, "app:shared")
    assert call(router, :put, "session-one", subscription()).status == 200
    agent = Router.init(relay: relay, auth: :device, shared_messages: true)

    body = %{
      "sender" => "app:shared",
      "message" => %{
        "title" => "Shared question",
        "created_at" => 1,
        "message_type" => "request",
        "answer_ui" => %{
          "schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
        }
      },
      "recipients" => %{"kind" => "people", "people" => [c.person, c.second_person]},
      "answer_policy" => %{"kind" => "everyone"}
    }

    sent =
      Plug.Test.conn(:post, "/v2/agent/messages", JSON.encode!(body))
      |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})
      |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
      |> Plug.Conn.put_req_header("idempotency-key", "10000000-0000-4000-8000-000000000991")
      |> Router.call(agent)

    assert sent.status == 200
    receiver = self()

    assert :ok =
             AttentionServer.BrowserPush.drain(relay, %{
               send: fn _, payload ->
                 send(receiver, {:shared_push, payload})
                 :ok
               end
             })

    assert_receive {:shared_push, payload}
    assert %{"title" => "app:shared", "body" => "Shared question"} = payload
    assert %{status: 200} = result = intent(router, "session-one", payload["intent_id"])
    assert "shared_" <> _ = json(result)["item_id"]
    assert intent(router, "other-person", payload["intent_id"]).status == 404
  end

  test "stopping the disposable Relay also stops its in-flight fixture sender", c do
    receiver = self()

    {relay, router} =
      start(c.path, %{
        public_key: "fixture-public-key",
        send: fn _, _ ->
          send(receiver, {:fixture_sender, self()})

          receive do
            :release -> :ok
          end
        end
      })

    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())
    question(relay, "shutdown")
    assert_receive {:fixture_sender, worker}, 2_000
    ref = Process.monitor(worker)
    assert :ok = GenServer.stop(relay)
    assert_receive {:DOWN, ^ref, :process, ^worker, :shutdown}
  end

  test "intent storage failures remain retryable instead of looking like a missing intent", c do
    {relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    provision_origin(relay, c.person)
    call(router, :put, "session-one", subscription())
    question(relay, "unavailable")
    assert {:ok, claim} = GenServer.call(relay, :browser_push_next)
    db = :sys.get_state(relay).store.db

    assert :ok =
             Exqlite.Sqlite3.execute(
               db,
               "ALTER TABLE harklight_browser_push_intents RENAME TO fixture_unavailable_intents"
             )

    assert %{status: 503} = intent(router, "session-one", claim.intent)
  end

  defp guarded(router, method, cookie, guards, body \\ nil) do
    conn =
      Plug.Test.conn(
        method,
        "/v2/browser-push/subscription",
        if(body, do: JSON.encode!(body), else: "")
      )
      |> Plug.Conn.put_req_header("origin", "https://example.test")

    conn = if cookie, do: Plug.Test.put_req_cookie(conn, "__Host-harklight", cookie), else: conn
    headers = Enum.map(guards, &{"harklight-push-session", &1})
    Router.call(%{conn | req_headers: headers ++ conn.req_headers}, router)
  end

  test "session guard stays stable across binding replacement, deletion and restart", c do
    config = %{public_key: "fixture-public-key"}
    {relay, router} = start(c.path, config)
    a = json(call(router, :get, "session-one"))["session_guard"]
    b = json(call(router, :get, "session-two"))["session_guard"]
    assert is_binary(a) and a != ""
    refute a == b
    refute a == "session-one"
    refute a == BrowserAuth.hash("session-one")
    assert json(call(router, :get, "session-one"))["session_guard"] == a

    for endpoint <- ["https://push.example.test/one", "https://push.example.test/replacement"] do
      assert %{status: 200} =
               put = guarded(router, :put, "session-one", [a], subscription(endpoint))

      assert json(put)["session_guard"] == a
    end

    assert guarded(router, :delete, "session-one", [a]).status == 204
    assert json(call(router, :get, "session-one"))["session_guard"] == a
    assert :ok = GenServer.stop(relay)
    {_relay, router} = start(c.path, config)
    assert json(call(router, :get, "session-one"))["session_guard"] == a
  end

  test "missing empty and repeated guards fail without changing subscriptions", c do
    {_relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    state = json(call(router, :put, "session-one", subscription()))
    guard = state["session_guard"]

    for method <- [:put, :delete], headers <- [[], [""], [guard, guard]] do
      response = guarded(router, method, "session-one", headers, subscription())
      assert response.status == 400
      assert %{"error" => "invalid_field", "field" => "session_guard"} = json(response)
      assert json(call(router, :get, "session-one")) == state
    end

    assert guarded(router, :put, nil, [guard], subscription()).status == 401
    assert guarded(router, :delete, nil, [guard]).status == 401
  end

  test "A guard with B cookie cannot replace either endpoint binding or delete B", c do
    {_relay, router} = start(c.path, %{public_key: "fixture-public-key"})
    a = json(call(router, :put, "session-one", subscription()))

    for cookie <- ["session-two", "other-person"] do
      b = json(call(router, :put, cookie, subscription("https://push.example.test/" <> cookie)))

      for method <- [:put, :delete] do
        response = guarded(router, method, cookie, [a["session_guard"]], subscription())
        assert response.status == 409
        assert %{"error" => "stale_request"} = json(response)
        assert json(call(router, :get, "session-one")) == a
        assert json(call(router, :get, cookie)) == b
      end

      assert %{status: 200} =
               current =
               guarded(
                 router,
                 :put,
                 cookie,
                 [b["session_guard"]],
                 subscription("https://push.example.test/" <> cookie)
               )

      assert json(current) == b
      assert guarded(router, :delete, cookie, [b["session_guard"]]).status == 204
    end
  end
end
