defmodule AttentionServer.ParkedChatsTest do
  use ExUnit.Case, async: false

  # Two Relays start from copies of one saved store. One parks every chat; the
  # other never does. Whatever is then read from or written to them must come
  # out the same, and so must what each has saved at the end.

  alias AttentionServer.{AgentAPIInProcess, JSON, ParkedChats, Relay, Store}
  alias AttentionServer.ClientAPI.{FeedStep, Reads, Writes}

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
        :origin_feeds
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

      # A restart loads every chat, and the Relay parks them again by itself
      # a second after it starts.
      assert :ok = GenServer.stop(relay)
      relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert parked(relay) == []
      before = views(relay)
      Process.sleep(1_500)
      assert key("read") in parked(relay)
      assert key("result") in parked(relay)
      assert views(relay) == before
      assert :ok = GenServer.stop(relay)
    end
  end
end
