defmodule AttentionServer.AgentAPI.FeedActivity do
  @moduledoc false

  alias AttentionServer.{ChangeLog, Conversation, Engine, RouteBIndex, Store}
  alias AttentionServer.AgentAPI.Owners

  @recent_ms 60_000
  @projection_page_size 100
  @empty %{open: %{}, batches: %{}}

  # A reader that declares its owners listens for its owned conversations
  # whichever connection it reads through; one that owns nothing listens for
  # none. An undeclared reader listens for its own connection.
  def observe(
        %{relay: relay, principal: %{person: person, key: key},
          params: %{ack2: :observe, listening_sessions: sessions}}, action
      ) do
    Enum.each(sessions, &notify(relay, action, {person, key, &1}))
    :ok
  end

  def observe(%{params: %{ack2: :observe}}, _action), do: :ok

  def observe(%{params: %{owners: %Owners{owner: []}}}, _action), do: :ok

  def observe(
        %{relay: relay, principal: %{person: person}, params: %{session: session, owners: %Owners{owner: owner}}},
        action
      ),
      do: notify(relay, action, {:owners, person, owner, session})

  def observe(
        %{relay: relay, principal: %{person: person, key: key}, params: %{session: session}},
        action
      ),
      do: notify(relay, action, {person, key, session})

  defp notify(relay, action, scope) do
    send(GenServer.whereis(relay), {:agent_feed_activity, action, scope})
    :ok
  catch
    :error, :badarg -> :ok
  end

  def activity(state), do: Map.get(state, :agent_feed_activity, @empty)

  def listening?(state, scope),
    do: listening?(state.store.engine, activity(state), scope)

  def listening?(engine, activity, {person, origin, _} = scope, owner \\ nil) do
    covered?(activity, scope) or
      (RouteBIndex.v2_session?(engine.route_b_index, scope) and
         covered?(activity, {person, origin, nil})) or
      owner_listening?(engine, activity, scope, owner)
  end

  defp owner_listening?(_engine, _activity, _scope, nil), do: false

  defp owner_listening?(engine, activity, {person, _, handle} = scope, owner) do
    Enum.any?([activity.open, activity.batches], fn readers ->
      Enum.any?(Map.keys(readers), fn
        {:owners, ^person, list, session} ->
          (session == handle or (is_nil(session) and RouteBIndex.v2_session?(engine.route_b_index, scope))) and
            Owners.matches?(list, owner)

        _ ->
          false
      end)
    end)
  end

  # Render only the availability committed with the Item's revision.
  def item_availability(engine, {person, _, _} = key) do
    case Map.get(engine.messages, key) do
      %{origin: origin, session_handle: handle} = record when is_binary(handle) ->
        session = Map.get(engine.origin_sessions, {person, origin, handle})
        legacy = legacy_availability(engine, key, record)
        {status, stamp} = committed_availability(record, session, Map.get(engine.item_availability, key), legacy)
        render_committed(status, stamp)

      _ ->
        nil
    end
  end

  @doc false
  def committed_availability(record, session, item, legacy) do
    case item || get_in(session, ["client_availability", record.accepted_seq]) do
      {status, stamp} -> {status, stamp}
      nil -> {baseline_status(record, legacy), legacy["last_detached_at"]}
    end
  end

  defp baseline_status(record, legacy) do
    legacy["availability"] ||
      if(unsupported?(record, nil, legacy), do: "unsupported", else: "not_listening")
  end

  defp legacy_availability(engine, {person, _, _} = key, record) do
    get_in(engine.route_b_index, [:conversation_summary_by_item, key, :availability, :payload]) ||
      get_in(engine.events, [{person, record.accepted_seq}, :payload]) || %{}
  end

  defp desired_status(engine, activity, {person, origin, _} = scope, owner, session, record, legacy) do
    cond do
      Map.get(session || %{}, :gone, false) or
          Engine.authorized_person(engine, origin) != {:ok, person} ->
        "gone"

      unsupported?(record, session, legacy) ->
        "unsupported"

      listening?(engine, activity, scope, owner) ->
        "listening"

      true ->
        "not_listening"
    end
  end

  @doc false
  def render_committed(status, detached_at) do
    state = %{"state" => status}

    if status != "listening" and is_integer(detached_at) and detached_at > 0,
      do: Map.put(state, "last_detached_at_ms", detached_at),
      else: state
  end

  defp unsupported?(record, session, legacy) do
    not Map.get(record, :agent_api_v2, false) and
      case Map.get(session || %{}, :support) do
        nil -> legacy["availability"] == "unsupported"
        support -> is_binary(support["unsupported_reason"])
      end
  end

  def reset(state) do
    keys =
      for {key, %{session_handle: handle}} <- state.store.engine.messages,
          is_binary(handle),
          do: key

    enqueue(state, keys)
  end

  def refresh_session(state, scope) do
    enqueue(state, RouteBIndex.session_messages(state.store.engine.route_b_index, scope))
  end

  def refresh_origin(state, person, origin) do
    index = state.store.engine.route_b_index

    keys =
      for handle <- RouteBIndex.origin_sessions(index, person, origin),
          key <- RouteBIndex.session_messages(index, {person, origin, handle}),
          do: key

    enqueue(state, keys)
  end

  def handle_info(:project, nil, state), do: project(state)

  def handle_info(action, {:owners, person, owner, session} = scope, state) do
    state = reopen_owned(state, scope, action)
    previous = activity(state)
    current = update(previous, scope, action)
    state = Map.put(state, :agent_feed_activity, current)

    if covered?(previous, scope) == covered?(current, scope) do
      state
    else
      keys =
        for {{^person, sender, _} = key, %{session_handle: handle}} <- state.store.engine.messages,
            is_binary(handle),
            is_nil(session) or session == handle,
            Owners.matches?(owner, sender),
            do: key

      enqueue(state, keys)
    end
  end

  def handle_info(action, {person, origin, session} = scope, state) do
    before = state
    state = maybe_reopen(state, scope, action)
    previous = activity(state)
    current = update(previous, scope, action)
    state = Map.put(state, :agent_feed_activity, current)
    engine = state.store.engine

    if covered?(previous, scope) == covered?(current, scope) and
         before.store.engine.origin_sessions == engine.origin_sessions do
      state
    else
      index = engine.route_b_index

      handles =
        if session, do: [session], else: RouteBIndex.origin_sessions(index, person, origin)

      keys =
        for handle <- handles,
            session_scope = {person, origin, handle},
            listening?(engine, previous, session_scope) !=
              listening?(engine, current, session_scope) or
              Map.get(before.store.engine.origin_sessions, session_scope) !=
                Map.get(engine.origin_sessions, session_scope),
            key <- RouteBIndex.session_messages(index, session_scope),
            do: key

      enqueue(state, keys)
    end
  end

  defp maybe_reopen(state, {person, origin, _} = scope, :open) do
    store = state.store
    next = Conversation.reopen(store.engine, scope, :scoped_stream)

    if next == store.engine do
      state
    else
      case Store.commit(store, next, %{person: person, actor: origin, action: "origin_reopen"}) do
        {:ok, committed} -> %{state | store: committed}
        {:error, _, _} -> state
      end
    end
  end

  defp maybe_reopen(state, _, _), do: state

  # A declared reader scoped to one session reopens that session where it
  # holds a conversation the reader owns, as a connection's own reader does.
  defp reopen_owned(state, {:owners, person, owner, session}, :open) when is_binary(session) do
    engine = state.store.engine

    origins =
      for {{^person, origin, ^session} = scope, %{gone: true}} <- engine.origin_sessions,
          Enum.any?(RouteBIndex.session_messages(engine.route_b_index, scope), fn {_, sender, _} ->
            Owners.matches?(owner, sender)
          end),
          do: origin

    Enum.reduce(origins, state, &maybe_reopen(&2, {person, &1, session}, :open))
  end

  defp reopen_owned(state, _scope, _action), do: state

  defp covered?(activity, scope),
    do: Map.has_key?(activity.open, scope) or Map.has_key?(activity.batches, scope)

  defp update(activity, scope, :open) do
    update_in(activity.open, &Map.update(&1, scope, 1, fn count -> count + 1 end))
  end

  defp update(activity, scope, :close) do
    update_in(activity.open, fn open ->
      case Map.get(open, scope) do
        count when count > 1 -> Map.put(open, scope, count - 1)
        _ -> Map.delete(open, scope)
      end
    end)
  end

  defp update(activity, scope, :batch) do
    case Map.get(activity.batches, scope) do
      {timer, _} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    token = make_ref()

    timer =
      Process.send_after(self(), {:agent_feed_activity, {:expire, token}, scope}, @recent_ms)

    put_in(activity.batches[scope], {timer, token})
  end

  defp update(activity, scope, {:expire, token}) do
    case Map.get(activity.batches, scope) do
      {_, ^token} -> update_in(activity.batches, &Map.delete(&1, scope))
      _ -> activity
    end
  end

  defp enqueue(state, []), do: state

  defp enqueue(state, keys) do
    pending = Map.get(state, :agent_availability_jobs, MapSet.new())
    state = Map.put(state, :agent_availability_jobs, Enum.into(keys, pending))
    if MapSet.size(pending) == 0, do: project(state), else: state
  end

  defp project(state) do
    pending = Map.fetch!(state, :agent_availability_jobs)
    page = Enum.take(pending, @projection_page_size)

    case apply_page(state, page) do
      {:ok, state} ->
        remaining = Enum.reduce(page, pending, &MapSet.delete(&2, &1))

        if MapSet.size(remaining) > 0, do: send(self(), {:agent_feed_activity, :project, nil})
        Map.put(state, :agent_availability_jobs, remaining)

      {:error, _} ->
        Process.send_after(self(), {:agent_feed_activity, :project, nil}, 250)
        state
    end
  end

  defp apply_page(state, keys) do
    store = state.store
    activity = activity(state)

    result =
      Enum.reduce_while(keys, {:ok, store.engine, []}, fn key, {:ok, engine, changed} ->
        case prepare_item(store, engine, key, activity, state.clock) do
          {:ok, ^engine} -> {:cont, {:ok, engine, changed}}
          {:ok, updated, true} -> {:cont, {:ok, updated, [key | changed]}}
          error -> {:halt, error}
        end
      end)

    with {:ok, next, changed} <- result do
      if changed == [] do
        {:ok, state}
      else
        audit = %{
          person: "system",
          actor: "server",
          action: "item_availability",
          item_refresh: changed
        }

        case Store.commit(store, next, audit) do
          {:ok, committed} -> {:ok, %{state | store: committed}}
          {:error, reason, _} -> {:error, reason}
        end
      end
    end
  end

  defp prepare_item(store, engine, {person, owner, _} = key, activity, clock) do
    with %{origin: origin, session_handle: handle} = record when is_binary(handle) <-
           Map.get(engine.messages, key),
         scope = {person, origin, handle},
         %{} = session <- Map.get(engine.origin_sessions, scope) do
      legacy = legacy_availability(engine, key, record)
      status = desired_status(engine, activity, scope, owner, session, record, legacy)
      {previous, stamp} = committed_availability(record, session, Map.get(engine.item_availability, key), legacy)
      prior = render_committed(previous, stamp)
      legacy_state = render_committed(baseline_status(record, legacy), legacy["last_detached_at"])
      rollback_mismatch? = is_binary(legacy["availability"]) and prior != legacy_state

      with {:ok, refresh?} <- refresh?(store, key, previous != status, rollback_mismatch?) do
        if refresh? do
          detached_at =
            if previous == "listening" and status == "not_listening", do: clock.(), else: stamp

          item = {status, detached_at}
          next = put_availability(store.mode, engine, key, scope, session, record, item)
          {:ok, next, true}
        else
          {:ok, engine}
        end
      end
    else
      _ -> {:ok, engine}
    end
  end

  defp put_availability(:keyed, engine, key, _scope, _session, _record, item),
    do: Engine.put_row(engine, :item_availability, key, item)

  defp put_availability(_mode, engine, _key, scope, session, record, item) do
    published = Map.get(session, "client_availability", %{})

    updated =
      Map.put(session, "client_availability", Map.put(published, record.accepted_seq, item))

    Engine.put_row(engine, :origin_sessions, scope, updated)
  end

  defp refresh?(_store, _key, true, _), do: {:ok, true}
  defp refresh?(store, key, false, true), do: ChangeLog.old_item_writer?(store, key)
  defp refresh?(_store, _key, false, false), do: {:ok, false}
end
