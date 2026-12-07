defmodule AttentionServer.Store.KeyedBounceValidationTest do
  # W3c: bounce state (inventory rows 29-34) and the open default index (#3)
  # checked per touched address. Each refused proposal is refused by the
  # whole-state check; the per-address verdict must refuse it for the stated
  # reason, and committing it through the keyed Store, which runs both
  # validators in the test environment and raises when they disagree, must
  # fail. The acceptance tests commit real bounce transitions with the touched
  # set the engine reports.
  use ExUnit.Case, async: true

  alias AttentionServer.{BounceDecision, Engine, JSON, LargeData, Store}
  alias AttentionServer.Store.{RecordCodec, RecordTable}
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @moduletag :capture_log

  @person "a"
  @other "b"
  @sender "app:test/worker"
  @origin String.duplicate("a", 64)
  @reader String.duplicate("b", 64)
  @handle "00000000-0000-4000-8000-000000000001"
  @m1 {@person, @sender, "m1"}
  @m2 {@person, @sender, "m2"}
  @m3 {@person, @sender, "m3"}
  @feed {@person, @origin, @handle}
  @default_at 10_000_000_000_000

  setup %{tmp_dir: directory} do
    path = Path.join(directory, "state.sqlite3")
    {:ok, legacy} = Store.open(path)
    {:ok, engine} = Engine.setup_person(legacy.engine, @person)
    {:ok, engine} = Engine.setup_person(engine, @other)
    {:ok, engine} = Engine.setup_device(engine, @person, @origin)
    {:ok, engine} = Engine.setup_device(engine, @person, @reader)
    {:ok, engine} = Engine.setup_sender(engine, @origin, @sender)

    engine =
      [
        forward("m1"),
        forward("m2", %{
          "default" => %{"value" => %{"acknowledgment" => "seen"}, "at" => @default_at}
        }),
        forward("m3")
      ]
      |> Enum.with_index(1)
      |> Enum.reduce(engine, fn {frame, n}, engine ->
        raw = frame |> Map.merge(%{"v" => 1, "op_id" => op(n)}) |> JSON.encode_line()
        {engine, {:ok, response}} = Engine.request_line(engine, @origin, raw, 1_000 + n)
        refute response =~ ~s("type":"error"), response
        engine
      end)

    # Recreate retained pre-priority rows so these tests drive the original
    # score, deferral, and migration paths from an unselected revision.
    engine =
      Enum.reduce([@m1, @m2, @m3], engine, fn key, current ->
        put_in(current.bounce_revisions[key].revisions[1].selection, nil)
      end)
      |> BounceDecision.rebuild_indexes()

    {:ok, legacy} = Store.commit(legacy, engine, audit())
    :ok = Store.close(legacy)
    {:ok, staged} = Store.open(path, :keyed_cutover)
    :ok = Store.close(staged)
    {:ok, store} = Store.open(path, :keyed)
    on_exit(fn -> Store.close(store) end)
    %{store: store, path: path}
  end

  # --- acceptance --------------------------------------------------------------

  describe "real bounce transitions commit with the reported touches" do
    test "score, defer, requeue, bounce and acknowledge", %{store: store, path: path} do
      store = scored(store)
      assert selection(store.engine, @m1)["decision"] == "pending"
      assert BounceDecision.next_deadline(store.engine) == due(store.engine)

      store = deferred(store)
      assert selection(store.engine, @m1)["decision"] == "pending"
      assert MapSet.size(store.engine.bounce_waiting_routes[@feed]) == 2
      assert BounceDecision.next_deadline(store.engine) == nil

      store = requeued(store)
      refute Map.has_key?(store.engine.bounce_waiting_routes, @feed)
      assert BounceDecision.next_deadline(store.engine) == due(store.engine)

      store = transition(store, &BounceDecision.evaluate_due(&1, due(&1, @m3) + 50))
      assert selection(store.engine, @m1)["decision"] == "bounced"
      assert selection(store.engine, @m3)["decision"] == "bounced"
      assert store.engine.advisory_feeds[@feed].high == 2

      id = advisory_id(store.engine, 2)
      store = transition(store, &ack(&1, id))
      assert store.engine.advisory_feeds[@feed].receipts == MapSet.new([id])

      # Acknowledging again changes nothing.
      store = transition(store, &ack(&1, id))

      :ok = Store.close(store)
      assert {:ok, reopened} = Store.open(path, :keyed)
      assert reopened.engine.advisory_feeds == store.engine.advisory_feeds

      for key <- [@m1, @m3] do
        assert BounceDecision.fully_bounced?(reopened.engine.messages[key])

        assert reopened.engine.messages[key].terminal == nil
      end

      assert reopened.engine.route_b_index.unresolved_count_by_person[@person] == 1
      assert AttentionServer.RouteBIndex.push_badge(reopened.engine.route_b_index, @person) == 1
      :ok = Store.close(reopened)

      original = File.read!(path)
      files = File.ls!(Path.dirname(path)) |> Enum.sort()
      assert {:ok, preview_engine} = Store.read_stopped_engine(path)
      assert preview_engine.advisory_feeds == store.engine.advisory_feeds
      assert File.read!(path) == original
      assert Enum.sort(File.ls!(Path.dirname(path))) == files

      # Preview also reads the same record encoding behind a FORMAT30 anchor.
      {:ok, db} = Sqlite3.open(path)
      payload = :erlang.term_to_binary({:attention_relay_keyed_state, 30, RecordCodec.identity()})
      checksum = :crypto.hash(:sha256, payload)
      assert :ok = RecordTable.run(db, "UPDATE relay_state SET payload = ?, checksum = ? WHERE id = 1", [
        {:blob, payload}, {:blob, checksum}
      ])
      assert :ok = Sqlite3.close(db)

      original = File.read!(path)
      assert {:ok, preview_engine} = Store.read_stopped_engine(path)
      assert preview_engine.advisory_feeds == store.engine.advisory_feeds
      assert File.read!(path) == original
    end

    test "a due revision in a supported session bounces directly", %{store: store} do
      store = transition(store, &supported/1) |> scored()
      store = transition(store, &BounceDecision.evaluate_due(&1, due(&1)))
      assert selection(store.engine, @m1)["decision"] == "bounced"
      assert store.engine.bounce_waiting_routes == %{}
    end

    test "revising, opening, discussing and answering scored messages", %{store: store} do
      store = scored(store)

      store =
        wire(store, @origin, 20, %{
          "type" => "conversation_revise",
          "sender_id" => @sender,
          "message_id" => "m1",
          "base_revision" => 1,
          "message" => message("m1", "revised")
        })

      assert store.engine.messages[@m1].revision == 2
      assert store.engine.bounce_revisions[@m1].current_substantive_revision == 2
      assert selection(store.engine, @m1, 1)["reason"] == "superseded"

      store = wire(store, @reader, 21, opened("m1", 2))
      assert MapSet.member?(store.engine.opened_revisions, {@person, @sender, "m1", 2})

      store =
        wire(store, @reader, 22, %{
          "type" => "discussion",
          "sender_id" => @sender,
          "message_id" => "m3",
          "request_revision" => 1,
          "text" => "p"
        })

      assert MapSet.member?(store.engine.bounce_discussed_messages, @m3)

      store =
        wire(store, @reader, 23, %{
          "type" => "answer",
          "sender_id" => @sender,
          "message_id" => "m2",
          "answer" => %{"acknowledgment" => "seen"}
        })

      refute Map.has_key?(store.engine.open_default_index, @m2)

      store = transition(store, &BounceDecision.evaluate_due(&1, due(&1, @m3)))
      assert selection(store.engine, @m3)["reason"] == "person_discussion"
    end

    test "a pending revision superseded while waiting leaves its route", %{store: store} do
      store = deferred(store)

      store =
        wire(store, @origin, 20, %{
          "type" => "conversation_revise",
          "sender_id" => @sender,
          "message_id" => "m1",
          "base_revision" => 1,
          "message" => message("m1", "revised")
        })

      assert store.engine.bounce_waiting_routes[@feed] == MapSet.new([{@m3, 1}])
    end
  end

  # --- states --------------------------------------------------------------------

  defp scored(store) do
    entries =
      for id <- ["m1", "m3"],
          do: %{"sender_id" => @sender, "message_id" => id, "score" => 0.9}

    transition(store, &BounceDecision.record_scores(&1, @person, entries, 2_000))
  end

  defp deferred(store) do
    store = scored(store)
    transition(store, &BounceDecision.evaluate_due(&1, due(&1, @m3)))
  end

  defp requeued(store),
    do: transition(store, &(&1 |> supported() |> BounceDecision.requeue_supported_session(@feed)))

  defp supported(engine) do
    session = engine.origin_sessions[@feed]
    Engine.put_row(engine, :origin_sessions, @feed, put_in(session.support["advisory_v1"], true))
  end

  defp ack(engine, id) do
    {:ok, engine, _reply} = BounceDecision.advisory_ack(engine, @origin, @handle, id)
    engine
  end

  defp due(engine, key \\ @m1), do: selection(engine, key)["due_at_ms"]

  defp selection(engine, key, revision \\ nil) do
    state = engine.bounce_revisions[key]
    get_in(state, [:revisions, revision || state.current_substantive_revision, :selection])
  end

  defp advisory_id(engine, seq), do: engine.advisory_feeds[@feed].entries[seq]["advisory_id"]

  # --- helpers -------------------------------------------------------------------

  defp transition(store, fun) do
    {next, :ok, touched} = Engine.with_touches(store.engine, &{fun.(&1), :ok})
    assert MapSet.subset?(codec_diff(store.engine, next), touched)
    assert :ok = Store.incremental_verdict(store, next, touched)
    assert {:ok, store} = Store.commit(store, {next, touched}, audit())
    store
  end

  defp wire(store, actor, n, frame) do
    {next, {:ok, response}, touched} =
      Engine.request_line_with_touches(store.engine, actor, line(n, frame), 3_000 + n)

    refute response =~ ~s("type":"error"), response
    assert :ok = Store.incremental_verdict(store, next, touched)
    assert {:ok, store} = Store.commit(store, {next, touched}, audit())
    store
  end

  defp line(n, frame), do: frame |> Map.merge(%{"v" => 1, "op_id" => op(n)}) |> JSON.encode_line()

  defp op(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  defp opened(id, revision),
    do: %{
      "type" => "message_open",
      "sender_id" => @sender,
      "message_id" => id,
      "request_revision" => revision
    }

  defp forward(id, extra \\ %{}) do
    %{
      "type" => "forward",
      "session_handle" => @handle,
      "route" => "claude-code",
      "cli_version" => "1",
      "unsupported_reason" => nil,
      "advisory_v1" => false,
      "message" => Map.merge(message(id), extra)
    }
  end

  defp message(id, title \\ nil) do
    %{
      "sender_id" => @sender,
      "message_id" => id,
      "created_at" => 1,
      "title" => title || id,
      "message_type" => "fyi",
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
  end

  defp audit, do: %{person: @person, actor: @origin, action: "keyed_bounce_probe"}

  defp codec_diff(old, next) do
    a = encode(old)
    b = encode(next)

    MapSet.union(MapSet.new(Map.keys(a)), MapSet.new(Map.keys(b)))
    |> Enum.reject(&(Map.fetch(a, &1) === Map.fetch(b, &1)))
    |> MapSet.new(&elem(:erlang.binary_to_term(&1), 1))
  end

  defp encode(engine) do
    Map.new(RecordCodec.encode(LargeData.persist_refs(engine)), fn {key, bytes, _} ->
      {key, bytes}
    end)
  end
end
