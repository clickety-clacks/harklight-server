defmodule AttentionServer.Repository.Postgres.SeenMarker do
  @moduledoc false

  alias AttentionServer.{AgentChangeLog, BounceDecision, ChangeLog, Engine, JSON}

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    BaselineRanks,
    BounceContext,
    InboxCounts,
    Transaction
  }

  # OrdinarySeen locks the message and recipient before calling this writer.
  def persist(row, actor, op, at), do: write(row, actor, op, at, :publish)

  # The default terminal transaction publishes the combined resource change.
  def persist_after_default(%{record: %{terminal: %{by: "default"}}} = row, actor, op, at),
    do: write(row, actor, op, at, :default)

  defp write(
         %{key: {person, sender, external} = key, record: record, sub: sub} = row,
         %{key: actor},
         op,
         at,
         mode
       ) do
    frame = %{
      "op_id" => op,
      "sender_id" => sender,
      "message_id" => external,
      "request_revision" => record.revision
    }

    route = {person, record.origin, record.session_handle}

    with {:ok, state} <- load_state(row),
         {:ok, heads} <- lock_streams(row, mode),
         {:ok, context} <- decision_context(row, state, route, at),
         {:ok, waiting} <- load_waiting(state, route),
         engine = engine(key, record, state, route, waiting, context),
         {:ok, next, ^sub} <- BounceDecision.open_at(engine, key, record, record.revision, at),
         {:ok, legacy} <-
           persist_legacy(route, engine.advisory_feeds, next.advisory_feeds, heads.agent, at),
         {:ok, removed?, item_notices} <- persist_open(row, next, heads.agent, at),
         :ok <- persist_decision(key, state, route, waiting, next),
         :ok <- insert_receipt(person, actor, op, frame),
         :ok <- publish(row, heads, removed?, legacy ++ item_notices, at, mode) do
      {:ok, :marked}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp publish(row, heads, removed?, notices, at, :publish) do
    with :ok <- append_changes(row, heads, removed?, notices, at),
         do: refresh_removed_rank(row, removed?, at)
  end

  defp publish(_row, _heads, false, [], _at, :default), do: :ok

  defp publish(_row, _heads, _removed?, _notices, _at, :default),
    do: {:error, :bounce_evaluation_unavailable}

  defp load_state(%{key: key, sub: sub, record: %{revision: raw}}) do
    case load_fact(:bounce_revisions, key) do
      {:ok, nil} when raw == 1 and sub == 1 ->
        {:ok, nil}

      {:ok,
       %{
         current_substantive_revision: ^sub,
         raw_to_substantive: %{^raw => ^sub},
         revisions: %{^sub => %{selection: _}}
       } = state} ->
        {:ok, state}

      {:ok, _} ->
        {:error, :storage_unavailable}

      {:error, _} = error ->
        error
    end
  end

  defp decision_context(%{sub: sub, record: record} = row, state, route, at) do
    case get_in(state || %{}, [:revisions, sub]) do
      %{selection: %{"decision" => "pending", "due_at_ms" => due}}
      when is_integer(due) and due > at ->
        {:ok, %{}}

      %{
        qualified: qualified,
        accepted_at_ms: accepted,
        selection: %{"decision" => "pending", "due_at_ms" => due}
      } = revision
      when is_boolean(qualified) and is_integer(accepted) and is_integer(due) ->
        if BounceDecision.record_suppression_reason(record, revision, due) do
          {:ok, %{}}
        else
          BounceContext.retained(row, route, state, sub)
        end

      %{selection: %{"decision" => "pending"}} ->
        {:error, :storage_unavailable}

      _ ->
        {:ok, %{}}
    end
  end

  defp persist_legacy(_route, feeds, feeds, _head, _at), do: {:ok, []}

  defp persist_legacy({person, origin, handle} = route, previous, next, head, at)
       when is_integer(head) and is_binary(handle) and handle != "" and map_size(next) == 1 do
    high = get_in(previous, [route, :high]) || 0
    position = high + 1

    with %{high: ^position, entries: %{^position => %{"advisory_id" => id} = entry}} <-
           Map.get(next, route),
         entry = Map.put(entry, "decided_at_rev", head),
         :ok <-
           write_one(
             """
             INSERT INTO harklight.allocation_highs AS allocation
               (person_id, origin_key, session_handle, kind, high)
             VALUES ($1, $2, $3, 'advisory_feed', $4)
             ON CONFLICT (person_id, origin_key, session_handle, kind)
             DO UPDATE SET high = excluded.high WHERE allocation.high = $5
             """,
             [person, origin, handle, position, high]
           ),
         :ok <-
           write_one(
             """
             INSERT INTO harklight.advisory_feed_entries
               (person_id, origin_key, session_handle, position, body)
             VALUES ($1, $2, $3, $4, $5)
             """,
             [person, origin, handle, position, Attributes.encode(entry)]
           ),
         :ok <- put_advisory_high(route, position),
         :ok <- insert_fact("advisory_feeds", {:advisory, route, {:entry, position}}, entry) do
      {:ok, [change("advisory", "advisory:" <> id, handle, at)]}
    else
      {:error, _} = error -> error
      _ -> {:error, :bounce_evaluation_unavailable}
    end
  end

  defp persist_legacy(_route, _previous, _next, _head, _at),
    do: {:error, :bounce_evaluation_unavailable}

  defp put_advisory_high(route, high) do
    write_one(
      """
      INSERT INTO harklight.compatibility_facts (family, address, body)
      VALUES ('advisory_feeds', $1, $2)
      ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
      """,
      [Attributes.key({:advisory, route, :high}), Attributes.encode(high)]
    )
  end

  defp load_waiting(state, route) do
    if BounceDecision.pending_selection?(state) do
      case load_fact(:bounce_waiting_routes, route) do
        {:ok, nil} -> {:ok, nil}
        {:ok, %MapSet{} = waiting} -> {:ok, waiting}
        {:ok, _} -> {:error, :storage_unavailable}
        {:error, _} = error -> error
      end
    else
      {:ok, nil}
    end
  end

  defp engine(key, record, state, route, waiting, context) do
    struct!(
      Engine,
      Map.merge(context, %{
        messages: %{key => record},
        bounce_revisions: if(state, do: %{key => state}, else: %{}),
        bounce_waiting_routes: if(waiting, do: %{route => waiting}, else: %{})
      })
    )
  end

  @record_effects ["bounce_opened_at", "full_bounced_at_ms", "item_advisories"]

  defp persist_open(
         %{
           key: {person, _, _} = key,
           record: record,
           attrs: attrs,
           recipient: recipient,
           id: id,
           sub: sub
         },
         next,
         agent_head,
         at
       ) do
    updated = Map.fetch!(next.messages, key)
    removed? = BounceDecision.fully_bounced?(updated)
    member = Tuple.append(key, sub)
    {updated, ids} = stamp_advisories(record, updated, agent_head)
    recipient = if removed?, do: Map.put(recipient, :visible, false), else: recipient
    attrs = Map.merge(attrs, Map.take(updated, @record_effects))

    with true <- BounceDecision.opened?(next, key, sub),
         true <- Map.drop(updated, @record_effects) == Map.drop(record, @record_effects),
         :ok <-
           write_one(
             "UPDATE harklight.message_recipients SET seen_revision=$3, attributes=$4 WHERE person_id=$1 AND message_id=$2",
             [person, id, sub, Attributes.encode(recipient)]
           ),
         :ok <-
           write_one(
             "UPDATE harklight.messages SET attributes=$2 WHERE id=$1",
             [id, Attributes.encode(attrs)]
           ),
         :ok <- insert_fact("opened_revisions", {:member, :opened_revisions, member}, true) do
      notices =
        Enum.map(ids, fn id ->
          change(
            "advisory",
            AgentChangeLog.item_advisory_resource(key, id),
            record.session_handle,
            at
          )
        end)

      {:ok, removed?, notices}
    else
      false -> {:error, :bounce_evaluation_unavailable}
      {:error, _} = error -> error
    end
  end

  defp stamp_advisories(record, %{"item_advisories" => notices} = updated, head) do
    prior = Map.get(record, "item_advisories", %{})
    added = Map.keys(notices) -- Map.keys(prior)

    stamped =
      Enum.reduce(added, notices, fn id, acc ->
        update_in(acc[id], &Map.put_new(&1, "decided_at_rev", head))
      end)

    {Map.put(updated, "item_advisories", stamped), Enum.sort(added)}
  end

  defp stamp_advisories(_record, updated, _head), do: {updated, []}

  defp persist_decision(key, prior, route, waiting, next) do
    with :ok <- store_fact(:bounce_revisions, key, prior, Map.fetch!(next.bounce_revisions, key)) do
      store_fact(
        :bounce_waiting_routes,
        route,
        waiting,
        Map.get(next.bounce_waiting_routes, route)
      )
    end
  end

  defp insert_receipt(person, actor, op, frame) do
    receipt = %{
      semantic: JSON.canonical(Engine.open_semantic(frame)),
      reply: Engine.open_reply(frame)
    }

    insert_fact("receipts", {:row, :receipts, {person, actor, op}}, receipt)
  end

  defp lock_streams(_row, :default), do: {:ok, %{agent: nil}}

  defp lock_streams(%{key: {person, _, _}, epoch: epoch, record: record}, :publish) do
    with {:ok, head} <- Transaction.lock_stream({person, ""}, epoch),
         {:ok, agent} <- Transaction.lock_stream({person, record.origin}, 0) do
      {:ok, %{person: head, agent: agent}}
    end
  end

  defp append_changes(
         %{key: {person, _, _} = key, record: record},
         heads,
         removed?,
         notices,
         at
       ) do
    item = ChangeLog.item_resource(key)
    person_scope = {person, ""}
    agent_scope = {person, record.origin}
    message = change("message", item, record.session_handle, at)

    with {:ok, changes} <- person_changes(person, item, removed?, at),
         {:ok, _} <- Transaction.append(%{person_scope => heads.person}, person_scope, changes),
         {:ok, _} <-
           Transaction.append(%{agent_scope => heads.agent}, agent_scope, [message | notices]) do
      :ok
    end
  end

  defp person_changes(person, item, true, at) do
    with :ok <- InboxCounts.decrement(person),
         do: {:ok, [change("item_removed", item, nil, at), change("counts", "counts", nil, at)]}
  end

  defp person_changes(_person, item, false, at), do: {:ok, [change("item", item, nil, at)]}

  defp refresh_removed_rank(row, true, at), do: BaselineRanks.remove(row, at)
  defp refresh_removed_rank(_row, false, _at), do: :ok

  defp change(kind, id, session, at) do
    %{
      kind: kind,
      resource_id: id,
      session_handle: session,
      created_at_ms: at,
      first_seen_at_ms: nil
    }
  end

  defp load_fact(family, key) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family = $1 AND address = $2 FOR UPDATE",
           [Atom.to_string(family), Attributes.key({:row, family, key})]
         ) do
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, %{rows: [[body]]}} -> Attributes.decode(body)
      {:error, _} = error -> error
    end
  end

  defp store_fact(_family, _key, prior, prior), do: :ok

  defp store_fact(family, key, nil, next),
    do: insert_fact(Atom.to_string(family), {:row, family, key}, next)

  defp store_fact(family, key, _prior, nil) do
    write_one(
      "DELETE FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
      [Atom.to_string(family), Attributes.key({:row, family, key})]
    )
  end

  defp store_fact(family, key, _prior, next) do
    write_one(
      "UPDATE harklight.compatibility_facts SET body = $3 WHERE family = $1 AND address = $2",
      [Atom.to_string(family), Attributes.key({:row, family, key}), Attributes.encode(next)]
    )
  end

  defp insert_fact(family, address, body) do
    write_one(
      "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)",
      [family, Attributes.key(address), Attributes.encode(body)]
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
