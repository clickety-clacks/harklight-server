defmodule AttentionServer.StoreScrubTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  # The Relay saves the records a change names. These tests leave a name out,
  # as a forgotten mark would, and check that Store.Scrub finds the record,
  # logs it, and saves it so that it survives a restart.

  alias AttentionServer.{BounceDecision, Engine, JSON, Message, Relay, Store}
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

  # Production trusts the marks, so a commit with one missing is accepted.
  setup do
    validation = Application.fetch_env!(:attention_server, :keyed_validation)
    Application.put_env(:attention_server, :keyed_validation, :incremental)
    on_exit(fn -> Application.put_env(:attention_server, :keyed_validation, validation) end)
  end

  test "the Relay finds, logs and saves a change that was not marked", %{tmp_dir: directory} do
    path = Path.join(directory, "relay.sqlite3")
    :ok = directory |> start("relay.sqlite3") |> Store.close()
    {:ok, relay} = Relay.start_link(store_path: path)

    log =
      capture_log(fn ->
        :sys.replace_state(relay, fn state ->
          {next, touched} = change(state.store.engine, :forward)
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
             "record=messages key=#{Base.encode16(key, case: :lower)} difference=not_saved outcome=repaired"

    for private <- [@person, @sender, "m1", "private title"], do: refute(line =~ private)

    expected = :sys.get_state(relay).store.engine.messages[@message].revisions
    :ok = GenServer.stop(relay)
    {:ok, relay} = Relay.start_link(store_path: path)
    assert :sys.get_state(relay).store.engine.messages[@message].revisions == expected
    :ok = GenServer.stop(relay)
  end

  # Every record of every change is left out in turn.
  @changes [:levels, :forward, :open, :discussion, :reply, :read, :revise, :answer, :forward_fyi, :bounce, :ack]
  for {change, number} <- Enum.with_index(@changes) do
    test "a repair of any record missing from #{change} leaves the store whole", %{tmp_dir: directory} do
      before = Enum.take(@changes, unquote(number))
      control = Enum.reduce(before, start(directory, "control"), &commit(&2, &1))
      {_next, touched} = change(control.engine, unquote(change))
      :ok = Store.close(control)
      assert MapSet.size(touched) > 0

      # A commit that names nothing is dropped whole, so memory cannot differ.
      for {address, n} <- Enum.with_index(Enum.sort(touched)), MapSet.size(touched) > 1 do
        store = Enum.reduce(before, start(directory, "#{n}"), &commit(&2, &1))
        {next, touched} = change(store.engine, unquote(change))

        case Store.commit(store, {next, MapSet.delete(touched, address)}, audit()) do
          {:ok, store} -> assert_repaired(store, "#{unquote(change)} without #{inspect(address)}")
          # An event and its counter are already refused apart.
          {:error, _, store} -> :ok = Store.close(store)
        end
      end
    end
  end

  test "a repair can save an event, its counter, and a removed record", %{tmp_dir: directory} do
    store = Enum.reduce([:forward, :open, :discussion], start(directory, "a"), &commit(&2, &1))
    {next, touched} = change(store.engine, :reply)
    events = for {:row, :conversation_events, _} = event <- touched, do: event
    left_out = [{:row, :conversation_highs, @person} | events]
    {:ok, store} = Store.commit(store, {next, MapSet.difference(touched, MapSet.new(left_out))}, audit())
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

  test "a record is logged and left alone when the save is newer or memory is invalid",
       %{tmp_dir: directory} do
    store = commit(start(directory, "a"), :forward)
    changed = put_in(store.engine.messages[@message].message["title"], "other title")
    :ok = Sqlite3.execute(store.db, "UPDATE relay_record_generation SET generation = generation + 1")
    before = saved(store, row())

    log = capture_log(fn -> assert scrub(changed) == changed end)
    assert log =~ "record=messages"
    assert log =~ "difference=changed outcome=saved_is_newer"
    assert saved(store, row()) == before

    :ok = Sqlite3.execute(store.db, "UPDATE relay_record_generation SET generation = generation - 1")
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
    :ok = RecordTable.run(store.db, "UPDATE relay_records SET payload = x'00' WHERE key = ?", [{:blob, key}])
    assert_repaired(store, "an unreadable row")
  end

  test "a store that agrees with memory is compared without a save", %{tmp_dir: directory} do
    store = Enum.reduce([:forward, :open, :discussion, :reply], start(directory, "a"), &commit(&2, &1))
    path = path(store)
    :ok = Store.close(store)
    {:ok, store} = Store.open(path, :keyed)

    # Earlier builds saved this derived member; loading ignores it.
    {key, payload, hash} = RecordCodec.encode_row({:member, :bounce_discussed_messages, @message}, true)

    :ok =
      RecordTable.run(store.db, "INSERT INTO relay_records VALUES (?, ?, ?, 1)", [
        {:blob, key},
        {:blob, payload},
        {:blob, hash}
      ])

    assert capture_log(fn -> assert scrub(store) == store end) == ""
    :ok = Store.close(store)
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
    case Scrub.step(store, cursor) do
      {store, {:saved, <<0>>}} -> store
      {store, cursor} -> scrub(store, cursor)
    end
  end

  defp row, do: {:row, :messages, @message}

  defp saved(store, address) do
    key = RecordCodec.encode_key(address)

    case RecordTable.select(store.db, "SELECT payload, checksum FROM relay_records WHERE key = ?", [{:blob, key}]) do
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

    reply = %{"type" => "conversation_reply", "request_revision" => 1, "in_reply_to" => seq, "text" => "o"}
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

    wire(engine, 6, @origin, about(%{
      "type" => "conversation_revise",
      "base_revision" => 1,
      "message" => Map.take(message, ~w(sender_id message_id created_at title))
    }))
  end

  defp change(engine, :answer),
    do: wire(engine, 9, @reader, about(%{"type" => "answer", "request_revision" => 2, "answer" => "yes"}))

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

  defp forward(engine, n, id, fields) do
    message = %{
      "sender_id" => @sender,
      "message_id" => id,
      "created_at" => 1,
      "title" => "private title",
      "body" => "b"
    }

    wire(engine, n, @origin, %{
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

  defp wire(engine, n, actor, frame) do
    op = "00000000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")
    line = frame |> Map.merge(%{"v" => 1, "op_id" => op}) |> JSON.encode_line()
    {next, {:ok, reply}, touched} = Engine.request_line_with_touches(engine, actor, line, at(n))
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply), inspect(frame)
    {next, touched}
  end

  defp audit, do: %{person: @person, actor: "fixture", action: "fixture"}
  defp at(n), do: 1_000_000 + n * 50_000_000
end
