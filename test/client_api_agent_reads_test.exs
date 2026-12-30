defmodule AttentionServer.ClientAPIAgentReadsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    AgentChangeLog,
    ChangeLog,
    ClientAPIFeedClient,
    ClientAPISchema,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  alias AttentionServer.AgentAPI.Feed, as: AgentFeed
  alias AttentionServer.ClientAPI.{Context, Resources}

  # An exception the Server has no named cause for.
  defmodule UnrecognisedFault do
    defexception [:message]
  end

  @first_session "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @other_session "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    defs = ClientAPISchema.contract_defs(Path.expand("../docs/client-api-v2.md", __DIR__))
    %{certs: certs, defs: defs}
  end

  setup %{certs: certs} = ctx do
    dir = Path.join(System.tmp_dir!(), "agent-reads-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    server_opts = [
      store_path: Path.join(dir, "relay.sqlite3"),
      certfile: Path.join(certs, "server.pem"),
      keyfile: Path.join(certs, "server.key"),
      cacertfile: Path.join(certs, "ca.pem"),
      port: 0,
      enrollment_enabled: false,
      agent_fixture_mode: true,
      progress_seen: Map.get(ctx, :progress_seen, false),
      ip: {127, 0, 0, 1}
    ]

    server = start_supervised!({Server, server_opts})

    relay = Server.relay(server)
    assert :ok = Relay.setup_person(relay, "A")
    assert :ok = Relay.setup_person(relay, "B")

    keys =
      Map.new([{"a1", "A"}, {"a2", "A"}, {"b1", "B"}], fn {name, person} ->
        assert {:ok, key} =
                 Relay.setup_device_certificate(
                   relay,
                   person,
                   TLSFixtures.certificate_der!(certs, name)
                 )

        {name, key}
      end)

    assert :ok = Relay.setup_sender(relay, keys["a1"], "app:test")
    assert :ok = Relay.setup_sender(relay, keys["a2"], "app:test")
    assert :ok = Relay.setup_sender(relay, keys["b1"], "app:test")

    %{
      server: server,
      server_opts: server_opts,
      relay: relay,
      keys: keys,
      port: Server.port(server)
    }
  end

  describe "account message access" do
    test "an enrolled device searches all retained senders and pages within its own account",
         ctx do
      assert :ok = Relay.setup_sender(ctx.relay, ctx.keys["a2"], "app:second")
      first = forward(ctx, "a1", 1, @first_session)

      %{"seq" => seq} =
        frame(ctx, "a2", %{
          "type" => "forward",
          "op_id" => op(2),
          "message" => %{
            "sender_id" => "app:second",
            "message_id" => "second-id",
            "title" => "Second sender",
            "created_at" => 2
          }
        })

      second = Resources.item_id(%{accepted_seq: seq})
      path = "/v2/search?limit=1"
      page = get(ctx, "a2", path)
      assert page.status == 200

      assert %{"items" => [%{"item_id" => ^second}], "next_page" => token} =
               decode_response(page)

      assert %{"items" => [%{"item_id" => ^first, "seen" => false}]} =
               decode_response(get(ctx, "a2", path <> "&page=" <> token))

      assert_error(get(ctx, "b1", path <> "&page=" <> token), 400, "invalid_field")

      assert %{"items" => [%{"item_id" => ^first}]} =
               decode_response(get(ctx, "a2", "/v2/search?message_id=item-1"))

      assert %{"items" => []} = decode_response(get(ctx, "b1", "/v2/search?message_id=item-1"))
    end

    test "another enrolled device retracts an open message and can replay the receipt", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      path = "/v2/agent/messages/#{id}/retract"
      assert_error(request(ctx, "b1", "POST", path, %{}, 2), 404, "not_found")

      result = request(ctx, "a2", "POST", path, %{}, 2)
      assert result.status == 200

      assert %{"message" => %{"terminal" => %{"state" => "retracted"}}} =
               contract(ctx, "AgentRetractResult", result)

      replay = request(ctx, "a2", "POST", path, %{}, 2)
      assert replay.status == 200
      assert {"idempotent-replayed", "true"} in replay.headers

      assert %{"item" => %{"seen" => false, "terminal" => %{"state" => "retracted"}}} =
               decode_response(get(ctx, "a1", "/v2/items/#{id}"))

      assert %{"message" => %{"terminal" => %{"state" => "retracted", "retracted_by" => actor}}} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{id}"))

      assert %{"messages" => [%{"item_id" => ^id, "terminal" => %{"retracted_by" => ^actor}}]} =
               decode_response(get(ctx, "a1", "/v2/agent/messages"))

      assert %{"changes" => origin_changes} =
               decode_response(
                 get(ctx, "a1", "/v2/agent/changes?after=0", [{"accept", "application/json"}])
               )

      assert Enum.any?(origin_changes, fn change ->
               match?(
                 %{"item_id" => ^id, "terminal" => %{"state" => "retracted", "retracted_by" => _}},
                 change["data"]
               )
             end)

      assert %{"messages" => []} =
               decode_response(get(ctx, "a2", "/v2/agent/messages"))

      assert_error(request(ctx, "a2", "POST", path, %{}, 3), 409, "already_retracted")
    end

    test "a retained legacy message from a revoked device remains readable and retractable",
         ctx do
      id = forward(ctx, "a1", 1, @first_session)
      assert :ok = Relay.revoke_device(ctx.relay, ctx.keys["a1"])

      assert %{"items" => [%{"item_id" => ^id}]} =
               decode_response(get(ctx, "a2", "/v2/search?message_id=item-1"))

      assert get(ctx, "a2", "/v2/items/#{id}/revisions/1").status == 200
      assert request(ctx, "a2", "POST", "/v2/agent/messages/#{id}/retract", %{}, 2).status == 200
    end

    test "a foreign correlated retract leaves the terminal and chat unchanged", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      entry_id = person_reply(ctx, id, 2)
      item_path = "/v2/items/#{id}"
      entries_path = "/v2/agent/messages/#{id}/entries"
      before = decode_response(get(ctx, "a1", entries_path))
      path = "/v2/agent/messages/#{id}/retract"

      assert_error(
        request(ctx, "a2", "POST", path, %{"in_reply_to" => entry_id}, 3),
        404,
        "not_found"
      )

      assert %{"item" => %{"terminal" => nil, "seen" => false}} =
               decode_response(get(ctx, "a2", item_path))

      assert decode_response(get(ctx, "a1", entries_path)) == before
      assert request(ctx, "a2", "POST", path, %{}, 3).status == 200
    end

    test "a person answer and another device's retract settle the message once", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      path = "/v2/items/#{id}"
      retract_path = "/v2/agent/messages/#{id}/retract"
      parent = self()

      answer =
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :start ->
              body = %{"request_revision" => 1, "comment" => "Concurrent answer"}
              request(ctx, "a2", "POST", path <> "/answer", body, 2)
          end
        end)

      retract =
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :start -> request(ctx, "a2", "POST", retract_path, %{}, 3)
          end
        end)

      for _ <- 1..2 do
        assert_receive {:ready, _pid}, 1_000
      end

      send(answer.pid, :start)
      send(retract.pid, :start)
      answer_result = Task.await(answer)
      retract_result = Task.await(retract)
      assert Enum.sort([answer_result.status, retract_result.status]) == [200, 409]

      assert %{"item" => %{"terminal" => %{"state" => state}}} =
               decode_response(get(ctx, "a2", path))

      case state do
        "answered" ->
          assert answer_result.status == 200
          assert_error(retract_result, 409, "already_closed")

        "retracted" ->
          assert retract_result.status == 200
          assert_error(answer_result, 409, "already_retracted")
      end
    end
  end

  describe "delivery baseline" do
    @baseline "/v2/agent/delivery-baseline"

    test "restoring an earlier ended route keeps pending answers and Chat", ctx do
      chat_item = forward(ctx, "a1", 1, @first_session)
      waiting = forward(ctx, "a1", 2, @first_session)
      end_path = "/v2/agent/sessions/#{@first_session}/end"
      assert request(ctx, "a1", "POST", end_path, %{}, 3).status == 403

      entry = person_reply(ctx, chat_item, 4)

      answer = %{"request_revision" => 1, "comment" => "Saved while away"}
      assert request(ctx, "a2", "POST", "/v2/items/#{chat_item}/answer", answer, 5).status == 200

      # Persist the state left by the older session-end implementation.
      :sys.replace_state(ctx.relay, fn state ->
        alias AttentionServer.{Engine, Store}
        origin = ctx.keys["a1"]
        assert {:ok, engine} = Engine.origin_session_gone(state.store.engine, origin, @first_session)
        assert {:ok, store} = Store.commit(state.store, engine, %{person: "A", actor: origin, action: "test_legacy_end"})
        %{state | store: store}
      end)

      assert :ok = stop_supervised(Server)
      server = start_supervised!({Server, ctx.server_opts})
      ctx = %{ctx | server: server, relay: Server.relay(server), port: Server.port(server)}

      assert %{"item" => %{"terminal" => nil, "availability" => %{"state" => availability}}} =
               decode_response(get(ctx, "a2", "/v2/items/#{waiting}"))
      assert availability in ["not_listening", "unsupported"]
      assert request(ctx, "a2", "POST", "/v2/items/#{waiting}/answer", answer, 6).status == 200

      path = @baseline <> "?session=#{@first_session}&limit=50"
      headers = [{"harklight-ack2", "true"}]
      assert %{"next_page" => page} = decode_response(get(ctx, "a1", path, headers))
      {_, %{"changes" => changes}} = next_delivery_page(ctx, path, page, headers)

      assert Enum.any?(changes, &match?(%{"kind" => "entry", "data" => %{"entry_id" => ^entry, "text" => "Person turn"}}, &1))
      assert Enum.any?(changes, fn change ->
               match?(%{"kind" => "message", "data" => %{"item_id" => ^chat_item, "terminal" => %{"state" => "answered", "answer" => "Saved while away"}}}, change)
             end)
    end

    test "pending messages and replies survive an idle session past replay retention", ctx do
      replied = forward(ctx, "a1", 1, @first_session)
      waiting = forward(ctx, "a1", 2, @first_session)
      entry = person_reply(ctx, replied, 3)
      answer = %{"request_revision" => 1, "comment" => "Saved while away"}
      assert request(ctx, "a2", "POST", "/v2/items/#{replied}/answer", answer, 4).status == 200

      # Age the change journal without fetching or acknowledging pending replies.
      cutoff = System.system_time(:millisecond) + 45 * 24 * 60 * 60 * 1000
      :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> cutoff end})
      send(ctx.relay, :change_log_prune)
      :sys.get_state(ctx.relay)

      cursor = "/v2/agent/changes?session=#{@first_session}&after=0"
      assert_error(get(ctx, "a1", cursor, [{"harklight-ack2", "observe"}]), 410, "cursor_expired")

      assert :ok = stop_supervised(Server)
      server = start_supervised!({Server, Keyword.put(ctx.server_opts, :clock, fn -> cutoff end)})
      ctx = %{ctx | server: server, relay: Server.relay(server), port: Server.port(server)}

      assert %{"item" => %{"terminal" => nil}} =
               decode_response(get(ctx, "a2", "/v2/items/#{waiting}"))

      late_answer = %{"request_revision" => 1, "comment" => "Answered after restart"}
      assert request(ctx, "a2", "POST", "/v2/items/#{waiting}/answer", late_answer, 5).status ==
               200

      path = @baseline <> "?session=#{@first_session}&limit=50"
      headers = [{"harklight-ack2", "true"}]
      assert %{"next_page" => page} = decode_response(get(ctx, "a1", path, headers))
      {_, %{"changes" => changes}} = next_delivery_page(ctx, path, page, headers)

      assert Enum.any?(changes, fn change ->
               match?(%{"kind" => "entry", "data" => %{"entry_id" => ^entry, "text" => "Person turn"}}, change)
             end)

      assert Enum.any?(changes, fn change ->
               match?(%{
                 "kind" => "message",
                 "data" => %{"item_id" => ^replied, "terminal" => %{"state" => "answered", "answer" => "Saved while away"}}
               }, change)
             end)

      assert Enum.any?(changes, fn change ->
               match?(%{
                 "kind" => "message",
                 "data" => %{
                   "item_id" => ^waiting,
                   "terminal" => %{"state" => "answered", "answer" => "Answered after restart"}
                 }
               }, change)
             end)
    end

    test "pages pending terminal Chat and answers, and retries the served page", ctx do
      item = forward(ctx, "a1", 1, @first_session)
      entry = person_reply(ctx, item, 2)
      outside = forward(ctx, "a1", 3, @other_session)
      person_reply(ctx, outside, 4)

      assert request(
               ctx,
               "a2",
               "POST",
               "/v2/items/#{item}/answer",
               %{"request_revision" => 1, "comment" => "Answer after Chat"},
               5
             ).status == 200

      entries = "/v2/items/#{item}/entries"

      assert %{"entries" => [%{"delivery" => %{"delivered" => false}}]} =
               decode_response(get(ctx, "a2", entries))

      path = @baseline <> "?session=#{@first_session}&limit=1"
      headers = [{"harklight-ack2", "true"}]
      prepared = get(ctx, "a1", path, headers)
      assert prepared.status == 200
      assert List.keyfind(prepared.headers, "harklight-ack2", 0) == {"harklight-ack2", "true"}
      assert %{"rev" => rev, "next_page" => page} = decode_response(prepared)

      assert %{"entries" => [%{"delivery" => %{"delivered" => false}}]} =
               decode_response(get(ctx, "a2", entries))

      {first_path, first} = next_delivery_page(ctx, path, page, headers)

      assert %{
               "rev" => ^rev,
               "changes" => [%{"kind" => "entry", "data" => %{"entry_id" => ^entry}}],
               "next_page" => next
             } = first

      assert %{"entries" => [%{"delivery" => %{"delivered" => true, "ack2_expected" => true}}]} =
               decode_response(get(ctx, "a2", entries))

      assert :ok = stop_supervised(Server)
      restarted = start_supervised!({Server, ctx.server_opts})

      ctx = %{
        ctx
        | server: restarted,
          relay: Server.relay(restarted),
          port: Server.port(restarted)
      }

      assert %{"changes" => [%{"kind" => "entry", "data" => %{"entry_id" => ^entry}}]} =
               decode_response(get(ctx, "a1", first_path, headers))

      assert %{
               "rev" => ^rev,
               "changes" => [
                 %{"kind" => "message", "data" => %{"item_id" => ^item, "terminal" => %{}}}
               ]
             } = last = elem(next_delivery_page(ctx, path, next, headers), 1)

      if last["next_page"] do
        assert {_path, %{"changes" => []} = tail} =
                 next_delivery_page(ctx, path, last["next_page"], headers)

        refute Map.has_key?(tail, "next_page")
      end

      assert %{"message" => %{"terminal" => %{"delivery" => %{"delivered" => true}}}} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{item}"))

      [baseline_chat] = first["changes"]
      feed_path = "/v2/agent/changes?session=#{@first_session}"
      assert %{"rev" => caught_up, "changes" => changes} =
               decode_response(get(ctx, "a1", feed_path <> "&after=#{rev}"))

      assert replay = Enum.find(changes, &(get_in(&1, ["data", "entry_id"]) == entry))
      assert replay["rev"] > baseline_chat["rev"]
      assert get_in(replay, ["data", "delivery", "delivered"]) == true
      assert normalize_delivery_replay(replay) == normalize_delivery_replay(baseline_chat)

      receipt = "/v2/agent/messages/#{item}/entries/#{entry}/receipt"
      assert request(ctx, "a1", "POST", receipt, %{"outcome" => "handed"}, 6).status == 200

      assert %{"changes" => changes} =
               decode_response(get(ctx, "a1", feed_path <> "&after=#{caught_up}"))

      assert updated = Enum.find(changes, &(get_in(&1, ["data", "entry_id"]) == entry))
      assert get_in(updated, ["data", "delivery", "outcome"]) == "handed"
      refute normalize_delivery_replay(updated) == normalize_delivery_replay(replay)
      assert %{"changes" => []} = decode_response(get(ctx, "a1", first_path, headers))

      assert %{"next_page" => fresh} = decode_response(get(ctx, "a1", path, headers))

      assert {_path, %{"changes" => []} = finished} =
               next_delivery_page(ctx, path, fresh, headers)

      refute Map.has_key?(finished, "next_page")
    end

    test "the attempt excludes concurrent arrivals and a new scoped attempt recovers them after expiry",
         ctx do
      item = forward(ctx, "a1", 1, @first_session)
      first = person_reply(ctx, item, 2)
      path = @baseline <> "?session=#{@first_session}"
      assert %{"rev" => rev, "next_page" => page} = decode_response(get(ctx, "a1", path))

      late = person_reply(ctx, item, 3)

      assert {_path,
              %{
                "rev" => ^rev,
                "changes" => [
                  %{"kind" => "entry", "data" => %{"entry_id" => ^first}}
                ]
              }} = next_delivery_page(ctx, path, page, [])

      assert %{"delivery" => %{"delivered" => false}} =
               person_chat(ctx, "/v2/items/#{item}/entries", late)

      assert {:ok, _} =
               ClientAPIFeedClient.prune_changes(ctx.relay, System.system_time(:millisecond) + 1)

      assert get(ctx, "a1", "/v2/agent/changes?after=#{rev}&session=#{@first_session}").status ==
               410

      assert %{"next_page" => next} = decode_response(get(ctx, "a1", path))

      assert {_path,
              %{
                "changes" => [
                  %{"kind" => "entry", "data" => %{"entry_id" => ^late}}
                ]
              }} = next_delivery_page(ctx, path, next, [])

      assert %{"delivery" => %{"delivered" => true} = unknown} =
               person_chat(ctx, "/v2/items/#{item}/entries", late)

      refute Map.has_key?(unknown, "ack2_expected")
      refute Map.has_key?(unknown, "legacy_caption")
    end

    test "an attachment failure does not settle a saved baseline turn", ctx do
      item = forward(ctx, "a1", 1, @first_session)
      handle = contract(ctx, "FileCreated", upload(ctx, "a2", 2, "Attachment"))["file_id"]

      posted =
        request(
          ctx,
          "a2",
          "POST",
          "/v2/items/#{item}/replies",
          %{"text" => "Chat with attachment", "file_ids" => [handle]},
          3
        )

      assert %{"entry" => %{"entry_id" => id, "files" => [%{"file_id" => file}]}} =
               contract(ctx, "WriteResult", posted)

      path = @baseline <> "?session=#{@first_session}"
      assert %{"next_page" => token} = decode_response(get(ctx, "a1", path))

      assert {_, %{"changes" => [%{"data" => %{"entry_id" => ^id}}]}} =
               next_delivery_page(ctx, path, token, [])

      use = "/v2/agent/messages/#{item}/entries/#{id}/file-use"
      body = %{"file_id" => file, "transfer" => "not_transferred", "reason" => "Read interrupted"}
      assert request(ctx, "a1", "POST", use, body, 4).status == 200

      assert :ok = stop_supervised(Server)
      server = start_supervised!({Server, ctx.server_opts})
      ctx = %{ctx | server: server, relay: Server.relay(server), port: Server.port(server)}

      assert {_, %{"changes" => [%{"data" => %{"entry_id" => ^id}}]}} =
               next_delivery_page(ctx, path, token, [])
    end

    test "a stored answer predating answer authorship reads as unknown after restart", ctx do
      item = forward(ctx, "a1", 1, @first_session)
      assert request(
               ctx,
               "a2",
               "POST",
               "/v2/items/#{item}/answer",
               %{"request_revision" => 1, "comment" => "Legacy answer"},
               2
             ).status == 200

      :sys.replace_state(ctx.relay, fn state ->
        key = {"A", "app:test", "item-1"}
        record = state.store.engine.messages[key]
        record = update_in(record.terminal, &Map.delete(&1, "answer_author"))
        engine = AttentionServer.Engine.put_message(state.store.engine, key, record)

        assert {:ok, store} =
                 AttentionServer.Store.commit(state.store, engine, %{
                   person: "A", actor: "fixture", action: "legacy_answer"
                 })

        %{state | store: store}
      end)

      assert :ok = stop_supervised(Server)
      server = start_supervised!({Server, ctx.server_opts})
      ctx = %{ctx | port: Server.port(server)}

      assert %{"message" => %{"terminal" => %{
                 "state" => "answered", "answer" => "Legacy answer", "answer_author" => "unknown"
               }}} = decode_response(get(ctx, "a1", "/v2/agent/messages/#{item}"))
    end

    test "a person answer lost at the stream write is pending after the cursor expires", ctx do
      item = forward(ctx, "a1", 1, @first_session)
      path = @baseline <> "?session=#{@first_session}"
      assert %{"rev" => cursor} = decode_response(get(ctx, "a1", path))
      stream = open_dropping_stream(ctx, cursor, "Answer near disconnect")

      assert request(
               ctx,
               "a2",
               "POST",
               "/v2/items/#{item}/answer",
               %{"request_revision" => 1, "comment" => "Answer near disconnect"},
               2
             ).status == 200

      assert_receive :stream_write_dropped, 2_000
      assert %{status: 200} = Task.await(stream)

      assert %{"message" => %{"terminal" => %{"state" => "answered", "answer_author" => "person"}}} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{item}"))

      assert {:ok, _} =
               ClientAPIFeedClient.prune_changes(ctx.relay, System.system_time(:millisecond) + 1)

      assert get(ctx, "a1", "/v2/agent/changes?session=#{@first_session}&after=#{cursor}").status ==
               410

      assert %{"next_page" => page} = decode_response(get(ctx, "a1", path))

      assert {_,
              %{
                "changes" => [
                  %{
                    "kind" => "message",
                    "data" => %{
                      "item_id" => ^item,
                      "terminal" => %{"state" => "answered", "answer_author" => "person"}
                    }
                  }
                ]
              }} = next_delivery_page(ctx, path, page, [])

      receipt = "/v2/agent/messages/#{item}/receipt"
      assert request(ctx, "a1", "POST", receipt, %{"outcome" => "handed"}, 3).status == 200
      assert %{"next_page" => fresh} = decode_response(get(ctx, "a1", path))
      assert {_, %{"changes" => []}} = next_delivery_page(ctx, path, fresh, [])
    end

    test "answered terminals say whether the answer was selected or written", ctx do
      actions = %{
        "schema" => "attention-client.actions/1",
        "actions" => [
          %{"id" => "ok", "label" => "OK", "kind" => "value", "value" => "ok"},
          %{"id" => "no", "label" => "No", "kind" => "value", "value" => "no"}
        ]
      }

      send = fn n ->
        %{"seq" => seq} =
          frame(ctx, "a1", %{
            "type" => "forward",
            "op_id" => op(n),
            "session_handle" => @first_session,
            "message" => %{
              "sender_id" => "app:test", "message_id" => "pick-#{n}", "title" => "Pick #{n}",
              "created_at" => n, "message_type" => "request", "answer_ui" => actions
            }
          })

        Resources.item_id(%{accepted_seq: seq})
      end

      answer = fn n, body ->
        id = send.(n)
        assert request(ctx, "a2", "POST", "/v2/items/#{id}/answer", body, n + 100).status == 200
        id
      end

      # A written answer equal to a choice's value keeps today's stored choice
      # outcome; only answer_input tells it from a tap.
      tapped = answer.(10, %{"request_revision" => 1, "choice" => "ok"})
      typed = answer.(11, %{"request_revision" => 1, "comment" => "ok"})
      other = answer.(12, %{"request_revision" => 1, "comment" => "something else"})

      for {id, input} <- [{tapped, "selection"}, {typed, "written"}, {other, "written"}] do
        assert %{"message" => %{"terminal" => terminal}} =
                 decode_response(get(ctx, "a1", "/v2/agent/messages/#{id}"))

        assert %{"state" => "answered", "answer_input" => ^input} = terminal
      end

      assert %{"message" => %{"terminal" => %{"outcome" => %{"kind" => "choice", "id" => "ok"}}}} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{typed}"))

      # The member is optional in every API version, so an older client still reads
      # the same terminal and ignores it.
      older = get(ctx, "a1", "/v2/agent/messages/#{typed}", [{"harklight-api-version", "2026-12-09"}])
      assert %{"message" => %{"terminal" => %{"answer_input" => "written"}}} = decode_response(older)

      # An answer recorded without an input (no answer path) reads without the member.
      legacy = forward(ctx, "a1", 13, @first_session)

      assert %{"type" => "ok"} =
               frame(ctx, "a2", %{
                 "type" => "answer", "op_id" => op(14), "sender_id" => "app:test",
                 "message_id" => "item-13", "answer" => "Yes"
               })

      assert %{"message" => %{"terminal" => %{"state" => "answered"} = terminal}} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{legacy}"))

      refute Map.has_key?(terminal, "answer_input")
    end

    test "grouped and UI/1 answers are labelled from what was submitted", ctx do
      send = fn n, answer_ui ->
        %{"seq" => seq} =
          frame(ctx, "a1", %{
            "type" => "forward",
            "op_id" => op(n),
            "session_handle" => @first_session,
            "message" => %{
              "sender_id" => "app:test", "message_id" => "multi-#{n}", "title" => "Multi #{n}",
              "created_at" => n, "message_type" => "request", "answer_ui" => answer_ui
            }
          })

        Resources.item_id(%{accepted_seq: seq})
      end

      input_of = fn id ->
        assert %{"message" => %{"terminal" => terminal}} =
                 decode_response(get(ctx, "a1", "/v2/agent/messages/#{id}"))

        assert terminal["state"] == "answered"
        Map.get(terminal, "answer_input")
      end

      answer = fn id, n, body ->
        response = request(ctx, "a2", "POST", "/v2/items/#{id}/answer", Map.put(body, "request_revision", 1), n)
        assert response.status == 200, response.body
      end

      groups = %{
        "schema" => "attention-client.choice-groups/1",
        "groups" => [
          %{"id" => "day", "question" => "Which day?", "actions" => [
            %{"id" => "tue", "label" => "Tuesday", "kind" => "value", "value" => "tue"},
            %{"id" => "thu", "label" => "Thursday", "kind" => "value", "value" => "thu"}
          ]},
          %{"id" => "place", "question" => "Where?", "actions" => [
            %{"id" => "office", "label" => "Office", "kind" => "value", "value" => "office"},
            %{"id" => "park", "label" => "Park", "kind" => "value", "value" => "park"}
          ]}
        ]
      }

      for {n, body, expected} <- [
            {20, [%{"id" => "day", "choice" => "tue"}, %{"id" => "place", "choice" => "park", "comment" => "a note"}], "selection"},
            {21, [%{"id" => "day", "comment" => "tue"}, %{"id" => "place", "comment" => "The library"}], "written"},
            {22, [%{"id" => "day", "choice" => "tue"}, %{"id" => "place", "comment" => "park"}], nil}
          ] do
        id = send.(n, groups)
        answer.(id, n + 100, %{"groups" => body})
        assert input_of.(id) == expected
      end

      screen = fn open ->
        %{
          "schema" => "attention-client.ui/1",
          "requires" => ["scene/1", "result/1", "response/1", "text/1"],
          "illustrations" => [],
          "inputs" => [
            %{"kind" => "response", "id" => "pick", "label" => "Pick", "actions" => [
              %{"id" => "approve", "label" => "Approve", "kind" => "value", "value" => "approve"},
              %{"id" => "other", "label" => "Other", "kind" => "text"}
            ]},
            %{"kind" => "text", "id" => "why", "label" => "Why"}
          ],
          "open" => open,
          "resolved" => %{"kind" => "text", "text" => "Recorded", "style" => "body"},
          "submission" => %{"label" => "Send", "result" => %{"kind" => "object", "members" => [
            %{"name" => "pick", "value" => %{"kind" => "input", "id" => "pick"}},
            %{"name" => "why", "value" => %{"kind" => "input", "id" => "why"}}
          ]}}
        }
      end

      both = %{"kind" => "stack", "axis" => "vertical", "children" => [
        %{"kind" => "input", "id" => "pick", "layout" => "list"},
        %{"kind" => "input", "id" => "why", "layout" => "editor"}
      ]}

      for {n, selections, expected} <- [
            {30, [%{"input" => "pick", "action" => "approve"}], "selection"},
            {31, [%{"input" => "why", "text" => "Approve"}], "written"},
            {32, [%{"input" => "pick", "action" => "approve"}, %{"input" => "why", "text" => "ok"}], nil},
            {33, nil, nil},
            {34, [%{"input" => "pick", "action" => "other", "text" => "Approve"}], "written"}
          ] do
        id = send.(n, screen.(both))
        body = if selections, do: %{"result" => %{"pick" => "approve"}, "selections" => selections}, else: %{"result" => %{"pick" => "approve"}}
        answer.(id, n + 100, body)
        assert input_of.(id) == expected
      end
    end

    test "a person reply lost at stream stop is pending across restart", ctx do
      item = forward(ctx, "a1", 1, @first_session)
      path = @baseline <> "?session=#{@first_session}"
      assert %{"rev" => cursor} = decode_response(get(ctx, "a1", path))
      stream = open_dropping_stream(ctx, cursor, "Reply near disconnect")

      reply =
        request(
          ctx,
          "a2",
          "POST",
          "/v2/items/#{item}/replies",
          %{"text" => "Reply near disconnect"},
          2
        )

      assert %{"entry" => %{"entry_id" => id}} = contract(ctx, "WriteResult", reply)
      assert_receive :stream_write_dropped, 2_000
      assert %{status: 200} = Task.await(stream)

      assert %{"delivery" => %{"delivered" => true}} =
               person_chat(ctx, "/v2/items/#{item}/entries", id)

      assert :ok = stop_supervised(Server)
      server = start_supervised!({Server, ctx.server_opts})
      ctx = %{ctx | server: server, relay: Server.relay(server), port: Server.port(server)}

      assert %{"next_page" => page} = decode_response(get(ctx, "a1", path))

      assert {_, %{"changes" => [%{"kind" => "entry", "data" => %{"entry_id" => ^id}}]}} =
               next_delivery_page(ctx, path, page, [])

      confirm = "/v2/agent/messages/#{item}/entries/#{id}/listener-received"
      assert request(ctx, "a1", "PUT", confirm, %{}, 3).status == 204
      assert %{"next_page" => fresh} = decode_response(get(ctx, "a1", path))
      assert {_, %{"changes" => []}} = next_delivery_page(ctx, path, fresh, [])
    end

    test "a false declaration needs positive receipt and later declarations do not replace it",
         ctx do
      item = forward(ctx, "a1", 1, @first_session)
      id = person_reply(ctx, item, 2)
      path = "/v2/agent/changes?after=0&session=#{@first_session}"
      read = "/v2/items/#{item}/entries"
      confirm = "/v2/agent/messages/#{item}/entries/#{id}/listener-received"

      response = get(ctx, "a1", path, [{"harklight-ack2", "false"}])
      assert response.status == 200
      assert List.keyfind(response.headers, "harklight-ack2", 0) == {"harklight-ack2", "false"}
      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a1")
      headers = [{"accept", "text/event-stream"}, {"harklight-ack2", "true"}]
      assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
      feed = %{ref: ref, buffer: "", status: nil, headers: [], done: false}
      {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
      assert feed.status == 200
      assert List.keyfind(feed.headers, "harklight-ack2", 0) == {"harklight-ack2", "true"}
      Mint.HTTP.close(conn)

      assert %{"rev" => before, "delivery" => pending} = person_chat(ctx, read, id)
      assert pending == %{"delivered" => true, "acted" => false, "ack2_expected" => false}

      # Any connection of the account may confirm; it is the same turn.
      assert request(ctx, "a2", "PUT", confirm, %{}, 3).status == 204
      assert %{"rev" => confirmed, "delivery" => confirmed_delivery} = person_chat(ctx, read, id)
      assert confirmed > before
      assert confirmed_delivery == Map.put(pending, "listener_received", true)
      assert request(ctx, "a1", "PUT", confirm, %{}, 4).status == 204
      assert %{"rev" => ^confirmed} = person_chat(ctx, read, id)

      assert %{"features" => %{"handoff_captions" => true}} =
               decode_response(get(ctx, "a2", "/v2/me"))
    end

    test "person delivery shows a receipt transition without conflating action and handoff",
         ctx do
      item = forward(ctx, "a1", 1, @first_session)
      entry = person_reply(ctx, item, 2)
      receipt = "/v2/agent/messages/#{item}/entries/#{entry}/receipt"
      read = "/v2/items/#{item}/entries"

      assert request(
               ctx,
               "a1",
               "POST",
               receipt,
               %{"outcome" => "not_handed", "reason" => "Unavailable"},
               3
             ).status == 200

      assert %{"entries" => [%{"rev" => before, "delivery" => delivery}]} =
               decode_response(get(ctx, "a2", read))

      assert %{"outcome" => "not_handed", "reason" => "Unavailable", "acted" => true} = delivery
      refute Map.has_key?(delivery, "agent_acted")
      refute Map.has_key?(delivery, "legacy_caption")

      assert request(
               ctx,
               "a1",
               "POST",
               receipt,
               %{"outcome" => "handed", "agent" => "Fixture", "rerouted" => true},
               4
             ).status == 200

      assert %{"entries" => [%{"rev" => after_receipt, "delivery" => delivery}]} =
               decode_response(get(ctx, "a2", read))

      assert after_receipt > before
      assert %{"outcome" => "handed", "agent" => "Fixture", "rerouted" => true} = delivery
      refute Map.has_key?(delivery, "reason")
    end
  end

  describe "a deterministic projection fault" do
    @describetag :projection_fault

    setup ctx do
      on_exit(fn -> Application.delete_env(:attention_server, :client_api_projection_fault) end)
      %{item: forward(ctx, "a1", 1, @first_session)}
    end

    test "the person entries read reports a terminal error without restarting Relay", ctx do
      entry = person_reply(ctx, ctx.item, 2)

      # The fault is an exception the Server does not recognise, raised from a
      # frame whose arguments hold a value that must not reach the log.
      Application.put_env(:attention_server, :client_api_projection_fault, fn
        {:entry, ^entry} ->
          {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
          location = [file: ~c"test/client_api_agent_reads_test.exs", line: __ENV__.line]
          frame = {__MODULE__, :render_fault, ["argument-sentinel"], location}
          :erlang.raise(:error, %UnrecognisedFault{message: "message-sentinel"}, [frame | stack])

        _ ->
          :ok
      end)

      {reply, log} =
        ExUnit.CaptureLog.with_log(fn -> get(ctx, "a2", "/v2/items/" <> ctx.item <> "/entries") end)

      # The client's answer is unchanged by the diagnostic.
      assert_internal_error(reply)
      assert [_, _, _] = Map.keys(Elixir.JSON.decode!(reply.body))
      {"request-id", request_id} = List.keyfind(reply.headers, "request-id", 0)

      # One failure event, carrying the exception module and an argument-free stack.
      assert [line] = failure_lines(log)
      assert line =~ "request_id=#{request_id} resource=entry:#{entry} cause=exception_unknown"
      assert line =~ " exception=#{inspect(UnrecognisedFault)} stacktrace="
      assert line =~ "test/client_api_agent_reads_test.exs:"
      assert line =~ "lib/attention_server/client_api/resources.ex:"
      assert line =~ "render_fault/1"
      refute log =~ "message-sentinel"
      refute log =~ "argument-sentinel"
      assert Server.relay(ctx.server) == ctx.relay
    end

    test "a failed person batch leaves its cursor before the entry", ctx do
      entry = person_reply(ctx, ctx.item, 2)
      fault_on_entry(entry)
      path = "/v2/changes?after=0"

      assert_internal_error(get(ctx, "a2", path))
      assert Server.relay(ctx.server) == ctx.relay
      Application.delete_env(:attention_server, :client_api_projection_fault)

      assert %{"changes" => changes} = Elixir.JSON.decode!(get(ctx, "a2", path).body)
      assert Enum.any?(changes, &(get_in(&1, ["data", "entry_id"]) == entry))
    end

    for {name, path} <- [{"a2", "/v2/changes?after=0"}, {"a1", "/v2/agent/changes?after=0"}] do
      test "a failure before resource rendering stops #{path} at the original cursor", ctx do
        name = unquote(name)
        path = unquote(path)
        entry = person_reply(ctx, ctx.item, 2)

        Application.put_env(:attention_server, :client_api_projection_fault, fn
          :feed -> raise "feed setup fault"
          _ -> :ok
        end)

        assert_internal_error(get(ctx, name, path))
        assert Server.relay(ctx.server) == ctx.relay
        Application.delete_env(:attention_server, :client_api_projection_fault)

        assert %{"changes" => changes} = Elixir.JSON.decode!(get(ctx, name, path).body)
        assert Enum.any?(changes, &(get_in(&1, ["data", "entry_id"]) == entry))
      end
    end

    test "the person SSE backlog closes without advancing the cursor", ctx do
      assert {:ok, before} = ChangeLog.head(:sys.get_state(ctx.relay).store, "A")
      entry = person_reply(ctx, ctx.item, 2)
      fault_on_entry(entry)

      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
      {conn, feed} = ClientAPIFeedClient.open_feed(conn, "?after=#{before}")
      {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
      assert feed.status == 200
      {conn, feed, [event]} = ClientAPIFeedClient.events(conn, feed, 1)
      assert event == %{event: "closing", data: %{"reason" => "internal_error"}}
      {conn, feed} = ClientAPIFeedClient.drain(conn, feed)
      assert feed.done
      Mint.HTTP.close(conn)
      assert Server.relay(ctx.server) == ctx.relay
    end

    test "a live SSE feed closes on a subsequent projection fault", ctx do
      assert {:ok, before} = ChangeLog.head(:sys.get_state(ctx.relay).store, "A")
      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
      {conn, feed} = ClientAPIFeedClient.open_feed(conn, "?after=#{before}")
      {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
      assert feed.status == 200
      fault_on_entry(:any)

      path = "/v2/items/" <> ctx.item <> "/replies"
      assert_internal_error(request(ctx, "a2", "POST", path, %{"text" => "Live reply"}, 2))

      {conn, feed, [event]} = ClientAPIFeedClient.events(conn, feed, 1)
      assert event == %{event: "closing", data: %{"reason" => "internal_error"}}
      {conn, feed} = ClientAPIFeedClient.drain(conn, feed)
      assert feed.done
      Mint.HTTP.close(conn)
      assert Server.relay(ctx.server) == ctx.relay
    end

    test "an agent batch fails before recording delivery and replays the entry", ctx do
      entry = person_reply(ctx, ctx.item, 2)
      fault_on_entry(entry)
      path = "/v2/agent/changes?after=0"

      assert_internal_error(get(ctx, "a1", path))
      assert Server.relay(ctx.server) == ctx.relay

      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a1")
      headers = [{"accept", "text/event-stream"}]
      assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
      feed = %{ref: ref, buffer: "", status: nil, headers: [], done: false}
      {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
      assert feed.status == 200
      {conn, feed, [event]} = ClientAPIFeedClient.events(conn, feed, 1)
      assert event == %{event: "closing", data: %{"reason" => "internal_error"}}
      {conn, feed} = ClientAPIFeedClient.drain(conn, feed)
      assert feed.done
      Mint.HTTP.close(conn)
      Application.delete_env(:attention_server, :client_api_projection_fault)

      entries = get(ctx, "a1", "/v2/agent/messages/" <> ctx.item <> "/entries")
      assert %{"entries" => turns} = contract(ctx, "AgentEntriesPage", entries)
      assert %{"delivery" => %{"delivered" => false}} =
               Enum.find(turns, &(&1["entry_id"] == entry))

      assert %{"changes" => changes} = Elixir.JSON.decode!(get(ctx, "a1", path).body)
      assert Enum.any?(changes, &(get_in(&1, ["data", "entry_id"]) == entry))
    end

    for {stage, probe_key} <- [{"entry projection", :entry}, {"renderer setup", :feed}] do
      test "a committed reply survives a fault in #{stage} and keyed replay", ctx do
        probe_key = unquote(probe_key)

        Application.put_env(:attention_server, :client_api_projection_fault, fn
          {:entry, _id} when probe_key == :entry -> raise "deterministic projection fault"
          ^probe_key -> raise "deterministic projection fault"
          _ -> :ok
        end)

        path = "/v2/items/" <> ctx.item <> "/replies"
        body = %{"text" => "Committed before the response"}

        assert_internal_error(request(ctx, "a2", "POST", path, body, 2))
        assert Server.relay(ctx.server) == ctx.relay

        assert_internal_error(request(ctx, "a2", "POST", path, body, 2))
        Application.delete_env(:attention_server, :client_api_projection_fault)

        replay = request(ctx, "a2", "POST", path, body, 2)
        assert replay.status == 200
        assert {"idempotent-replayed", "true"} =
                 List.keyfind(replay.headers, "idempotent-replayed", 0)

        assert %{"entry" => %{"entry_id" => id}} = contract(ctx, "WriteResult", replay)

        read = get(ctx, "a2", "/v2/items/" <> ctx.item <> "/entries")
        assert [%{"entry_id" => ^id}] = contract(ctx, "EntriesPage", read)["entries"]
      end
    end

    test "a committed agent reply saves its receipt before rendering", ctx do
      fault_on_entry(:any)
      path = "/v2/agent/messages/" <> ctx.item <> "/replies"
      body = %{"text" => "Agent reply with a failing response"}

      assert_internal_error(request(ctx, "a1", "POST", path, body, 2))
      assert_internal_error(request(ctx, "a1", "POST", path, body, 2))
      assert Server.relay(ctx.server) == ctx.relay
      Application.delete_env(:attention_server, :client_api_projection_fault)

      replay = request(ctx, "a1", "POST", path, body, 2)
      assert replay.status == 200
      assert {"idempotent-replayed", "true"} = List.keyfind(replay.headers, "idempotent-replayed", 0)
      assert %{"entry" => %{"entry_id" => id}} = contract(ctx, "AgentWriteResult", replay)

      read = get(ctx, "a1", "/v2/agent/messages/" <> ctx.item <> "/entries")
      assert [%{"entry_id" => ^id}] = contract(ctx, "AgentEntriesPage", read)["entries"]
    end

    test "the shared file route distinguishes a projection error from storage", ctx do
      staged = upload(ctx, "a1", 2, "attachment bytes")
      assert %{"file_id" => handle} = contract(ctx, "FileCreated", staged)

      reply =
        request(
          ctx,
          "a1",
          "POST",
          "/v2/agent/messages/" <> ctx.item <> "/replies",
          %{"file_ids" => [handle]},
          3
        )

      assert %{"entry" => %{"files" => [%{"file_id" => file}]}} =
               contract(ctx, "AgentWriteResult", reply)

      Application.put_env(:attention_server, :client_api_projection_fault, fn
        :file -> raise "deterministic projection fault"
        _ -> :ok
      end)

      path = "/v2/files/" <> file
      assert_internal_error(get(ctx, "a2", path))
      assert Server.relay(ctx.server) == ctx.relay
      Application.delete_env(:attention_server, :client_api_projection_fault)
      assert get(ctx, "a2", path).body == "attachment bytes"
    end
  end

  # The file reports the agent reads back on the turn `entry` of the item at `item`.
  defp agent_file_uses(ctx, item, entry) do
    assert %{"entries" => entries} = decode_response(get(ctx, "a1", item <> "/entries"))
    entries |> Enum.find(&(&1["entry_id"] == entry)) |> get_in(["delivery", "file_uses"])
  end

  defp person_file_uses(changes, entry) do
    changes
    |> Enum.filter(&match?(%{"kind" => "entry", "data" => %{"entry_id" => ^entry}}, &1))
    |> List.last()
    |> get_in(["data", "delivery", "file_uses"])
  end

  defp fault_on_entry(target) do
    Application.put_env(:attention_server, :client_api_projection_fault, fn
      {:entry, id} when id == target or target == :any -> raise "deterministic projection fault"
      _ -> :ok
    end)
  end

  defp failure_lines(log) do
    log |> String.split("\n") |> Enum.filter(&(&1 =~ "event=harklight_projection_failure"))
  end

  defp assert_internal_error(reply) do
    assert reply.status == 500
    assert {"request-id", request_id} = List.keyfind(reply.headers, "request-id", 0)
    refute List.keymember?(reply.headers, "retry-after", 0)

    assert %{"error" => "internal_error", "retryable" => false, "request_id" => ^request_id} =
             Elixir.JSON.decode!(reply.body)
  end

  test "lists only the enrolled agent's messages, newest first, and filters by session", ctx do
    forward(ctx, "a1", 1, @first_session)
    forward(ctx, "a1", 2, @other_session)
    forward(ctx, "a2", 3, @first_session)
    forward(ctx, "b1", 4, @first_session)

    response = get(ctx, "a1", "/v2/agent/messages")
    assert response.status == 200

    assert %{"rev" => rev, "messages" => [newer, older]} =
             contract(ctx, "SentMessagesPage", response)

    assert rev > 0
    assert [newer["session"], older["session"]] == [@other_session, @first_session]

    scoped = get(ctx, "a1", "/v2/agent/messages?session=" <> @first_session)
    assert contract(ctx, "SentMessagesPage", scoped)["messages"] == [older]

    legacy =
      get(ctx, "a1", "/v2/agent/messages?sender=app%3Atest&legacy_message_id=item-1")

    assert older["legacy_message_id"] == "item-1"
    assert contract(ctx, "SentMessagesPage", legacy)["messages"] == [older]

    combined = "/v2/agent/messages?sender=app%3Atest&legacy_message_id=item-1&session="

    assert contract(ctx, "SentMessagesPage", get(ctx, "a1", combined <> @first_session))[
             "messages"
           ] == [older]

    assert contract(ctx, "SentMessagesPage", get(ctx, "a1", combined <> @other_session))[
             "messages"
           ] == []

    assert get(ctx, "a1", "/v2/agent/messages?session=invalid").status == 400
  end

  test "reads one message with an ETag and hides it from other principals", ctx do
    id = forward(ctx, "a1", 1, @first_session)

    path = "/v2/agent/messages/" <> id
    response = get(ctx, "a1", path)
    assert response.status == 200

    assert %{"message" => %{"item_id" => ^id, "session" => @first_session}} =
             contract(ctx, "SentMessageResponse", response)

    assert {_, tag} = List.keyfind(response.headers, "etag", 0)
    cached = get(ctx, "a1", path, [{"if-none-match", tag}])
    assert cached.status == 304
    assert cached.body == ""

    assert get(ctx, "a2", path).status == 404
    assert get(ctx, "b1", path).status == 404
  end

  test "Chat stays open 10 minutes after the item closes and tells the agent the minutes left",
       ctx do
    open = forward(ctx, "a1", 1, @first_session)
    closed = forward(ctx, "a1", 2, @first_session)
    now = System.system_time(:millisecond)

    for {n, at} <- [{1, now}, {2, now - 660_000}] do
      frame(ctx, "a1", %{
        "type" => "lifecycle",
        "op_id" => op(10 + n),
        "sender_id" => "app:test",
        "message_id" => "item-#{n}",
        "state" => "cleared",
        "at" => at
      })
    end

    closes_at = now + 600_000
    assert %{"item" => %{"chat" => chat}} = decode_response(get(ctx, "a2", "/v2/items/#{open}"))
    assert %{"available" => true, "closes_at_ms" => ^closes_at} = chat
    refute Map.has_key?(chat, "closed")

    entry_id = person_reply(ctx, open, 20)
    assert %{"entries" => entries} =
             contract(ctx, "AgentEntriesPage", get(ctx, "a1", "/v2/agent/messages/#{open}/entries"))

    assert %{"chat_window" => %{"closes_at_ms" => ^closes_at, "minutes_left" => left}} =
             Enum.find(entries, &(&1["entry_id"] == entry_id))

    assert left in 9..10

    assert %{"changes" => changes} =
             decode_response(
               get(ctx, "a1", "/v2/agent/changes?after=0", [{"accept", "application/json"}])
             )

    assert Enum.any?(changes, fn change ->
             match?(%{"kind" => "entry", "data" => %{"entry_id" => ^entry_id, "chat_window" => %{"closes_at_ms" => ^closes_at}}},
               change)
           end)

    reply = request(ctx, "a1", "POST", "/v2/agent/messages/#{open}/replies", %{"text" => "Yes"}, 21)
    assert reply.status == 200

    assert %{"item" => %{"chat" => chat}} = decode_response(get(ctx, "a2", "/v2/items/#{closed}"))
    assert %{"available" => true, "closed" => true, "closes_at_ms" => _} = chat

    assert_error(
      request(ctx, "a2", "POST", "/v2/items/#{closed}/replies", %{"text" => "Late"}, 22),
      409,
      "already_closed"
    )

    assert_error(
      request(ctx, "a1", "POST", "/v2/agent/messages/#{closed}/replies", %{"text" => "Late"}, 23),
      409,
      "already_closed"
    )
  end

  test "bounded entries render an agent reply's committed priority", ctx do
    id = forward(ctx, "a1", 1, @first_session)

    turn =
      frame(ctx, "a2", %{
        "type" => "discussion",
        "op_id" => op(2),
        "sender_id" => "app:test",
        "message_id" => "item-1",
        "request_revision" => 1,
        "text" => "Question"
      })

    %{"seq" => position} =
      frame(ctx, "a1", %{
        "type" => "conversation_reply",
        "op_id" => op(3),
        "sender_id" => "app:test",
        "message_id" => "item-1",
        "request_revision" => 1,
        "in_reply_to" => String.to_integer(turn["event_id"]),
        "text" => "Reply"
      })

    view = :sys.get_state(ctx.relay).priority_views["A"]
    assert %{^position => %{"conversation_seq" => ^position}} =
             view.reply_entries_by_item[{"app:test", "item-1"}]

    reply = %{
      "sender_id" => "app:test",
      "message_id" => "item-1",
      "conversation_seq" => position,
      "score" => 0.9
    }

    :sys.replace_state(ctx.relay, fn state ->
      {engine, positions} =
        AttentionServer.Engine.retain_reply_scores(state.store.engine, "A", [reply])

      assert {:ok, store} =
               AttentionServer.Store.commit(
                 state.store,
                 engine,
                 %{person: "A", actor: "server", action: "reply_group_scores"},
                 positions
               )

      %{state | store: store}
    end)

    path = "/v2/agent/messages/" <> id <> "/entries?limit=1"
    response = get(ctx, "a1", path)
    assert response.status == 200

    body = Elixir.JSON.decode!(response.body)
    assert ClientAPISchema.errors(ctx.defs, "AgentEntriesPage", body) == []

    assert %{
             "entries" => [
               %{"position" => ^position, "priority" => %{"level" => "normal", "score" => 0.9}}
             ],
             "older" => true
           } = body
  end

  @tag :agent_focus
  test "focus lists only eligible devices on the enrolled account", ctx do
    id = forward(ctx, "a1", 1, @first_session)
    report = %{"screen" => "message", "item_id" => id, "ttl_s" => 120}
    assert request(ctx, "a2", "PUT", "/v2/devices/me/focus", report, 2).status == 200

    assert request(
             ctx,
             "b1",
             "PUT",
             "/v2/devices/me/focus",
             %{"screen" => "inbox", "ttl_s" => 120},
             3
           ).status == 200

    route = "/v2/agent/focus"
    key = ctx.keys["a2"]
    snapshot = contract(ctx, "AgentFocus", get(ctx, "a1", route))

    assert %{"clients" => [%{"device_id" => ^key, "screen" => "message", "item_id" => ^id}]} =
             snapshot

    state = :sys.get_state(ctx.relay)
    assert {:ok, head} = AgentChangeLog.head(state.store, {"A", ctx.keys["a1"]})
    conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a1")
    feed_path = "/v2/agent/changes?after=#{head}&session=#{@other_session}&focus=1"

    assert {:ok, conn, ref} =
             Mint.HTTP.request(conn, "GET", feed_path, [{"accept", "text/event-stream"}], nil)

    feed = %{ref: ref, buffer: "", status: nil, headers: [], done: false}
    {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
    {conn, _feed, [event]} = ClientAPIFeedClient.events(conn, feed, 1)
    Mint.HTTP.close(conn)

    assert %{event: "focus", data: %{"focus" => ^snapshot}} = event
    refute Map.has_key?(event, :id)
  end

  @tag :projection_fault
  test "a Focus fault returns 500 on GET or closes the agent SSE feed", ctx do
    id = forward(ctx, "a1", 1, @first_session)
    report = %{"screen" => "message", "item_id" => id, "ttl_s" => 120}
    assert request(ctx, "a2", "PUT", "/v2/devices/me/focus", report, 2).status == 200

    on_exit(fn -> Application.delete_env(:attention_server, :client_api_projection_fault) end)

    Application.put_env(:attention_server, :client_api_projection_fault, fn
      :focus_snapshot -> raise "Focus snapshot fault"
      _ -> :ok
    end)

    assert_internal_error(get(ctx, "a1", "/v2/agent/focus"))

    Application.put_env(:attention_server, :client_api_projection_fault, fn
      {:feed_event, "focus"} -> raise "Focus frame fault"
      _ -> :ok
    end)

    store = :sys.get_state(ctx.relay).store
    assert {:ok, head} = AgentChangeLog.head(store, {"A", ctx.keys["a1"]})
    conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a1")
    feed_path = "/v2/agent/changes?after=#{head}&session=#{@other_session}&focus=1"

    assert {:ok, conn, ref} =
             Mint.HTTP.request(conn, "GET", feed_path, [{"accept", "text/event-stream"}], nil)

    feed = %{ref: ref, buffer: "", status: nil, headers: [], done: false}
    {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
    assert feed.status == 200
    {conn, feed, [event]} = ClientAPIFeedClient.events(conn, feed, 1)
    assert event == %{event: "closing", data: %{"reason" => "internal_error"}}
    {conn, feed} = ClientAPIFeedClient.drain(conn, feed)
    assert feed.done
    Mint.HTTP.close(conn)

    Application.delete_env(:attention_server, :client_api_projection_fault)
    assert get(ctx, "a1", "/v2/agent/focus").status == 200
    assert Server.relay(ctx.server) == ctx.relay
  end

  test "me lists legacy sender_names only for agent connections, for older Agent CLI setup", ctx do
    assert me_sender_names(ctx, "a1") == ["app:test"]

    # An agent connection approved without sender IDs.
    :sys.replace_state(ctx.relay, fn state ->
      update_in(state.store.engine.sender_grants, &Map.delete(&1, {"A", ctx.keys["a2"]}))
    end)

    assert me_sender_names(ctx, "a2") == ["app:agent/"]

    # A connection that is not an agent, such as a phone.
    :sys.replace_state(ctx.relay, fn state ->
      update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
    end)

    assert me_sender_names(ctx, "a2") == []
  end

  defp me_sender_names(ctx, name) do
    response = get(ctx, name, "/v2/me")
    assert response.status == 200
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    errors = ClientAPISchema.errors(ctx.defs, "Me", body)
    assert errors -- ["Me: undeclared principal", "Me: undeclared server"] == []
    body["sender_names"]
  end

  describe "agent message writes" do
    @describetag :agent_message_writes

    test "send creates one server-issued item and only successes consume a key", ctx do
      path = "/v2/agent/messages"

      body = %{
        "sender" => "app:test",
        "session" => @first_session,
        "message" => %{"title" => "Sent over v2", "created_at" => 1}
      }

      invalid = put_in(body["message"]["message_id"], "caller-id")
      assert request(ctx, "a1", "POST", path, invalid, 1).status == 400

      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200
      assert %{"message" => message} = contract(ctx, "AgentWriteResult", sent)
      assert message["item_id"]
      refute Map.has_key?(message, "legacy_message_id")

      replay = request(ctx, "a1", "POST", path, body, 1)
      assert replay.status == 200

      assert List.keyfind(replay.headers, "idempotent-replayed", 0) ==
               {"idempotent-replayed", "true"}

      assert replay.body == sent.body

      changed = put_in(body["message"]["title"], "Different intent")
      assert_error(request(ctx, "a1", "POST", path, changed, 1), 409, "idempotency_conflict")

      other_key = request(ctx, "a2", "POST", path, body, 1)
      assert other_key.status == 200

      refute contract(ctx, "AgentWriteResult", other_key)["message"]["item_id"] ==
               message["item_id"]
    end

    test "ask survives revise, supersede and answer on person and agent reads", ctx do
      path = "/v2/agent/messages"
      ask = "Help me choose a release date"
      content = %{"title" => "Choose", "created_at" => 1, "message_type" => "request", "ask" => ask,
        "answer_ui" => %{"schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}
      body = %{"sender" => "app:test", "session" => @first_session, "message" => content}
      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      revised = request(ctx, "a1", "PUT", "#{path}/#{id}",
        %{"message" => %{"title" => "Choose, revised", "created_at" => 2}}, 2, [{"if-match", "1"}])
      assert revised.status == 200, revised.body
      answered = request(ctx, "a2", "POST", "/v2/items/#{id}/answer",
        %{"request_revision" => 2, "comment" => "Next week"}, 3)
      assert answered.status == 200, answered.body
      assert decode_response(answered)["item"]["ask"] == ask
      assert decode_response(get(ctx, "a2", "/v2/items/#{id}"))["item"]["message"]["ask"] == ask
      assert decode_response(get(ctx, "a1", "#{path}/#{id}"))["message"]["message"]["ask"] == ask

      original = request(ctx, "a1", "POST", path, body, 4) |> decode_response()
      original_id = original["message"]["item_id"]
      for {value, n} <- [{nil, 5}, {"Another request", 6}] do
        message = if value, do: Map.put(content, "ask", value), else: Map.delete(content, "ask")
        superseding = Map.merge(body, %{"message" => message, "supersedes" => [original_id]})
        response = request(ctx, "a1", "POST", path, superseding, n)
        assert response.status == 200, response.body
        assert decode_response(response)["message"]["message"]["ask"] == (value || ask)
      end
    end

    test "a message keeps its thread on every read, open or closed", ctx do
      path = "/v2/agent/messages"
      ui = %{"schema" => "attention-client.actions/1",
        "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}

      send = fn n, message, fields ->
        content = Map.merge(%{"title" => "Part #{n}", "created_at" => n, "message_type" => "request",
          "answer_ui" => ui}, message)
        body = Map.merge(%{"sender" => "app:test", "session" => @first_session, "message" => content}, fields)
        response = request(ctx, "a1", "POST", path, body, n)
        assert response.status == 200, response.body
        contract(ctx, "AgentWriteResult", response)["message"]["item_id"]
      end

      first = send.(1, %{"thread" => "idea"}, %{})
      response = request(ctx, "a1", "PUT", "#{path}/#{first}",
        %{"message" => %{"title" => "Part 1, revised", "created_at" => 2}}, 2, [{"if-match", "1"}])
      assert response.status == 200, response.body
      heir = send.(3, %{}, %{"supersedes" => [first]})
      retracted = send.(4, %{"thread" => "idea"}, %{})
      moved = send.(5, %{"thread" => "idea"}, %{})
      response = request(ctx, "a1", "PUT", "#{path}/#{moved}",
        %{"message" => %{"title" => "Moved", "created_at" => 6, "thread" => "other"}}, 6, [{"if-match", "1"}])
      assert response.status == 200, response.body
      bare = send.(7, %{}, %{})

      progress = send.(10, %{"thread" => "idea", "message_type" => "progress", "progress" => %{"percent" => 10},
        "answer_ui" => AttentionServer.Message.seen_descriptor()}, %{})

      response = request(ctx, "a2", "POST", "/v2/items/#{heir}/answer",
        %{"request_revision" => 1, "comment" => "Yes"}, 8)
      assert response.status == 200, response.body
      assert %{"item" => %{"thread" => "idea", "terminal" => %{"state" => "answered"}}} = decode_response(response)
      assert request(ctx, "a1", "POST", "#{path}/#{retracted}/retract", %{}, 9).status == 200

      # A send without a thread is given a new one.
      assigned = decode_response(get(ctx, "a1", "#{path}/#{bare}"))["message"]["thread"]
      assert AttentionServer.Message.uuid_v4?(assigned)

      # People's clients see no thread until another message joins it; agents see it.
      threads = %{first => "idea", heir => "idea", retracted => "idea", moved => "other", bare => nil, progress => "idea"}
      agent_threads = Map.put(threads, bare, assigned)
      seen = fn items -> Map.new(items, &{&1["item_id"], &1["thread"]}) end
      kind = fn changes, kind -> for %{"kind" => ^kind, "data" => data} <- changes, do: data end
      json = [{"accept", "application/json"}]

      assert seen.(decode_response(get(ctx, "a2", "/v2/inbox"))["items"]) == threads
      # a2 is an agent connection: account search shows it the assigned thread.
      assert seen.(decode_response(get(ctx, "a2", "/v2/search"))["items"]) == agent_threads
      assert seen.(kind.(decode_response(get(ctx, "a2", "/v2/changes?after=0", json))["changes"], "item")) == threads
      assert seen.(contract(ctx, "SentMessagesPage", get(ctx, "a1", path))["messages"]) == agent_threads
      assert seen.(kind.(decode_response(get(ctx, "a1", "/v2/agent/changes?after=0", json))["changes"], "message")) == agent_threads

      for {id, thread} <- threads do
        assert decode_response(get(ctx, "a2", "/v2/items/#{id}"))["item"]["thread"] == agent_threads[id]
        assert decode_response(get(ctx, "a1", "#{path}/#{id}"))["message"]["thread"] == agent_threads[id]
      end
    end

    test "search lists an item matching both its item ID and its text once", ctx do
      path = "/v2/agent/messages"
      body = %{"sender" => "app:test", "session" => @first_session, "message" => %{"title" => "Plain", "created_at" => 1}}
      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200, sent.body
      "i" <> digits = id = decode_response(sent)["message"]["item_id"]

      revised = %{"message" => %{"title" => "See #{id}", "created_at" => 1}}
      response = request(ctx, "a1", "PUT", path <> "/" <> id, revised, 2, [{"if-match", ~s("1")}])
      assert response.status == 200, response.body

      for q <- [id, "I" <> digits] do
        assert %{"items" => [%{"item_id" => ^id, "message" => %{"title" => title}}]} =
                 decode_response(get(ctx, "a2", "/v2/search?q=" <> q))
        assert title == "See #{id}"
      end
    end

    test "message html is stored verbatim, kept, replaced and cleared on revise, and read back", ctx do
      path = "/v2/agent/messages"
      html = "<h1 onclick=\"x()\">Hi</h1><script>1<2</script>"
      original = %{"title" => "Rich", "body" => "plain fallback", "created_at" => 1, "html" => html}
      body = %{"sender" => "app:test", "session" => @first_session, "message" => original}
      assert %{"features" => %{"message_html" => true}} = decode_response(get(ctx, "a1", "/v2/me"))

      for {bad, n} <- [{1, 30}, {["x"], 31}, {nil, 32}] do
        response = request(ctx, "a1", "POST", path, put_in(body["message"]["html"], bad), n)
        assert_error(response, 400, "invalid_field")
        assert decode_response(response)["field"] == "message.html"
      end

      sent = request(ctx, "a1", "POST", path, body, 33)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      assert get_in(decode_response(sent), ["message", "message", "html"]) == html
      read = fn -> get_in(decode_response(get(ctx, "a1", path <> "/" <> id)), ["message", "message"]) end
      assert read.()["html"] == html

      revise = fn fields, revision, n ->
        message = Map.merge(%{"title" => "Rich", "body" => "plain fallback", "created_at" => 1}, fields)
        response = request(ctx, "a1", "PUT", path <> "/" <> id, %{"message" => message}, n, [{"if-match", ~s("#{revision}")}])
        assert response.status == 200, response.body
        get_in(decode_response(response), ["message", "message"])
      end

      assert revise.(%{}, 1, 34)["html"] == html
      assert revise.(%{"html" => "<p>new</p>"}, 2, 35)["html"] == "<p>new</p>"
      assert %{"html" => ""} = revise.(%{"html" => ""}, 3, 36)
      refute Map.has_key?(revise.(%{"html" => nil}, 4, 37), "html")
      refute Map.has_key?(read.(), "html")
      bad = request(ctx, "a1", "PUT", path <> "/" <> id,
        %{"message" => Map.put(original, "html", 5)}, 38, [{"if-match", ~s("5")}])
      assert_error(bad, 400, "invalid_field")
      assert decode_response(bad)["field"] == "message.html"

      # The first revision keeps its own HTML in history, for agents and people.
      assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id <> "/revisions/1")),
                    ["revision", "message", "html"]) == html
      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
      end)
      assert get_in(decode_response(get(ctx, "a2", "/v2/items/" <> id <> "/revisions/1")),
                    ["revision", "message", "html"]) == html
    end

    test "mementos survive agent writes, revisions, feeds and account search but never person reads", ctx do
      path = "/v2/agent/messages"
      original = %{"title" => "Tracked", "created_at" => 1, "mementos" => ["topline:7", "", "topline:7"]}
      body = %{"sender" => "app:test", "session" => @first_session, "message" => original}
      assert %{"features" => %{"mementos" => true}} = decode_response(get(ctx, "a1", "/v2/me"))

      for {bad, n} <- [{"wrong", 20}, {[1], 21}, {nil, 22}] do
        response = request(ctx, "a1", "POST", path, put_in(body["message"]["mementos"], bad), n)
        assert_error(response, 400, "invalid_field")
        assert decode_response(response)["field"] == "mementos"
      end

      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200, sent.body
      message = decode_response(sent)["message"]
      id = message["item_id"]
      assert message["message"]["mementos"] == original["mementos"]
      assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id)), ["message", "message", "mementos"]) == original["mementos"]
      assert %{"items" => [found]} = decode_response(get(ctx, "a2", "/v2/search?memento=topline%3A7"))
      assert found["item_id"] == id
      assert found["message"]["mementos"] == original["mementos"]
      assert %{"items" => []} = decode_response(get(ctx, "a2", "/v2/search?memento=Topline%3A7"))
      assert %{"items" => []} = decode_response(get(ctx, "b1", "/v2/search?memento=topline%3A7"))

      for {fields, expected, revision} <- [
        {%{"mementos" => ["replacement"]}, ["replacement"], 1},
        {%{}, ["replacement"], 2},
        {%{"mementos" => []}, [], 3}
      ] do
        revised = %{"message" => Map.merge(Map.delete(original, "mementos"), fields)}
        response = request(ctx, "a1", "PUT", path <> "/" <> id, revised, revision + 1, [{"if-match", ~s("#{revision}")}])
        assert response.status == 200, response.body
        assert get_in(decode_response(response), ["message", "message", "mementos"]) == expected
      end
      assert %{"items" => []} = decode_response(get(ctx, "a2", "/v2/search?memento=replacement"))

      progress = %{"sender" => "app:test", "message" => %{"title" => "Work", "created_at" => 2,
        "message_type" => "progress", "answer_ui" => AttentionServer.Message.seen_descriptor(), "progress" => %{"percent" => 10}, "mementos" => ["progress:9"]}}
      response = request(ctx, "a1", "POST", path, progress, 5)
      assert response.status == 200, response.body
      progress_id = decode_response(response)["message"]["item_id"]
      assert get_in(decode_response(response), ["message", "message", "mementos"]) == ["progress:9"]
      agent_feed = get(ctx, "a1", "/v2/agent/changes?after=0")
      assert agent_feed.status == 200, agent_feed.body
      assert agent_feed.body =~ "progress:9"

      # Person feeds and inboxes exclude mementos even when an agent reads them.
      for route <- ["/v2/inbox", "/v2/changes?after=0"] do
        response = get(ctx, "a2", route)
        assert response.status == 200, response.body
        refute response.body =~ "mementos"
      end

      # Turn the second connection into a person device, retaining account reads.
      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
      end)
      for route <- ["/v2/items/" <> progress_id, "/v2/items/" <> id,
                    "/v2/items/" <> progress_id <> "/revisions/1",
                    "/v2/inbox", "/v2/changes?after=0"] do
        response = get(ctx, "a2", route)
        assert response.status == 200, response.body
        refute response.body =~ "mementos"
        refute response.body =~ "progress:9"
      end
    end

    test "memento-only Progress updates preserve person reads, feed and Seen", ctx do
      path = "/v2/agent/messages"
      content = %{"title" => "Work", "created_at" => 1, "message_type" => "progress",
        "progress" => %{"percent" => 10}, "answer_ui" => AttentionServer.Message.seen_descriptor(),
        "mementos" => ["before"]}
      body = %{"sender" => "app:test", "session" => @first_session, "message" => content}
      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
      end)
      person_path = "/v2/items/" <> id
      seen = request(ctx, "a2", "POST", person_path <> "/seen", %{}, 2)
      assert seen.status == 200, seen.body
      before = decode_response(get(ctx, "a2", person_path))
      assert before["item"]["seen"] == true
      head = decode_response(get(ctx, "a2", "/v2/changes?after=0"))["rev"]
      pushes = :sys.get_state(ctx.relay).store.engine.push_bindings

      update = %{"message" => Map.put(content, "mementos", ["after", "", "after"])}
      revised = request(ctx, "a1", "PUT", path <> "/" <> id, update, 3, [{"if-match", ~s("1")}])
      assert revised.status == 200, revised.body
      assert decode_response(revised)["message"]["revision"] == 2
      assert decode_response(get(ctx, "a2", person_path)) == before
      assert %{"rev" => ^head, "changes" => []} = decode_response(get(ctx, "a2", "/v2/changes?after=#{head}"))
      assert :sys.get_state(ctx.relay).store.engine.push_bindings == pushes
      assert %{"items" => [%{"message" => %{"mementos" => ["after", "", "after"]}}]} =
        decode_response(get(ctx, "a1", "/v2/search?memento=after"))
      assert %{"items" => []} = decode_response(get(ctx, "a1", "/v2/search?memento=before"))
      assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id <> "/revisions/1")), ["revision", "message", "mementos"]) == ["before"]
      assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id <> "/revisions/2")), ["revision", "message", "mementos"]) == ["after", "", "after"]
      assert_error(request(ctx, "a1", "PUT", path <> "/" <> id, update, 4, [{"if-match", ~s("1")}]), 412, "precondition_failed")
      assert request(ctx, "a1", "PUT", path <> "/" <> id, update, 3, [{"if-match", ~s("1")}]).body == revised.body

      # Repeating the same tags and clearing an already-empty array stay agent-only.
      for {mementos, base, op_id} <- [{["after", "", "after"], 2, 6}, {[], 3, 7}, {[], 4, 8}] do
        metadata = %{"message" => Map.put(content, "mementos", mementos)}
        response = request(ctx, "a1", "PUT", path <> "/" <> id, metadata, op_id, [{"if-match", ~s("#{base}")}])
        assert response.status == 200, response.body
        assert decode_response(response)["message"]["revision"] == base + 1
        assert decode_response(get(ctx, "a2", person_path)) == before
        assert %{"rev" => ^head, "changes" => []} = decode_response(get(ctx, "a2", "/v2/changes?after=#{head}"))
        assert :sys.get_state(ctx.relay).store.engine.push_bindings == pushes
      end

      mixed = put_in(update["message"]["title"], "Visible edit")
      changed = request(ctx, "a1", "PUT", path <> "/" <> id, mixed, 5, [{"if-match", ~s("5")}])
      assert changed.status == 200, changed.body
      assert decode_response(changed)["message"]["revision"] == 6
      after_visible = decode_response(get(ctx, "a2", person_path))["item"]
      assert after_visible["request_revision"] == 2
      assert after_visible["message"]["title"] == "Visible edit"
      assert after_visible["seen"] == false
    end

    @tag progress_seen: true
    test "legacy Progress mementos-only updates leave person item and feed positions unchanged", ctx do
      path = "/v2/agent/messages"
      content = %{"title" => "Work", "created_at" => 1, "message_type" => "fyi",
        "progress" => %{"percent" => 10}, "answer_ui" => AttentionServer.Message.seen_descriptor(),
        "mementos" => ["before"]}
      sent = request(ctx, "a1", "POST", path,
        %{"sender" => "app:test", "session" => @first_session, "message" => content}, 1)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
      end)
      person_path = "/v2/items/" <> id
      seen = request(ctx, "a2", "POST", person_path <> "/seen", %{}, 2)
      assert seen.status == 200, seen.body
      before = decode_response(get(ctx, "a2", person_path))
      assert before["item"]["seen"] == true
      entries = decode_response(get(ctx, "a2", person_path <> "/entries"))
      head = decode_response(get(ctx, "a2", "/v2/changes?after=0"))["rev"]
      pushes = :sys.get_state(ctx.relay).store.engine.push_bindings

      for {mementos, base} <- Enum.with_index([["after"], ["after", "after"], [""], [], []], 1) do
        update = %{"message" => Map.put(content, "mementos", mementos)}
        headers = [{"if-match", ~s("#{base}")}]
        revised = request(ctx, "a1", "PUT", path <> "/" <> id, update, base + 2, headers)
        assert revised.status == 200, revised.body
        assert decode_response(revised)["message"]["revision"] == base + 1
        assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id)), ["message", "message", "mementos"]) == mementos
        assert get_in(decode_response(get(ctx, "a1", path <> "/" <> id <> "/revisions/#{base + 1}")), ["revision", "message", "mementos"]) == mementos
        assert request(ctx, "a1", "PUT", path <> "/" <> id, update, base + 2, headers).body == revised.body
        assert decode_response(get(ctx, "a2", person_path)) == before
        assert decode_response(get(ctx, "a2", person_path <> "/entries")) == entries
        assert %{"rev" => ^head, "changes" => []} = decode_response(get(ctx, "a2", "/v2/changes?after=#{head}"))
        assert :sys.get_state(ctx.relay).store.engine.push_bindings == pushes
      end
    end

    test "agent answer and revision entries address agent history after metadata diverges", ctx do
      path = "/v2/agent/messages"
      content = %{"title" => "First content", "created_at" => 1, "mementos" => ["before"],
        "message_type" => "request", "answer_ui" => %{"schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "yes", "label" => "Yes", "kind" => "value", "value" => %{"ok" => true}}]}}
      sent = request(ctx, "a1", "POST", path, %{"sender" => "app:test", "session" => @first_session, "message" => content}, 1)
      assert sent.status == 200, sent.body
      item = decode_response(sent)["message"]
      id = item["item_id"]
      content = Map.put(item["message"], "mementos", ["after"])
      metadata = request(ctx, "a1", "PUT", path <> "/" <> id, %{"message" => content}, 2, [{"if-match", ~s("1")}])
      assert metadata.status == 200, metadata.body
      visible = Map.put(content, "title", "Second content")
      staged = upload(ctx, "a1", 5, "Visible attachment")
      assert staged.status == 201, staged.body
      file_id = decode_response(staged)["file_id"]
      edited = request(ctx, "a1", "PUT", path <> "/" <> id, %{"message" => visible, "file_ids" => [file_id]}, 3, [{"if-match", ~s("2")}])
      assert edited.status == 200, edited.body
      assert decode_response(edited)["message"]["revision"] == 3
      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.devices[ctx.keys["a2"]], &Map.delete(&1, "agent_connection"))
      end)
      answer = request(ctx, "a2", "POST", "/v2/items/" <> id <> "/answer", %{"request_revision" => 2, "choice" => "yes"}, 4)
      assert answer.status == 200, answer.body

      entries = decode_response(get(ctx, "a1", path <> "/" <> id <> "/entries"))["entries"]
      assert Enum.any?(entries, &(&1["kind"] == "revision" and &1["request_revision"] == 3))
      # The origin feed is agent-facing; person answers use its agent numbering too.
      feed = :sys.get_state(ctx.relay).store.engine.origin_feeds[{"A", ctx.keys["a1"]}]
      origin_answer = Enum.find(Map.values(feed.entries), &(&1["kind"] == "terminal"))
      assert origin_answer["request_revision"] == 3
      assert Enum.any?(Map.values(feed.entries), &(&1["kind"] == "revision" and &1["request_revision"] == 3))
      historical = decode_response(get(ctx, "a1", path <> "/" <> id <> "/revisions/#{origin_answer["request_revision"]}"))
      assert historical["revision"]["message"]["title"] == "Second content"
      assert historical["revision"]["message"]["mementos"] == ["after"]
    end

    test "acks and file-use keep both revision references after a later visible edit", ctx do
      path = "/v2/agent/messages"
      content = %{"title" => "First", "created_at" => 1, "mementos" => ["before"]}
      sent = request(ctx, "a1", "POST", path, %{"sender" => "app:test", "session" => @first_session, "message" => content}, 1)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      content = Map.put(content, "mementos", ["after"])
      updated = request(ctx, "a1", "PUT", path <> "/" <> id, %{"message" => content}, 2, [{"if-match", ~s("1")}])
      assert updated.status == 200, updated.body
      staged = upload(ctx, "a2", 3, "Person attachment")
      assert staged.status == 201, staged.body
      handle = decode_response(staged)["file_id"]
      reply = request(ctx, "a2", "POST", "/v2/items/" <> id <> "/replies",
        %{"text" => "A file", "file_ids" => [handle]}, 4)
      assert reply.status == 200, reply.body
      turn = decode_response(reply)["entry"]
      entry_id = turn["entry_id"]
      agent_turn = path <> "/" <> id <> "/entries/" <> entry_id
      receipt = request(ctx, "a1", "POST", agent_turn <> "/receipt", %{"outcome" => "handed"}, 5)
      assert receipt.status == 200, receipt.body
      report = request(ctx, "a1", "POST", agent_turn <> "/file-use",
        %{"file_id" => hd(turn["files"])["file_id"], "use" => "used"}, 6)
      assert report.status == 200, report.body

      visible = request(ctx, "a1", "PUT", path <> "/" <> id,
        %{"message" => Map.put(content, "title", "Second")}, 7, [{"if-match", ~s("2")}])
      assert visible.status == 200, visible.body
      engine = :sys.get_state(ctx.relay).store.engine
      assert {:ok, person_facts, _} = AttentionServer.Engine.conversation_events(engine, ctx.keys["a2"], 0)
      assert {:ok, agent_facts, _} = AttentionServer.Engine.conversation_events(engine, ctx.keys["a1"], 0)
      for {facts, revision} <- [{person_facts, 1}, {agent_facts, 2}] do
        relevant = Enum.filter(facts, &(&1["kind"] in ["delivery_ack", "file_use"]))
        assert Enum.any?(relevant, &(&1["kind"] == "delivery_ack"))
        assert Enum.any?(relevant, &(&1["kind"] == "file_use"))
        assert Enum.all?(relevant, &(&1["request_revision"] == revision))
        assert Enum.all?(relevant, &(not Map.has_key?(&1, "agent_request_revision")))
      end
      assert Enum.all?(engine.origin_feeds[{"A", ctx.keys["a1"]}].delivery_acks,
        fn {seq, _} -> AttentionServer.Conversation.valid_delivery_ack?(engine, {"A", ctx.keys["a1"]}, seq) end)
      agent_entries = decode_response(get(ctx, "a1", path <> "/" <> id <> "/entries"))["entries"]
      assert Enum.find(agent_entries, &(&1["entry_id"] == entry_id))["request_revision"] == 2
      person_entries = decode_response(get(ctx, "a2", "/v2/items/" <> id <> "/entries"))["entries"]
      assert Enum.find(person_entries, &(&1["entry_id"] == entry_id))["request_revision"] == 1
    end

    @tag progress_seen: true
    test "a deadline accompanying mementos follows the normal Progress update path", ctx do
      path = "/v2/agent/messages"
      first_due = System.system_time(:millisecond) + 500_000
      new_due = first_due + 500_000
      content = %{"title" => "Deadline", "created_at" => 1, "message_type" => "progress",
        "answer_ui" => AttentionServer.Message.seen_descriptor(), "progress" => %{"percent" => 10},
        "mementos" => ["before"]}
      sent = request(ctx, "a1", "POST", path,
        %{"sender" => "app:test", "session" => @first_session, "message" => content, "next_update_due_at_ms" => first_due}, 1)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      content = Map.put(content, "mementos", ["after"])
      metadata = request(ctx, "a1", "PUT", path <> "/" <> id, %{"message" => content}, 2, [{"if-match", ~s("1")}])
      assert metadata.status == 200, metadata.body
      assert decode_response(metadata)["message"]["next_update_due_at_ms"] == first_due
      updated = request(ctx, "a1", "PUT", path <> "/" <> id,
        %{"message" => content, "next_update_due_at_ms" => new_due}, 3, [{"if-match", ~s("2")}])
      assert updated.status == 200, updated.body
      assert decode_response(updated)["message"]["next_update_due_at_ms"] == new_due
      assert decode_response(updated)["message"]["revision"] == 3
      person = decode_response(get(ctx, "a2", "/v2/items/" <> id))["item"]
      assert person["request_revision"] == 2
      assert person["next_update_due_at_ms"] == new_due
    end

    test "memento search combines filters and binds paging to the exact value", ctx do
      path = "/v2/agent/messages"
      for n <- 1..3 do
        body = %{"sender" => "app:test", "message" => %{"title" => "Tracked #{n}", "created_at" => n, "mementos" => ["page:7", "page:8"]}}
        response = request(ctx, "a1", "POST", path, body, n)
        assert response.status == 200, response.body
      end
      first = decode_response(get(ctx, "a2", "/v2/search?memento=page%3A7&limit=1"))
      assert [%{"message" => %{"title" => "Tracked 3"}}] = first["items"]
      token = URI.encode_www_form(first["next_page"])
      second = decode_response(get(ctx, "a2", "/v2/search?memento=page%3A7&limit=1&page=" <> token))
      assert [%{"message" => %{"title" => "Tracked 2"}}] = second["items"]
      assert_error(get(ctx, "a2", "/v2/search?memento=page%3A8&limit=1&page=" <> token), 400, "invalid_field")
      assert %{"items" => []} = decode_response(get(ctx, "a2", "/v2/search?memento=page%3A7&sender=Other"))
      assert %{"items" => [%{"message" => %{"title" => "Tracked 1"}}]} =
        decode_response(get(ctx, "a2", "/v2/search?memento=page%3A7&q=Tracked%201"))
    end

    test "Alarm is additive, survives a revision omission and replay, and can be cleared", ctx do
      path = "/v2/agent/messages"
      discovery = get(ctx, "a1", "/v2/me")
      assert %{"features" => %{"alarm" => true}} = decode_response(discovery)

      original = %{"title" => "Alarm", "created_at" => 1, "urgency" => "low", "alarm" => true}
      body = %{"sender" => "app:test", "session" => @first_session, "message" => original}
      invalid = put_in(body["message"]["alarm"], "true")
      assert_error(request(ctx, "a1", "POST", path, invalid, 1), 400, "invalid_field")

      for kind <- ["people", "group"] do
        shared = Map.put(body, "recipients", %{"kind" => kind})
        assert_error(request(ctx, "a1", "POST", path, shared, 1), 400, "unsupported")
      end

      sent = request(ctx, "a1", "POST", path, body, 1)
      assert sent.status == 200, sent.body
      assert %{"message" => %{"item_id" => id, "message" => %{"alarm" => true}}} =
               decode_response(sent)
      assert request(ctx, "a1", "POST", path, body, 1).body == sent.body

      for n <- [4, 5] do
        ordinary = put_in(body["message"], %{"title" => "Ordinary #{n}", "created_at" => n})
        assert request(ctx, "a1", "POST", path, ordinary, n).status == 200
      end

      first = decode_response(get(ctx, "a2", "/v2/inbox?limit=2"))
      assert %{
               "items" => [%{"message" => %{"alarm" => true}}, ordinary],
               "next_page" => token
             } = first
      refute Map.has_key?(ordinary["message"], "alarm")
      second = decode_response(get(ctx, "a2", "/v2/inbox?limit=2&page=" <> URI.encode_www_form(token)))
      assert %{"items" => [last]} = second
      assert ordinary["rank"]["key"] < last["rank"]["key"]

      if fixture_path = System.get_env("HARKLIGHT_ALARM_FIXTURE_PATH") do
        File.write!(fixture_path, JSON.encode!(%{
          "me" => decode_response(discovery),
          "inbox_page_1" => first,
          "inbox_page_2" => second,
          "alarm_detail" => decode_response(get(ctx, "a2", "/v2/items/" <> id)),
          "item_changes" => decode_response(get(ctx, "a2", "/v2/changes?after=0"))
        }))
      end

      revise = %{"message" => original |> Map.delete("alarm") |> Map.put("title", "Still Alarm")}
      revised = request(ctx, "a1", "PUT", path <> "/" <> id, revise, 2, [{"if-match", ~s("1")}])
      assert revised.status == 200, revised.body

      assert %{"item" => %{"message" => %{"alarm" => true, "urgency" => "low"}}} =
               decode_response(get(ctx, "a2", "/v2/items/" <> id))

      clear = put_in(revise["message"]["alarm"], false)
      cleared = request(ctx, "a1", "PUT", path <> "/" <> id, clear, 3, [{"if-match", ~s("2")}])
      assert cleared.status == 200, cleared.body
      refute Map.has_key?(get_in(decode_response(get(ctx, "a2", "/v2/items/" <> id)), ["item", "message"]), "alarm")
    end

    test "released CLI reads and revises native Progress through the legacy wire form", ctx do
      capabilities = []
      n = 200
      message = %{"title" => "Working", "created_at" => 1, "message_type" => "progress",
        "progress" => %{"percent" => 10}, "answer_ui" => AttentionServer.Message.seen_descriptor()}
      sent = request(ctx, "a1", "POST", "/v2/agent/messages",
        %{"sender" => "app:test", "session" => @first_session, "message" => message}, n)
      assert sent.status == 200, sent.body
      id = decode_response(sent)["message"]["item_id"]
      path = "/v2/agent/messages/" <> id
      native = get(ctx, "a1", path, [{"harklight-features", "progress_kind"}])
      assert decode_response(native)["message"]["message"]["message_type"] == "progress"
      assert decode_response(get(ctx, "a1", path, capabilities))["message"]["message"]["message_type"] == "fyi"
      revision = decode_response(get(ctx, "a1", path <> "/revisions/1", capabilities))
      assert revision["revision"]["message"]["message_type"] == "fyi"
      legacy = message |> Map.put("message_type", "fyi") |> Map.put("progress", %{"percent" => 50})
      headers = [{"if-match", "1"} | capabilities]
      revised = request(ctx, "a1", "PUT", path, %{"message" => legacy}, n + 1, headers)
      assert revised.status == 200, revised.body
      assert decode_response(revised)["message"]["message"]["message_type"] == "fyi"
      replay = request(ctx, "a1", "PUT", path, %{"message" => legacy}, n + 1, headers)
      assert replay.status == 200, replay.body
      assert replay.body == revised.body
      for {headers, type} <- [{capabilities, "fyi"}, {[{"harklight-features", "progress_kind"}], "progress"}] do
        feed = get(ctx, "a1", "/v2/agent/changes?after=0", headers)
        assert feed.status == 200, feed.body
        messages = for %{"kind" => "message", "data" => %{"item_id" => ^id} = data} <- decode_response(feed)["changes"], do: data["message"]
        assert messages != []
        assert Enum.all?(messages, &(&1["message_type"] == type))
      end
      # Omitting both type and progress preserves the old transition to a plain FYI.
      cleared = request(ctx, "a1", "PUT", path,
        %{"message" => %{"title" => "Finished update", "created_at" => 1}}, n + 2, [{"if-match", "2"}])
      assert cleared.status == 200, cleared.body
      assert decode_response(cleared)["message"]["message"]["message_type"] == "fyi"
    end

    test "send and revise refuse a UI/1 screen that cannot be shown, with its exact problem", ctx do
      no_inputs = %{
        "schema" => "attention-client.ui/1",
        "requires" => ["scene/1", "result/1"],
        "illustrations" => [],
        "inputs" => [],
        "open" => %{"kind" => "text", "text" => "Open", "style" => "body"},
        "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
        "submission" => %{"label" => "Send", "result" => %{"kind" => "literal", "value" => true}}
      }

      message = %{
        "title" => "Pick one",
        "created_at" => 1,
        "message_type" => "request",
        "answer_ui" => no_inputs
      }

      send = fn message, n ->
        body = %{"sender" => "app:test", "session" => @first_session, "message" => message}
        request(ctx, "a1", "POST", "/v2/agent/messages", body, n)
      end

      refused = send.(message, 1)
      assert refused.status == 400

      assert %{"error" => "invalid_field", "field" => "answer_ui", "reason" => "answer_ui_invalid",
               "message" => detail} = contract(ctx, "Error", refused)

      assert detail =~ "attention-client.ui/1"
      assert detail =~ "at least one input"

      # Nothing was stored: the same key sends the fixed message.
      assert decode_response(get(ctx, "a1", "/v2/agent/messages"))["messages"] == []
      sent = send.(Map.drop(message, ["answer_ui", "message_type"]), 1)
      assert sent.status == 200
      id = contract(ctx, "AgentSendResult", sent)["message"]["item_id"]

      path = "/v2/agent/messages/" <> id
      headers = [{"if-match", ~s("1")}]
      revise = request(ctx, "a1", "PUT", path, %{"message" => message}, 2, headers)
      assert revise.status == 400

      assert %{"field" => "answer_ui", "reason" => "answer_ui_invalid", "message" => ^detail} =
               contract(ctx, "Error", revise)

      assert %{"message" => %{"revision" => 1}} = decode_response(get(ctx, "a1", path))

      # A schema this Server does not know is still stored and delivered unchanged.
      unknown = %{"schema" => "attention-client.ui/9", "anything" => [1, 2]}
      untyped = %{"title" => "Future", "created_at" => 3, "answer_ui" => unknown}
      future = send.(untyped, 3)
      assert future.status == 200
      assert %{"message" => %{"message" => %{"answer_ui" => ^unknown}}} = decode_response(future)
    end

    test "revise uses If-Match, advances revision, and replays before checking it", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      path = "/v2/agent/messages/" <> id
      body = %{"message" => %{"title" => "Updated", "created_at" => 1}}

      assert_error(request(ctx, "a1", "PUT", path, body, 2), 412, "precondition_failed")

      assert_error(
        request(ctx, "a1", "PUT", path, body, 2, [{"if-match", ~s("2")}]),
        412,
        "precondition_failed"
      )

      headers = [{"if-match", ~s("1")}]
      revised = request(ctx, "a1", "PUT", path, body, 2, headers)
      assert revised.status == 200

      assert %{"message" => %{"revision" => 2, "message" => %{"title" => "Updated"}}} =
               contract(ctx, "AgentWriteResult", revised)

      replay = request(ctx, "a1", "PUT", path, body, 2, headers)
      assert replay.status == 200
      assert replay.body == revised.body
      assert_error(request(ctx, "a2", "PUT", path, body, 3, headers), 404, "not_found")
    end

    test "large write responses stay out of durable receipts and off the relay", ctx do
      alias AttentionServer.ClientAPI.Idempotency
      alias AttentionServer.LargeData
      alias Exqlite.Sqlite3

      title = String.duplicate("large-title-", div(LargeData.inline_limit(), 12) + 1)

      %{"seq" => seq} =
        frame(ctx, "a1", %{
          "type" => "forward",
          "op_id" => op(1),
          "session_handle" => @first_session,
          "message" => %{
            "sender_id" => "app:test",
            "message_id" => "large-title",
            "title" => title,
            "created_at" => 1
          }
        })

      state = :sys.get_state(ctx.relay)
      record = state.store.engine.messages[{"A", "app:test", "large-title"}]
      assert %LargeData.Ref{} = record.message["title"]
      path = "/v2/agent/messages/" <> Resources.item_id(%{accepted_seq: seq}) <> "/lifecycle"
      body = %{"action" => "expired"}
      trace = {LargeData, :read!, 1}
      relay = ctx.relay
      :erlang.trace_pattern(trace, true, [])
      :erlang.trace(relay, true, [:call])

      try do
        first = request(ctx, "a1", "POST", path, body, 2)
        assert first.status == 200

        assert %{"message" => %{"message" => %{"title" => ^title}}} =
                 contract(ctx, "AgentMessageResult", first)

        replay = request(ctx, "a1", "POST", path, body, 2)
        assert replay.status == 200
        assert replay.body == first.body
        assert {"idempotent-replayed", "true"} in replay.headers

        delivered = :erlang.trace_delivered(relay)
        assert_receive {:trace_delivered, ^relay, ^delivered}, 1_000
        refute_received {:trace, ^relay, :call, {LargeData, :read!, [_]}}

        assert {:ok, stmt} =
                 Sqlite3.prepare(
                   state.store.db,
                   "SELECT length(body) FROM client_idempotency WHERE person_id = ? AND idempotency_key = ?"
                 )

        try do
          assert :ok =
                   Sqlite3.bind(stmt, [Idempotency.agent_scope("A", ctx.keys["a1"]), op(2)])

          assert {:row, [bytes]} = Sqlite3.step(state.store.db, stmt)
          assert bytes < 1_024
        after
          Sqlite3.release(state.store.db, stmt)
        end
      after
        :erlang.trace(relay, false, [:call])
        :erlang.trace_pattern(trace, false, [])
      end
    end

    test "a full success receipt from before compact storage still replays", ctx do
      alias AttentionServer.ClientAPI.Idempotency

      id = forward(ctx, "a1", 1, nil)
      path = "/v2/agent/messages/" <> id <> "/lifecycle"
      body = %{"action" => "expired"}
      first = request(ctx, "a1", "POST", path, body, 2)
      assert first.status == 200

      state = :sys.get_state(ctx.relay)
      scope = Idempotency.agent_scope("A", ctx.keys["a1"])

      digest =
        Idempotency.digest("POST", ["v2", "agent", "messages", id, "lifecycle"], %{
          "body" => body,
          "if_match" => []
        })

      assert :ok = Idempotency.save(state.store, scope, op(3), digest, 200, decode_response(first))

      replay = request(ctx, "a1", "POST", path, body, 3)
      assert replay.status == 200
      assert replay.body == first.body
      assert {"idempotent-replayed", "true"} in replay.headers
    end

    test "can retract a message without a session", ctx do
      id = forward(ctx, "a1", 1, nil)
      item = "/v2/agent/messages/" <> id
      response = request(ctx, "a1", "POST", item <> "/retract", %{}, 2)
      assert response.status == 200

      assert %{"message" => %{"terminal" => %{"state" => "retracted"}}} =
               contract(ctx, "AgentRetractResult", response)
    end

    test "plain and repeated correlated replies are accepted on an answered conversation", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      received = person_reply(ctx, id, 2)
      item = "/v2/agent/messages/" <> id

      answer =
        request(ctx, "a2", "POST", "/v2/items/" <> id <> "/answer", %{"request_revision" => 1}, 3)

      assert answer.status == 200

      for {n, body} <- [
            {4, %{"text" => "Plain"}},
            {5, %{"text" => "Correlated", "in_reply_to" => received}},
            {6, %{"text" => "Follow-up", "in_reply_to" => received}}
          ] do
        response = request(ctx, "a1", "POST", item <> "/replies", body, n)
        assert response.status == 200

        assert %{"entry" => %{"kind" => "reply", "author" => "origin"}} =
                 contract(ctx, "AgentWriteResult", response)
      end

      sessionless = forward(ctx, "a1", 7, nil)

      assert_error(
        request(
          ctx,
          "a1",
          "POST",
          "/v2/agent/messages/" <> sessionless <> "/replies",
          %{"text" => "No chat"},
          8
        ),
        400,
        "unsupported"
      )
    end
  end

  describe "rendering an agent revision with a v2 attachment" do
    @describetag :revision_attachment_render

    setup ctx do
      sent =
        request(
          ctx,
          "a1",
          "POST",
          "/v2/agent/messages",
          %{
            "sender" => "app:test",
            "session" => @first_session,
            "message" => %{"title" => "Original", "created_at" => 1}
          },
          1
        )

      assert %{"message" => %{"item_id" => id}} = contract(ctx, "AgentWriteResult", sent)
      turn = person_reply(ctx, id, 2)
      staged = upload(ctx, "a1", 3, "revision attachment")
      assert %{"file_id" => handle} = contract(ctx, "FileCreated", staged)

      revised =
        request(
          ctx,
          "a1",
          "PUT",
          "/v2/agent/messages/" <> id,
          %{
            "message" => %{"title" => "Revised", "created_at" => 1},
            "file_ids" => [handle],
            "in_reply_to" => turn
          },
          4,
          [{"if-match", "1"}]
        )

      assert revised.status == 200

      assert %{"message" => %{"files" => [file]}, "entry" => %{"entry_id" => ^turn}} =
               contract(ctx, "AgentWriteResult", revised)

      %{revised_item: id, revision_file: file}
    end

    test "a person reply succeeds after the revision", ctx do
      assert is_binary(person_reply(ctx, ctx.revised_item, 5))
    end

    test "the person SSE backlog includes the revision attachment", ctx do
      # A later, independent item provides a cursor the stream can reach
      # even if the revision entry was dropped.
      forward(ctx, "a2", 5, @other_session)
      store = :sys.get_state(ctx.relay).store
      assert {:ok, latest} = ChangeLog.head(store, "A")

      conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
      {conn, feed} = ClientAPIFeedClient.open_feed(conn, "?after=0")
      {conn, feed} = ClientAPIFeedClient.await_open(conn, feed)
      assert feed.status == 200
      {conn, _feed, changes} = ClientAPIFeedClient.changes_through(conn, feed, latest)
      Mint.HTTP.close(conn)

      entries = for %{event: "entry", data: entry} <- changes, do: entry
      assert_revision_attachment(entries, ctx)
    end

  end

  defp assert_revision_attachment(entries, %{revised_item: id, revision_file: file}) do
    assert Enum.any?(
             entries,
             &match?(
               %{"kind" => "revision", "item_id" => ^id, "request_revision" => 2, "files" => [^file]},
               &1
             )
           )
  end

  describe "agent results, receipts and session end" do
    @describetag :agent_receipts

    test "the message receipt and result require a session and an answer in that order", ctx do
      for {n, session, status, token} <- [
            {1, nil, 400, "unsupported"},
            {2, @first_session, 409, "not_answered"}
          ] do
        id = forward(ctx, "a1", n, session)
        path = "/v2/agent/messages/" <> id

        assert_error(
          request(ctx, "a1", "POST", path <> "/receipt", %{"outcome" => "handed"}, n + 2),
          status,
          token
        )

        assert_error(
          request(ctx, "a1", "POST", path <> "/result", %{"status" => "received"}, n + 4),
          status,
          token
        )
      end
    end

    test "a registered agent answer identifies the author and leaves receipt and result unsupported",
         ctx do
      der = fn name -> TLSFixtures.certificate_der!(ctx.certs, name) end

      for name <- ~w(ga-owner ga-sender ga-agent),
          do: TLSFixtures.make_self_signed_client!(ctx.certs, name)

      {:ok, person} = Relay.operator_bootstrap(ctx.relay, der.("ga-owner"))
      {:ok, sender} = Relay.setup_device_certificate(ctx.relay, person, der.("ga-sender"))
      assert :ok = Relay.setup_sender(ctx.relay, sender, "app:test")
      {:ok, agent} = AttentionServer.DeviceIdentity.from_certificate(der.("ga-agent"))

      assert :ok =
               Relay.setup_agent_fixture(
                 ctx.relay,
                 person,
                 "00000000-0000-4000-8000-0000000000a1",
                 agent,
                 ["app:test"]
               )

      line =
        JSON.encode!(%{
          "v" => 1,
          "type" => "forward",
          "op_id" => op(21),
          "session_handle" => @first_session,
          "message" => %{
            "sender_id" => "app:test",
            "message_id" => "granted-answer",
            "title" => "Granted",
            "created_at" => 21
          }
        }) <> "\n"

      assert {:ok, reply} = Relay.request_line(ctx.relay, sender, line)
      assert {:ok, %{"type" => "ok", "seq" => seq}} = JSON.decode_line(reply)
      id = Resources.item_id(%{accepted_seq: seq})

      assert {:ok, _} =
               Relay.fixture_agent_answer(ctx.relay, agent, %{
                 "type" => "answer",
                 "op_id" => op(22),
                 "sender_id" => "app:test",
                 "message_id" => "granted-answer",
                 "acceptance_seq" => seq,
                 "answer" => "Agent answer"
               })

      path = "/v2/agent/messages/" <> id

      assert %{"message" => %{"terminal" => %{"state" => "answered", "answer_author" => "agent"}}} =
               decode_response(get(ctx, "ga-sender", path))

      # The item is answered, so not_answered does not apply; a receipt and a
      # result follow only a person's answer (contract addendum 8).
      assert_error(
        request(ctx, "ga-sender", "POST", path <> "/receipt", %{"outcome" => "handed"}, 23),
        400,
        "unsupported"
      )

      assert_error(
        request(ctx, "ga-sender", "POST", path <> "/result", %{"status" => "received"}, 24),
        400,
        "unsupported"
      )
    end

    test "answer receipt ensures delivery and a result marks the answer acted", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      item = "/v2/agent/messages/" <> id

      answer =
        request(
          ctx,
          "a2",
          "POST",
          "/v2/items/" <> id <> "/answer",
          %{"request_revision" => 1, "comment" => "Person answer"},
          2
        )

      assert answer.status == 200

      receipt =
        request(
          ctx,
          "a1",
          "POST",
          item <> "/receipt",
          %{"outcome" => "handed", "agent" => "fixture"},
          3
        )

      assert receipt.status == 200

      assert %{
               "status" => "recorded",
               "stage_outcome" => "handed",
               "message" => %{
                 "terminal" => %{"delivery" => %{"delivered" => true, "agent" => "fixture"}}
               }
             } = contract(ctx, "AgentReceiptResult", receipt)

      result = request(ctx, "a1", "POST", item <> "/result", %{"status" => "applied"}, 4)
      assert result.status == 200

      assert %{
               "message" => %{
                 "result" => %{"status" => "applied"},
                 "terminal" => %{"delivery" => %{"acted" => true}}
               },
               "entry" => %{"kind" => "result"}
             } = contract(ctx, "AgentWriteResult", result)

      assert_error(
        request(ctx, "a1", "POST", item <> "/result", %{"status" => "received"}, 5),
        409,
        "already_closed"
      )
    end

    test "chat receipt applies only to the scoped person turn", ctx do
      id = forward(ctx, "a1", 1, @first_session)
      entry = person_reply(ctx, id, 2)
      path = "/v2/agent/messages/" <> id <> "/entries/" <> entry <> "/receipt"
      body = %{"outcome" => "not_handed", "reason" => "Fixture declined"}

      # Any connection of the account can report the handoff of a turn it
      # heard; the receipt is recorded for the conversation's own connection.
      first = request(ctx, "a2", "POST", path, body, 3)
      assert first.status == 200

      assert %{"entry" => %{"delivery" => %{"delivered" => true, "outcome" => "not_handed"}}} =
               contract(ctx, "AgentReceiptResult", first)

      rescued = request(ctx, "a1", "POST", path, %{"outcome" => "handed", "rerouted" => true}, 4)

      assert %{"status" => "recorded", "stage_outcome" => "handed"} =
               contract(ctx, "AgentReceiptResult", rescued)

      already = request(ctx, "a1", "POST", path, body, 5)

      assert %{"status" => "superseded", "stage_outcome" => "handed"} =
               contract(ctx, "AgentReceiptResult", already)
    end

  end

  describe "agent files" do
    @describetag :agent_files

    test "upload handles are scoped, attach to file-only replies, and give distinct download IDs",
         ctx do
      id = forward(ctx, "a1", 1, @first_session)
      characters = "file contents"
      upload = upload(ctx, "a1", 2, characters)
      assert upload.status == 201
      handle = contract(ctx, "FileCreated", upload)["file_id"]
      path = "/v2/files/" <> handle
      assert_error(get(ctx, "a1", path), 404, "not_found")

      :sys.replace_state(ctx.relay, fn state ->
        update_in(state.store.engine.sender_grants, &Map.delete(&1, {"A", ctx.keys["a2"]}))
      end)

      assert_error(request(ctx, "a2", "DELETE", path, %{}, 3), 404, "not_found")

      sent =
        request(
          ctx,
          "a1",
          "POST",
          "/v2/agent/messages/" <> id <> "/replies",
          %{"file_ids" => [handle]},
          4
        )

      assert sent.status == 200

      assert %{"entry" => %{"files" => [%{"file_id" => download}]}} =
               contract(ctx, "AgentWriteResult", sent)

      refute handle == download
      file = get(ctx, "a1", "/v2/files/" <> download)
      assert file.status == 200
      assert file.body == characters
      assert_error(request(ctx, "a1", "DELETE", path, %{}, 5), 409, "already_closed")
    end

    test "shared file idempotency is person scoped across device keys", ctx do
      first = upload(ctx, "a1", 1, "first")
      assert first.status == 201
      assert_error(upload(ctx, "a2", 1, "different"), 409, "idempotency_conflict")
      assert upload(ctx, "b1", 1, "different account").status == 201

      first_id = contract(ctx, "FileCreated", first)["file_id"]
      second = upload(ctx, "a2", 2, "second")
      second_id = contract(ctx, "FileCreated", second)["file_id"]

      assert request(ctx, "a1", "DELETE", "/v2/files/" <> first_id, %{}, 3).status == 204

      assert_error(
        request(ctx, "a2", "DELETE", "/v2/files/" <> second_id, %{}, 3),
        409,
        "idempotency_conflict"
      )

      assert request(ctx, "a2", "DELETE", "/v2/files/" <> second_id, %{}, 4).status == 204
    end

    test "a same-account device can discard a handle staged before ownership tracking", ctx do
      test_pid = self()

      :sys.replace_state(ctx.relay, fn state ->
        alias AttentionServer.ClientAPI.Uploads

        {:ok, dir} = Uploads.dir(state.store)
        path = Path.join(dir, "pre-owner-fixture")
        File.write!(path, "fixture")
        attrs = %{
          name: "legacy.txt",
          content_type: "text/plain",
          size: 7,
          sha256: :crypto.hash(:sha256, "fixture") |> Base.encode16(case: :lower)
        }

        {:ok, handle} = Uploads.stage(state.store, "A", attrs, path)
        send(test_pid, {:pre_owner_handle, handle})
        state
      end)

      assert_receive {:pre_owner_handle, handle}
      path = "/v2/files/" <> handle
      assert_error(request(ctx, "b1", "DELETE", path, %{}, 1), 404, "not_found")
      assert request(ctx, "a2", "DELETE", path, %{}, 1).status == 204
    end

    test "file-use preserves transfer failure, duplicate and conflict outcomes", ctx do
      item_id = forward(ctx, "a1", 1, @first_session)
      item = "/v2/agent/messages/" <> item_id
      handle = contract(ctx, "FileCreated", upload(ctx, "a2", 2, "person attachment"))["file_id"]

      reply =
        request(
          ctx,
          "a2",
          "POST",
          "/v2/items/" <> item_id <> "/replies",
          %{"text" => "File for the agent", "file_ids" => [handle]},
          3
        )

      assert %{"entry" => %{"entry_id" => entry, "files" => [%{"file_id" => file}]}} =
               contract(ctx, "WriteResult", reply)

      turn = item <> "/entries/" <> entry
      path = turn <> "/file-use"
      failed = %{"file_id" => file, "transfer" => "not_transferred", "reason" => "Fixture"}
      assert_error(request(ctx, "a1", "POST", path, failed, 4), 404, "not_found")

      assert request(ctx, "a1", "POST", turn <> "/receipt", %{"outcome" => "handed"}, 5).status ==
               200

      response = request(ctx, "a1", "POST", path, failed, 4)
      assert response.status == 200

      assert %{"file_id" => ^file, "transfer" => "not_transferred"} =
               decode_response(response)

      # The agent's read of the turn lists a transfer report that has no use
      # report beside it, as the person's read below does.
      only_transfer = %{
        "file_id" => file,
        "transfer" => "not_transferred",
        "transfer_reason" => "Fixture"
      }

      assert %{"entry" => %{"delivery" => %{"file_uses" => [^only_transfer]}}} =
               decode_response(response)

      assert [^only_transfer] = agent_file_uses(ctx, item, entry)

      assert %{"duplicate" => true} =
               decode_response(request(ctx, "a1", "POST", path, failed, 6))

      # The person's feed carries the agent's report on the turn.
      assert %{"rev" => before_use, "changes" => changes} =
               decode_response(get(ctx, "a2", "/v2/changes?after=0"))

      assert [%{"file_id" => ^file, "transfer" => "not_transferred", "transfer_reason" => "Fixture"}] =
               person_file_uses(changes, entry)

      usable = request(ctx, "a1", "POST", path, %{"file_id" => file, "use" => "used"}, 7)
      assert usable.status == 200

      # The use report alone advances the person entry: it syncs as a new revision.
      assert %{"changes" => changes} =
               decode_response(get(ctx, "a2", "/v2/changes?after=#{before_use}"))

      assert [%{"file_id" => ^file, "transfer" => "not_transferred", "use" => "used"} = use] =
               person_file_uses(changes, entry)

      refute Map.has_key?(use, "use_reason")

      assert %{"entries" => entries} =
               decode_response(get(ctx, "a2", "/v2/items/" <> item_id <> "/entries"))

      assert %{"delivery" => %{"file_uses" => [%{"use" => "used"}]}} =
               Enum.find(entries, &(&1["entry_id"] == entry))

      assert %{
               "use" => "used",
               "entry" => %{
                 "delivery" => %{
                   "file_uses" => [
                     %{"file_id" => ^file, "transfer" => "not_transferred", "use" => "used"}
                   ]
                 }
               }
             } = decode_response(usable)

      conflict = %{"file_id" => file, "transfer" => "transferred", "use" => "used"}
      assert_error(request(ctx, "a1", "POST", path, conflict, 8), 409, "already_closed")

      # A report of use alone, on a later turn, is listed on both reads too.
      handle = contract(ctx, "FileCreated", upload(ctx, "a2", 9, "second attachment"))["file_id"]

      reply =
        request(
          ctx,
          "a2",
          "POST",
          "/v2/items/" <> item_id <> "/replies",
          %{"text" => "Another file", "file_ids" => [handle]},
          10
        )

      assert %{"entry" => %{"entry_id" => later, "files" => [%{"file_id" => second}]}} =
               contract(ctx, "WriteResult", reply)

      turn = item <> "/entries/" <> later

      assert request(ctx, "a1", "POST", turn <> "/receipt", %{"outcome" => "handed"}, 11).status ==
               200

      alone =
        request(ctx, "a1", "POST", turn <> "/file-use", %{"file_id" => second, "use" => "used"}, 12)

      assert alone.status == 200
      only_use = %{"file_id" => second, "use" => "used"}

      assert %{"use" => "used", "entry" => %{"delivery" => %{"file_uses" => [^only_use]}}} =
               decode_response(alone)

      assert [^only_use] = agent_file_uses(ctx, item, later)

      assert %{"entries" => entries} =
               decode_response(get(ctx, "a2", "/v2/items/" <> item_id <> "/entries"))

      assert %{"delivery" => %{"file_uses" => [^only_use]}} =
               Enum.find(entries, &(&1["entry_id"] == later))
    end

    test "the uploader can delete an unattached upload, including idempotent retry", ctx do
      assert %{"file_id" => handle} =
               contract(ctx, "FileCreated", upload(ctx, "a1", 1, "discard"))

      path = "/v2/files/" <> handle
      first = request(ctx, "a1", "DELETE", path, %{}, 2)
      assert first.status == 204
      assert first.body == ""
      replay = request(ctx, "a1", "DELETE", path, %{}, 2)
      assert replay.status == 204

      assert List.keyfind(replay.headers, "idempotent-replayed", 0) ==
               {"idempotent-replayed", "true"}

      assert_error(request(ctx, "a1", "DELETE", path, %{}, 3), 404, "not_found")
    end
  end

  # Two staged files with the same bytes under one name attach as one upload
  # twice. Today's refusal names no field, and no message is sent.
  test "a send naming two staged files under one name is refused", ctx do
    handles =
      for n <- [1, 2] do
        assert %{"file_id" => handle} =
                 contract(ctx, "FileCreated", upload(ctx, "a1", n, "same bytes"))

        handle
      end

    refute Enum.at(handles, 0) == Enum.at(handles, 1)

    body = %{
      "sender" => "app:test",
      "session" => @first_session,
      "message" => %{"title" => "Twins", "created_at" => 1},
      "file_ids" => handles
    }

    refused = request(ctx, "a1", "POST", "/v2/agent/messages", body, 3)
    assert refused.status == 400
    assert {:ok, %{"error" => "invalid_field"} = error} = JSON.decode_line(refused.body <> "\n")
    refute Map.has_key?(error, "field")
    assert :sys.get_state(ctx.relay).store.engine.messages == %{}
  end

  defp upload(ctx, name, n, data) do
    headers = [
      {"content-type", "text/plain"},
      {"content-length", Integer.to_string(byte_size(data))},
      {"content-disposition", "attachment; filename*=UTF-8''fixture.txt"},
      {"idempotency-key", op(n)}
    ]

    conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, name)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/v2/files", headers, data)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  for {scenario, opened, kind} <- [
        {:unopened, false, "unseen_interval_elapsed"},
        {:opened, true, "soft_bounce"},
        {:ended, true, "soft_bounce"},
        {:moot, true, "soft_bounce"},
        {:chat_moot, true, "soft_bounce"},
        {:late_open, false, "unseen_interval_elapsed"}
      ] do
    @tag :agent_advisory
    test "lists the #{kind} advisory for #{scenario}", ctx do
      alias AttentionServer.{BounceDecision, BouncePolicy, Store}

      :sys.replace_state(ctx.relay, fn state ->
        at = state.clock.()
        levels = [%{"name" => "Urgent", "lower_bound" => 0, "bounce_after_days" => 0.5}]
        {:ok, normalized} = BouncePolicy.normalize_levels(levels)

        {:ok, configured, _} =
          BounceDecision.configure_levels(state.store.engine, "A", normalized, at)

        {:ok, store} =
          Store.commit(state.store, configured, %{
            person: "A",
            actor: "fixture",
            action: "configure_fixture"
          })

        %{state | store: store, clock: fn -> 1_795_507_200_000 end}
      end)

      sent =
        request(
          ctx,
          "a1",
          "POST",
          "/v2/agent/messages",
          %{
            "sender" => "app:test",
            "session" => @first_session,
            "message" => %{
              "title" => "Needs attention",
              "created_at" => 1,
              "message_type" => "fyi",
              "default" => %{
                "value" => %{"acknowledgment" => "seen"},
                "at" => 1_795_507_200_000 + 86_400_000
              },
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
          },
          1
        )

      assert sent.status == 200
      id = contract(ctx, "AgentSendResult", sent)["message"]["item_id"]
      state = :sys.get_state(ctx.relay)
      {:ok, {person, sender, message_id} = key} = Resources.item_key(state.store.engine, "A", id)
      at = state.store.engine.messages[key].accepted_at

      assert BounceDecision.next_deadline(state.store.engine) == at + 43_200_000
      assert is_reference(state.bounce_deadline_timer)

      # The settings fixture commits directly, outside Relay's rank publication.
      send(ctx.relay, :retry_client_ranks)
      :sys.get_state(ctx.relay)

      if unquote(scenario) == :unopened do
        response =
          request(ctx, "a1", "POST", "/v2/agent/messages/#{id}/replies", %{"text" => "Context"}, 19)

        assert response.status == 200, response.body
        assert %{"entries" => [_ | _]} =
                 decode_response(get(ctx, "a2", "/v2/items/#{id}/entries"))

        assert :sys.get_state(ctx.relay).store.engine.open_default_index[key] == at + 86_400_000
      end

      {:ok, before_due} =
        AgentChangeLog.head(:sys.get_state(ctx.relay).store, {person, ctx.keys["a1"]})

      assert %{"rev" => person_before_due, "items" => [before_item]} =
               decode_response(get(ctx, "a2", "/v2/inbox"))

      assert before_item["rank"]["section"] == "current"
      refute Map.has_key?(before_item, "bounced")

      open = %{
        "type" => "message_open",
        "op_id" => op(2),
        "sender_id" => sender,
        "message_id" => message_id,
        "request_revision" => 1
      }

      case unquote(scenario) do
        :late_open ->
          forward(ctx, "a2", 20, @other_session)
          :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> at + 43_198_000 end})

          # Opening another item arms the Relay's real timer for the pending FYI.
          assert %{"opened" => true} =
                   frame(ctx, "a1", %{
                     "type" => "message_open",
                     "op_id" => op(21),
                     "sender_id" => "app:test",
                     "message_id" => "item-20",
                     "request_revision" => 1
                   })

          state = :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> at + 43_200_001 end})
          timer = state.bounce_deadline_timer
          due = {:bounce_due, state.bounce_deadline_generation}
          request = {:request_line, ctx.keys["a2"], JSON.encode!(Map.put(open, "v", 1)) <> "\n"}

          :ok = :sys.suspend(ctx.relay)

          request_id =
            try do
              request_id = :gen_server.send_request(ctx.relay, request)
              remaining = Process.read_timer(timer)
              assert is_integer(remaining)
              Process.sleep(remaining + 50)

              {:messages, queued} = Process.info(ctx.relay, :messages)
              open_index = Enum.find_index(queued, &match?({:"$gen_call", _, ^request}, &1))
              timer_index = Enum.find_index(queued, &(&1 == due))
              assert is_integer(open_index) and is_integer(timer_index) and open_index < timer_index
              request_id
            after
              :ok = :sys.resume(ctx.relay)
            end

          assert {:reply, {:ok, reply}} = :gen_server.wait_response(request_id, 1_000)
          assert {:ok, %{"opened" => true}} = JSON.decode_line(reply)
          # A call after the queued timer must still reach the original Relay.
          assert %{bounce_deadline_timer: nil} = :sys.get_state(ctx.relay)

        _ ->
          if unquote(opened), do: assert(%{"opened" => true} = frame(ctx, "a2", open))
      end

      if unquote(scenario) == :ended do
        path = "/v2/agent/sessions/#{@first_session}/end"
        assert request(ctx, "a1", "POST", path, %{}, 10).status == 403
      end

      due = at + 43_200_001
      state = :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> due end})
      send(ctx.relay, {:bounce_due, state.bounce_deadline_generation})
      :sys.get_state(ctx.relay)

      case unquote(scenario) do
        :opened ->
          assert %{"items" => [%{"rank" => %{"section" => "current"}} = item],
                   "counts" => %{"unresolved" => 1}} = decode_response(get(ctx, "a2", "/v2/inbox"))

          refute Map.has_key?(item, "bounced")

        :unopened ->
          path = "/v2/items/#{id}"
          assert %{"items" => [], "counts" => %{"unresolved" => 0}} =
                   decode_response(get(ctx, "a2", "/v2/inbox"))

          assert %{"items" => []} = decode_response(get(ctx, "a2", "/v2/search?q=Needs"))

          for suffix <- ["", "/revisions/1", "/entries"] do
            assert_error(get(ctx, "a2", path <> suffix), 404, "not_found")
          end

          for {answer, n} <- [{%{"choice" => "seen"}, 40}, {%{}, 41}] do
            response =
              request(ctx, "a2", "POST", path <> "/answer", Map.put(answer, "request_revision", 1), n)

            assert_error(response, 404, "not_found")
          end

          assert %{"changes" => changes} =
                   decode_response(get(ctx, "a2", "/v2/changes?after=#{person_before_due}"))

          assert Enum.any?(changes, &match?(%{"kind" => "item_removed", "data" => %{"item_id" => ^id}}, &1))
          assert Enum.any?(changes, &match?(%{"kind" => "counts", "data" => %{"unresolved" => 0}}, &1))

          assert %{"changes" => replay} = decode_response(get(ctx, "a2", "/v2/changes?after=0"))
          refute Enum.any?(replay, fn change ->
            change["kind"] in ["item", "entry"] and change["data"]["item_id"] == id
          end)

        _ ->
          :ok
      end

      assert %{
               "messages" => [
                 %{
                   "item_id" => ^id,
                   "rev" => message_rev,
                   "advisories" => [
                     %{
                       "advisory_id" => advisory_id,
                       "advisory_type" => unquote(kind),
                       "delivered" => false
                     } = advisory
                   ]
                 }
               ]
             } = decode_response(get(ctx, "a1", "/v2/agent/messages"))

      assert %{"message" => %{"advisories" => [open_advisory]} = agent_item} =
               decode_response(get(ctx, "a1", "/v2/agent/messages/#{id}"))

      assert is_nil(agent_item["terminal"])
      refute open_advisory["moot"] == true

      assert ClientAPISchema.errors(ctx.defs, "AgentAdvisory", advisory) == []

      if unquote(scenario) == :late_open do
        assert before_due > 0
        assert advisory["decided_at_rev"] == before_due
      end

      assert %{"changes" => changes, "rev" => cursor} =
               decode_response(get(ctx, "a1", "/v2/agent/changes?after=0"))

      assert Enum.any?(changes, fn
               %{"kind" => "advisory", "data" => %{"item_id" => ^id, "advisory" => notice}} ->
                 notice["advisory_id"] == advisory_id and
                   notice["advisory_type"] == unquote(kind) and
                   notice["evaluated_at_ms"] == at + 43_200_001

               _ ->
                 false
             end)

      if unquote(scenario) == :ended do
        assert %{"message" => message} = decode_response(get(ctx, "a1", "/v2/agent/messages/" <> id))
        refute message["availability"]
      end

      path = "/v2/agent/messages/" <> id <> "/advisories/ack"
      body = %{"advisory_id" => advisory_id}
      assert_error(request(ctx, "a2", "POST", path, body, 2), 404, "not_found")

      case unquote(scenario) do
        :chat_moot ->
          person_reply(ctx, id, 9)

          assert %{
                   "message" => %{
                     "rev" => after_chat,
                     "advisories" => [%{"advisory_id" => ^advisory_id, "moot" => true}]
                   }
                 } = decode_response(get(ctx, "a1", "/v2/agent/messages/" <> id))

          assert after_chat > message_rev

          for filter <- ["", "&session=#{@first_session}"] do
            assert %{"changes" => updates} =
                     decode_response(get(ctx, "a1", "/v2/agent/changes?after=#{cursor}" <> filter))

            assert Enum.any?(updates, fn
                     %{"kind" => "advisory", "data" => %{"advisory" => updated}} ->
                       updated["advisory_id"] == advisory_id and updated["moot"] == true

                     _ ->
                       false
                   end)
          end

        :moot ->
          assert %{"seq" => _} =
                   frame(ctx, "a2", %{
                     "type" => "answer",
                     "op_id" => op(9),
                     "sender_id" => sender,
                     "message_id" => message_id,
                     "answer" => %{"acknowledgment" => "seen"},
                     "request_revision" => 1
                   })

          assert %{"messages" => [%{"advisories" => [notice]}]} =
                   decode_response(get(ctx, "a1", "/v2/agent/messages"))

          assert %{"advisory_id" => ^advisory_id, "moot" => true, "delivered" => false} = notice

          assert %{"changes" => updates} =
                   decode_response(get(ctx, "a1", "/v2/agent/changes?after=#{cursor}"))

          assert Enum.any?(updates, fn
                   %{"kind" => "advisory", "data" => %{"advisory" => updated}} ->
                     updated["advisory_id"] == advisory_id and updated["moot"] == true

                   _ ->
                     false
                 end)

          assert %{"advisory_id" => ^advisory_id, "moot" => true, "delivered" => false} =
                   contract(
                     ctx,
                     "AgentAdvisoryAckResult",
                     request(ctx, "a1", "POST", path, body, 2)
                   )

        _ ->
          {:ok, person_rev} = ChangeLog.head(:sys.get_state(ctx.relay).store, person)
          first = request(ctx, "a1", "POST", path, body, 2)
          assert {:ok, ^person_rev} = ChangeLog.head(:sys.get_state(ctx.relay).store, person)
          assert first.status == 200

          assert %{"delivered" => true, "already_delivered" => false} =
                   contract(ctx, "AgentAdvisoryAckResult", first)

          assert %{"already_delivered" => true} =
                   contract(
                     ctx,
                     "AgentAdvisoryAckResult",
                     request(ctx, "a1", "POST", path, body, 3)
                   )
      end

      if unquote(scenario) == :unopened do
        agent_path = "/v2/agent/messages/#{id}"
        engine = :sys.get_state(ctx.relay).store.engine
        refute Map.has_key?(engine.open_default_index, key)
        assert AttentionServer.Engine.sweep_due_defaults(engine, at + 86_400_001) == engine

        assert_error(
          request(ctx, "a1", "POST", agent_path <> "/replies", %{"text" => "Follow-up"}, 30),
          409,
          "already_closed"
        )

        for {message, n} <- [
              {%{"title" => "Revision", "created_at" => 1}, 31},
              {%{"title" => "Progress", "created_at" => 1, "message_type" => "progress"}, 32}
            ] do
          assert_error(
            request(ctx, "a1", "PUT", agent_path, %{"message" => message}, n, [{"if-match", "1"}]),
            409,
            "already_closed"
          )
        end

        assert request(ctx, "a1", "POST", agent_path <> "/retract", %{}, 33).status == 200
        assert %{"message" => %{"terminal" => %{"state" => "retracted"}}} =
                 decode_response(get(ctx, "a1", agent_path))

        assert_error(get(ctx, "a2", "/v2/items/#{id}"), 404, "not_found")

        assert %{"changes" => replay} = decode_response(get(ctx, "a2", "/v2/changes?after=0"))

        refute Enum.any?(replay, fn change ->
          change["kind"] in ["item", "entry"] and change["data"]["item_id"] == id
        end)
      end
    end
  end

  defp normalize_delivery_replay(change) do
    change
    |> Map.delete("rev")
    |> update_in(["data"], &Map.delete(&1, "rev"))
    |> update_in(["data", "delivery"], &Map.delete(&1, "delivered"))
  end

  defp person_chat(ctx, path, id) do
    %{"entries" => entries} = decode_response(get(ctx, "a2", path))
    Enum.find(entries, &(&1["entry_id"] == id))
  end

  for opened? <- [false, true] do
    @tag :agent_advisory
    test "settling a message prevents a bounce (opened: #{opened?})", ctx do
      alias AttentionServer.{BounceDecision, Store}

      accepted = 1_795_507_200_000
      close_at = accepted + 1_000
      due = accepted + 43_200_000
      :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> accepted end})

      items =
        for {stop, n} <-
              Enum.with_index(~w(answer no_comment seen retract supersede expiry default), 1) do
          message = %{
            "sender_id" => "app:test",
            "message_id" => stop,
            "title" => "Stop by #{stop}",
            "created_at" => accepted,
            "message_type" => if(stop == "seen", do: "fyi", else: "request")
          }

          message =
            case stop do
              "seen" ->
                Map.put(message, "answer_ui", %{
                  "schema" => "attention-client.actions/1",
                  "actions" => [
                    %{
                      "id" => "seen",
                      "label" => "Seen",
                      "kind" => "value",
                      "value" => %{"acknowledgment" => "seen"}
                    }
                  ]
                })

              "default" ->
                Map.merge(message, %{
                  "answer_ui" => %{
                    "schema" => "attention-client.actions/1",
                    "actions" => [
                      %{
                        "id" => "approve",
                        "label" => "Approve",
                        "kind" => "value",
                        "value" => "approved"
                      }
                    ]
                  },
                  "default" => %{"value" => "approved", "at" => close_at}
                })

              _ ->
                Map.put(message, "answer_ui", %{
                  "schema" => "attention-client.actions/1",
                  "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
                })
            end

          assert %{"seq" => seq} =
                   frame(ctx, "a1", %{
                     "type" => "forward",
                     "op_id" => op(n),
                     "session_handle" => @first_session,
                     "message" => message
                   })

          {stop, n, Resources.item_id(%{accepted_seq: seq})}
        end

      :sys.replace_state(ctx.relay, fn state ->
        scores =
          for {stop, _, _} <- items,
              do: %{"sender_id" => "app:test", "message_id" => stop, "score" => 0.9}

        engine = BounceDecision.record_scores(state.store.engine, "A", scores, accepted)
        assert BounceDecision.next_deadline(engine) == due

        {:ok, store} =
          Store.commit(state.store, engine, %{person: "A", actor: "fixture", action: "score"})

        %{state | store: store}
      end)

      send(ctx.relay, :retry_client_ranks)
      :sys.get_state(ctx.relay)

      for {stop, n, id} <- items do
        if unquote(opened?) do
          assert request(ctx, "a2", "POST", "/v2/items/#{id}/seen", %{}, n + 10).status == 200
        end

        case stop do
          "retract" ->
            path = "/v2/agent/messages/#{id}/retract"
            assert request(ctx, "a1", "POST", path, %{}, n + 20).status == 200

          "supersede" ->
            frame(ctx, "a1", %{
              "type" => "forward",
              "op_id" => op(n + 20),
              "session_handle" => @first_session,
              "message" => %{
                "sender_id" => "app:test",
                "message_id" => "replacement",
                "title" => "Replacement",
                "created_at" => accepted,
                "supersedes" => [stop]
              }
            })

          "expiry" ->
            frame(ctx, "a1", %{
              "type" => "lifecycle",
              "op_id" => op(n + 20),
              "sender_id" => "app:test",
              "message_id" => stop,
              "state" => "expired",
              "at" => accepted
            })

          "default" ->
            :ok

          _ ->
            answer =
              case stop do
                "answer" -> %{"comment" => "My answer"}
                "seen" -> %{"choice" => "seen"}
                "no_comment" -> %{}
              end

            path = "/v2/items/#{id}/answer"
            body = Map.put(answer, "request_revision", 1)
            response = request(ctx, "a2", "POST", path, body, n + 20)
            assert response.status == 200, "#{stop}: #{response.body}"
        end
      end

      state = :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> close_at end})
      send(ctx.relay, {:default_sweep, state.default_timer_generation})
      state = :sys.replace_state(ctx.relay, &%{&1 | clock: fn -> due end})
      send(ctx.relay, {:bounce_due, state.bounce_deadline_generation})

      engine = :sys.get_state(ctx.relay).store.engine
      assert BounceDecision.next_deadline(engine) == nil
      assert engine.advisory_feeds == %{}

      for {stop, _, id} <- items do
        assert {:ok, key} = Resources.item_key(engine, "A", id)
        record = engine.messages[key]
        assert %{} = record.terminal
        assert Map.get(record, "item_advisories", %{}) == %{}
        refute Map.has_key?(record, "full_bounced_at_ms")

        assert get_in(engine.bounce_revisions, [key, :revisions, 1, :selection, "reason"]) ==
                 "terminal"

        if stop == "default", do: assert(record.terminal.by == "default")
      end
    end
  end

  defmodule DroppingStream do
    def send_chunked({test, _} = adapter, 200, _headers) do
      send(test, :stream_opened)
      {:ok, "", adapter}
    end

    def chunk({test, text}, data) do
      if String.contains?(IO.iodata_to_binary(data), text) do
        send(test, :stream_write_dropped)
        {:error, :closed}
      else
        :ok
      end
    end
  end

  defp open_dropping_stream(ctx, cursor, text) do
    test = self()

    stream =
      Task.async(fn ->
        path = "/v2/agent/changes?session=#{@first_session}&after=#{cursor}"

        conn =
          :get
          |> Plug.Test.conn(path)
          |> Plug.Conn.put_req_header("accept", "text/event-stream")
          |> Plug.Conn.put_req_header("harklight-ack2", "false")

        stream_ctx = %Context{
          principal: %{kind: :device, person: "A", key: ctx.keys["a1"]},
          relay: ctx.relay,
          request_id: "dropping-agent-feed"
        }

        AgentFeed.changes(%{conn | adapter: {DroppingStream, {test, text}}}, stream_ctx)
      end)

    assert_receive :stream_opened, 2_000
    stream
  end

  defp next_delivery_page(ctx, path, page, headers) do
    page_path = path <> "&page=" <> URI.encode_www_form(page)
    response = get(ctx, "a1", page_path, headers)
    assert response.status == 200

    case decode_response(response) do
      %{"changes" => [], "next_page" => next} -> next_delivery_page(ctx, path, next, headers)
      body -> {page_path, body}
    end
  end

  test "identical person replies correlate on live and replayed SSE before the POST results", ctx do
    item = forward(ctx, "a1", 90, @first_session)
    path = "/v2/items/#{item}"
    cursor = decode_response(get(ctx, "a2", "/v2/inbox"))["rev"]
    query = "?after=#{cursor}"

    feed_conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
    {feed_conn, feed} = ClientAPIFeedClient.open_feed(feed_conn, query)
    {feed_conn, feed} = ClientAPIFeedClient.await_open(feed_conn, feed)
    assert feed.status == 200

    body = %{"text" => "Same prompt"}
    keys = [op(91), op(92)]
    pending =
      for key <- keys do
        conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
        headers = [{"content-type", "application/json"}, {"idempotency-key", key}]
        assert {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", path <> "/replies", headers, JSON.encode!(body))
        {conn, ref}
      end

    {feed_conn, _feed, streamed} = ClientAPIFeedClient.reply_entries(feed_conn, feed, 2)
    Mint.HTTP.close(feed_conn)
    assert MapSet.new(Enum.map(streamed, & &1["client_operation_id"])) == MapSet.new(keys)
    entries = decode_response(get(ctx, "a2", path <> "/entries"))["entries"]
    assert MapSet.new(streamed) == MapSet.new(entries)

    for {{conn, ref}, key} <- Enum.zip(pending, keys) do
      {conn, response} = ClientAPIFeedClient.collect(conn, ref)
      Mint.HTTP.close(conn)
      assert %{"entry" => %{"client_operation_id" => ^key} = entry} =
               contract(ctx, "WriteResult", response)
      assert entry in streamed
    end

    reconnected = ClientAPIFeedClient.connect(ctx.port, ctx.certs, "a2")
    {reconnected, replay_feed} = ClientAPIFeedClient.open_feed(reconnected, query)
    {reconnected, _, replayed} = ClientAPIFeedClient.reply_entries(reconnected, replay_feed, 2)
    Mint.HTTP.close(reconnected)
    assert replayed == streamed

    batch = decode_response(get(ctx, "a2", "/v2/changes" <> query))
    assert (for %{"kind" => "entry", "data" => %{"kind" => "reply"} = entry} <- batch["changes"], do: entry) == streamed

    sibling = decode_response(get(ctx, "a1", path <> "/entries"))["entries"]
    assert sibling == Enum.map(entries, &Map.delete(&1, "client_operation_id"))
    agent = decode_response(get(ctx, "a1", "/v2/agent/messages/#{item}/entries"))["entries"]
    refute Enum.any?(agent, &Map.has_key?(&1, "client_operation_id"))

    retry = request(ctx, "a2", "POST", path <> "/replies", body, 91)
    assert {"idempotent-replayed", "true"} in retry.headers
    assert %{"entry" => %{"client_operation_id" => key}} = decode_response(retry)
    assert key == op(91)
    assert decode_response(get(ctx, "a2", path <> "/entries"))["entries"] == entries

    assert :ok = stop_supervised(Server)
    server = start_supervised!({Server, ctx.server_opts})
    restarted = %{ctx | port: Server.port(server)}
    assert decode_response(get(restarted, "a2", path <> "/entries"))["entries"] == entries
    assert_error(request(restarted, "a2", "POST", path <> "/replies", %{"text" => "Different"}, 91),
      409, "idempotency_conflict")
  end

  defp person_reply(ctx, id, n) do
    path = "/v2/items/" <> id <> "/replies"
    response = request(ctx, "a2", "POST", path, %{"text" => "Person turn"}, n)
    assert response.status == 200
    contract(ctx, "WriteResult", response)["entry"]["entry_id"]
  end

  defp assert_error(response, status, token) do
    assert response.status == status
    assert {:ok, %{"error" => ^token}} = JSON.decode_line(response.body <> "\n")
  end

  defp request(ctx, name, method, path, body, n, extra_headers \\ []) do
    headers = [{"content-type", "application/json"}, {"idempotency-key", op(n)} | extra_headers]
    conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, name)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, JSON.encode!(body))
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp forward(ctx, name, n, session) do
    %{"seq" => seq} =
      frame(ctx, name, %{
        "type" => "forward",
        "op_id" => op(n),
        "session_handle" => session,
        "message" => %{
          "sender_id" => "app:test",
          "message_id" => "item-#{n}",
          "title" => "Message #{n}",
          "created_at" => n
        }
      })

    Resources.item_id(%{accepted_seq: seq})
  end

  defp frame(ctx, name, payload) do
    line = JSON.encode!(Map.put(payload, "v", 1)) <> "\n"
    assert {:ok, response} = Relay.request_line(ctx.relay, ctx.keys[name], line)
    assert {:ok, %{"type" => "ok"} = decoded} = JSON.decode_line(response)
    decoded
  end

  defp op(n), do: "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp get(ctx, name, path, headers \\ []) do
    conn = ClientAPIFeedClient.connect(ctx.port, ctx.certs, name)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp decode_response(response) do
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    body
  end

  defp contract(ctx, schema, response) do
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    assert ClientAPISchema.errors(ctx.defs, schema, body) == []
    body
  end
end
