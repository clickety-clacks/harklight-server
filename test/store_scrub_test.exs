defmodule AttentionServer.StoreScrubTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  # The Relay saves the records a change names. These tests leave a name out,
  # as a forgotten mark would. A save refuses a changed collection in which
  # nothing is named. It cannot see a record left out of a collection where
  # another is named, so Store.Scrub finds that one, logs it, and saves it.

  alias AttentionServer.{BounceDecision, Engine, JSON, Message, ParkedChats, ParkedFeeds, Relay, Store}
  alias AttentionServer.Store.{DerivedIndex, RecordCodec, RecordTable, Scrub}
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @moduletag :capture_log
  @person "00000000-0000-4000-8000-0000000000aa"
  @origin String.duplicate("a", 64)
  @reader String.duplicate("b", 64)
  @sender "app:test/worker"
  @session "00000000-0000-4000-8000-000000000101"
  @message {@person, @sender, "m1"}

  # The check that production runs. The tests otherwise compare every record.
  setup do
    validation = Application.fetch_env!(:attention_server, :keyed_validation)
    Application.put_env(:attention_server, :keyed_validation, :incremental)
    on_exit(fn -> Application.put_env(:attention_server, :keyed_validation, validation) end)
  end

  test "a send that forgets to mark its message is refused and can be retried", %{
    tmp_dir: directory
  } do
    path = Path.join(directory, "relay.sqlite3")
    :ok = directory |> start("relay.sqlite3") |> Store.close()
    {:ok, relay} = Relay.start_link(store_path: path)
    before = records(:sys.get_state(relay).store.engine)
    send = send_frame(1, "m1", %{})

    log =
      capture_log(fn ->
        without_message_marks(fn ->
          {:ok, reply} = Relay.request_line(relay, @origin, send)

          assert {:ok, %{"type" => "error", "reason" => "storage_unavailable"}} =
                   JSON.decode_line(reply)
        end)
      end)

    assert log =~ "[error] event=harklight_unmarked_change records=messages outcome=refused"
    for private <- [@person, @sender, "m1", "private title"], do: refute(log =~ private)
    assert records(:sys.get_state(relay).store.engine) == before

    :ok = GenServer.stop(relay)
    {:ok, relay} = Relay.start_link(store_path: path)
    refute Map.has_key?(:sys.get_state(relay).store.engine.messages, @message)

    {:ok, reply} = Relay.request_line(relay, @origin, send)
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
    :ok = GenServer.stop(relay)
    {:ok, relay} = Relay.start_link(store_path: path)
    assert Map.has_key?(:sys.get_state(relay).store.engine.messages, @message)
    :ok = GenServer.stop(relay)
  end

  test "a save that names nothing is refused if anything changed", %{tmp_dir: directory} do
    store = start(directory, "a")
    {next, _touched} = change(store.engine, :forward)

    log =
      capture_log(fn ->
        assert {:error, :storage_unavailable, ^store} =
                 Store.commit(store, {next, MapSet.new()}, audit())
      end)

    assert log =~ "event=harklight_unmarked_change"
    assert {:ok, ^store} = Store.commit(store, {store.engine, MapSet.new()}, audit())
    :ok = Store.close(store)
  end

  test "the Relay finds, logs and saves a change that was not marked", %{tmp_dir: directory} do
    path = Path.join(directory, "relay.sqlite3")
    :ok = directory |> start("relay.sqlite3") |> Store.close()
    {:ok, relay} = Relay.start_link(store_path: path)

    log =
      capture_log(fn ->
        :sys.replace_state(relay, fn state ->
          # One save with two messages, of which it names the second.
          {next, first} = change(state.store.engine, :forward)
          {next, second} = change(next, :forward_fyi)
          touched = MapSet.union(first, second)
          {:ok, store} = Store.commit(state.store, {next, MapSet.delete(touched, row())}, audit())
          %{state | store: store}
        end)

        assert {:ok, :error} = saved(:sys.get_state(relay).store, row())
        for _ <- 1..20, do: send(relay, :scrub)
        assert {:ok, {:ok, _}} = saved(:sys.get_state(relay).store, row())
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "harklight_store_mismatch"))
    key = row() |> RecordCodec.encode_key() |> then(&:crypto.hash(:sha256, &1))

    assert line =~
             "record=messages resource=item:i1 key=#{Base.encode16(key, case: :lower)} difference=not_saved outcome=repaired"

    for private <- [@person, @sender, "m1", "private title"], do: refute(line =~ private)

    expected = :sys.get_state(relay).store.engine.messages[@message].revisions
    :ok = GenServer.stop(relay)
    {:ok, relay} = Relay.start_link(store_path: path)
    assert :sys.get_state(relay).store.engine.messages[@message].revisions == expected
    :ok = GenServer.stop(relay)
  end

  # Every record of every change is left out in turn.
  @changes [
    :levels,
    :forward,
    :open,
    :discussion,
    :reply,
    :read,
    :revise,
    :answer,
    :forward_fyi,
    :bounce,
    :ack
  ]
  for {change, number} <- Enum.with_index(@changes) do
    test "a repair of any record missing from #{change} leaves the store whole", %{
      tmp_dir: directory
    } do
      before = Enum.take(@changes, unquote(number))
      control = Enum.reduce(before, start(directory, "control"), &commit(&2, &1))
      {_next, touched} = change(control.engine, unquote(change))
      :ok = Store.close(control)
      assert MapSet.size(touched) > 0

      repaired =
        for n <- 0..(MapSet.size(touched) - 1) do
          store = Enum.reduce(before, start(directory, "#{n}"), &commit(&2, &1))
          {next, touched} = change(store.engine, unquote(change))
          address = touched |> Enum.sort() |> Enum.at(n)
          label = "#{unquote(change)} without #{inspect(address)}"

          case Store.commit(store, {next, MapSet.delete(touched, address)}, audit()) do
            {:ok, store} ->
              assert_repaired(store, label)

            # Refused. Save it all, then put the row back as it was.
            {:error, _, _} ->
              earlier = saved(store, address)
              {:ok, store} = Store.commit(store, {next, touched}, audit())

              if counted?(address) do
                :ok = Store.close(store)
                :skipped
              else
                restore(store, address, earlier)
                assert_repaired(store, label)
              end
          end
        end

      assert :ok in repaired
    end

    test "a repair of #{change} tells clients what a save would", %{tmp_dir: directory} do
      before = Enum.take(@changes, unquote(number))
      store = Enum.reduce(before, start(directory, "a"), &commit(&2, &1))
      heads = heads(store)
      {next, _touched} = change(store.engine, unquote(change))
      unsaved = %{store | engine: next}
      assert log_rows(unsaved, heads) == []
      repaired = scrub(unsaved)
      assert records(repaired.engine) == records(next)

      control = Enum.reduce(before ++ [unquote(change)], start(directory, "b"), &commit(&2, &1))
      assert log_rows(repaired, heads) == log_rows(control, heads)
      :ok = Store.close(repaired)
      :ok = Store.close(control)
    end
  end

  test "a repair can save an event, its counter, and a removed record", %{tmp_dir: directory} do
    store = Enum.reduce([:forward, :open, :discussion], start(directory, "a"), &commit(&2, &1))
    {next, touched} = change(store.engine, :reply)
    counter = {:row, :conversation_highs, @person}
    unsaved = for {:row, :conversation_events, _} = event <- touched, do: event
    earlier = for address <- [counter | unsaved], do: {address, saved(store, address)}
    {:ok, store} = Store.commit(store, {next, touched}, audit())
    for {address, value} <- earlier, do: restore(store, address, value)
    assert_repaired(store, "events and counter")

    store = start(directory, "b")
    store = apply_change(store, &Engine.put_row(&1, :alert_choices, @person, "all"))
    store = update_in(store.engine.alert_choices, &Map.delete(&1, @person))
    assert_repaired(store, "a removed record")

    store = start(directory, "c")
    key = RecordCodec.encode_key({:field, :relay_instance_id})
    :ok = RecordTable.run(store.db, "DELETE FROM relay_records WHERE key = ?", [{:blob, key}])
    assert_repaired(store, "a missing field")
  end

  test "a repair of large content keeps its reference rows and file owners", %{tmp_dir: directory} do
    large = %{"body" => String.duplicate("x", AttentionServer.LargeData.inline_limit() + 1)}
    earlier = commit(start(directory, "a"), :levels)
    {next, touched} = forward(earlier.engine, 1, "m1", large)
    {:ok, store} = Store.commit(earlier, {next, touched}, audit())
    assert [_ | _] = reference_rows(store)
    assert_references(store)

    # Changed while it keeps the content.
    record = store.engine.messages[@message]

    changed =
      put_in(store.engine.messages[@message], Map.put(record, :progress_dismissed_revision, 1))

    log = capture_log(fn -> send(self(), {:store, scrub(changed)}) end)
    assert_received {:store, store}
    assert log =~ "record=messages"
    refute log =~ "not_repaired"
    assert saved_records(store) == records(changed.engine)
    assert_references(store)

    # Gone from memory, as if the whole send had been undone.
    log = capture_log(fn -> send(self(), {:store, scrub(%{store | engine: earlier.engine})}) end)
    assert_received {:store, store}
    assert log =~ "difference=only_saved outcome=repaired"
    assert saved_records(store) == records(earlier.engine)
    assert reference_rows(store) == []
    assert store.blob_owners == %{}
    :ok = Store.close(store)
  end

  test "one record that cannot be saved does not hold back the others", %{tmp_dir: directory} do
    store =
      Enum.reduce(
        [:forward, :open, :discussion, :forward_fyi],
        start(directory, "a"),
        &commit(&2, &1)
      )

    changed = put_in(store.engine.messages[@message].accepted_seq, "not a position")

    changed =
      update_in(
        changed.engine.messages[{@person, @sender, "m2"}],
        &Map.put(&1, :progress_dismissed_revision, 1)
      )

    changed = put_in(changed.engine.alert_choices[@person], "all")

    log = capture_log(fn -> send(self(), {:store, scrub(changed)}) end)
    assert_received {:store, store}
    assert log =~ ~r/record=messages resource=item:i2 .* outcome=repaired/
    assert log =~ ~r/record=alert_choices .* outcome=repaired/
    assert log =~ ~r/record=messages .* outcome=not_repaired/
    assert [left] = records(changed.engine) -- saved_records(store)
    assert elem(left, 0) == RecordCodec.encode_key(row())
    :ok = Store.close(store)
  end

  test "a record is logged and left alone when the save is newer or memory is invalid",
       %{tmp_dir: directory} do
    store = commit(start(directory, "a"), :forward)
    changed = put_in(store.engine.messages[@message].message["title"], "other title")

    :ok =
      Sqlite3.execute(store.db, "UPDATE relay_record_generation SET generation = generation + 1")

    before = saved(store, row())

    log = capture_log(fn -> assert scrub(changed) == changed end)
    assert log =~ "record=messages"
    assert log =~ "difference=changed outcome=saved_is_newer"
    assert saved(store, row()) == before

    :ok =
      Sqlite3.execute(store.db, "UPDATE relay_record_generation SET generation = generation - 1")

    invalid = put_in(store.engine.messages[@message].accepted_seq, "not a position")
    log = capture_log(fn -> assert scrub(invalid) == invalid end)
    assert log =~ "record=messages"
    assert log =~ "outcome=not_repaired"
    assert saved(store, row()) == before
    :ok = Store.close(store)
  end

  test "a saved row that cannot be read is written again", %{tmp_dir: directory} do
    store = commit(start(directory, "a"), :forward)
    key = RecordCodec.encode_key(row())

    :ok =
      RecordTable.run(store.db, "UPDATE relay_records SET payload = x'00' WHERE key = ?", [
        {:blob, key}
      ])

    assert_repaired(store, "an unreadable row")
  end

  test "a store that agrees with memory is compared without a save", %{tmp_dir: directory} do
    store =
      Enum.reduce([:forward, :open, :discussion, :reply], start(directory, "a"), &commit(&2, &1))

    path = path(store)
    :ok = Store.close(store)
    {:ok, store} = Store.open(path, :keyed)

    # Earlier builds saved this derived member; loading ignores it.
    {key, payload, hash} =
      RecordCodec.encode_row({:member, :bounce_discussed_messages, @message}, true)

    :ok =
      RecordTable.run(store.db, "INSERT INTO relay_records VALUES (?, ?, ?, 1)", [
        {:blob, key},
        {:blob, payload},
        {:blob, hash}
      ])

    assert capture_log(fn -> assert scrub(store) == store end) == ""
    :ok = Store.close(store)
  end

  test "a parked chat's saved entries are left alone", %{tmp_dir: directory} do
    store =
      Enum.reduce(
        [:forward, :open, :discussion, :reply, :read],
        start(directory, "a"),
        &commit(&2, &1)
      )

    entries =
      for {{_, seq} = key, %{key: @message}} <- store.engine.conversation_events,
          do: {seq, saved(store, {:row, :conversation_events, key})}

    parked = %{store | engine: ParkedChats.park(store.engine, @message)}
    assert ParkedChats.parked?(parked.engine, @message)
    assert ParkedChats.entries(parked.engine) == length(entries)
    assert length(entries) > 0

    refute Enum.any?(parked.engine.conversation_events, fn {_, event} ->
             event.key == @message
           end)

    saved_entries = fn store ->
      for {seq, _} <- entries,
          do: {seq, saved(store, {:row, :conversation_events, {@person, seq}})}
    end

    # The comparison with the saved store neither reports nor removes them.
    assert capture_log(fn -> assert scrub(parked) == parked end) == ""
    assert saved_entries.(parked) == entries

    # A save of another item passes every check with the chat parked, the
    # whole-state ones included.
    Application.put_env(:attention_server, :keyed_validation, :both)
    next = commit(parked, :forward_fyi)
    assert ParkedChats.parked?(next.engine, @message)
    assert capture_log(fn -> assert scrub(next) == next end) == ""
    assert saved_entries.(next) == entries

    # Opening the store loads every chat.
    path = path(next)
    :ok = Store.close(next)
    {:ok, reopened} = Store.open(path, :keyed)
    assert ParkedChats.entries(reopened.engine) == 0

    for {seq, {:ok, {:ok, value}}} <- entries,
        do: assert(reopened.engine.conversation_events[{@person, seq}] == value)

    :ok = Store.close(reopened)
  end

  test "parked receipts are left alone, and one that cannot be read is reported",
       %{tmp_dir: directory} do
    store = Enum.reduce([:forward, :open], start(directory, "a"), &commit(&2, &1))
    [receipt | _] = Map.keys(store.engine.receipts)
    rows = saved_records(store)

    parked = Store.park_receipts(store)
    assert parked.engine.receipts == %{}
    assert capture_log(fn -> assert scrub(parked) == parked end) == ""
    assert saved_records(parked) == rows

    key = RecordCodec.encode_key({:row, :receipts, receipt})

    :ok =
      RecordTable.run(parked.db, "UPDATE relay_records SET payload = x'00' WHERE key = ?", [
        {:blob, key}
      ])

    log = capture_log(fn -> assert scrub(parked) == parked end)
    assert log =~ ~r/record=receipts .*outcome=not_repaired/
    :ok = Store.close(parked)
  end

  test "an item's parked agent-feed entries are left alone, and one that cannot be read is reported",
       %{tmp_dir: directory} do
    store =
      Enum.reduce([:forward, :open, :discussion, :reply], start(directory, "a"), &commit(&2, &1))

    scope = {@person, @origin}
    [seq | _] = seqs = Map.keys(store.engine.origin_feeds[scope].entries)
    rows = saved_records(store)

    parked = %{store | engine: ParkedFeeds.park(store.engine, [@message])}
    assert ParkedFeeds.entries(parked.engine) == length(seqs)
    assert parked.engine.origin_feeds[scope].entries == %{}
    assert capture_log(fn -> assert scrub(parked) == parked end) == ""
    assert saved_records(parked) == rows

    key = RecordCodec.encode_key({:origin_feed, scope, {:entry, seq}})

    :ok =
      RecordTable.run(parked.db, "UPDATE relay_records SET payload = x'00' WHERE key = ?", [
        {:blob, key}
      ])

    log = capture_log(fn -> assert scrub(parked) == parked end)
    assert log =~ ~r/record=origin_feed_entry .*outcome=not_repaired/
    :ok = Store.close(parked)
  end

  defp assert_repaired(store, label) do
    memory = store.engine
    log = capture_log(fn -> send(self(), {:store, scrub(store)}) end)
    assert_received {:store, store}
    assert log =~ "harklight_store_mismatch", label
    refute log =~ "not_repaired", "#{label}: #{log}"
    assert records(store.engine) == records(memory), label
    assert saved_records(store) == records(store.engine), label
    assert capture_log(fn -> assert scrub(store) == store end) == "", label

    # The index rows equal those built from the saved records alone.
    rows = index_rows(store.db)
    :ok = Sqlite3.execute(store.db, "UPDATE relay_index_state SET generation = -1")
    :ok = DerivedIndex.ensure(store.db, store.version)
    assert index_rows(store.db) == rows, label

    path = path(store)
    :ok = Store.close(store)
    assert {:ok, reopened} = Store.open(path, :keyed), label
    assert records(reopened.engine) == records(memory), label
    :ok = Store.close(reopened)
  end

  defp scrub(store, cursor \\ Scrub.new()) do
    {next, cursor} = Scrub.step(store, cursor)
    assert (next.version - store.version) in 0..1, "a step makes at most one commit"
    if cursor == Scrub.new(), do: next, else: scrub(next, cursor)
  end

  # A save cannot take an event without its counter.
  defp counted?({:row, field, _}),
    do: field in [:events, :persons, :conversation_events, :conversation_highs]

  defp counted?(_), do: false

  defp restore(store, address, earlier) do
    key = {:blob, RecordCodec.encode_key(address)}

    case earlier do
      {:ok, :error} ->
        :ok = RecordTable.run(store.db, "DELETE FROM relay_records WHERE key = ?", [key])

      {:ok, {:ok, value}} ->
        {_, payload, hash} = RecordCodec.encode_row(address, value)
        sql = "UPDATE relay_records SET payload = ?, checksum = ? WHERE key = ?"
        :ok = RecordTable.run(store.db, sql, [{:blob, payload}, {:blob, hash}, key])
    end
  end

  # Runs with an Engine whose one marking function skips messages.
  defp without_message_marks(run) do
    {Engine, beam, file} = :code.get_object_code(Engine)
    {:ok, {Engine, [abstract_code: {_, forms}]}} = :beam_lib.chunks(beam, [:abstract_code])

    skip =
      {:clause, 0,
       [{:var, 0, :E}, {:tuple, 0, [{:atom, 0, :row}, {:atom, 0, :messages}, {:var, 0, :_}]}], [],
       [{:var, 0, :E}]}

    forms =
      Enum.map(forms, fn
        {:function, line, :touch_fact, 2, clauses} ->
          {:function, line, :touch_fact, 2, [skip | clauses]}

        form ->
          form
      end)

    {:ok, Engine, forgetful} = :compile.forms(forms, [])

    try do
      load_engine(file, forgetful)
      run.()
    after
      load_engine(file, beam)
    end
  end

  defp load_engine(file, beam) do
    :code.purge(Engine)
    {:module, Engine} = :code.load_binary(Engine, file, beam)
  end

  defp reference_rows(store) do
    {:ok, rows} =
      RecordTable.select(
        store.db,
        "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs"
      )

    Enum.sort(rows)
  end

  # What an open would derive from memory.
  defp assert_references(store) do
    expected = AttentionServer.LargeData.persisted_references(Map.from_struct(store.engine))
    assert reference_rows(store) == Enum.sort(expected)
    assert store.blob_owners == AttentionServer.Store.KeyedReference.blob_owners(store.engine)
  end

  @logs %{
    "client_changes" => "person_id, kind, resource_id",
    "agent_account_changes" => "person_id, agent_key, session, resource_id"
  }

  defp heads(store) do
    for {table, _} <- @logs, into: %{} do
      {:ok, [[head]]} = RecordTable.select(store.db, "SELECT coalesce(max(rev), 0) FROM #{table}")
      {table, head}
    end
  end

  # What each feed was told about since `heads`. Advisory ids are random.
  defp log_rows(store, heads) do
    for {table, columns} <- @logs do
      sql = "SELECT #{columns} FROM #{table} WHERE rev > ?"
      {:ok, rows} = RecordTable.select(store.db, sql, [heads[table]])

      for row <- rows,
          do: List.update_at(row, -1, &String.replace(&1, ~r/advisory:.*/, "advisory"))
    end
    |> Enum.concat()
    |> Enum.sort()
  end

  defp row, do: {:row, :messages, @message}

  defp saved(store, address) do
    key = RecordCodec.encode_key(address)

    case RecordTable.select(
           store.db,
           "SELECT payload, checksum FROM relay_records WHERE key = ?",
           [{:blob, key}]
         ) do
      {:ok, [[payload, hash]]} ->
        {:ok, ^address, value} = RecordCodec.decode_row({key, payload, hash})
        {:ok, {:ok, value}}

      {:ok, []} ->
        {:ok, :error}
    end
  end

  defp records(engine),
    do: Enum.sort(RecordCodec.encode(engine, &AttentionServer.LargeData.persist_refs/1))

  defp path(store) do
    {:ok, [[_, "main", path]]} = RecordTable.select(store.db, "PRAGMA database_list")
    path
  end

  defp saved_records(store) do
    {:ok, rows} = RecordTable.rows(store.db)
    Enum.sort(rows)
  end

  defp index_rows(db) do
    for table <- ~w(relay_items relay_entries relay_feed relay_advisories relay_sessions
                    relay_authority relay_upload_refs),
        into: %{} do
      {:ok, rows} = RecordTable.select(db, "SELECT * FROM #{table}")
      {table, Enum.sort(rows)}
    end
  end

  defp start(directory, name) do
    {:ok, store} = Store.open_relay(Path.join(directory, name))
    {:ok, store} = Store.enable_change_log(store)

    apply_change(store, fn engine ->
      owner = String.duplicate("c", 64)
      {:ok, engine, _} = Engine.hosted_account_create(engine, "acct-1", true, @person, owner)
      {:ok, engine} = Engine.setup_device(engine, @person, @origin)
      {:ok, engine} = Engine.setup_device(engine, @person, @reader)
      {:ok, engine} = Engine.setup_sender(engine, @origin, @sender)
      engine
    end)
  end

  defp apply_change(store, change) do
    {next, :ok, touched} = Engine.with_touches(store.engine, &{change.(&1), :ok})
    {:ok, store} = Store.commit(store, {next, touched}, audit())
    store
  end

  defp commit(store, change) do
    {next, touched} = change(store.engine, change)
    assert MapSet.size(touched) > 0, "#{change} changed nothing"
    {:ok, store} = Store.commit(store, {next, touched}, audit())
    store
  end

  defp change(engine, :forward), do: forward(engine, 1, "m1", %{})

  defp change(engine, :forward_fyi) do
    fyi = %{"message_type" => "fyi", "answer_ui" => Message.seen_descriptor()}
    forward(engine, 7, "m2", fyi)
  end

  defp change(engine, :levels) do
    levels = [
      %{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil},
      %{"name" => "Urgent", "lower_bound" => 0.5, "bounce_after_days" => 1}
    ]

    wire(engine, 0, @reader, %{"type" => "levels_set", "ref" => "levels", "levels" => levels})
  end

  defp change(engine, :open),
    do: wire(engine, 2, @reader, about(%{"type" => "message_open", "request_revision" => 1}))

  defp change(engine, :discussion) do
    file = %{"name" => "f.txt", "data_base64" => Base.encode64("file")}
    turn = %{"type" => "discussion", "request_revision" => 1, "text" => "p", "files" => [file]}
    wire(engine, 3, @reader, about(turn))
  end

  defp change(engine, :reply) do
    {seq, _} =
      Enum.find(engine.origin_feeds[{@person, @origin}].entries, fn {_, entry} ->
        entry["kind"] == "discussion"
      end)

    reply = %{
      "type" => "conversation_reply",
      "request_revision" => 1,
      "in_reply_to" => seq,
      "text" => "o"
    }

    wire(engine, 4, @origin, about(reply))
  end

  defp change(engine, :read) do
    {{_, seq}, _} =
      Enum.find(engine.conversation_events, fn {_, event} -> event.payload["kind"] == "reply" end)

    read = %{"type" => "conversation_read", "read_through_conversation_seq" => seq}
    wire(engine, 5, @reader, about(read))
  end

  defp change(engine, :revise) do
    message = engine.messages[@message].message |> Map.put("title", "second title")

    wire(
      engine,
      6,
      @origin,
      about(%{
        "type" => "conversation_revise",
        "base_revision" => 1,
        "message" => Map.take(message, ~w(sender_id message_id created_at title))
      })
    )
  end

  defp change(engine, :answer),
    do:
      wire(
        engine,
        9,
        @reader,
        about(%{"type" => "answer", "request_revision" => 2, "answer" => "yes"})
      )

  defp change(engine, :bounce) do
    {next, :ok, touched} =
      Engine.with_touches(engine, fn engine ->
        score = %{"sender_id" => @sender, "message_id" => "m2", "score" => 0.9}
        scored = BounceDecision.record_scores(engine, @person, [score], at(8))
        {BounceDecision.evaluate_due(scored, at(8) + 30 * 86_400_000), :ok}
      end)

    {next, touched}
  end

  defp change(engine, :ack) do
    [%{"advisory_id" => id}] =
      Map.values(engine.advisory_feeds[{@person, @origin, @session}].entries)

    {next, :ok, touched} =
      Engine.with_touches(engine, fn engine ->
        {:ok, next, _} = BounceDecision.advisory_ack(engine, @origin, @session, id)
        {next, :ok}
      end)

    {next, touched}
  end

  defp forward(engine, n, id, fields), do: request(engine, n, @origin, send_frame(n, id, fields))

  defp send_frame(n, id, fields) do
    message = %{
      "sender_id" => @sender,
      "message_id" => id,
      "created_at" => 1,
      "title" => "private title",
      "body" => "b"
    }

    line(n, %{
      "type" => "forward",
      "session_handle" => @session,
      "route" => "claude-code",
      "cli_version" => "fixture",
      "unsupported_reason" => nil,
      "advisory_v1" => true,
      "message" => Map.merge(message, fields)
    })
  end

  defp about(fields), do: Map.merge(%{"sender_id" => @sender, "message_id" => "m1"}, fields)

  defp wire(engine, n, actor, frame), do: request(engine, n, actor, line(n, frame))

  defp line(n, frame) do
    op = "00000000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")
    frame |> Map.merge(%{"v" => 1, "op_id" => op}) |> JSON.encode_line()
  end

  defp request(engine, n, actor, line) do
    {next, {:ok, reply}, touched} = Engine.request_line_with_touches(engine, actor, line, at(n))
    {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
    {next, touched}
  end

  defp audit, do: %{person: @person, actor: "fixture", action: "fixture"}
  defp at(n), do: 1_000_000 + n * 50_000_000
end
