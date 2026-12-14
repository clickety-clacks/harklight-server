defmodule AttentionServer.ClientAPIFeedClosingTest do
  # The change feed over real HTTPS for device and browser principals
  # (docs/client-api-v2.md §6): catch-up, live changes, and closing events.
  use ExUnit.Case, async: false

  import AttentionServer.ClientAPIFeedClient

  alias AttentionServer.{
    ChangeLog,
    ClientAPI,
    DashboardBrowserSession,
    DashboardHTTPS,
    DeviceIdentity,
    GuidedJoin,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Resources

  @handle "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup %{certs: certs} do
    dir = Path.join(System.tmp_dir!(), "harklight-closing-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, certs: certs}
  end

  defp heartbeat_fast do
    Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)
    on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)
  end

  ## Devices

  describe "a device feed" do
    setup ctx do
      relay =
        start_supervised!(
          {Relay,
           store_path: Path.join(ctx.dir, "state.sqlite3"),
           enrollment_fixture_mode: true,
           agent_fixture_mode: true},
          restart: :temporary
        )

      assert :ok = Relay.setup_person(relay, "A")

      keys =
        Map.new(~w(a1 a2), fn name ->
          der = TLSFixtures.certificate_der!(ctx.certs, name)
          assert {:ok, key} = Relay.setup_device_certificate(relay, "A", der)
          {name, key}
        end)

      listener =
        start_supervised!(
          {ClientAPI.Listener,
           [
             relay: relay,
             certfile: Path.join(ctx.certs, "server.pem"),
             keyfile: Path.join(ctx.certs, "server.key"),
             cacertfile: Path.join(ctx.certs, "ca.pem"),
             routes: [ClientAPI.Feed]
           ]},
          id: make_ref()
        )

      %{relay: relay, keys: keys, port: ClientAPI.Listener.port(listener)}
    end

    test "revoking the device ends its feed with closing: revoked, and not the other device's",
         ctx do
      heartbeat_fast()
      {conn, feed} = open(ctx, "a1")
      {other, other_feed} = open(ctx, "a2")

      assert :ok = Relay.revoke_device(ctx.relay, ctx.keys["a1"])

      # Changes the revocation itself made may come first.
      {conn, feed, closing} = until_closing(conn, feed)
      assert closing == %{event: "closing", data: %{"reason" => "revoked"}}
      assert {_conn, %{done: true, buffer: ""}} = drain(conn, feed)

      # The person's other device keeps its feed.
      {_other, _feed, beats} = events(other, other_feed, 3)
      refute Enum.any?(beats, &(&1[:event] == "closing"))
    end

    test "pausing the account ends its feeds with closing: account_paused", ctx do
      assert {:ok, person} = Relay.hosted_account_create(ctx.relay, "acct-paused")
      TLSFixtures.make_self_signed_client!(ctx.certs, "paused-device")
      der = TLSFixtures.certificate_der!(ctx.certs, "paused-device")
      assert {:ok, _key} = Relay.setup_device_certificate(ctx.relay, person, der)

      {conn, feed} = open(ctx, "paused-device")
      assert {:ok, _} = Relay.hosted_delivery_state(ctx.relay, person, "STOPPED")

      {conn, feed, closing} = until_closing(conn, feed)
      assert closing == %{event: "closing", data: %{"reason" => "account_paused"}}
      assert {_conn, %{done: true}} = drain(conn, feed)

      # A new feed is refused while paused.
      conn = connect(ctx.port, ctx.certs, "paused-device")
      {_conn, status, body} = batch(conn, "")
      assert {status, body["error"]} == {403, "account_paused"}
      refute Map.has_key?(body, "message")
    end

    test "a Hosted company lock ends an open feed with closing: account_paused until lifted", ctx do
      heartbeat_fast()
      assert {:ok, person} = Relay.hosted_account_create(ctx.relay, "acct-company-lock")
      TLSFixtures.make_self_signed_client!(ctx.certs, "lock-device")
      der = TLSFixtures.certificate_der!(ctx.certs, "lock-device")
      assert {:ok, _key} = Relay.setup_device_certificate(ctx.relay, person, der)

      {conn, feed} = open(ctx, "lock-device")
      {other, other_feed} = open(ctx, "a1")
      assert {:ok, %{sources: ["company"]}} = Relay.hosted_lock(ctx.relay, person, "company", true)

      {conn, feed, closing} = until_closing(conn, feed)
      assert closing == %{event: "closing", data: %{"reason" => "account_paused"}}
      assert {_conn, %{done: true}} = drain(conn, feed)

      # The other person's open feed keeps going.
      {_other, _feed, beats} = events(other, other_feed, 3)
      refute Enum.any?(beats, &(&1[:event] == "closing"))

      conn = connect(ctx.port, ctx.certs, "lock-device")
      {_conn, status, body} = batch(conn, "")
      assert {status, body["error"]} == {403, "account_paused"}

      assert {:ok, %{sources: []}} = Relay.hosted_lock(ctx.relay, person, "company", false)
      conn = connect(ctx.port, ctx.certs, "lock-device")
      assert {_conn, 200, _} = batch(conn, "")
    end

    test "a pause message reaches both an open feed and new requests", ctx do
      message = "Manage your account at https://example.test/settings"
      Application.put_env(:attention_server, :account_paused_message, message)
      on_exit(fn -> Application.delete_env(:attention_server, :account_paused_message) end)

      assert {:ok, person} = Relay.hosted_account_create(ctx.relay, "acct-configured-pause")
      device = "configured-pause"
      TLSFixtures.make_self_signed_client!(ctx.certs, device)
      der = TLSFixtures.certificate_der!(ctx.certs, device)
      assert {:ok, _key} = Relay.setup_device_certificate(ctx.relay, person, der)

      {conn, feed} = open(ctx, device)
      assert {:ok, _} = Relay.hosted_delivery_state(ctx.relay, person, "STOPPED")

      {conn, feed, closing} = until_closing(conn, feed)

      assert closing == %{
               event: "closing",
               data: %{"reason" => "account_paused", "message" => message}
             }

      assert {_conn, %{done: true}} = drain(conn, feed)

      conn = connect(ctx.port, ctx.certs, device)
      assert {_conn, 403, %{"error" => "account_paused", "message" => ^message}} = batch(conn, "")
    end

    test "a stopped relay ends the feed with closing: server_shutdown", ctx do
      {conn, feed} = open(ctx, "a1")
      GenServer.stop(ctx.relay)

      {conn, feed, closing} = until_closing(conn, feed)
      assert closing == %{event: "closing", data: %{"reason" => "server_shutdown"}}
      assert {_conn, %{done: true}} = drain(conn, feed)
    end

    test "a closed feed releases its subscriptions", ctx do
      {conn, feed} = open(ctx, "a1")
      scope = {:closing, {:device, ctx.keys["a1"]}}
      assert [{feed_pid, _}] = Registry.lookup(ChangeLog.Registry, scope)
      assert [{watcher, _}] = Registry.lookup(ChangeLog.Registry, "A")

      assert :ok = Relay.revoke_device(ctx.relay, ctx.keys["a1"])
      {conn, feed, _closing} = until_closing(conn, feed)
      drain(conn, feed)

      # This feed's own registrations, so no other process can disturb the
      # check (review N2).
      released = fn ->
        Registry.keys(ChangeLog.Registry, feed_pid) == [] and
          Registry.keys(ChangeLog.Registry, watcher) == []
      end

      assert eventually(released),
             "still registered: " <>
               inspect(
                 feed: {Process.alive?(feed_pid), Registry.keys(ChangeLog.Registry, feed_pid)},
                 watcher: {Process.alive?(watcher), Registry.keys(ChangeLog.Registry, watcher)}
               )
    end
  end

  ## The server stopping (review H1)

  test "a graceful server stop ends open feeds with closing: server_shutdown", ctx do
    server =
      start_supervised!(
        {Server,
         [
           store_path: Path.join(ctx.dir, "server.sqlite3"),
           certfile: Path.join(ctx.certs, "server.pem"),
           keyfile: Path.join(ctx.certs, "server.key"),
           cacertfile: Path.join(ctx.certs, "ca.pem"),
           enrollment_enabled: false
         ]},
        restart: :temporary
      )

    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "A")
    der = TLSFixtures.certificate_der!(ctx.certs, "a1")
    assert {:ok, _key} = Relay.setup_device_certificate(relay, "A", der)

    {conn, feed} = open(%{port: Server.port(server), certs: ctx.certs}, "a1")

    # The listeners stop before the Relay; the feed must hear first.
    stopping = Task.async(fn -> Supervisor.stop(server) end)
    {_conn, _feed, closing} = until_closing(conn, feed)
    assert closing == %{event: "closing", data: %{"reason" => "server_shutdown"}}
    assert :ok = Task.await(stopping, 10_000)
  end

  ## Browsers

  describe "a browser feed" do
    setup ctx do
      web_origin(ctx)
    end

    test "serves the batch and the stream to a signed-in browser", ctx do
      forward(ctx, "m1", 1)
      conn = connect(ctx.web_port, ctx.certs)
      {conn, 200, batch} = batch(conn, "?after=0", [cookie(ctx)])
      assert [%{"kind" => "item"} | _] = for(c <- batch["changes"], c["kind"] == "item", do: c)

      {conn, feed} = open_feed(conn, "?after=0", [cookie(ctx)])
      {_conn, _feed, events} = changes_through(conn, feed, batch["rev"])
      assert Enum.map(events, & &1.id) == Enum.map(batch["changes"], & &1["rev"])
    end

    test "the signed-in browser receives a Chat handoff outcome in its change feed", ctx do
      person = :sys.get_state(ctx.relay).store.engine.devices["origin"].person
      assert :ok = Relay.setup_device(ctx.relay, person, "reader")
      forward(ctx, "chat", 1)

      turn = %{
        "v" => 1,
        "type" => "discussion",
        "sender_id" => "app:test",
        "message_id" => "chat",
        "request_revision" => 1,
        "text" => "Chat from the person",
        "op_id" => "00000000-0000-4000-8000-000000000002"
      }

      assert {:ok, line} = Relay.request_line(ctx.relay, "reader", JSON.encode_line(turn))
      assert {:ok, %{"type" => "ok", "event_id" => event_id}} = JSON.decode_line(line)
      conn = connect(ctx.web_port, ctx.certs)
      {conn, 200, %{"rev" => before}} = batch(conn, "", [cookie(ctx)])

      receipt = %{
        "op_id" => "00000000-0000-4000-8000-000000000003",
        "outcome" => "not_handed",
        "reason" => "No consumer"
      }

      assert {:ok, %{"status" => "recorded"}} =
               GenServer.call(
                 ctx.relay,
                 {:origin_ack2, "origin", String.to_integer(event_id), receipt}
               )

      {conn, 200, %{"changes" => changes}} = batch(conn, "?after=#{before}", [cookie(ctx)])

      assert Enum.any?(changes, fn
               %{
                 "kind" => "entry",
                 "data" => %{
                   "delivery" =>
                     %{
                       "outcome" => "not_handed",
                       "reason" => "No consumer",
                       "acted" => true
                     } = delivery
                 }
               } ->
                 not Map.has_key?(delivery, "agent_acted")

               _ ->
                 false
             end)

      Mint.HTTP.close(conn)
    end

    test "signing out ends the browser's feed with closing: revoked", ctx do
      conn = connect(ctx.web_port, ctx.certs)
      {conn, feed} = open_feed(conn, "", [cookie(ctx)])
      {conn, feed} = await_open(conn, feed)
      assert feed.status == 200

      DashboardBrowserSession.end_session(ctx.sessions, ctx.cookie)

      {conn, feed, closing} = until_closing(conn, feed)
      assert closing == %{event: "closing", data: %{"reason" => "revoked"}}
      assert {conn, %{done: true}} = drain(conn, feed)

      # Its next feed is refused.
      {_conn, status, body} = batch(conn, "", [cookie(ctx)])
      assert {status, body["error"]} == {401, "unauthorized"}
    end
  end

  describe "person feed catch-up" do
    setup ctx do
      ctx = Map.merge(ctx, web_origin(ctx))
      reader_cert = TLSFixtures.certificate_der!(ctx.certs, "b1")
      assert {:ok, _} = Relay.setup_device_certificate(ctx.relay, ctx.person, reader_cert)
      der = TLSFixtures.certificate_der!(ctx.certs, "a2")
      assert {:ok, agent} = Relay.setup_device_certificate(ctx.relay, ctx.person, der)
      assert :ok = Relay.setup_sender(ctx.relay, agent, "app:test")

      listener =
        start_supervised!(
          {ClientAPI.Listener,
           relay: ctx.relay,
           certfile: Path.join(ctx.certs, "server.pem"),
           keyfile: Path.join(ctx.certs, "server.key"),
           cacertfile: Path.join(ctx.certs, "ca.pem")},
          id: make_ref()
        )

      Map.merge(ctx, %{port: ClientAPI.Listener.port(listener), agent: agent})
    end

    for principal <- [:device, :browser], transport <- [:json, :sse] do
      test "#{principal} #{transport} catch-up publishes one latest revision per entry", ctx do
        {device, item, first, reply, removed} = catch_up_backlog(ctx)
        path = "/v2/items/#{item}/entries?limit=200"
        {device, %{"entries" => expected}} = json_request(device, "GET", path)
        Mint.HTTP.close(device)
        assert first["client_operation_id"] == op(2)
        assert Enum.find(expected, &(&1["entry_id"] == first["entry_id"]))["client_operation_id"] == op(2)

        expected_entries =
          Map.new(expected, fn entry ->
            visible =
              if unquote(principal) == :browser,
                do: Map.delete(entry, "client_operation_id"),
                else: entry

            {entry["entry_id"], visible}
          end)

        assert %{"delivery" => %{"delivered" => true, "acted" => true}} =
                 expected_entries[first["entry_id"]]

        {conn, headers} =
          case unquote(principal) do
            :device -> {connect(ctx.port, ctx.certs, "b1"), []}
            :browser -> {connect(ctx.web_port, ctx.certs), [cookie(ctx)]}
          end

        {conn, 200, batch} = batch(conn, "?after=0", headers)

        changes =
          case unquote(transport) do
            :json ->
              # The original fact is still a raw log row. Its page must
              # advance even though the latest revision lies on a later page.
              after_rev = first["rev"] - 1
              {conn, 200, skipped} = batch(conn, "?after=#{after_rev}&limit=1", headers)
              paged = paged_changes(conn, headers, 0, batch["rev"])
              Mint.HTTP.close(conn)
              assert paged == batch["changes"]
              assert skipped == %{"changes" => [], "rev" => first["rev"], "more" => true}
              batch["changes"]

            :sse ->
              {conn, feed} = open_feed(conn, "?after=999999", [{"last-event-id", "0"} | headers])
              {conn, feed} = await_open(conn, feed)
              assert feed.status == 200
              {conn, _feed, events} = changes_through(conn, feed, batch["rev"])
              Mint.HTTP.close(conn)

              for event <- events do
                %{"kind" => event.event, "rev" => event.id, "data" => event.data}
              end
          end

        revs = Enum.map(changes, & &1["rev"])
        assert revs == Enum.sort(Enum.uniq(revs))

        entries = for %{"kind" => "entry", "data" => entry} <- changes, do: entry
        assert length(entries) == length(expected)
        assert Map.new(entries, &{&1["entry_id"], &1}) == expected_entries

        assert [%{"chat" => %{"read_position" => ^reply, "unread_replies" => 0}}] =
                 for(
                   %{"kind" => "item", "data" => %{"item_id" => ^item} = row} <- changes,
                   do: row
                 )

        assert [
                 %{
                   "kind" => "item_removed",
                   "rev" => batch["rev"],
                   "data" => %{"item_id" => removed}
                 }
               ] ==
                 Enum.filter(changes, &(&1["kind"] == "item_removed"))
      end
    end

    test "browser SSE and JSON refresh a closed chat when its agent returns", ctx do
      agent = connect(ctx.port, ctx.certs, "a2")

      {agent, sent} =
        json_request(
          agent,
          "POST",
          "/v2/agent/messages",
          %{
            "sender" => "app:test",
            "session" => @handle,
            "message" => %{"title" => "Closed chat", "created_at" => 1}
          },
          1
        )

      item = sent["message"]["item_id"]

      {agent, retracted} =
        json_request(agent, "POST", "/v2/agent/messages/#{item}/retract", %{}, 2)

      headers = [cookie(ctx)]
      browser = connect(ctx.web_port, ctx.certs)
      {browser, 200, cached} = batch(browser, "?after=0", headers)

      assert [%{"data" => %{"availability" => %{"state" => "not_listening"}} = away}] =
               Enum.filter(cached["changes"], &(&1["kind"] == "item"))

      cursor = cached["rev"]
      {browser, feed} = open_feed(browser, "?after=#{cursor}", headers)
      {browser, feed} = await_open(browser, feed)
      assert feed.status == 200

      path = "/v2/agent/changes?session=#{@handle}&after=#{retracted["rev"]}"

      assert {:ok, agent, ref} =
               Mint.HTTP.request(agent, "GET", path, [{"accept", "text/event-stream"}], nil)

      agent_feed = %{ref: ref, buffer: "", status: nil, headers: [], done: false}
      {agent, agent_feed} = await_open(agent, agent_feed)
      assert agent_feed.status == 200

      {browser, feed, [%{event: "item", id: rev, data: updated}]} = events(browser, feed, 1)
      assert rev == updated["rev"] and rev > away["rev"]
      assert updated["availability"] == %{"state" => "listening"}
      assert Map.drop(updated, ~w(rev availability)) == Map.drop(away, ~w(rev availability))

      json = connect(ctx.web_port, ctx.certs)

      {json, 200, %{"changes" => [%{"kind" => "item", "rev" => latest_rev, "data" => latest}]}} =
        batch(json, "?after=#{cursor}", headers)

      if latest_rev > rev do
        {browser, _, subsequent} = changes_through(browser, feed, latest_rev)
        assert List.last(subsequent).data == latest
        Mint.HTTP.close(browser)
      else
        assert latest == updated
      end

      Enum.each([agent, browser, json], &Mint.HTTP.close/1)
    end

    test "an Entry updated after a backlog page can appear once more at its new revision", ctx do
      item = forward(ctx, "backlog-handoff", 1, ctx.agent)
      device = connect(ctx.port, ctx.certs, "b1")
      path = "/v2/items/#{item}/replies"

      {device, %{"entry" => first}} =
        json_request(device, "POST", path, %{"text" => "First turn"}, 2)

      device =
        Enum.reduce(3..104, device, fn n, device ->
          {device, _} = json_request(device, "POST", path, %{"text" => "Turn #{n}"}, n)
          device
        end)

      {device, _} = json_request(device, "POST", path, %{"text" => "Turn 105"}, 105)
      {device, 200, first_page} = batch(device, "?after=0&limit=100")
      assert first_page["more"]
      assert Enum.any?(first_page["changes"], &(&1["data"]["entry_id"] == first["entry_id"]))

      # Gate the response after the first serialized read, before page two.
      {conn, feed, request} = gated_feed(ctx, "?after=0")
      record_receipt(ctx, item, first["entry_id"], 106)
      {device, 200, %{"rev" => last}} = batch(device, "?after=0")
      send(request, :allow_stream_headers)

      {conn, feed} = await_open(conn, feed)
      assert feed.status == 200
      {conn, _feed, events} = changes_through(conn, feed, last)
      Enum.each([device, conn], &Mint.HTTP.close/1)

      assert [original, latest] = matching_entries(events, first["entry_id"])
      assert original.id == first["rev"]
      assert latest.id == last
      assert original.data["delivery"] == %{"delivered" => false, "acted" => false}

      assert %{"delivered" => true, "acted" => true, "outcome" => "handed"} =
               latest.data["delivery"]

      ids = Enum.map(events, & &1.id)
      assert ids == Enum.sort(Enum.uniq(ids))

      turns =
        for %{event: "entry", data: %{"author" => "person", "entry_id" => id}} <- events,
            do: id

      assert Enum.frequencies(turns)[first["entry_id"]] == 2
      assert length(Enum.uniq(turns)) == 104
      assert length(turns) == 105
    end

    test "replying after a revision delivers and acts on the original chat turn", ctx do
      agent = connect(ctx.port, ctx.certs, "a2")
      message = %{"title" => "Original title", "created_at" => 1}

      {agent, sent} =
        json_request(
          agent,
          "POST",
          "/v2/agent/messages",
          %{"sender" => "app:test", "session" => @handle, "message" => message},
          1
        )

      item = sent["message"]["item_id"]
      device = connect(ctx.port, ctx.certs, "b1")

      {device, %{"entry" => turn}} =
        json_request(
          device,
          "POST",
          "/v2/items/#{item}/replies",
          %{"text" => "Please rename this"},
          2
        )

      id = turn["entry_id"]
      assert turn["request_revision"] == 1

      {agent, %{"changes" => changes}} =
        json_request(agent, "GET", "/v2/agent/changes?after=0")

      assert Enum.any?(changes, &(&1["data"]["entry_id"] == id))

      headers = [
        {"content-type", "application/json"},
        {"idempotency-key", op(3)},
        {"if-match", "1"}
      ]

      body = JSON.encode!(%{"message" => Map.put(message, "title", "Renamed")})

      {:ok, agent, ref} =
        Mint.HTTP.request(agent, "PUT", "/v2/agent/messages/#{item}", headers, body)

      {agent, revised} = collect(agent, ref)
      assert revised.status == 200, revised.body

      {agent, %{"entry" => reply}} =
        json_request(
          agent,
          "POST",
          "/v2/agent/messages/#{item}/replies",
          %{"text" => "Renamed as requested", "in_reply_to" => id},
          4
        )

      assert reply["request_revision"] == 2
      {device, 200, feed} = batch(device, "?after=0")

      updates =
        for %{"kind" => "entry", "data" => %{"entry_id" => ^id} = entry} <-
              feed["changes"],
            do: entry

      assert %{"delivery" => %{"delivered" => true, "acted" => true}} = List.last(updates)
      Enum.each([agent, device], &Mint.HTTP.close/1)
    end

    test "a caught-up stream still emits both live delivery rows from one commit", ctx do
      item = forward(ctx, "chat", 1, ctx.agent)
      device = connect(ctx.port, ctx.certs, "b1")

      {device, %{"entry" => entry}} =
        json_request(device, "POST", "/v2/items/#{item}/replies", %{"text" => "A live turn"}, 2)

      {conn, 200, %{"rev" => before}} = batch(connect(ctx.port, ctx.certs, "b1"), "")
      {conn, feed} = open_feed(conn, "?after=#{before}")
      {conn, feed} = await_open(conn, feed)
      assert feed.status == 200

      # A receipt without a prior agent feed read commits Delivered and Acted together.
      id = entry["entry_id"]
      path = "/v2/agent/messages/#{item}/entries/#{id}/receipt"

      {agent, %{"status" => "recorded"}} =
        json_request(
          connect(ctx.port, ctx.certs, "a2"),
          "POST",
          path,
          %{"outcome" => "handed"},
          3
        )

      {device, 200, %{"rev" => after_receipt}} = batch(device, "?after=#{before}")
      {conn, _feed, events} = changes_through(conn, feed, after_receipt)

      assert [delivered, acted] =
               for(%{event: "entry", data: %{"entry_id" => ^id}} = event <- events, do: event)

      assert before < delivered.id and delivered.id < acted.id

      assert %{"delivered" => true, "acted" => true, "outcome" => "handed"} =
               acted.data["delivery"]

      Enum.each([conn, device, agent], &Mint.HTTP.close/1)
    end
  end

  ## Helpers

  defp gated_feed(ctx, query) do
    owner = self()
    router = AttentionServer.ClientAPI.Router
    opts = router.init(relay: ctx.relay, auth: :device)

    plug = fn conn, _ ->
      conn
      |> Plug.Conn.register_before_send(fn conn ->
        send(owner, {:initial_read_finished, self()})

        receive do
          :allow_stream_headers -> conn
        after
          5_000 -> raise "test did not release the response"
        end
      end)
      |> router.call(opts)
    end

    listener =
      start_supervised!(
        {Bandit,
         plug: plug,
         scheme: :https,
         ip: {127, 0, 0, 1},
         port: 0,
         certfile: Path.join(ctx.certs, "server.pem"),
         keyfile: Path.join(ctx.certs, "server.key"),
         startup_log: false,
         thousand_island_options: [
           transport_options: [
             versions: [:"tlsv1.3"],
             verify: :verify_peer,
             verify_fun: AttentionServer.EnrolledLeafVerify.client_api(ctx.relay),
             fail_if_no_peer_cert: true,
             cacertfile: Path.join(ctx.certs, "ca.pem")
           ]
         ]},
        id: make_ref()
      )

    port = ClientAPI.Listener.port(listener)
    {conn, feed} = open_feed(connect(port, ctx.certs, "b1"), query)
    assert_receive {:initial_read_finished, request}, 5_000
    {conn, feed, request}
  end

  defp record_receipt(ctx, item, id, n) do
    {agent, %{"status" => "recorded"}} =
      json_request(
        connect(ctx.port, ctx.certs, "a2"),
        "POST",
        "/v2/agent/messages/#{item}/entries/#{id}/receipt",
        %{"outcome" => "handed"},
        n
      )

    Mint.HTTP.close(agent)
  end

  defp matching_entries(events, id),
    do: for(%{event: "entry", data: %{"entry_id" => ^id}} = event <- events, do: event)

  defp open(ctx, name) do
    conn = connect(ctx.port, ctx.certs, name)
    {conn, feed} = open_feed(conn)
    {conn, feed} = await_open(conn, feed)
    assert feed.status == 200
    {conn, feed}
  end

  defp cookie(ctx), do: {"cookie", "__Host-harklight=#{ctx.cookie}"}

  defp forward(ctx, id, n, origin \\ "origin") do
    frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => op(n),
      "session_handle" => @handle,
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => id,
        "created_at" => n,
        "title" => id
      }
    }

    assert {:ok, line} = Relay.request_line(ctx.relay, origin, JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok", "seq" => seq}} = JSON.decode_line(line)
    Resources.item_id(%{accepted_seq: seq})
  end

  defp op(n), do: "00000000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")

  defp json_request(conn, method, path, body \\ nil, n \\ 0) do
    {headers, data} =
      if body,
        do:
          {[{"content-type", "application/json"}, {"idempotency-key", op(n)}], JSON.encode!(body)},
        else: {[], nil}

    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, data)
    {conn, response} = collect(conn, ref)
    assert response.status == 200, response.body
    assert {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {conn, decoded}
  end

  defp catch_up_backlog(ctx) do
    item = forward(ctx, "chat", 1, ctx.agent)
    device = connect(ctx.port, ctx.certs, "b1")
    agent = connect(ctx.port, ctx.certs, "a2")
    replies = "/v2/items/#{item}/replies"

    {device, %{"entry" => first}} =
      json_request(device, "POST", replies, %{"text" => "First turn"}, 2)

    # Split the first turn and its acknowledgments across SSE's 100 raw rows.
    device =
      Enum.reduce(3..104, device, fn n, device ->
        {device, _} = json_request(device, "POST", replies, %{"text" => "Turn #{n}"}, n)
        device
      end)

    id = first["entry_id"]
    agent_item = "/v2/agent/messages/#{item}"

    {agent,
     %{
       "changes" => [%{"kind" => "message"}, %{"kind" => "entry", "data" => %{"entry_id" => ^id}}]
     }} =
      json_request(agent, "GET", "/v2/agent/changes?after=0&limit=2")

    {agent, %{"status" => "recorded"}} =
      json_request(
        agent,
        "POST",
        "#{agent_item}/entries/#{id}/receipt",
        %{"outcome" => "handed"},
        105
      )

    {agent, %{"entry" => %{"entry_id" => reply}}} =
      json_request(
        agent,
        "POST",
        "#{agent_item}/replies",
        %{"text" => "Reply", "in_reply_to" => id},
        106
      )

    {device, _} =
      json_request(device, "PUT", "/v2/items/#{item}/read-position", %{"entry_id" => reply}, 107)

    # End on a retained tombstone, seeded because no public write removes an item.
    removed = forward(ctx, "removed", 108, ctx.agent)
    seed_tombstone(ctx, "removed")
    Mint.HTTP.close(agent)
    {device, item, first, reply, removed}
  end

  defp seed_tombstone(ctx, message_id) do
    key = {ctx.person, "app:test", message_id}
    pending = %{ctx.person => [{:item_removed, ChangeLog.item_resource(key)}]}

    :sys.replace_state(ctx.relay, fn %{store: store} = state ->
      assert :ok = Exqlite.Sqlite3.execute(store.db, "BEGIN IMMEDIATE")
      assert {:ok, _} = ChangeLog.append(store.db, pending, %{}, store.version)
      assert :ok = Exqlite.Sqlite3.execute(store.db, "COMMIT")
      update_in(state.store.engine.messages, &Map.delete(&1, key))
    end)
  end

  defp paged_changes(conn, headers, after_rev, head) do
    limit = 20
    {conn, 200, page} = batch(conn, "?after=#{after_rev}&limit=#{limit}", headers)
    assert page["rev"] > after_rev
    assert length(page["changes"]) <= limit

    if page["more"] do
      assert page["rev"] < head
      page["changes"] ++ paged_changes(conn, headers, page["rev"], head)
    else
      assert page["rev"] == head
      page["changes"]
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end

  # The web origin with the feed mounted, and a signed-in browser session.
  defp web_origin(%{dir: dir, certs: certs}) do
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
         store_path: Path.join(dir, "web.sqlite3"),
         join_configuration: join,
         dashboard_origin: origin,
         agent_fixture_mode: true,
         enrollment_fixture_mode: true},
        restart: :temporary
      )

    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, owner_key} = DeviceIdentity.from_certificate(owner_cert)
    assert :ok = Relay.setup_device(relay, person, "origin")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")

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
         client_api_routes: [ClientAPI.Feed]
       ]}
    )

    sessions = {:global, {DashboardHTTPS, relay}}
    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, owner_key)
    {:ok, cookie, _} = DashboardBrowserSession.redeem(sessions, credential["sign_in_token"])

    %{relay: relay, person: person, web_port: port, cookie: cookie, sessions: sessions}
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
