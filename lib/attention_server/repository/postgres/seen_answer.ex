defmodule AttentionServer.Repository.Postgres.SeenAnswer do
  @moduledoc false

  alias AttentionServer.{ChangeLog, Conversation, Engine, JSON, Message}
  alias AttentionServer.AgentAPI.Advisories
  alias AttentionServer.ClientAPI.BulkSeen
  alias AttentionServer.Migration.ImportAnswers

  alias AttentionServer.Repository.Postgres.{
    AgentMessage,
    Attributes,
    BaselineRanks,
    InboxCounts,
    OrdinarySeen,
    Repo,
    SeenMarker,
    Transaction
  }

  # OrdinarySeen has locked the item and checked eligibility. The transaction
  # also owns the derived projections; propagate any projection error so that
  # allocation, terminal state, and receipts are rolled back with them.
  def persist(
        %{key: {person, sender, message_id}, record: record} = row,
        %{kind: :device, key: actor_key} = actor,
        op,
        at,
        project
      ) do
    %{"actions" => [%{"value" => value}]} = Message.seen_descriptor()

    frame = %{
      "sender_id" => sender,
      "message_id" => message_id,
      "request_revision" => record.revision,
      "answer" => value,
      "answer_path" => "choice"
    }

    build = &Engine.terminal_record(frame, true, actor, op, &1, at)

    follow = fn _row, terminal ->
      with :ok <-
             insert_fact(:receipts, {person, actor_key, op}, %{
               semantic: JSON.canonical(Engine.terminal_semantic(frame, true)),
               reply: %{"seq" => terminal.seq}
             }),
           do: {:ok, :marked}
    end

    commit(row, :typed, build, follow, at, project)
  end

  # FORMAT32 sweeps the default after eligibility but before the admitted
  # operation. A typed answer is then closed, while an open marker can
  # proceed. Both use the terminal transaction's single resource update.
  def settle_default(%{record: record} = row, actor, op, at) do
    build = &Engine.default_terminal_record(record, &1, at)

    follow =
      case BulkSeen.operation(record) do
        :answer ->
          fn _row, _terminal -> {:ok, :ineligible} end

        :seen ->
          fn row, terminal ->
            SeenMarker.persist_after_default(put_in(row.record.terminal, terminal), actor, op, at)
          end
      end

    commit(row, :default, build, follow, at, &BaselineRanks.refresh_current/4)
  end

  defp commit(%{key: {person, _, _} = key, record: record} = row, kind, build, follow, at, project) do
    with true <- Repo.in_transaction?(),
         {:ok, heads} <- OrdinarySeen.lock_streams(row),
         {:ok, advisories} <- supported_advisories(kind, row),
         {:ok, seq} <- next_accepted(person),
         terminal = build.(seq),
         :ok <- unchanged_advisories(advisories, key, record, terminal),
         {:ok, entry} <- origin_entry(person, record, key, terminal),
         :ok <- put_terminal(row, terminal),
         :ok <- insert_fact(:events, {person, seq}, lifecycle(key, entry)),
         {:ok, outcome} <- follow.(row, terminal),
         :ok <- InboxCounts.decrement(person),
         {:ok, settings_changed?} <- queue_push_hints(person, seq, at),
         :ok <- append_changes(row, heads, settings_changed?, at),
         :ok <- project.(row, terminal, entry, at) do
      {:ok, outcome}
    else
      false -> {:error, :transaction_required}
      {:error, _} = error -> error
    end
  end

  defp supported_advisories(:typed, %{key: {person, _, _} = key, record: record, sub: sub}) do
    scope = {person, record.origin}

    with notices when is_map(notices) <- Map.get(record, "item_advisories", %{}),
         true <- Enum.all?(notices, fn {_, notice} ->
           match?(%{"request_revision" => revision} when is_integer(revision) and revision > 0, notice)
         end),
         {:ok, facts} <- AgentMessage.advisory_facts(scope, key, record),
         false <- Map.has_key?(facts, :advisory_feeds),
         true <- map_size(notices) == 0 or current_revision?(facts, key, record.revision, sub),
         engine = struct!(Engine, Map.put(facts, :messages, %{key => record})),
         rendered = Advisories.for_message(engine, scope, key),
         true <- Enum.all?(rendered, &(&1["moot"] == true)) do
      {:ok, {scope, engine, rendered}}
    else
      _ -> {:error, :advisory_projection_unavailable}
    end
  end

  defp supported_advisories(:default, %{key: {person, _, _}, record: record}) do
    case Map.get(record, "item_advisories", %{}) do
      advisories when is_map(advisories) and map_size(advisories) == 0 ->
        case Transaction.query(
               """
               SELECT EXISTS (SELECT 1 FROM harklight.advisory_feed_entries
                 WHERE person_id = $1 AND origin_key = $2 AND session_handle = $3)
               """,
               [person, record.origin, record.session_handle]
             ) do
          {:ok, %{rows: [[false]]}} -> {:ok, nil}
          {:ok, %{rows: [[true]]}} -> {:error, :advisory_projection_unavailable}
          {:error, _} = error -> error
        end

      _ ->
        {:error, :advisory_projection_unavailable}
    end
  end

  defp current_revision?(facts, key, raw, sub) do
    match?(
      %{current_substantive_revision: ^sub, raw_to_substantive: %{^raw => ^sub}},
      get_in(facts, [:bounce_revisions, key])
    )
  end

  defp unchanged_advisories(nil, _key, _record, _terminal), do: :ok

  defp unchanged_advisories({scope, engine, expected}, key, record, terminal) do
    engine = put_in(engine.messages[key], %{record | terminal: terminal})

    if Advisories.for_message(engine, scope, key) == expected,
      do: :ok,
      else: {:error, :advisory_projection_unavailable}
  end

  defp next_accepted(person) do
    with {:ok, %{rows: [[seq]]}} <-
           Transaction.query(
             """
             UPDATE harklight.allocation_highs SET high = high + 1
             WHERE person_id = $1 AND origin_key = '' AND session_handle = '' AND kind = 'accepted'
             RETURNING high
             """,
             [person]
           ),
         :ok <- put_high("persons", {:row, :persons, person}, seq) do
      {:ok, seq}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp origin_entry(person, record, key, terminal) do
    case Conversation.terminal_fact(record, key, terminal) do
      nil ->
        {:ok, nil}

      fact ->
        scope = {person, record.origin}

        with {:ok, position} <- next_origin(scope),
             entry = Conversation.stamp_entry(fact, position),
             :ok <-
               write_one(
                 """
                 INSERT INTO harklight.origin_feed_entries
                   (person_id, origin_key, session_handle, position, body)
                 VALUES ($1, $2, $3, $4, $5)
                 """,
                 [
                   person,
                   record.origin,
                   record.session_handle,
                   position,
                   Attributes.encode(entry)
                 ]
               ),
             :ok <- insert("origin_feeds", {:origin_feed, scope, {:entry, position}}, entry) do
          {:ok, entry}
        end
    end
  end

  defp next_origin({person, origin} = scope) do
    with {:ok, %{rows: [[position]]}} <-
           Transaction.query(
             """
             INSERT INTO harklight.allocation_highs AS allocation
               (person_id, origin_key, session_handle, kind, high)
             VALUES ($1, $2, '', 'origin_feed', 1)
             ON CONFLICT (person_id, origin_key, session_handle, kind)
             DO UPDATE SET high = allocation.high + 1
             RETURNING high
             """,
             [person, origin]
           ),
         :ok <- put_high("origin_feeds", {:origin_feed, scope, :high}, position) do
      {:ok, position}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp put_terminal(%{id: id, item: item, key: {person, _, _}, record: record}, terminal) do
    with :ok <-
           write_one(
             "UPDATE harklight.messages SET terminal = $2 WHERE id = $1 AND terminal IS NULL",
             [id, Attributes.encode(terminal)]
           ) do
      write_one(
        """
        INSERT INTO harklight.answers (id, message_id, person_id, request_revision, body)
        VALUES ($1, $2, $3, $4, $5)
        """,
        [
          ImportAnswers.id(id, record.revision),
          id,
          person,
          record.revision,
          Attributes.encode(%{terminal: terminal, item_id: item})
        ]
      )
    end
  end

  defp lifecycle(key, nil), do: %{kind: :lifecycle, key: key}

  defp lifecycle(key, entry) do
    %{kind: :lifecycle, key: key, payload: Map.take(entry, ["event_id", "request_revision"])}
  end

  defp queue_push_hints(person, seq, at) do
    with {:ok, %{rows: devices}} <-
           Transaction.query(
             "SELECT key FROM harklight.principals WHERE person_id = $1 AND kind = 'device' ORDER BY key",
             [person]
           ) do
      Enum.reduce_while(devices, {:ok, false}, fn [device], {:ok, changed?} ->
        case queue_push_hint({person, device}, seq, at) do
          {:ok, queued?} -> {:cont, {:ok, changed? or queued?}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp queue_push_hint(key, seq, at) do
    address = Attributes.key({:row, :push_bindings, key})
    cursor = Attributes.key({:row, :cursors, key})

    case Transaction.query(
           """
           SELECT binding.body, cursor.body FROM harklight.compatibility_facts AS binding
           LEFT JOIN harklight.compatibility_facts AS cursor
             ON cursor.family = 'cursors' AND cursor.address = $2
           WHERE binding.family = 'push_bindings' AND binding.address = $1
           FOR UPDATE OF binding
           """,
           [address, cursor]
         ) do
      {:ok, %{rows: []}} ->
        {:ok, false}

      {:ok, %{rows: [[body, cursor_body]]}} ->
        with {:ok, %{active: active?} = binding} <- Attributes.decode(body),
             {:ok, high} when is_integer(high) and high >= 0 <- decode_cursor(cursor_body) do
          next =
            if active? and seq > high,
              do: Engine.queue_push_binding(binding, seq, at, false),
              else: binding

          if next == binding do
            {:ok, false}
          else
            with :ok <- update("push_bindings", address, next), do: {:ok, true}
          end
        else
          _ -> {:error, :storage_unavailable}
        end

      {:error, _} = error ->
        error
    end
  end

  defp decode_cursor(nil), do: {:ok, 0}
  defp decode_cursor(body), do: Attributes.decode(body)

  defp append_changes(%{key: {person, _, _} = key, record: record}, heads, settings?, at) do
    resource = ChangeLog.item_resource(key)
    changes = [change("item", resource, nil, at), change("counts", "counts", nil, at)]

    changes =
      if settings?, do: changes ++ [change("settings", "settings", nil, at)], else: changes

    person_scope = {person, ""}
    agent_scope = {person, record.origin}
    message = change("message", resource, record.session_handle, at)

    with {:ok, _} <- Transaction.append(%{person_scope => heads.person}, person_scope, changes),
         {:ok, _} <- Transaction.append(%{agent_scope => heads.agent}, agent_scope, [message]) do
      :ok
    end
  end

  defp change(kind, resource, session, at) do
    %{
      kind: kind,
      resource_id: resource,
      session_handle: session,
      created_at_ms: at,
      first_seen_at_ms: nil
    }
  end

  defp insert_fact(family, key, value),
    do: insert(Atom.to_string(family), {:row, family, key}, value)

  defp insert(family, address, value) do
    write_one(
      "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)",
      [family, Attributes.key(address), Attributes.encode(value)]
    )
  end

  defp put_high(family, address, high) do
    write_one(
      """
      INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)
      ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
      """,
      [family, Attributes.key(address), Attributes.encode(high)]
    )
  end

  defp update(family, address, value) do
    write_one(
      "UPDATE harklight.compatibility_facts SET body = $3 WHERE family = $1 AND address = $2",
      [family, address, Attributes.encode(value)]
    )
  end

  defp write_one(sql, params) do
    case Transaction.query(sql, params) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end
end
