defmodule AttentionServer.Repository.Postgres.ReplyScores do
  @moduledoc false

  alias AttentionServer.{ChangeLog, ReplyPriority}
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, Transaction}

  # A Seen transition may clear scores for replies to its target. Both of the
  # target's streams are already locked. Other items must retain their scores.
  def persist(before, after_scores, {person, _, _} = key, changed, head, at) do
    previous = Map.delete(before.reply_group_history, key)
    current = Map.delete(after_scores.reply_group_history, key)
    history = Map.get(after_scores.reply_group_history, key)

    with true <- previous == current,
         {:ok, positions} <- positions(after_scores, key, changed),
         :ok <- write_history(key, Map.get(before.reply_group_history, key), history) do
      publish(after_scores, person, key, positions, head, at)
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  # Settings may affect replies from multiple origins. All participating
  # stream heads must be present in the caller's already locked set.
  def persist_settings(before, after_scores, person, changed, heads, at) do
    current = after_scores.reply_group_history
    previous = before.reply_group_history
    scope = {person, ""}
    head = Map.fetch!(heads, scope)

    with {:ok, entries} <- settings_entries(after_scores, person, changed),
         :ok <- write_histories(previous, current),
         {:ok, head} <- publish_settings(after_scores, scope, entries, heads, head, at) do
      {:ok, head}
    end
  end

  defp settings_entries(engine, person, changed) do
    changed
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn
      {^person, position} = entry, {:ok, entries} ->
        with %{key: key, payload: %{"kind" => "reply", "author" => "origin"}} <-
               Map.get(engine.conversation_events, entry),
             %{origin: origin, session_handle: session} = record <- Map.get(engine.messages, key) do
          {:cont, {:ok, [{position, key, record, {person, origin}, session} | entries]}}
        else
          _ -> {:halt, {:error, :rank_projection_unavailable}}
        end

      _, _ ->
        {:halt, {:error, :rank_projection_unavailable}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp write_histories(previous, current) do
    changed = Map.keys(previous) ++ Map.keys(current)

    Enum.reduce_while(Enum.uniq(changed), :ok, fn key, :ok ->
      case write_history(key, Map.get(previous, key), Map.get(current, key)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp publish_settings(_engine, _scope, [], _heads, head, _at), do: {:ok, head}

  defp publish_settings(engine, {person, ""} = scope, entries, heads, head, at) do
    person_changes = Enum.map(entries, fn {position, _, _, _, _} -> change(position, nil, at) end)
    agent_changes = Enum.group_by(entries, &elem(&1, 3), fn {position, _, _, _, session} ->
      change(position, session, at)
    end)

    with {:ok, next_head} <- Transaction.append(heads, scope, person_changes),
         :ok <- publish_agent_entries(agent_changes, heads),
         :ok <- update_settings_entries(engine, person, entries, head) do
      {:ok, next_head}
    end
  end

  defp publish_agent_entries(agent_changes, heads) do
    agent_changes
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {scope, entries}, :ok ->
      case Transaction.append(heads, scope, entries) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp update_settings_entries(engine, person, entries, head) do
    Enum.reduce_while(Enum.with_index(entries, head + 1), :ok, fn
      {{position, key, record, _, _}, rev}, :ok ->
        item = Resources.item_id(record)
        priority = ReplyPriority.project(engine, key, position, record)

        case EntryViews.refresh_reply_priority(person, item, position, priority, rev) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
    end)
  end

  defp positions(engine, {person, _, _} = key, changed) do
    if Enum.all?(changed, fn {entry_person, _} = entry ->
         entry_person == person and
           match?(%{key: ^key, payload: %{"kind" => "reply", "author" => "origin"}},
             Map.get(engine.conversation_events, entry))
       end) do
      {:ok, changed |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()}
    else
      {:error, :rank_projection_unavailable}
    end
  end

  defp write_history(_key, prior, prior), do: :ok

  defp write_history(key, _prior, history) when is_map(history) do
    with {:ok, %{num_rows: 1}} <-
           Transaction.query(
             """
             INSERT INTO harklight.compatibility_facts (family,address,body)
             VALUES ('reply_group_history',$1,$2)
             ON CONFLICT (family,address) DO UPDATE SET body=excluded.body
             """,
             [Attributes.key({:row, :reply_group_history, key}), Attributes.encode(history)]
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp write_history(_key, _prior, _history), do: {:error, :rank_projection_unavailable}

  defp publish(_engine, _person, _key, [], head, _at), do: {:ok, head}

  defp publish(engine, person, key, positions, head, at) do
    record = Map.fetch!(engine.messages, key)
    %{origin: origin, session_handle: session} = record
    person_scope = {person, ""}
    agent_scope = {person, origin}
    entries = Enum.map(positions, &change(&1, nil, at))
    agent_entries = Enum.map(positions, &change(&1, session, at))

    with {:ok, %{rows: [[agent_head]]}} <-
           Transaction.query(
             "SELECT head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=$2",
             [person, origin]
           ),
         {:ok, next_head} <- Transaction.append(%{person_scope => head}, person_scope, entries),
         {:ok, _} <- Transaction.append(%{agent_scope => agent_head}, agent_scope, agent_entries),
         :ok <- update_entries(engine, key, record, positions, head) do
      {:ok, next_head}
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp update_entries(engine, {person, _, _} = key, record, positions, head) do
    item = Resources.item_id(record)

    Enum.reduce_while(Enum.with_index(positions, head + 1), :ok, fn {position, rev}, :ok ->
      priority = ReplyPriority.project(engine, key, position, record)

      case EntryViews.refresh_reply_priority(person, item, position, priority, rev) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp change(position, session, at) do
    %{
      kind: "entry",
      resource_id: ChangeLog.entry_resource(position),
      session_handle: session,
      created_at_ms: at,
      first_seen_at_ms: nil
    }
  end
end
