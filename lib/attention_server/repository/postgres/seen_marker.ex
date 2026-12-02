defmodule AttentionServer.Repository.Postgres.SeenMarker do
  @moduledoc false

  alias AttentionServer.{BounceDecision, ChangeLog, Engine, JSON}
  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  # OrdinarySeen locks the message and recipient before calling this writer.
  # Until advisory-producing bounces have complete projections, admit only
  # due decisions that FORMAT32 can suppress from the message facts alone.
  def persist(
        %{key: {person, sender, external} = key, record: record, sub: sub} = row,
        %{key: actor},
        op,
        at
      ) do
    frame = %{
      "op_id" => op,
      "sender_id" => sender,
      "message_id" => external,
      "request_revision" => record.revision
    }

    route = {person, record.origin, record.session_handle}

    with {:ok, state} <- load_state(row),
         :ok <- supported_decision(record, state, sub, at),
         {:ok, waiting} <- load_waiting(state, route),
         engine = engine(key, record, state, route, waiting),
         {:ok, next, ^sub} <- BounceDecision.open_at(engine, key, record, record.revision, at),
         :ok <- persist_open(row, next),
         :ok <- persist_decision(key, state, route, waiting, next),
         :ok <- insert_receipt(person, actor, op, frame),
         :ok <- append_changes(row, at) do
      {:ok, :marked}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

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

  defp supported_decision(record, state, sub, at) do
    case get_in(state || %{}, [:revisions, sub]) do
      %{selection: %{"decision" => "pending", "due_at_ms" => due}}
      when is_integer(due) and due > at ->
        :ok

      %{
        qualified: qualified,
        accepted_at_ms: accepted,
        selection: %{"decision" => "pending", "due_at_ms" => due}
      } = revision
      when is_boolean(qualified) and is_integer(accepted) and is_integer(due) ->
        if BounceDecision.record_suppression_reason(record, revision, due),
          do: :ok,
          else: {:error, :bounce_evaluation_unavailable}

      %{selection: %{"decision" => "pending"}} ->
        {:error, :storage_unavailable}

      _ ->
        :ok
    end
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

  defp engine(key, record, state, route, waiting) do
    %Engine{
      messages: %{key => record},
      bounce_revisions: if(state, do: %{key => state}, else: %{}),
      bounce_waiting_routes: if(waiting, do: %{route => waiting}, else: %{})
    }
  end

  defp persist_open(
         %{key: {person, _, _} = key, record: record, attrs: attrs, id: id, sub: sub},
         next
       ) do
    updated = Map.fetch!(next.messages, key)
    times = updated["bounce_opened_at"]
    member = Tuple.append(key, sub)

    with true <- BounceDecision.opened?(next, key, sub),
         true <- Map.delete(updated, "bounce_opened_at") == Map.delete(record, "bounce_opened_at"),
         :ok <-
           write_one(
             "UPDATE harklight.message_recipients SET seen_revision = $3 WHERE person_id = $1 AND message_id = $2",
             [person, id, sub]
           ),
         :ok <-
           write_one(
             "UPDATE harklight.messages SET attributes = $2 WHERE id = $1",
             [id, Attributes.encode(Map.put(attrs, "bounce_opened_at", times))]
           ),
         :ok <- insert_fact("opened_revisions", {:member, :opened_revisions, member}, true) do
      :ok
    else
      false -> {:error, :bounce_evaluation_unavailable}
      {:error, _} = error -> error
    end
  end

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

  defp append_changes(%{key: {person, _, _} = key, epoch: epoch, record: record}, at) do
    resource = ChangeLog.item_resource(key)

    item = %{
      kind: "item",
      resource_id: resource,
      session_handle: nil,
      created_at_ms: at,
      first_seen_at_ms: nil
    }

    message = %{item | kind: "message", session_handle: record.session_handle}

    with :ok <- append({person, ""}, epoch, item) do
      append({person, record.origin}, 0, message)
    end
  end

  defp append(scope, seed, change) do
    with {:ok, head} <- Transaction.lock_stream(scope, seed),
         {:ok, _} <- Transaction.append(%{scope => head}, scope, [change]),
         do: :ok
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
