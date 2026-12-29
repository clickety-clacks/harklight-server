defmodule AttentionServer.ClientAPI.AgentResources do
  @moduledoc "Shared agent snapshot and change-feed projections."

  alias AttentionServer.{AgentChangeLog, ChangeLog, ChatWindow, Conversation, Engine, Placement, RouteBIndex}
  alias AttentionServer.ClientAPI.{Projection, Resources}

  alias AttentionServer.Repository.AgentItems

  def own_item_key(state, scope, item_id),
    do: AgentItems.item_key(state.store.engine, scope, :owned, item_id)

  def message(state, {person, _agent} = scope, {person, _, _} = key) do
    engine = state.store.engine

    with {:ok, record} <- AgentItems.owned_record(engine, scope, key),
         {:ok, rev} <- known_rev(state.store, scope, {:message, key}),
         request_revision = AttentionServer.Mementos.agent_revision(record),
         {:ok, current} <- revision(state, key, request_revision) do
      Projection.run({:item, Resources.item_id(record)}, fn ->
        message = project_message(engine, scope, key, record, rev, current, Resources.acknowledged?(engine, key, record))
        {:ok, AttentionServer.ProgressReminders.put_fields(message, record)}
      end)
    end
  end

  @doc false
  def project_message(engine, {person, agent} = scope, {person, sender, id} = key, record, rev, current, acknowledged) do
    %{
      "item_id" => Resources.item_id(record),
      "rev" => rev,
      "sender" => sender,
      "revision" => AttentionServer.Mementos.agent_revision(record),
      "message" => current["message"],
      "files" => current["files"],
      "acknowledged" => acknowledged,
      "chat" => ChatWindow.sent_chat(ChatWindow.record_closes_at(record), false, ChatWindow.now())
    }
    |> put("thread", Placement.thread(engine, key, record))
    |> Map.merge(Map.take(record.message, ["ask"]))
    |> put("session", Map.get(record, :session_handle))
    |> put("created_at_ms", Map.get(record, :accepted_at))
    |> put("legacy_message_id", if(!Map.get(record, :agent_api_v2, false), do: id))
    |> put("terminal", terminal(engine, scope, record))
    |> put("availability", availability(engine, person, agent, record))
    |> put("advisories", advisories(engine, scope, key))
    |> put("result", Resources.origin_result(record))
    |> put("via", AttentionServer.Via.origin(engine, record.origin))
  end

  def revision(state, key, n) do
    record = Map.fetch!(state.store.engine.messages, key)
    result = case AttentionServer.Mementos.agent_snapshot(record, n) do
      nil -> if Map.has_key?(record, "agent_history"), do: {:error, :not_found}, else: Resources.revision(state.store.engine, key, n)
      snapshot -> {:ok, %{"request_revision" => n, "message" => snapshot["message"],
        "files" => Resources.revision_file_refs(record.accepted_seq, snapshot["person_revision"], snapshot["files"], state.store.engine.uploads)}}
    end
    with {:ok, revision} <- result do
      {:ok, Map.update!(revision, "message", &Map.drop(&1, ["sender_id", "message_id"]))}
    end
  end

  def entries(state, scope, key) do
    with {:ok, raw} <- raw_entries(state, scope, key) do
      render_entries(state, scope, raw)
    end
  end

  def raw_entries(state, scope, key) do
    engine = state.store.engine

    with {:ok, record} <- AgentItems.owned_record(engine, scope, key) do
      entries =
        engine
        |> AttentionServer.ParkedChats.index(key)
        |> RouteBIndex.entry_page(key)
        |> :gb_trees.values()
        |> Enum.reverse()
        |> Enum.map(&Resources.agent_entry(engine, key, record, &1))

      {:ok, entries}
    end
  end

  def raw_entries(state, scope, key, positions) do
    engine = state.store.engine

    with {:ok, record} <- AgentItems.owned_record(engine, scope, key) do
      entries =
        Enum.flat_map(positions, fn position ->
          case Resources.agent_entry(engine, key, record, position) do
            nil -> []
            entry -> [entry]
          end
        end)

      {:ok, entries}
    end
  end

  def entry_page(state, scope, key, before, limit) do
    engine = state.store.engine
    tree = RouteBIndex.entry_page(AttentionServer.ParkedChats.index(engine, key), key)

    with {:ok, record} <- AgentItems.owned_record(engine, scope, key),
         {:ok, iterator} <- entry_iterator(tree, before) do
      positions =
        iterator
        |> Stream.unfold(fn cursor ->
          case :gb_trees.next(cursor) do
            :none -> nil
            {_, position, rest} -> {position, rest}
          end
        end)
        |> Enum.take(limit + 1)

      {page, rest} = Enum.split(positions, limit)
      raw = Enum.map(Enum.reverse(page), &Resources.agent_entry(engine, key, record, &1))

      with {:ok, rendered} <- render_entries(state, scope, raw) do
        {:ok, rendered, rest != []}
      end
    end
  end

  defp entry_iterator(tree, nil), do: {:ok, :gb_trees.iterator(tree)}

  defp entry_iterator(tree, before) do
    with {:ok, position} <- Resources.entry_seq(before),
         true <- :gb_trees.is_defined(-position, tree) do
      {:ok, :gb_trees.iterator_from(1 - position, tree)}
    else
      _ -> {:error, :invalid_field, "before"}
    end
  end

  def render_entries(state, scope, raw_entries) do
    raw_entries
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case render_entry(state, scope, raw) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  def entry(state, scope, key, position) do
    engine = state.store.engine

    with {:ok, record} <- AgentItems.owned_record(engine, scope, key),
         %{} = raw <- Resources.agent_entry(engine, key, record, position) do
      render_entry(state, scope, raw)
    else
      _ -> {:error, :not_found}
    end
  end

  defp render_entry(state, {person, _agent} = scope, %{"position" => position} = raw) do
    with {:ok, rev} <- known_rev(state.store, scope, {:entry, position}) do
      at =
        case ChangeLog.created_at(state.store, person, ChangeLog.entry_resource(position)) do
          {:ok, at_ms} -> at_ms
          _ -> nil
        end

      Projection.run({:entry, Resources.entry_id(position)}, fn ->
        {:ok, project_entry(raw, state.store.engine, scope, rev, at)}
      end)
    end
  end

  @doc false
  def project_entry(raw, engine, scope, rev, at, record \\ nil) do
    raw
    |> enrich_delivery(engine, scope)
    |> Resources.put_at(at)
    |> put_chat_window(engine, scope, record)
    |> Resources.stamp(rev)
    |> then(&Resources.render(:entry, &1, nil))
  end

  defp enrich_delivery(
         %{"author" => "person", "kind" => "reply"} = raw,
         engine,
         {person, _} = scope
       ) do
    event = AttentionServer.ParkedChats.event(engine, {person, raw["position"]})
    delivery = delivery(engine, scope, event.payload["event_id"], raw["files"] || [])
    Map.update!(raw, "delivery", &Map.merge(&1, delivery))
  end

  defp enrich_delivery(raw, _engine, _scope), do: raw

  # A person Chat entry written after the item closed tells the agent how long
  # Chat stays open.
  defp put_chat_window(%{"author" => "person", "kind" => "reply"} = entry, engine, {person, _}, record) do
    record =
      record ||
        case AttentionServer.ParkedChats.event(engine, {person, entry["position"]}) do
          %{key: key} -> Map.get(engine.messages, key)
          _ -> nil
        end

    with %{terminal: %{at: terminal_at}} <- record,
         %{} = window <- ChatWindow.entry_window(terminal_at, entry["at_ms"]) do
      Map.put(entry, "chat_window", window)
    else
      _ -> entry
    end
  end

  defp put_chat_window(entry, _engine, _scope, _record), do: entry

  defp terminal(_engine, _scope, %{terminal: nil}), do: nil

  defp terminal(engine, {person, _agent} = scope, %{terminal: terminal} = record) do
    base =
      %{"state" => terminal.state, "at_ms" => terminal.at}
      |> put("outcome", Resources.answer_outcome(record, terminal))
      |> put("answer_author", Resources.answer_author(terminal))
      |> put("answer_input", Resources.answer_input(terminal))
      |> put("files", Resources.answer_files(engine, terminal))
      |> put("selections", Map.get(terminal, "selections"))
      |> put("retracted_by", Conversation.retracted_by(person, terminal))

    base =
      if terminal.answer_present, do: Map.put(base, "answer", terminal.answer), else: base

    if terminal.state == "answered" and Conversation.terminal_author(record, terminal) == "person" do
      event_id = get_in(engine.events, [{person, terminal.seq}, :payload, "event_id"])

      case delivery(engine, scope, event_id, Map.get(terminal, "files", [])) do
        %{} = details when map_size(details) > 0 -> Map.put(base, "delivery", details)
        _ -> base
      end
    else
      base
    end
  end

  defp delivery(engine, {person, agent}, event_id, files) when is_binary(event_id) do
    with {seq, ""} <- Integer.parse(event_id),
         %{} = entry <- AttentionServer.ParkedFeeds.entry(engine, {person, agent}, seq) do
      ack1 = Engine.delivery_ack_fact(engine, person, agent, entry, :ack1)
      ack2 = Engine.delivery_ack_fact(engine, person, agent, entry, :ack2) || %{}
      receipt = Map.get(engine.origin_receipts, {person, agent, seq}, %{})
      uses = Map.get(receipt, :uses, %{})
      transfers = Map.get(receipt, :transfers, %{})

      # A file is listed when the agent has reported on it at all: a transfer
      # report, a use report, or both.
      reports =
        for file <- files,
            use <- [Map.get(uses, file["name"])],
            transfer <- [Map.get(transfers, file["name"])],
            use || transfer do
          %{"file_id" => file["file_id"]}
          |> put("transfer", transfer && transfer["status"])
          |> put("transfer_reason", transfer && transfer["reason"])
          |> put("use", use && use["status"])
          |> put("use_reason", use && use["reason"])
        end

      Map.take(ack2, ["outcome", "reason", "rerouted"])
      |> put("agent", get_in(ack2, ["acknowledger", "agent"]))
      |> put("delivered", not is_nil(ack1) or map_size(receipt) > 0)
      |> put("acted", Map.has_key?(engine.origin_actions, {person, agent, seq}))
      |> put("file_uses", if(reports != [], do: reports))
    else
      _ -> %{}
    end
  end

  defp delivery(_engine, _scope, _event_id, _files), do: %{}

  defp availability(engine, person, agent, %{session_handle: handle}) when is_binary(handle) do
    case Map.get(engine.origin_sessions, {person, agent, handle}) do
      %{gone: true} -> %{"state" => "gone"}
      _ -> nil
    end
  end

  defp availability(_engine, _person, _agent, _record), do: nil

  defp advisories(engine, scope, key) do
    case AttentionServer.AgentAPI.Advisories.for_message(engine, scope, key) do
      [] -> nil
      retained -> retained
    end
  end

  defp known_rev(store, scope, resource) do
    case AgentChangeLog.rev(store, scope, resource) do
      {:ok, rev} -> {:ok, rev}
      {:error, :disabled} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)
end
