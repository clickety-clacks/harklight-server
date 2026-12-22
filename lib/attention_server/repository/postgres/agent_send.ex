defmodule AttentionServer.Repository.Postgres.AgentSend do
  @moduledoc false

  alias AttentionServer.{ChangeLog, Engine}
  alias AttentionServer.AgentAPI.FeedActivity
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Migration.ImportMessages

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    BaselineRanks,
    Certificates,
    InboxCounts,
    Operations,
    Settings,
    Transaction,
    Wake
  }

  def execute(%{person: person, key: origin} = actor, mode, op, digest, prepare, project, at) do
    scope = {person, origin}

    result =
      Transaction.run([], fn _ ->
        with :ok <- Certificates.lock_device(actor, mode),
             {:ok, serving?} <- Settings.lock_agent_account(person),
             {:ok, {status, body, replayed?}} <-
               execute_operation(serving?, {person, origin, op}, digest, prepare, project, at),
             {:ok, heads} <- if(replayed?, do: {:ok, %{}}, else: feed_heads(scope)),
             :ok <- Wake.publish(heads) do
          {:ok, {{status, body, replayed?}, heads}}
        end
      end)

    case result do
      {:ok, {response, heads}} ->
        :ok = ChangeLog.notify(heads)
        {:ok, response}

      error ->
        error
    end
  end

  defp execute_operation(true, {person, origin, _} = address, digest, prepare, project, at) do
    Operations.execute_client(
      address,
      digest,
      at,
      fn ->
        with {:ok, key, frame} <- prepare.(), do: insert({person, origin}, key, frame, at)
      end,
      project
    )
  end

  defp execute_operation(false, address, digest, _prepare, project, at) do
    with {:ok, {status, receipt}} <- Operations.lookup_agent(address, digest, at),
         {:ok, body} <- project.(receipt) do
      {:ok, {status, body, true}}
    end
  end

  defp insert({person, origin} = scope, {person, _, _} = key, frame, at) do
    person_scope = {person, ""}

    with {:ok, %{seed: seed}} <- Settings.for_person(person),
         {:ok, heads} <- Transaction.lock_streams(%{person_scope => seed, scope => 0}),
         {:ok, view} <- Settings.for_person(person),
         {:ok, engine} <- load(scope, frame["session_handle"], view),
         {next, {:ok, fields}, touched} <-
           Engine.with_touches(engine, &Engine.request_command(&1, origin, frame, at)),
         record = Map.fetch!(next.messages, key),
         item = Resources.item_id(record),
         :ok <- InboxCounts.increment(person),
         {:ok, head} <-
           Transaction.append(heads, person_scope, [change("counts", "counts", nil, at)]),
         :ok <- BaselineRanks.insert(key, record, head, at),
         :ok <- write_session(scope, next, record.session_handle),
         :ok <- write_item(key, record, item),
         :ok <- write_facts(next, touched),
         :ok <- persist_highs(scope, next, record),
         {:ok, agent_head} <-
           Transaction.append(heads, scope, [
             change("message", ChangeLog.item_resource(key), record.session_handle, at)
           ]) do
      outcome = Map.take(fields, ["field_warnings"]) |> Map.put("rev", agent_head)

      {:ok, 200,
       %{
         "agent_write" => 1,
         "item_id" => item,
         "include_message" => true,
         "entry_position" => nil,
         "outcome" => outcome
       }}
    else
      {_, {:error, reason, field, terminal}, _} -> {:error, {:engine, reason, field, terminal}}
      {:error, _} = error -> error
    end
  end

  # Only the counters, account settings and addressed session are read.
  # The request engine is for command semantics; PostgreSQL owns live state.
  defp load({person, origin} = scope, handle, view) do
    with {:ok, %{rows: [[free, feed]]}} <-
           Transaction.query(
             """
             SELECT coalesce((SELECT high FROM harklight.allocation_highs
                      WHERE person_id=$1 AND origin_key='' AND session_handle='' AND kind='free_order'),0),
                    coalesce((SELECT high FROM harklight.allocation_highs
                      WHERE person_id=$1 AND origin_key=$2 AND session_handle='' AND kind='origin_feed'),0)
             """,
             [person, origin]
           ),
         {:ok, sessions} <- load_session(scope, handle) do
      bounce =
        case Map.fetch(view.attributes, :bounce_levels) do
          {:ok, levels} -> %{person => levels}
          :error -> %{}
        end

      {:ok,
       %Engine{
         persons: %{person => view.accepted_high},
         devices: %{origin => %{person: person, revoked: false}},
         bounce_levels: bounce,
         free_order_highs: %{person => free},
         origin_feeds: %{scope => %{high: feed, entries: %{}}},
         origin_sessions: sessions
       }}
    end
  end

  defp load_session(_scope, nil), do: {:ok, %{}}

  defp load_session({person, origin}, handle) do
    case Transaction.query(
           "SELECT attributes FROM harklight.origin_sessions WHERE person_id=$1 AND origin_key=$2 AND handle=$3",
           [person, origin, handle]
         ) do
      {:ok, %{rows: [[body]]}} ->
        with {:ok, attributes} <- Attributes.decode(body),
             do: {:ok, %{{person, origin, handle} => attributes}}

      {:ok, %{rows: []}} ->
        {:ok, %{}}

      error ->
        error
    end
  end

  defp write_session(_scope, _engine, nil), do: :ok

  defp write_session({person, origin}, engine, handle) do
    write(
      """
      INSERT INTO harklight.origin_sessions (person_id, origin_key, handle, attributes)
      VALUES ($1,$2,$3,$4)
      ON CONFLICT (person_id, origin_key, handle) DO UPDATE SET attributes=excluded.attributes
      """,
      [
        person,
        origin,
        handle,
        Attributes.encode(engine.origin_sessions[{person, origin, handle}])
      ]
    )
  end

  defp write_item({person, sender, external} = key, record, item) do
    id = ImportMessages.id(key, record)

    attrs =
      Map.drop(record, [
        :message,
        :origin,
        :session_handle,
        :revision,
        :accepted_seq,
        :free_order,
        :accepted_at,
        :terminal
      ])

    recipient = %{visible: true, substantive_revision: 1, origin_result: nil}

    summary = %{
      source_key: key,
      chat_started: false,
      latest_origin_reply_seq: nil,
      unread_replies: 0
    }

    with :ok <-
           write(
             """
             INSERT INTO harklight.messages
               (id, person_id, origin_key, sender_id, message_id, session_handle, revision,
                accepted_at_ms, accepted_position, free_order, attributes)
             VALUES ($1,$2,$3,$4,$5,$6,1,$7,$8,$9,$10)
             """,
             [
               id,
               person,
               record.origin,
               sender,
               external,
               record.session_handle,
               record.accepted_at,
               record.accepted_seq,
               record.free_order,
               Attributes.encode(attrs)
             ]
           ),
         :ok <-
           write(
             "INSERT INTO harklight.message_revisions VALUES ($1,1,$2,$3)",
             [id, record.accepted_at, Attributes.encode(record.message)]
           ),
         :ok <-
           write(
             "INSERT INTO harklight.message_recipients (message_id,person_id,item_id,attributes) VALUES ($1,$2,$3,$4)",
             [id, person, item, Attributes.encode(recipient)]
           ),
         :ok <-
           write(
             "INSERT INTO harklight.conversations (id,message_id,attributes) VALUES ($1,$1,$2)",
             [id, Attributes.encode(summary)]
           ),
         :ok <- fact("ordinary_revision_files", {person, item, 1}, []),
         :ok <- fact("ordinary_item_files", {person, item, 1}, []),
         :ok <- fact("ordinary_entry_view_state", {person, item}, true) do
      availability = FeedActivity.committed_availability(record, nil, nil, %{})
      fact("ordinary_item_availability", {person, item}, availability)
    end
  end

  defp write_facts(engine, touched) do
    Enum.reduce_while(touched, :ok, fn address, :ok ->
      case write_fact(engine, address) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The normalized message and revision rows already carry this record.
  defp write_fact(_engine, {:row, :messages, _key}), do: :ok

  defp write_fact(engine, {:row, family, key} = address) do
    fact(Atom.to_string(family), address, Map.fetch!(Map.fetch!(engine, family), key))
  end

  defp write_fact(engine, {:origin_feed, {person, origin} = scope, {:entry, position}} = address) do
    entry = engine.origin_feeds[scope].entries[position]

    with :ok <-
           write(
             "INSERT INTO harklight.origin_feed_entries (person_id,origin_key,session_handle,position,body) VALUES ($1,$2,$3,$4,$5)",
             [person, origin, entry["session_handle"], position, Attributes.encode(entry)]
           ),
         do: fact("origin_feeds", address, entry)
  end

  defp write_fact(engine, {:origin_feed, scope, :high} = address),
    do: fact("origin_feeds", address, engine.origin_feeds[scope].high)

  defp persist_highs({person, origin} = scope, engine, record) do
    with :ok <- high(person, "", "accepted", record.accepted_seq),
         :ok <- high(person, "", "free_order", record.free_order) do
      high(person, origin, "origin_feed", engine.origin_feeds[scope].high)
    end
  end

  defp high(person, origin, kind, value) do
    write(
      """
      INSERT INTO harklight.allocation_highs (person_id, origin_key, session_handle, kind, high)
      VALUES ($1,$2,'',$3,$4)
      ON CONFLICT (person_id,origin_key,session_handle,kind) DO UPDATE SET high=excluded.high
      """,
      [person, origin, kind, value]
    )
  end

  defp fact(family, key, body) do
    write(
      """
      INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)
      ON CONFLICT (family,address) DO UPDATE SET body=excluded.body
      """,
      [family, Attributes.key(key), Attributes.encode(body)]
    )
  end

  defp write(sql, params) do
    case Transaction.query(sql, params) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, _} -> {:error, :storage_unavailable}
      error -> error
    end
  end

  defp change(kind, resource, session, at),
    do: %{
      kind: kind,
      resource_id: resource,
      session_handle: session,
      created_at_ms: at,
      first_seen_at_ms: nil
    }

  defp feed_heads({person, origin}) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             "SELECT origin_key, head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key IN ('',$2)",
             [person, origin]
           ) do
      {:ok,
       Map.new(rows, fn
         ["", head] -> {person, head}
         [^origin, head] -> {{:agent, person, origin}, head}
       end)}
    end
  end
end
