defmodule AttentionServer.ParkedChatsTest do
  use ExUnit.Case, async: false

  # Two Relays start from copies of one saved store. One parks every chat; the
  # other never does. Whatever is then read from or written to them must come
  # out the same, and so must what each has saved at the end.

  alias AttentionServer.{
    AgentAPIInProcess,
    Conversation,
    JSON,
    LargeData,
    ParkedChats,
    ParkedFeeds,
    Relay,
    Store
  }
  alias AttentionServer.AgentAPI.DeliveryBaseline
  alias AttentionServer.ClientAPI.{FeedStep, Reads, Writes}
  alias AttentionServer.Store.{KeyedValidation, RecordCodec, RecordTable}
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

  # The agent has a closed item's answer and reports it applied.
  defp settle_answer(relay, id, n) do
    target = %{item_id: item_id(relay, id)}

    assert {:ok, 200, %{"status" => "recorded"}, false} =
             AgentAPIInProcess.write(
               relay,
               "A",
               "origin",
               :answer_receipt,
               target,
               %{"outcome" => "handed"},
               op(n)
             )

    assert {:ok, 200, %{"entry" => %{"kind" => "result"}}, false} =
             AgentAPIInProcess.write(
               relay,
               "A",
               "origin",
               :result,
               target,
               %{"status" => "applied"},
               op(n + 1)
             )

    :ok
  end

  # A new item "filed" with a turn of the person's that has a file attached.
  # Returns the turn's position in the agent's feed and the file's upload id.
  defp file_turn(relay, root) do
    assert %{"type" => "ok"} = forward(relay, "filed", 70)

    bytes = "attached bytes"
    hash = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    source = Path.join(root, "attached.bin")
    File.write!(source, bytes)

    attrs = %{
      "op_id" => op(700),
      "sender_id" => "app:test",
      "message_id" => "filed",
      "revision" => 1,
      "name" => "attached.bin"
    }

    assert {:ok, lease} = Relay.upload_begin(relay, "reader", attrs, byte_size(bytes))

    assert {:ok, %{"upload_id" => upload}} =
             Relay.upload_file(relay, "reader", attrs, source, byte_size(bytes), hash, lease)

    assert :ok = Relay.upload_end(relay, lease)
    file = %{"name" => "attached.bin", "upload_id" => upload, "size" => byte_size(bytes), "sha256" => hash}

    assert %{"type" => "ok", "event_id" => turn} =
             request(relay, "reader", %{
               "type" => "discussion",
               "op_id" => op(700),
               "sender_id" => "app:test",
               "message_id" => "filed",
               "request_revision" => 1,
               "text" => "With a file",
               "files" => [file]
             })

    {String.to_integer(turn), upload}
  end

  # The agent reports that it used the file of the person's turn that has one.
  defp use_file(relay, changes, n) do
    assert [{item, entry, file}] =
             for %{"kind" => "entry", "data" => %{"files" => [%{"file_id" => file} | _]} = data} <-
                   changes,
                 do: {data["item_id"], data["entry_id"], file}

    AgentAPIInProcess.write(
      relay,
      "A",
      "origin",
      :file_use,
      %{item_id: item, entry_id: entry},
      %{"file_id" => file, "use" => "used"},
      op(n)
    )
  end

  # Builds the items with "filed" and has the agent take every turn. It
  # reports the file of "filed"'s turn, replies to that turn, and applies the
  # answers of all items but "result". Returns the turn's position in the
  # agent's feed and the agent's changes.
  defp confirm_all(relay, root) do
    build(relay)
    {turn, _upload} = file_turn(relay, root)
    assert {:ok, changes, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)
    hand_over(relay, person_turns(changes), 200)
    assert {:ok, 200, _, false} = use_file(relay, changes, 730)
    assert %{"type" => "ok"} = reply(relay, "filed", 740, turn, "Got it")
    assert %{"type" => "ok"} = answer(relay, "filed", 741)
    assert %{"type" => "ok"} = read_through(relay, "filed", 742, newest_reply(relay, "filed"))
    assert {:ok, _, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)

    for {id, n} <- Enum.with_index(~w(read unread quiet filed)) do
      assert :ok = settle_answer(relay, id, 300 + 2 * n)
    end

    {turn, changes}
  end

  # Saves `value` as the record at `address` of the stopped Server in `dir`.
  defp save_record(dir, address, value) do
    assert {:ok, db} = Sqlite3.open(Path.join(dir, "state.sqlite3"))
    {key, payload, checksum} = RecordCodec.encode_row(address, value)

    assert :ok =
             RecordTable.run(
               db,
               "INSERT OR REPLACE INTO relay_records (key, payload, checksum, account) VALUES (?, ?, ?, 0)",
               [{:blob, key}, {:blob, payload}, {:blob, checksum}]
             )

    assert :ok = Sqlite3.close(db)
  end

  # Every change a new baseline of the agent serves, page by page.
  defp baseline(relay) do
    capability = %{shared?: false, groups?: false, progress_kind?: false, continuation: nil}

    call = fn page ->
      request = {:baseline, nil, nil, page, 100, capability}
      principal = %{kind: :device, person: "A", key: "origin"}
      GenServer.call(relay, {:client_api, DeliveryBaseline, {principal, request}}, :infinity)
    end

    assert {:ok, %{"next_page" => page}} = call.(nil)
    baseline_pages(call, page, [])
  end

  defp baseline_pages(call, page, served) do
    assert {:ok, %{"changes" => changes} = body} = call.(page)

    case body do
      %{"next_page" => next} -> baseline_pages(call, next, served ++ changes)
      _ -> served ++ changes
    end
  end

  # What is known of each feed entry in memory, for a failed expectation.
  defp feed_facts(relay) do
    engine = engine(relay)

    for {{person, origin}, feed} <- engine.origin_feeds, {seq, entry} <- Enum.sort(feed.entries) do
      facts = {person, origin, seq}

      {entry["message_id"], seq, entry["kind"], entry["author"],
       receipt: Map.get(engine.origin_receipts, facts),
       acted: is_map_key(engine.origin_actions, facts),
       acks: Map.keys(Map.get(Map.get(feed, :delivery_acks, %{}), seq, %{})),
       mark: AttentionServer.Conversation.answer_baseline_attempt(entry)}
    end
  end

  # The engine after a full load and one park step with no waiting time.
  defp parked_after_load(relay) do
    loaded = engine(relay)

    loaded
    |> ParkedChats.due(AttentionServer.Clock.now_ms(), 0)
    |> Enum.reduce(loaded, &ParkedChats.park(&2, &1))
  end

  # The engine after a full load and one park step with no waiting time, with
  # the feed entries that step parks out of memory as well.
  defp feeds_parked_after_load(relay) do
    loaded = engine(relay)

    engine =
      loaded
      |> ParkedChats.due(AttentionServer.Clock.now_ms(), 0)
      |> Enum.reduce(loaded, &ParkedChats.park(&2, &1))

    # The step reads a parked chat's entry from the saved store when it has to
    # know whether a listener received a turn. Here the loaded engine answers.
    reader = fn
      {:event, person, seq} ->
        loaded.conversation_events[{person, seq}]

      {:chat, person, item, _large} ->
        Enum.sort(
          for {{^person, seq}, %{key: key} = event} <- loaded.conversation_events,
              loaded.messages[key].accepted_seq == item,
              do: {seq, event}
        )
    end

    ParkedChats.with_reader(reader, fn ->
      ParkedFeeds.park(engine, ParkedFeeds.due(engine, AttentionServer.Clock.now_ms(), 0))
    end)
  end

  # What a start that leaves feed entries out has to arrive at without them.
  defp feed_state(engine) do
    uploads =
      Map.new(engine.route_b_index.parked_feed_uploads, fn {key, files} -> {key, Enum.sort(files)} end)

    {ParkedFeeds.items(engine), uploads, engine.origin_feeds, engine.bounce_origin_entries}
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
  test "a parked chat's person reply keeps its client operation for the originating client",
       %{root: root} do
    relay = start(Path.join(root, "plain"))
    on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)

    assert :ok = Relay.setup_person(relay, "A")
    assert :ok = Relay.setup_device(relay, "A", "origin")
    assert :ok = Relay.setup_device(relay, "A", "reader")
    assert :ok = Relay.setup_device(relay, "A", "other")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")
    assert %{"type" => "ok"} = forward(relay, "read", 1)

    item = item_id(relay, "read")
    operation = op(2)

    assert {:ok, 200, %{"entry" => %{"client_operation_id" => ^operation}}, false} =
             Writes.reply(relay, "reader", item, "Before", operation)

    assert %{"type" => "ok"} = answer(relay, "read", 3)
    assert {:ok, %{"entries" => in_memory}} = Reads.entries(relay, "reader", item)
    assert {:ok, %{"entries" => elsewhere}} = Reads.entries(relay, "other", item)

    assert :ok = park_every_chat(relay)
    assert key("read") in parked(relay)

    assert {:ok, %{"entries" => ^in_memory}} = Reads.entries(relay, "reader", item)
    assert {:ok, %{"entries" => ^elsewhere}} = Reads.entries(relay, "other", item)
    assert Enum.any?(in_memory, &(&1["client_operation_id"] == operation))
    refute Enum.any?(elsewhere, &Map.has_key?(&1, "client_operation_id"))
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

    test "on, an item's agent-feed entries follow its chat once the agent has confirmed them",
         %{root: root} do
      plain_dir = Path.join(root, "plain")
      parked_dir = Path.join(root, "parked")

      first = start(plain_dir)
      build(first)
      assert :ok = GenServer.stop(first)
      File.cp_r!(plain_dir, parked_dir)

      plain = start(plain_dir)
      relay = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

      # Each step runs on both, the park step follows on the one, and whatever
      # can be read from the two stays the same.
      both = fn step ->
        there = step.(relay)
        here = step.(plain)
        assert timeless(there) == timeless(here)
        assert :ok = park_step(relay)
        assert views(relay) == views(plain)
        here
      end

      # The chats that are closed and read are parked. Their feed entries
      # stay: the agent has confirmed nothing yet.
      assert :ok = park_step(relay)
      assert key("read") in parked(relay)
      assert feed_parked(relay) == []

      # The agent takes its turns and confirms each one. Every closed item
      # still has an answer that it has not confirmed.
      assert {:ok, changes, false, _} = both.(&AgentAPIInProcess.changes(&1, "A", "origin", 0))
      assert [_ | _] = handed = person_turns(changes)
      both.(&hand_over(&1, handed, 200))
      assert feed_parked(relay) == []

      # It confirms the answers of all but "result" and reports them applied.
      # A baseline would serve the answer of "result" again, and the chat of
      # "unread" is in memory for its unread reply, so those two stay.
      for {id, n} <- Enum.with_index(~w(read unread quiet)) do
        both.(&settle_answer(&1, id, 300 + 2 * n))
      end

      assert feed_parked(relay) == [key("quiet"), key("read")],
             inspect(feed_facts(relay), pretty: true, limit: :infinity)

      assert feed_entries(relay) < feed_entries(plain)

      # A new baseline passes over the parked entries and serves what it
      # would have served with them in memory.
      both.(&baseline/1)
      assert feed_parked(relay) == [key("quiet"), key("read")]

      # A late entry from the person brings the item's entries back, and they
      # stay while the agent owes it something. A baseline serves the entry.
      assert %{"type" => "ok", "event_id" => late} = both.(&discussion(&1, "read", 400, "After"))
      refute key("read") in feed_parked(relay)
      assert [_] = new = person_turns(both.(&baseline/1))
      refute key("read") in feed_parked(relay)

      # Confirmed and replied to, and the reply read, they are parked again.
      both.(&hand_over(&1, new, 500))
      late = String.to_integer(late)
      assert %{"type" => "ok"} = both.(&reply(&1, "read", 401, late, "Late reply"))
      refute key("read") in parked(relay)
      newest = newest_reply(plain, "read")
      assert %{"type" => "ok"} = both.(&read_through(&1, "read", 402, newest))
      assert key("read") in parked(relay)

      assert key("read") in feed_parked(relay),
             inspect(feed_facts(relay), pretty: true, limit: :infinity)

      assert :ok = GenServer.stop(relay)
      assert :ok = GenServer.stop(plain)

      # A start leaves the same entries out.
      again = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert key("read") in feed_parked(again)
      assert key("quiet") in feed_parked(again)
      assert :ok = GenServer.stop(again)

      # With the flag off, nothing is parked.
      again = start(parked_dir)
      assert :ok = park_step(again)
      assert feed_parked(again) == []
      assert :ok = GenServer.stop(again)
    end

    test "on, a file named only by a parked feed entry stays referenced", %{root: root} do
      relay = start(Path.join(root, "plain"), park_closed_chats: true, park_closed_chats_after_ms: 0)
      build(relay)
      {turn, upload} = file_turn(relay, root)
      links = fn -> relay |> engine() |> KeyedValidation.upload_index() |> Map.get(upload) end
      address = {:origin_feed, {"A", "origin"}, {:entry, turn}}
      assert links.() == MapSet.new([address])

      # The agent takes the turn, replies, and applies the answer; the person
      # reads the reply. Nothing is left to do on the item.
      assert {:ok, changes, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)
      hand_over(relay, person_turns(changes), 710)
      assert %{"type" => "ok"} = reply(relay, "filed", 740, turn, "Got it")
      assert %{"type" => "ok"} = answer(relay, "filed", 741)
      assert %{"type" => "ok"} = read_through(relay, "filed", 742, newest_reply(relay, "filed"))
      assert {:ok, _, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)
      assert :ok = settle_answer(relay, "filed", 750)
      assert :ok = park_step(relay)

      assert key("filed") in feed_parked(relay),
             inspect(feed_facts(relay), pretty: true, limit: :infinity)

      refute is_map_key(engine(relay).origin_feeds[{"A", "origin"}].entries, turn)

      # Both indexes of referenced files still name it, also when the Relay
      # builds its own again from memory, and the file is served.
      assert links.() == MapSet.new([address])
      :sys.replace_state(relay, &Relay.refresh_shared_upload_index/1)
      assert {:ok, _file} = Reads.file(relay, "reader", "fu" <> upload)
      assert :ok = GenServer.stop(relay)
    end

    test "on, a start takes a chat it leaves out whose turn has an agent's file report", %{root: root} do
      dir = Path.join(root, "plain")
      relay = start(dir)
      build(relay)
      {turn, _upload} = file_turn(relay, root)

      # The agent takes its turns, and reports what it did with the file. That
      # is kept on a receipt made from the turn's delivery acknowledgment,
      # which is an entry of the item's chat.
      assert {:ok, changes, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)
      hand_over(relay, person_turns(changes), 710)

      assert {:ok, 200, _, false} = use_file(relay, changes, 730)

      receipt = engine(relay).origin_receipts[{"A", "origin", turn}]
      assert %{implicit_ack: true} = receipt
      assert %{"type" => "ok"} = answer(relay, "filed", 741)
      assert :ok = GenServer.stop(relay)

      # The item is closed with no agent reply, so a start leaves its chat out.
      for _ <- 1..2 do
        relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
        assert key("filed") in parked(relay)
        loaded = engine(relay)
        assert loaded.origin_receipts[{"A", "origin", turn}] == receipt

        # The receipt stands on the turn's delivery acknowledgment. With none
        # recorded for the turn it is refused, also while the chat is parked.
        check = &Conversation.valid_origin_receipt?(&1, {"A", "origin", turn}, receipt)
        assert check.(loaded)

        for stages <- [%{ack1: nil}, %{}] do
          refute check.(put_in(loaded.origin_feeds[{"A", "origin"}].delivery_acks[turn], stages))
        end

        {_stages, without} = pop_in(loaded.origin_feeds[{"A", "origin"}].delivery_acks[turn])
        refute check.(without)
        assert :ok = GenServer.stop(relay)
      end

      relay = start(dir)
      assert parked(relay) == []
      assert engine(relay).origin_receipts[{"A", "origin", turn}] == receipt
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

    test "on, a start leaves out the feed entries it would park and nothing else changes",
         %{root: root} do
      plain_dir = Path.join(root, "plain")
      parked_dir = Path.join(root, "parked")

      # The agent has taken every turn. It has reported a file of one, replied
      # to it, and applied the answers of all items but "result".
      first = start(plain_dir)
      {turn, changes} = confirm_all(first, root)
      assert %{implicit_ack: true} = engine(first).origin_receipts[{"A", "origin", turn}]
      assert is_map_key(engine(first).origin_actions, {"A", "origin", turn})
      assert :ok = GenServer.stop(first)
      File.cp_r!(plain_dir, parked_dir)

      plain = start(plain_dir)
      relay = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      on_exit(fn -> for pid <- [plain, relay], Process.alive?(pid), do: GenServer.stop(pid) end)

      # Left out: the entries of the closed items whose chat is left out and
      # whose agent has confirmed everything. Loaded: those of "result", whose
      # answer the agent has not confirmed, of "unread", whose chat is loaded
      # for its unread reply, and of "open".
      left = Enum.sort([key("filed"), key("quiet"), key("read")])
      assert feed_parked(relay) == left
      assert feed_entries(relay) < feed_entries(plain)

      # The start arrives where a full load followed by a park step does.
      assert feed_state(engine(relay)) == feed_state(feeds_parked_after_load(plain))
      assert parked_state(engine(relay)) == parked_state(parked_after_load(plain))
      assert views(relay) == views(plain)
      assert feed_parked(relay) == left

      both = fn step ->
        there = step.(relay)
        here = step.(plain)
        assert timeless(there) == timeless(here)
        assert :ok = park_step(relay)
        assert views(relay) == views(plain)
        here
      end

      # A new baseline passes over the entries that were never loaded.
      both.(&baseline/1)
      assert feed_parked(relay) == left

      # The agent reports the file again, against an entry that was never
      # loaded, and is answered as it would have been.
      assert {:ok, 200, _, false} = both.(&use_file(&1, changes, 731))

      # A late entry from the person brings an item's entries in.
      assert %{"type" => "ok"} = both.(&discussion(&1, "read", 400, "After"))
      refute key("read") in feed_parked(relay)

      assert :ok = GenServer.stop(relay)
      assert :ok = GenServer.stop(plain)
      assert saved(parked_dir) == saved(plain_dir)

      # Started again, the entries of "read" are loaded: the agent has not
      # confirmed the late entry. Its chat is left out all the same.
      again = start(parked_dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert key("read") in parked(again)
      refute key("read") in feed_parked(again)
      assert key("quiet") in feed_parked(again)
      assert :ok = GenServer.stop(again)
      assert saved(parked_dir) == saved(plain_dir)

      # With the flag off every feed entry is loaded.
      again = start(parked_dir)
      assert feed_parked(again) == []
      loaded = feed_entries(again)
      assert :ok = GenServer.stop(again)
      plain = start(plain_dir)
      assert feed_entries(plain) == loaded
      assert :ok = GenServer.stop(plain)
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

    test "on, a start refuses a record saved without a value against an entry it would leave out",
         %{root: root} do
      dir = Path.join(root, "plain")
      path = Path.join(dir, "state.sqlite3")
      first = start(dir)
      {turn, _changes} = confirm_all(first, root)
      recorded = engine(first)
      assert :ok = GenServer.stop(first)

      # The turn of "filed" has delivery acknowledgments, a receipt and an
      # action recorded against it.
      scope = {"A", "origin"}
      at = {"A", "origin", turn}

      records = [
        {{:origin_feed, scope, {:delivery_ack, turn}}, recorded.origin_feeds[scope].delivery_acks[turn]},
        {{:row, :origin_receipts, at}, recorded.origin_receipts[at]},
        {{:row, :origin_actions, at}, recorded.origin_actions[at]}
      ]

      on = [park_closed_chats: true, park_closed_chats_after_ms: 0]

      for {address, value} <- records do
        assert is_map(value)

        # Saved again as it was, the record changes nothing: a start leaves the
        # turn out with the rest of its item.
        save_record(dir, address, value)
        relay = start(dir, on)
        assert key("filed") in feed_parked(relay)
        assert :ok = GenServer.stop(relay)

        # Saved without a value, it is refused with the flag on as it is with
        # the flag off.
        save_record(dir, address, nil)

        for options <- [[], on] do
          assert {:error, {:storage_unavailable, _}} =
                   GenServer.start(Relay, [store_path: path] ++ options)
        end

        save_record(dir, address, value)
      end

      relay = start(dir, on)
      assert key("filed") in feed_parked(relay)
      assert :ok = GenServer.stop(relay)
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

      # The item's feed entries hold the large body as well, and stayed in
      # memory: the agent had not confirmed the answer. It does now.
      assert Enum.any?(rows, fn [path | _] ->
               match?([{:map, :origin_feeds} | _], :erlang.binary_to_term(path))
             end)

      relay = start(dir)
      assert {:ok, _, false, _} = AgentAPIInProcess.changes(relay, "A", "origin", 0)
      assert :ok = settle_answer(relay, "big", 410)
      entries = length(big.(relay))
      assert :ok = GenServer.stop(relay)
      assert stored_files(dir) == files
      assert reference_rows(dir) == rows

      # A start then leaves them out with the chat, and keeps what they hold.
      for _ <- 1..2 do
        relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
        assert key("big") in parked(relay)
        assert key("big") in feed_parked(relay)

        refute Enum.any?(engine(relay).origin_feeds[{"A", "origin"}].entries, fn {_seq, entry} ->
                 entry["message_id"] == "big"
               end)

        assert :ok = GenServer.stop(relay)
        assert stored_files(dir) == files
        assert reference_rows(dir) == rows
      end

      # A write brings the chat back, and its large content stays saved as it was.
      relay = start(dir, park_closed_chats: true, park_closed_chats_after_ms: 0)
      assert %{"type" => "ok"} = turn.(relay, 405, "discussion", %{"text" => "After"})
      refute key("big") in feed_parked(relay)

      assert Enum.any?(engine(relay).origin_feeds[{"A", "origin"}].entries, fn {_seq, entry} ->
               entry["message_id"] == "big" and holds?(entry, large)
             end)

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
