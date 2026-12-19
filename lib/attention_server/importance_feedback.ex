defmodule AttentionServer.ImportanceFeedback do
  @moduledoc """
  "Not pressing", "Buried" and the per-person trace (docs/client-api-v2.md,
  "Importance feedback").

  A person's switch is off unless Hosted's provisioning interface turned it on.
  The switch and the trace live in two SQL tables, created when a person is
  first switched on, so a Server nobody switched on has neither.

  A mark lives on the message record under a string key, which earlier Servers
  ignore. `"importance_mark"` is a mark that applies; switching the person off
  renames it to `"importance_mark_off"`, so nothing else needs the switch to
  know whether a mark applies.
  """

  alias AttentionServer.{BounceDecision, Engine, JSON, Message, Placement, SharedMessages}
  alias AttentionServer.ApiVersions.Connections
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Store.{RecordCodec, RecordTable}
  alias Exqlite.Sqlite3

  @people "harklight_importance_people"
  @trace "harklight_importance_trace"
  @mark "importance_mark"
  @off "importance_mark_off"
  @timing "importance_timing"

  @schema """
  CREATE TABLE IF NOT EXISTS #{@people} (
    person_id TEXT PRIMARY KEY NOT NULL,
    enabled INTEGER NOT NULL
  ) WITHOUT ROWID;
  CREATE TABLE IF NOT EXISTS #{@trace} (
    id INTEGER PRIMARY KEY,
    person_id TEXT NOT NULL,
    at_ms INTEGER NOT NULL,
    event TEXT NOT NULL,
    sender_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    request_revision INTEGER NOT NULL,
    score REAL,
    rank_place INTEGER,
    context TEXT,
    undone TEXT,
    answer_kind TEXT
  );
  CREATE INDEX IF NOT EXISTS #{@trace}_by_person ON #{@trace} (person_id, id);
  """

  ## The switch

  @doc "The people switched on, read once when the Relay starts."
  def load(nil), do: {:ok, MapSet.new()}

  def load(db) do
    with {:ok, true} <- table?(db, @people),
         {:ok, rows} <-
           RecordTable.select(db, "SELECT person_id FROM #{@people} WHERE enabled = 1", []) do
      {:ok, MapSet.new(rows, &hd/1)}
    else
      {:ok, false} -> {:ok, MapSet.new()}
      error -> error
    end
  end

  def enabled?(state, person),
    do: MapSet.member?(Map.get(state, :importance_feedback, MapSet.new()), person)

  @doc """
  Whether this device or browser is offered the feature. An agent's connection
  never is, even through the person's own API.
  """
  def offered?(state, %{person: person} = principal) do
    enabled?(state, person) and
      Connections.person_client?(state.store.engine, state.store.db, principal)
  end

  @doc """
  A rendered Item as `principal` may see it: an agent's connection may read the
  person's items, but is never told of a mark.
  """
  def visible_item(item, store, principal) do
    if is_map_key(item, @mark) and
         not Connections.person_client?(store.engine, store.db, principal),
       do: Map.delete(item, @mark),
       else: item
  end

  @doc """
  The person's ranking as if no message were marked, `{engine, view, item_ids}`
  with the marked items' IDs, or nil when no open message is marked. An agent's
  connection is served this, because a moved rank would tell it of a mark.
  """
  def unmarked(%Engine{} = engine, person, %{engine_entries: entries} = view) do
    keys =
      for %{"sender_id" => sender, "message_id" => id} <- entries,
          key = {person, sender, id},
          mark(engine.messages[key]),
          uniq: true,
          do: key

    if keys != [] do
      ids = Enum.map(keys, &Resources.item_id(engine.messages[&1]))
      messages = Enum.reduce(keys, engine.messages, &update_in(&2, [&1], fn record -> Map.delete(record, @mark) end))
      engine = %{engine | messages: messages}
      {_items, replies} = Placement.ranking_projection(engine, person)
      {shown, _entries} = Placement.client_view(engine, person, view, entries, replies)
      {engine, shown, ids}
    end
  end

  def unmarked(_engine, _person, _view), do: nil

  @doc "Applies the person's kept marks again, or stops applying them, with their return timing."
  def switch(%Engine{} = engine, person, enabled?) do
    {from, to} = if enabled?, do: {@off, @mark}, else: {@mark, @off}

    for {{^person, _, _} = key, %{^from => mark, terminal: nil}} <- engine.messages,
        reduce: engine do
      current ->
        current = if enabled?, do: current, else: BounceDecision.restore_timing(current, key)
        record = current.messages |> Map.fetch!(key) |> Map.delete(from) |> Map.put(to, mark)
        current = Engine.put_message(current, key, record)
        if enabled?, do: BounceDecision.hold_timing(current, key), else: current
    end
  end

  ## Marks

  @doc "The mark that applies to an open message, or nil."
  def mark(%{@mark => mark, terminal: nil}), do: mark
  def mark(_record), do: nil

  @doc "The record fields that hold a mark. Agents are never told about a change to them."
  def record_fields, do: [@mark, @off, @timing]

  def marked?(record), do: is_map(record) and Enum.any?(record_fields(), &is_map_key(record, &1))

  @doc "Sets `mark`, or clears it for nil, and the return timing that goes with it."
  def put_mark(%Engine{} = engine, key, mark) do
    engine = BounceDecision.restore_timing(engine, key)
    record = Map.fetch!(engine.messages, key)
    record = if mark, do: Map.put(record, @mark, mark), else: Map.delete(record, @mark)
    engine |> Engine.put_message(key, record) |> BounceDecision.hold_timing(key)
  end

  @doc "The score a marked message is ordered and served with."
  def effective_score("not_pressing", score), do: min(score, 0.45)
  def effective_score("buried", score), do: max(score, 0.80)

  @doc "The level a marked message is served with where a level is served."
  def effective_urgency("not_pressing", urgency) when urgency in ["now", "high"], do: "normal"
  def effective_urgency("buried", urgency) when urgency in ["normal", "low"], do: "high"
  def effective_urgency(_mark, urgency), do: urgency

  ## The trace

  @doc """
  One trace row for an ordinary message, with the ranker's own score and the
  message's place in the Priority order the person has now.
  """
  def row(state, {person, sender, id} = key, event, fields \\ %{}) do
    record = Map.fetch!(state.store.engine.messages, key)

    Map.merge(
      %{
        person_id: person,
        at_ms: state.clock.(),
        event: event,
        sender_id: sender,
        message_id: id,
        request_revision: Map.get(record, :revision, 1)
      },
      Map.merge(placement(state, key), fields)
    )
  end

  @doc "One trace row for a shared message, which is never ranked."
  def shared_row(state, person, record, event, fields) do
    Map.merge(
      %{
        person_id: person,
        at_ms: state.clock.(),
        event: event,
        sender_id: record.sender_id,
        message_id: record.id,
        request_revision: record.revision
      },
      fields
    )
  end

  defp placement(state, {person, sender, id}) do
    with %{algorithm: "jev-set", basis: "selected", engine_entries: raw, entries: shown} <-
           Map.get(state.priority_views, person),
         scores =
           for(
             %{"sender_id" => s, "message_id" => m, "score" => score} = entry <- raw,
             not is_map_key(entry, "conversation_seq"),
             into: %{},
             do: {{s, m}, score}
           ),
         {:ok, score} <- Map.fetch(scores, {sender, id}) do
      ranked =
        for entry <- shown,
            key = {entry["sender_id"], entry["message_id"]},
            is_map_key(scores, key),
            do: key

      # Alarms are served above every other message.
      {alarms, others} =
        Enum.split_with(ranked, fn {s, m} ->
          Message.alarm?(state.store.engine.messages[{person, s, m}].message)
        end)

      place = Enum.find_index(alarms ++ others, &(&1 == {sender, id}))
      %{score: score, rank_place: place && place + 1}
    else
      _ -> %{}
    end
  end

  @doc """
  Adds an `answered` row to the commit of a person's own answer or
  acknowledgement. A default answer, an expiry and an agent's write add none.
  """
  def trace_answer(audit, state, actor, next, %{"sender_id" => sender, "message_id" => id}) do
    old = state.store.engine

    with {:ok, %{person: person} = principal} <- Engine.principal(old, actor),
         true <- offered?(state, principal),
         key = {person, sender, id},
         %{} = before <- Map.get(old.messages, key),
         %{} = record <- Map.get(next.messages, key),
         kind when is_binary(kind) <- answer_kind(old, next, key, before, record) do
      Map.put(audit, :importance_trace, [row(state, key, "answered", %{answer_kind: kind})])
    else
      _ -> audit
    end
  end

  def trace_answer(audit, _state, _actor, _next, _command), do: audit

  defp answer_kind(
         _old,
         _next,
         _key,
         %{terminal: nil},
         %{terminal: %{state: "answered"} = terminal} = record
       ),
       do: outcome_kind(Resources.answer_outcome(record, terminal))

  defp answer_kind(old, next, key, before, record) do
    if not Resources.acknowledged?(old, key, before) and
         Resources.acknowledged?(next, key, record),
       do: "acknowledged"
  end

  defp outcome_kind(%{"kind" => kind}) when kind != "default", do: kind
  defp outcome_kind(_outcome), do: nil

  @doc "The same for a shared message, whose answers and Seen checkmark are each person's own."
  def trace_shared_answer(audit, state, next, record, recipient, operation) do
    with {:ok, %{person: person} = principal} <- Engine.principal(state.store.engine, audit.actor),
         kind when is_binary(kind) <- shared_answer_kind(next, record, recipient, operation),
         true <- offered?(state, principal) do
      row = shared_row(state, person, record, "answered", %{answer_kind: kind})
      Map.put(audit, :importance_trace, [row])
    else
      _ -> audit
    end
  end

  defp shared_answer_kind(next, _record, _recipient, {:answer, id}) do
    case next.shared_answers[id].outcome do
      %{"kind" => "seen"} -> "acknowledged"
      %{"kind" => kind} -> kind
    end
  end

  defp shared_answer_kind(_next, %{revision: revision}, %{seen_revision: seen}, :seen)
       when seen != revision,
       do: "acknowledged"

  defp shared_answer_kind(_next, _record, _recipient, _operation), do: nil

  @doc "The shared message behind a person's shared item, at the revision that person sees."
  def shared_item(engine, person, item) do
    with {:ok, record, recipient} <- SharedMessages.recipient_message(engine, person, item) do
      case recipient do
        %{frozen: %{revision: revision}} -> {:ok, %{record | revision: revision}}
        _ -> {:ok, record}
      end
    end
  end

  ## SQL

  @doc "Writes a commit's switch and trace rows, inside that commit's transaction."
  def write(db, audit) do
    with :ok <- write_switch(db, audit), do: append(db, Map.get(audit, :importance_trace, []))
  end

  defp write_switch(db, %{importance_switch: {person, enabled?}}) do
    with :ok <- Sqlite3.execute(db, @schema) do
      RecordTable.run(
        db,
        "INSERT INTO #{@people} (person_id, enabled) VALUES (?, ?) ON CONFLICT (person_id) DO UPDATE SET enabled = excluded.enabled",
        [person, if(enabled?, do: 1, else: 0)]
      )
    end
  end

  defp write_switch(_db, _audit), do: :ok

  @doc "Appends trace rows for people who are switched on."
  def append(db, rows) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      values = [
        row.person_id,
        row.at_ms,
        row.event,
        row.sender_id,
        row.message_id,
        row.request_revision,
        row[:score],
        row[:rank_place],
        if(row[:context], do: JSON.encode!(row.context)),
        row[:undone],
        row[:answer_kind]
      ]

      case RecordTable.run(
             db,
             """
             INSERT INTO #{@trace} (person_id, at_ms, event, sender_id, message_id, request_revision,
               score, rank_place, context, undone, answer_kind) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             """,
             values
           ) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  One person's trace, oldest first, read from the store at `path` without
  writing to it, so the Server may be running.
  """
  def read(path, person) when is_binary(path) and is_binary(person) do
    with true <- File.regular?(path) || {:error, :enoent},
         {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 5000"),
             :ok <- known_person(db, person),
             {:ok, true} <- table?(db, @trace),
             {:ok, rows} <-
               RecordTable.select(
                 db,
                 """
                 SELECT at_ms, event, sender_id, message_id, request_revision, score, rank_place,
                   context, undone, answer_kind FROM #{@trace} WHERE person_id = ? ORDER BY id
                 """,
                 [person]
               ) do
          {:ok, Enum.map(rows, &public_row/1)}
        else
          {:ok, false} -> {:ok, []}
          error -> error
        end
      after
        Sqlite3.close(db)
      end
    end
  end

  defp known_person(db, person) do
    key = RecordCodec.encode_key({:row, :persons, person})

    case RecordTable.select(db, "SELECT 1 FROM relay_records WHERE key = ?", [{:blob, key}]) do
      {:ok, []} -> {:error, :unknown_person}
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp public_row([at, event, sender, id, revision, score, place, context, undone, kind]) do
    row = %{
      "at_ms" => at,
      "event" => event,
      "sender_id" => sender,
      "message_id" => id,
      "request_revision" => revision,
      "score" => score,
      "rank_place" => place
    }

    context =
      with text when is_binary(text) <- context,
           {:ok, value} <- JSON.decode_line(text <> "\n"),
           do: value

    for {name, value} <- [{"context", context}, {"undone", undone}, {"answer_kind", kind}],
        value != nil,
        into: row,
        do: {name, value}
  end

  defp table?(db, table) do
    case RecordTable.select(db, "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", [
           table
         ]) do
      {:ok, rows} -> {:ok, rows != []}
      error -> error
    end
  end
end
