defmodule AttentionServer.ParkedChatsTest do
  use ExUnit.Case, async: false

  # Two Relays start from copies of one saved store. One parks every chat; the
  # other never does. Whatever is then read from or written to them must come
  # out the same, and so must what each has saved at the end.

  alias AttentionServer.{
    AgentAPIInProcess,
    JSON,
    LargeData,
    ParkedChats,
    ParkedFeeds,
    Relay,
    Store
  }
  alias AttentionServer.ClientAPI.{FeedStep, Reads, Writes}
  alias Exqlite.Sqlite3

  @handle "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @chats ~w(read unread open result)

  setup do
    root = Path.join(System.tmp_dir!(), "harklight-parked-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "plain"))
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp start(dir, options \\ []) do
    assert {:ok, relay} =
             Relay.start_link([store_path: Path.join(dir, "state.sqlite3")] ++ options)

    relay
  end

  # Runs the Relay's park step now and waits for it.
  defp park_step(relay) do
    send(relay, :park_closed_chats)
    _ = :sys.get_state(relay)
    :ok
  end

  defp op(n), do: "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp request(relay, key, frame) do
    assert {:ok, line} =
             Relay.request_line(relay, key, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")

    assert {:ok, response} = JSON.decode_line(line)
    response
  end

  defp forward(relay, id, n) do
    request(relay, "origin", %{
      "type" => "forward",
      "op_id" => op(n),
      "session_handle" => @handle,
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => id,
        "created_at" => n,
        "title" => "Question #{id}"
      }
    })
  end

  defp discussion(relay, id, n, text) do
    request(relay, "reader", %{
      "type" => "discussion",
      "op_id" => op(n),
      "sender_id" => "app:test",
      "message_id" => id,
      "request_revision" => 1,
      "text" => text
    })
  end

  defp reply(relay, id, n, to, text) do
    request(relay, "origin", %{
      "type" => "conversation_reply",
      "op_id" => op(n),
      "sender_id" => "app:test",
      "message_id" => id,
      "in_reply_to" => to,
      "request_revision" => 1,
      "text" => text
    })
  end

  defp answer(relay, id, n) do
    request(relay, "reader", %{
      "type" => "answer",
      "op_id" => op(n),
      "sender_id" => "app:test",
      "message_id" => id,
      "request_revision" => 1,
      "answer" => "Yes"
    })
  end

  defp read_through(relay, id, n, seq) do
    request(relay, "reader", %{
      "type" => "conversation_read",
      "op_id" => op(n),
      "sender_id" => "app:test",
      "message_id" => id,
      "read_through_conversation_seq" => seq
    })
  end

  # Four chats: closed and read, closed with an unread reply, still open, and
  # closed with nothing but the person's own entry.
  defp build(relay) do
    assert :ok = Relay.setup_person(relay, "A")
    assert :ok = Relay.setup_device(relay, "A", "origin")
    assert :ok = Relay.setup_device(relay, "A", "reader")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")

    for {id, n} <- Enum.with_index(@chats ++ ["quiet"], 1) do
      assert %{"type" => "ok"} = forward(relay, id, n)
    end

    turns =
      for {id, n} <- Enum.with_index(@chats, 1), into: %{} do
        assert %{"type" => "ok", "event_id" => event} = discussion(relay, id, 10 * n, "Before")
        {id, String.to_integer(event)}
      end

    for {id, n} <- [{"read", 1}, {"unread", 2}, {"open", 3}] do
      assert %{"type" => "ok"} = reply(relay, id, 10 * n + 1, turns[id], "First reply")
      assert %{"type" => "ok"} = reply(relay, id, 10 * n + 2, turns[id], "Second reply")
    end

    for {id, n} <- [{"read", 51}, {"unread", 52}, {"result", 53}, {"quiet", 54}] do
      assert %{"type" => "ok"} = answer(relay, id, n)
    end

    newest = newest_reply(relay, "read")
    assert %{"type" => "ok"} = read_through(relay, "read", 60, newest)
    turns
  end

  defp engine(relay), do: :sys.get_state(relay).store.engine

  defp newest_reply(relay, id) do
    engine(relay).route_b_index.conversation_summary_by_item[{"A", "app:test", id}].latest_origin_reply_seq
  end

  defp park_every_chat(relay) do
    :sys.replace_state(relay, fn state ->
      engine = state.store.engine

      parked =
        engine.route_b_index.conversations_by_item
        |> Map.keys()
        |> Enum.reduce(engine, &ParkedChats.park(&2, &1))

      put_in(state.store.engine, parked)
    end)

    :ok
  end

  defp parked(relay), do: relay |> engine() |> ParkedChats.chats() |> Map.keys() |> Enum.sort()

  # Moves every item's agent-feed entries out of memory as well.
  defp park_every_feed(relay) do
    :sys.replace_state(relay, fn state ->
      engine = state.store.engine
      put_in(state.store.engine, ParkedFeeds.park(engine, Map.keys(engine.messages)))
    end)

    :ok
  end

  defp feed_parked(relay),
    do: relay |> engine() |> ParkedFeeds.items() |> Map.keys() |> Enum.sort()

  defp feed_entries(relay) do
    for {_scope, feed} <- engine(relay).origin_feeds, reduce: 0 do
      sum -> sum + map_size(feed.entries)
    end
  end

  # The person's entries among an agent's changes.
  defp person_turns(changes) do
    for %{"kind" => "entry", "data" => %{"author" => "person"} = entry} <- changes,
        do: Map.take(entry, ["item_id", "entry_id"])
  end

  # The agent reports each of these entries as handed over.
  defp hand_over(relay, turns, n) do
    for {%{"item_id" => item, "entry_id" => entry}, index} <- Enum.with_index(turns) do
      target = %{item_id: item, entry_id: entry}

      assert {:ok, 200, %{"status" => "recorded"}, false} =
               AgentAPIInProcess.write(
                 relay,
                 "A",
                 "origin",
                 :chat_receipt,
                 target,
                 %{"outcome" => "handed"},
                 op(n + index)
               )
    end

    turns
  end

  # The engine after a full load and one park step with no waiting time.
  defp parked_after_load(relay) do
    loaded = engine(relay)

    loaded
    |> ParkedChats.due(AttentionServer.Clock.now_ms(), 0)
    |> Enum.reduce(loaded, &ParkedChats.park(&2, &1))
  end

  # What a start that leaves chats parked has to arrive at without their entries.
  defp parked_state(engine) do
    {ParkedChats.chats(engine), engine.conversation_events,
     engine.route_b_index.conversation_summary_by_item, engine.bounce_discussed_messages}
  end

  defp stored_files(dir),
    do: dir |> Path.join("state.sqlite3.uploads") |> File.ls!() |> Enum.sort()

  defp reference_rows(dir) do
    assert {:ok, db} = Sqlite3.open(Path.join(dir, "state.sqlite3"))

    assert {:ok, stmt} =
             Sqlite3.prepare(
               db,
               "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs ORDER BY path"
             )

    assert {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    assert :ok = Sqlite3.release(db, stmt)
    assert :ok = Sqlite3.close(db)
    rows
  end

  defp holds?(%LargeData.Ref{} = ref, text), do: LargeData.read!(ref) == text

  defp holds?(%{} = map, text) when not is_struct(map),
    do: Enum.any?(Map.values(map), &holds?(&1, text))

  defp holds?(list, text) when is_list(list), do: Enum.any?(list, &holds?(&1, text))
  defp holds?(tuple, text) when is_tuple(tuple), do: holds?(Tuple.to_list(tuple), text)
  defp holds?(value, text), do: value == text

  defp key(id), do: {"A", "app:test", id}

  defp item_id(relay, id), do: AgentAPIInProcess.item_id(relay, "A", "app:test", id)

  # Everything a person and the agent can read, without the wall-clock times
  # that differ between two Relays.
  defp views(relay) do
    principal = %{person: "A", kind: :device, key: "reader"}
    assert {:ok, inbox} = Reads.inbox(relay, "reader")

    items =
      for id <- @chats ++ ["quiet"] do
        item = item_id(relay, id)
        assert {:ok, person_item} = Reads.item(relay, "reader", item)
        assert {:ok, person_entries} = Reads.entries(relay, "reader", item)
        assert {:ok, agent_message} = AgentAPIInProcess.message(relay, "A", "origin", item)
        assert {:ok, agent_entries} = AgentAPIInProcess.entries(relay, "A", "origin", item)
        {id, person_item, person_entries, agent_message, agent_entries}
      end

    assert {:ok, changes, more, position} = FeedStep.read(relay, principal, 0, 1_000)
    timeless({inbox, items, changes, more, position})
  end

  defp timeless(%{} = map) when not is_struct(map) do
    map
    |> Map.delete("minutes_left")
    |> Map.new(fn {name, value} -> {name, timeless(value)} end)
  end

  defp timeless(list) when is_list(list), do: Enum.map(list, &timeless/1)

  defp timeless(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> timeless() |> List.to_tuple()

  defp timeless(time) when is_integer(time) and time >= 1_000_000_000_000, do: :time
  defp timeless(other), do: other

  # The saved records the two Relays must agree on once both have stopped.
  defp saved(dir) do
    assert {:ok, store} = Store.open(Path.join(dir, "state.sqlite3"), :keyed)
    engine = store.engine
    assert :ok = Store.close(store)

    timeless(
      Map.take(engine, [
        :messages,
        :conversation_events,
        :conversation_highs,
        :chat_read_positions,
        :events,
        :free_order_highs,
        :reply_group_history,
        :origin_feeds,
        :receipts
      ])
    )
  end

  test "a parked chat reads, and takes writes, as it did in memory", %{root: root} do
    plain_dir = Path.join(root, "plain")
    parked_dir = Path.join(root, "parked")

    first = start(plain_dir)
    turns = build(first)
    assert :ok = GenServer.stop(first)
    File.cp_r!(plain_dir, parked_dir)

    plain = start(plain_dir)
    relay = start(parked_dir)
    on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

    assert :ok = park_every_chat(relay)
    assert Enum.all?(@chats, &(key(&1) in parked(relay)))
    assert parked(plain) == []
    assert map_size(engine(relay).conversation_events) == 0

    # Reads go through to the saved store and leave the chats parked.
    assert views(relay) == views(plain)
    assert Enum.all?(@chats, &(key(&1) in parked(relay)))
    assert map_size(engine(relay).conversation_events) == 0

    both = fn step ->
      there = step.(relay)
      here = step.(plain)
      assert timeless(there) == timeless(here)
      assert views(relay) == views(plain)
      here
    end

    # A late agent reply in a closed, read chat: an unread change.
    assert %{"type" => "ok"} = both.(&reply(&1, "read", 101, turns["read"], "Late reply"))
    refute key("read") in parked(relay)
    assert key("unread") in parked(relay)

    # The same reply sent again answers as it did, and adds nothing.
    assert %{"type" => "ok"} = both.(&reply(&1, "read", 101, turns["read"], "Late reply"))

    # The person reads it, through the client API.
    assert {:ok, 200, _, false} =
             both.(fn each ->
               assert {:ok, %{"entries" => entries}} =
                        Reads.entries(each, "reader", item_id(each, "read"))

               newest = List.last(entries)["entry_id"]
               Writes.read_position(each, "reader", item_id(each, "read"), newest, op(102))
             end)

    # A late entry from the person in a parked chat that has an unread reply.
    assert %{"type" => "ok"} = both.(&discussion(&1, "unread", 103, "After"))
    refute key("unread") in parked(relay)

    # A read position in a chat that was parked again in between.
    assert :ok = park_every_chat(relay)
    assert key("unread") in parked(relay)
    assert views(relay) == views(plain)

    assert %{"type" => "ok"} =
             both.(&read_through(&1, "unread", 104, newest_reply(plain, "unread")))

    # The agent's feed acknowledges the person's entries as it returns them.
    assert :ok = park_every_chat(relay)

    assert {:ok, _changes, _more, _position} =
             both.(&AgentAPIInProcess.changes(&1, "A", "origin", 0))

    # Closing an open item whose chat is parked.
    assert :ok = park_every_chat(relay)
    assert %{"type" => "ok"} = both.(&answer(&1, "open", 105))

    # An agent reply to the person's parked entry in a chat with no reply yet.
    assert :ok = park_every_chat(relay)
    assert %{"type" => "ok"} = both.(&reply(&1, "result", 106, turns["result"], "First"))

    assert :ok = park_every_chat(relay)
    assert views(relay) == views(plain)

    assert :ok = GenServer.stop(relay)
    assert :ok = GenServer.stop(plain)
    assert saved(parked_dir) == saved(plain_dir)

    # A Relay that starts again holds every chat in memory.
    again = start(parked_dir)
    assert parked(again) == []
    assert :ok = GenServer.stop(again)
  end
  test "an item's parked agent-feed entries read, and take writes, as they did in memory",
       %{root: root} do
    plain_dir = Path.join(root, "plain")
    parked_dir = Path.join(root, "parked")

    first = start(plain_dir)
    turns = build(first)

    # The agent takes what waits for it and hands it over, so no feed entry is
    # still owed to it.
    assert {:ok, changes, false, _} = AgentAPIInProcess.changes(first, "A", "origin", 0)
    assert [_ | _] = handed = hand_over(first, person_turns(changes), 200)
    assert :ok = GenServer.stop(first)
    File.cp_r!(plain_dir, parked_dir)

    plain = start(plain_dir)
    relay = start(parked_dir)
    on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

    park = fn ->
      assert :ok = park_every_chat(relay)
      assert :ok = park_every_feed(relay)
    end

    park.()
    assert Enum.all?(@chats ++ ["quiet"], &(key(&1) in feed_parked(relay)))
    assert feed_parked(plain) == []
    assert feed_entries(relay) == 0
    assert ParkedFeeds.entries(engine(relay)) == feed_entries(plain)

    # Reads go through to the saved store and leave the entries parked.
    assert views(relay) == views(plain)
    assert feed_entries(relay) == 0

    both = fn step ->
      there = step.(relay)
      here = step.(plain)
      assert timeless(there) == timeless(here)
      assert views(relay) == views(plain)
      here
    end

    # A late agent reply to a parked turn brings that item's entries back, and
    # no other item's.
    assert %{"type" => "ok"} = both.(&reply(&1, "read", 101, turns["read"], "Late reply"))
    refute key("read") in feed_parked(relay)
    assert key("unread") in feed_parked(relay)
    assert %{"type" => "ok"} = both.(&reply(&1, "read", 101, turns["read"], "Late reply"))

    # A report on a parked turn that was already handed over answers as before.
    park.()
    [%{"item_id" => item, "entry_id" => entry} | _] = handed

    both.(fn each ->
      AgentAPIInProcess.write(
        each,
        "A",
        "origin",
        :chat_receipt,
        %{item_id: item, entry_id: entry},
        %{"outcome" => "handed"},
        op(200)
      )
    end)

    # A late entry from the person, which the agent then reads and hands over.
    park.()
    assert %{"type" => "ok"} = both.(&discussion(&1, "unread", 103, "After"))
    refute key("unread") in feed_parked(relay)
    park.()

    assert {:ok, late, _more, _position} =
             both.(&AgentAPIInProcess.changes(&1, "A", "origin", 0))

    assert [_] = new = person_turns(late) -- handed
    park.()
    both.(&hand_over(&1, new, 300))

    # Closing an open item whose entries are parked.
    park.()
    assert %{"type" => "ok"} = both.(&answer(&1, "open", 105))

    park.()
    assert views(relay) == views(plain)
    assert feed_entries(relay) == 0

    assert :ok = GenServer.stop(relay)
    assert :ok = GenServer.stop(plain)
    assert saved(parked_dir) == saved(plain_dir)

    # A Relay that starts again holds every feed entry in memory.
    again = start(parked_dir)
    assert feed_parked(again) == []
    assert :ok = GenServer.stop(again)
  end

  describe "ATTENTION_SERVER_PARK_CLOSED_CHATS" do
    test "off, nothing is parked", %{root: root} do
      relay = start(Path.join(root, "plain"), park_closed_chats_after_ms: 0)
      build(relay)
      assert :ok = park_step(relay)
      assert parked(relay) == []
      assert :ok = GenServer.stop(relay)
    end

    test "on, a chat is parked once its item has been closed for the given time", %{root: root} do
      dir = Path.join(root, "plain")
      relay = start(dir, park_closed_chats: true)
      turns = build(relay)

      # Closed moments ago: the default keeps a closed chat for a day.
      assert :ok = park_step(relay)
      assert parked(relay) == []
      assert :ok = GenServer.stop(relay)

      relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      before = views(relay)
      assert :ok = park_step(relay)

      # Closed and read through, or closed with no agent reply.
      assert key("read") in parked(relay)
      assert key("result") in parked(relay)
      # Closed with an unread agent reply, and still open.
      refute key("unread") in parked(relay)
      refute key("open") in parked(relay)
      assert views(relay) == before

      # A late reply brings the chat back, and it stays while the reply is unread.
      assert %{"type" => "ok"} = reply(relay, "read", 201, turns["read"], "Late")
      refute key("read") in parked(relay)
      assert :ok = park_step(relay)
      refute key("read") in parked(relay)

      # Read through again, it is parked at the next step.
      assert %{"type" => "ok"} = read_through(relay, "read", 202, newest_reply(relay, "read"))
      assert :ok = park_step(relay)
      assert key("read") in parked(relay)

      # A restart does not load the chats the park step would park.
      assert :ok = GenServer.stop(relay)
      relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert key("read") in parked(relay)
      assert key("result") in parked(relay)
      refute key("unread") in parked(relay)
      refute key("open") in parked(relay)
      assert :ok = GenServer.stop(relay)

      # With the flag off again, every chat is loaded.
      relay = start(dir)
      assert parked(relay) == []
      assert :ok = GenServer.stop(relay)
    end

    test "on, a start leaves out the chats it would park and nothing else changes", %{root: root} do
      plain_dir = Path.join(root, "plain")
      parked_dir = Path.join(root, "parked")

      first = start(plain_dir)
      turns = build(first)
      assert :ok = GenServer.stop(first)
      File.cp_r!(plain_dir, parked_dir)

      plain = start(plain_dir)
      relay = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

      # Closed and read through, or closed with no agent reply: never loaded.
      assert key("read") in parked(relay)
      assert key("result") in parked(relay)
      # Closed with an unread agent reply, and still open: loaded.
      refute key("unread") in parked(relay)
      refute key("open") in parked(relay)

      # The start arrives where a full load followed by a park step does.
      assert parked_state(engine(relay)) == parked_state(parked_after_load(plain))
      assert views(relay) == views(plain)
      assert key("read") in parked(relay)

      both = fn step ->
        there = step.(relay)
        here = step.(plain)
        assert timeless(there) == timeless(here)
        assert views(relay) == views(plain)
        here
      end

      # A late agent reply, then a read position, in a chat that was never loaded.
      assert %{"type" => "ok"} = both.(&reply(&1, "read", 301, turns["read"], "Late reply"))
      refute key("read") in parked(relay)

      assert %{"type" => "ok"} =
               both.(&read_through(&1, "read", 302, newest_reply(plain, "read")))

      # A late entry from the person, and the agent's first reply to it.
      assert %{"type" => "ok", "event_id" => turn} = both.(&discussion(&1, "result", 303, "After"))

      assert %{"type" => "ok"} =
               both.(&reply(&1, "result", 304, String.to_integer(turn), "First"))

      assert :ok = GenServer.stop(relay)
      assert :ok = GenServer.stop(plain)
      assert saved(parked_dir) == saved(plain_dir)

      # Started again, it leaves out the chats that are closed and read now.
      again = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert key("read") in parked(again)
      refute key("result") in parked(again)
      assert :ok = GenServer.stop(again)
      assert saved(parked_dir) == saved(plain_dir)
    end

    test "on, receipts leave memory and a repeated write is answered from the saved store",
         %{root: root} do
      plain_dir = Path.join(root, "plain")
      parked_dir = Path.join(root, "parked")

      first = start(plain_dir)
      turns = build(first)
      assert :ok = GenServer.stop(first)
      File.cp_r!(plain_dir, parked_dir)

      plain = start(plain_dir)
      relay = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

      # A start with the flag on loads no receipt; without it, all of them.
      assert engine(relay).receipts == %{}
      assert map_size(engine(plain).receipts) > 0

      both = fn step ->
        there = step.(relay)
        here = step.(plain)
        assert timeless(there) == timeless(here)
        here
      end

      # A write sent again is answered as the duplicate it is.
      assert %{"type" => "ok", "duplicate" => true} = both.(&forward(&1, "read", 1))
      assert %{"type" => "ok", "duplicate" => true} = both.(&answer(&1, "read", 51))

      assert %{"type" => "ok", "duplicate" => true} =
               both.(&reply(&1, "open", 31, turns["open"], "First reply"))

      # The same operation id with other content is refused as it was.
      other = fn each ->
        frame = %{
          "v" => 1,
          "type" => "conversation_reply",
          "op_id" => op(31),
          "sender_id" => "app:test",
          "message_id" => "open",
          "in_reply_to" => turns["open"],
          "request_revision" => 1,
          "text" => "Something else"
        }

        Relay.request_line(each, "origin", JSON.encode!(frame) <> "\n")
      end

      refused = other.(plain)
      refute match?({:ok, _}, refused) and elem(refused, 1) =~ ~s("type":"ok")
      assert other.(relay) == refused

      # A new write is saved with its receipt, which leaves memory at the next
      # look and still answers the same write sent again.
      assert %{"type" => "ok"} = both.(&discussion(&1, "open", 501, "More"))
      assert :ok = park_step(relay)
      assert engine(relay).receipts == %{}
      assert %{"type" => "ok", "duplicate" => true} = both.(&discussion(&1, "open", 501, "More"))
      assert views(relay) == views(plain)

      assert :ok = GenServer.stop(relay)
      assert :ok = GenServer.stop(plain)
      assert saved(parked_dir) == saved(plain_dir)
    end

    test "on, a start keeps the stored large content of the chats it leaves out", %{root: root} do
      dir = Path.join(root, "plain")
      relay = start(dir)
      build(relay)
      large = :binary.copy("x", LargeData.inline_limit() + 1)

      message = fn body ->
        %{
          "sender_id" => "app:test",
          "message_id" => "big",
          "created_at" => 9,
          "title" => "Question big",
          "body" => body
        }
      end

      revise = fn n, base, body ->
        request(relay, "origin", %{
          "type" => "conversation_revise",
          "op_id" => op(n),
          "sender_id" => "app:test",
          "message_id" => "big",
          "base_revision" => base,
          "message" => message.(body)
        })
      end

      turn = fn relay, n, type, fields ->
        request(
          relay,
          "reader",
          Map.merge(fields, %{
            "type" => type,
            "op_id" => op(n),
            "sender_id" => "app:test",
            "message_id" => "big",
            "request_revision" => 3
          })
        )
      end

      # An item whose chat holds a revision with a large body, since replaced
      # by a short one, and which is then closed with no agent reply.
      assert %{"type" => "ok"} =
               request(relay, "origin", %{
                 "type" => "forward",
                 "op_id" => op(401),
                 "session_handle" => @handle,
                 "message" => message.("First")
               })

      assert %{"type" => "ok"} = revise.(402, 1, large)
      assert %{"type" => "ok"} = revise.(403, 2, "Short")
      assert %{"type" => "ok"} = turn.(relay, 404, "answer", %{"answer" => "Yes"})

      big = fn relay ->
        for {_position, %{key: key} = event} <- engine(relay).conversation_events,
            key == key("big"),
            do: event
      end

      assert holds?(big.(relay), large)
      entries = length(big.(relay))
      assert :ok = GenServer.stop(relay)

      files = stored_files(dir)
      rows = reference_rows(dir)
      assert files != []

      # The chat entry's own reference row is among the saved ones.
      assert Enum.any?(rows, fn [path | _] ->
               match?([{:map, :conversation_events} | _], :erlang.binary_to_term(path))
             end)

      for _ <- 1..2 do
        relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
        assert key("big") in parked(relay)
        assert big.(relay) == []

        # Only the chat that holds stored large content is searched for it.
        chats = ParkedChats.chats(engine(relay))
        assert chats[key("big")].large
        assert Enum.any?(chats, fn {_key, chat} -> not chat.large end)
        assert :ok = GenServer.stop(relay)

        assert stored_files(dir) == files
        assert reference_rows(dir) == rows
      end

      # A write brings the chat back, and its large content stays saved as it was.
      relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert %{"type" => "ok"} = turn.(relay, 405, "discussion", %{"text" => "After"})
      assert :ok = GenServer.stop(relay)
      assert stored_files(dir) == files
      assert reference_rows(dir) == rows

      # With the flag off the chat is loaded, with the same content and the late entry.
      relay = start(dir)
      assert parked(relay) == []
      assert holds?(big.(relay), large)
      assert length(big.(relay)) == entries + 1
      assert :ok = GenServer.stop(relay)
      assert stored_files(dir) == files
      assert reference_rows(dir) == rows
    end
  end
end
