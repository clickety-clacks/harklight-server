defmodule AttentionServer.AgentAPI.DeliveryBaseline do
  @moduledoc false

  @behaviour AttentionServer.ClientAPI.Routes

  import Plug.Conn

  alias AttentionServer.{AgentChangeLog, Conversation, Engine, JSON, RouteBIndex, SharedAnswers, SharedMessages, Store}
  alias AttentionServer.AgentAPI.{Feed, FeedActivity, FeedStep, Owners}
  alias AttentionServer.ClientAPI.{AgentResources, Errors, Projection, Resources, SharedCapability, SharedContinuation}
  alias AttentionServer.ClientAPI.Feed, as: PersonFeed

  @max_token 512

  @impl true
  def routes do
    [
      {"GET", ["agent", "delivery-baseline"], :baseline},
      {"POST", ["agent", "delivery-baseline"], :declared_baseline},
      {"PUT", ["agent", "messages", :item_id, "entries", :entry_id, "listener-received"],
       :listener_received}
    ]
  end

  def baseline(conn, %{principal: %{kind: :device}} = ctx) do
    conn = fetch_query_params(conn)
    page = conn.query_params["page"]

    with {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, session} <- Feed.session(conn.query_params["session"]),
         {:ok, ack2} <- Feed.capability(conn, true),
         {:ok, limit} <- PersonFeed.limit(conn.query_params["limit"]),
         {:ok, body} <- call(ctx, {:baseline, session, ack2, page, limit, capability}) do
      ctx = %{ctx | params: Map.merge(ctx.params, %{session: session, ack2: ack2})}
      if page, do: FeedActivity.observe(ctx, :batch)

      conn
      |> Feed.echo_capability(ack2)
      |> put_resp_header("cache-control", "no-store")
      |> Errors.send_json(200, body)
    else
      {:error, "invalid_field", field} ->
        Errors.send_error(conn, "invalid_field", field: field)

      {:error, field} when is_binary(field) ->
        Errors.send_error(conn, "invalid_field", field: field)

      {:error, :delivery_unavailable} ->
        PersonFeed.send_read_error(conn, :storage_unavailable)

      {:error, reason} ->
        PersonFeed.send_read_error(conn, reason)
    end
  end

  def baseline(conn, _ctx), do: Errors.send_error(conn, "forbidden")

  # The account-wide baseline for a reader that declares its owners. The page
  # token travels in the body with the declaration.
  def declared_baseline(conn, %{principal: %{kind: :device}} = ctx) do
    with {:ok, owners, conn} <- Owners.parse(conn),
         {:ok, page} <- body_page(conn.assigns[:declared_body]),
         conn = fetch_query_params(conn),
         {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, session} <- Feed.session(conn.query_params["session"]),
         {:ok, ack2} <- Feed.capability(conn),
         {:ok, limit} <- PersonFeed.limit(conn.query_params["limit"]),
         {:ok, body} <- call(ctx, {:account_baseline, session, ack2, page, limit, owners, capability}) do
      ctx = %{ctx | params: Map.merge(ctx.params, %{session: session, owners: owners})}
      if page, do: FeedActivity.observe(ctx, :batch)

      conn
      |> Feed.echo_capability(ack2)
      |> put_resp_header("cache-control", "no-store")
      |> Errors.send_json(200, body)
    else
      {:error, "invalid_field", field} ->
        Errors.send_error(conn, "invalid_field", field: field)

      {:error, field} when is_binary(field) ->
        Errors.send_error(conn, "invalid_field", field: field)

      {:error, :delivery_unavailable} ->
        PersonFeed.send_read_error(conn, :storage_unavailable)

      {:error, reason} ->
        PersonFeed.send_read_error(conn, reason)
    end
  end

  def declared_baseline(conn, _ctx), do: Errors.send_error(conn, "forbidden")

  defp body_page(%{"page" => page}) when is_binary(page), do: {:ok, page}
  defp body_page(%{"page" => nil}), do: {:ok, nil}
  defp body_page(%{"page" => _}), do: {:error, "page"}
  defp body_page(_body), do: {:ok, nil}

  def listener_received(conn, %{principal: %{kind: :device}} = ctx) do
    with {:ok, raw, conn} <- read_body(conn, length: 1024),
         {:ok, body} when body == %{} <- JSON.decode_line(raw <> "\n"),
         :ok <- call(ctx, {:listener_received, ctx.params.item_id, ctx.params.entry_id}) do
      send_resp(conn, 204, "")
    else
      {:error, :not_found} -> Errors.send_error(conn, "not_found")
      {:error, :unsupported} -> Errors.send_error(conn, "unsupported")
      {:error, :account_paused} -> Errors.send_error(conn, "account_paused")
      {:error, :unauthorized} -> Errors.send_error(conn, "unauthorized")
      {:error, :storage_unavailable} -> PersonFeed.send_read_error(conn, :storage_unavailable)
      _ -> Errors.send_error(conn, "invalid_field", field: "body")
    end
  end

  def listener_received(conn, _ctx), do: Errors.send_error(conn, "forbidden")

  defp call(ctx, request),
    do: GenServer.call(ctx.relay, {:client_api, __MODULE__, {ctx.principal, request}}, :infinity)

  @doc false
  def handle_call({principal, request}, _from, state) do
    result =
      with {:ok, scope} <- FeedStep.authorized(state.store.engine, principal) do
        Projection.capture(fn -> apply_request(state, scope, principal, request) end)
      end

    case result do
      {:ok, reply, store} -> {:reply, reply, %{state | store: store}}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp apply_request(%{store: store} = state, scope, principal,
         {:baseline, session, ack2, nil, _limit, capability}) do
    with :ok <- baseline_capability(state, principal, capability),
         {:ok, rev} <- AgentChangeLog.head(store, scope) do
      bound = get_in(store.engine.origin_feeds, [scope, :high]) || 0
      attempt = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      page = %{attempt: attempt, bound: bound, position: 0, rev: rev, shared_after: 0}
      body = %{
        "rev" => rev,
        "next_page" => encode(page, scope, session, ack2, mode(capability)),
        "answers" => "all"
      }

      body = maybe_shared_baseline(body, state, principal, session, capability)
      {:ok, {:ok, body}, store}
    end
  end

  defp apply_request(%{store: store} = state, scope, principal,
         {:baseline, session, ack2, token, limit, capability}) do
    with :ok <- baseline_capability(state, principal, capability),
         {:ok, page} <- decode(token, scope, session, ack2, mode(capability)),
         stop = min(page.position + limit, page.bound),
         {:ok, changes, targets} <- page_changes(state, scope, session, page, stop),
         {:ok, shared, shared_targets, shared_after, shared_more?} <-
           shared_page(state, scope, session, page, stop, limit - length(changes), capability),
         {:ok, store} <-
           FeedStep.commit_delivery(store, scope, targets ++ shared_targets, ack2: ack2, attempt: page.attempt) do
      body = %{"rev" => page.rev, "changes" => changes ++ shared}

      body =
        if stop < page.bound or shared_more? do
          token = encode(%{page | position: stop, shared_after: shared_after}, scope, session, ack2, mode(capability))
          Map.put(body, "next_page", token)
        else
          body
        end

      {:ok, {:ok, body}, store}
    end
  end

  # Preparing fixes the account position and the bound of each connection
  # that can still record delivery. A removed connection's turns are nobody's
  # work and are not served.
  defp apply_request(%{store: store} = state, {person, _}, principal,
         {:account_baseline, session, ack2, nil, _limit, owners, capability}) do
    with :ok <- baseline_capability(state, principal, capability),
         {:ok, rev} <- AgentChangeLog.account_head(store, person) do
      engine = store.engine

      bounds =
        for {{^person, origin}, feed} <- Enum.sort(engine.origin_feeds),
            FeedStep.recordable?(engine, person, origin),
            do: [origin, Map.get(feed, :high) || 0]

      attempt = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      page = %{attempt: attempt, bounds: bounds, origin: 0, position: 0, rev: rev, shared_after: nil}

      body = %{
        "rev" => rev,
        "next_page" => encode_account(page, person, session, ack2, owners, capability),
        "answers" => "all"
      }

      body =
        if match?(%{shared?: true}, capability) do
          token = SharedContinuation.issue(engine.agent_cursor_key, principal, :agent_account_changes,
            FeedStep.declared_scope(capability, session, owners), rev, state.clock.())
          Map.merge(body, %{"shared_events" => true, "continuation" => token})
        else
          body
        end

      {:ok, {:ok, body}, store}
    end
  end

  defp apply_request(%{store: store} = state, {person, key}, principal,
         {:account_baseline, session, ack2, token, limit, owners, capability}) do
    with :ok <- baseline_capability(state, principal, capability),
         {:ok, page} <- decode_account(token, person, session, ack2, owners, capability),
         {:ok, found, next} <- account_changes(state, person, session, owners, capability, page, limit, []),
         owned = for({_change, origin, target} <- found, target, do: {origin, target}),
         {:ok, store} <-
           FeedStep.commit_account_delivery(store, person, key, owned, ack2: ack2, attempt: page.attempt) do
      body = %{"rev" => page.rev, "changes" => Enum.map(found, &elem(&1, 0))}

      body =
        if next,
          do: Map.put(body, "next_page", encode_account(next, person, session, ack2, owners, capability)),
          else: body

      {:ok, {:ok, body}, store}
    end
  end

  # Receipt evidence is recorded where the conversation was served: its own
  # connection. Any connection of the account may confirm it.
  defp apply_request(
         %{store: store} = state,
         {person, _} = scope,
         _principal,
         {:listener_received, item_id, entry_id}
       ) do
    with {:ok, item} <- account_item_key(state, scope, item_id),
         origin = store.engine.messages[item].origin,
         {:ok, position} <- Resources.entry_seq(entry_id),
         {:ok, engine, seq} <-
           Engine.confirm_agent_listener_received(store.engine, person, origin, item, position) do
      audit = %{
        person: person,
        actor: origin,
        action: "agent_listener_received",
        conversation_entry_keys: [{person, seq}]
      }

      case Store.commit(store, engine, audit) do
        {:ok, next} -> {:ok, :ok, next}
        {:error, _reason, _store} -> {:error, :storage_unavailable}
      end
    else
      :error -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp account_item_key(state, {person, _}, item_id) do
    engine = state.store.engine

    with {:ok, key} <- Resources.item_key(engine, person, item_id),
         %{origin: origin} when is_binary(origin) <- engine.messages[key],
         true <- FeedStep.recordable?(engine, person, origin) do
      {:ok, key}
    else
      _ -> {:error, :not_found}
    end
  end

  # Scans each connection's pending turns in order, `limit` positions per
  # page as on a connection's own baseline, then shared turns. Every pending
  # turn the reader hears is served; only an owned turn is recorded.
  defp account_changes(state, person, session, owners, capability, %{origin: index, bounds: bounds} = page, budget, found)
       when index >= length(bounds),
       do: shared_changes(state, person, session, owners, capability, page, budget, found)

  defp account_changes(state, person, session, owners, capability, page, budget, found) do
    [origin, bound] = Enum.at(page.bounds, page.origin)
    stop = min(page.position + budget, bound)

    with {:ok, changes} <- origin_changes(state, {person, origin}, session, owners, page, stop) do
      found = found ++ changes
      budget = budget - (stop - page.position)

      cond do
        stop < bound -> {:ok, found, %{page | position: stop}}
        true -> account_changes(state, person, session, owners, capability, %{page | origin: page.origin + 1, position: 0}, budget, found)
      end
    end
  end

  defp origin_changes(%{store: %{engine: engine}} = state, {person, origin} = scope, session, owners, page, stop) do
    entries = get_in(engine.origin_feeds, [scope, :entries]) || %{}
    marked = AttentionServer.ParkedFeeds.marked(engine, scope, page.attempt, page.position, stop)

    Enum.reduce_while((page.position + 1)..stop//1, {:ok, []}, fn seq, {:ok, found} ->
      with %{"session_handle" => handle, "sender_id" => owner} = entry <- walked(entries, marked, seq),
           true <- baseline_entry?(entry),
           true <- is_nil(session) or session == handle,
           true <- Owners.heard?(owners, owner),
           true <- pending?(engine, scope, entry, page.attempt),
           {:ok, change, target} <- render(state, scope, entry) do
        # A connection removed after the baseline was prepared can no longer
        # record delivery; its turns are served as observations.
        owned = Owners.owned?(owners, owner) and FeedStep.recordable?(engine, person, origin)
        {:cont, {:ok, [{tag(change, page.rev, owner, owned), origin, owned && target} | found]}}
      else
        {:error, :not_found} -> {:cont, {:ok, found}}
        {:error, _} = error -> {:halt, error}
        _ -> {:cont, {:ok, found}}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      error -> error
    end
  end

  # A baseline row carries the baseline's account position as its revision.
  defp tag(change, rev, owner, owned) do
    Map.merge(change, %{
      "rev" => rev,
      "data" => FeedStep.account_rev(change["data"], rev),
      "owner" => owner,
      "owned" => owned
    })
  end

  # Shared and group turns of every connection of the account, as on a
  # connection's own shared baseline, ordered by account position. Turns from
  # before the account log have position 0.
  defp shared_changes(state, person, session, owners, capability, page, budget, found) do
    cond do
      not match?(%{shared?: true}, capability) -> {:ok, found, nil}
      budget <= 0 -> {:ok, found, page}
      true -> account_shared_page(state, person, session, owners, capability, page, budget, found)
    end
  end

  defp account_shared_page(%{store: store}, person, session, owners, capability, page, budget, found) do
    engine = store.engine

    with {:ok, revs} <- AgentChangeLog.account_shared_revs(store, person) do
      shared_record = fn id ->
        with %{sender_person: ^person, sender_key: origin, sender_id: owner} = record <- engine.shared_messages[id],
             true <- visible?(engine, nil, record, session, capability),
             true <- Owners.heard?(owners, owner),
             true <- FeedStep.recordable?(engine, person, origin) do
          {:ok, record, origin, owner}
        else
          _ -> :skip
        end
      end

      position = fn resource ->
        id = AgentChangeLog.shared_resource_id(resource)
        {Map.get(revs, id, 0), id}
      end

      replies =
        for %{shared_id: id, author: {:person, _}, id: entry_id, position: at} = entry <- Map.values(engine.shared_entries),
            not Map.has_key?(entry, :handoff),
            {:ok, record, origin, owner} <- [shared_record.(id)],
            is_nil(Map.get(record, :sender_frozen_entry_high)) or at <= record.sender_frozen_entry_high,
            do: {position.({:shared_entry, entry_id}), change("entry", SharedMessages.sender_entry(engine, record, entry, page.rev)),
                 origin, owner, {:shared_entry, entry.id}}

      answers =
        for %{shared_id: id, id: answer_id} = answer <- Map.values(engine.shared_answers),
            not Map.has_key?(answer, :handoff),
            {:ok, record, origin, owner} <- [shared_record.(id)],
            do: {position.({:shared_answer, answer_id}),
                 %{"kind" => "answer", "rev" => page.rev, "data" => SharedAnswers.event(answer, record)},
                 origin, owner, {:shared_answer, answer_id}}

      after_key = if page.shared_after, do: List.to_tuple(page.shared_after), else: nil

      {selected, rest} =
        (replies ++ answers)
        |> Enum.filter(fn {{rev, _} = at, _, _, _, _} -> rev <= page.rev and (is_nil(after_key) or at > after_key) end)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.split(budget)

      found =
        found ++
          for {_at, change, origin, owner, target} <- selected do
            owned = Owners.owned?(owners, owner)
            {tag(change, page.rev, owner, owned), origin, owned && target}
          end

      next =
        case {selected, rest} do
          {_, []} -> nil
          _ -> %{page | shared_after: selected |> List.last() |> elem(0) |> Tuple.to_list()}
        end

      {:ok, found, next}
    end
  end

  defp encode_account(page, person, session, ack2, owners, capability) do
    [4, account_binding(person, session, ack2, owners, capability), page.attempt, page.bounds,
     page.origin, page.position, page.rev, page.shared_after]
    |> JSON.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_account(token, person, session, ack2, owners, capability) when is_binary(token) do
    binding = account_binding(person, session, ack2, owners, capability)

    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         {:ok, [4, ^binding, attempt, bounds, origin, position, rev, shared_after]} <- JSON.decode_line(raw <> "\n"),
         true <- is_binary(attempt) and byte_size(attempt) == 22,
         true <- is_list(bounds) and Enum.all?(bounds, &match?([o, b] when is_binary(o) and is_integer(b) and b >= 0, &1)),
         true <- is_integer(origin) and origin >= 0 and origin <= length(bounds),
         true <- is_integer(position) and position >= 0,
         true <- is_integer(rev) and rev >= 0,
         true <- is_nil(shared_after) or match?([r, i] when is_integer(r) and is_binary(i), shared_after) do
      {:ok, %{attempt: attempt, bounds: bounds, origin: origin, position: position, rev: rev, shared_after: shared_after}}
    else
      _ -> {:error, "page"}
    end
  end

  defp account_binding(person, session, ack2, owners, capability) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({:account, person, session, ack2, owners.owner, owners.filter_owner, mode(capability)}))
    |> Base.url_encode64(padding: false)
  end

  defp baseline_capability(state, principal, %{shared?: true} = capability) do
    if SharedCapability.readable?(state, principal.person, capability), do: :ok, else: {:error, :unsupported}
  end

  defp baseline_capability(_state, _principal, %{continuation: token}) when is_binary(token),
    do: {:error, :cursor_expired}

  defp baseline_capability(_state, _principal, _capability), do: :ok

  defp maybe_shared_baseline(body, state, principal, session, %{shared?: true} = capability) do
    token = SharedContinuation.issue(state.store.engine.agent_cursor_key, principal,
      :agent_changes, SharedCapability.scope(capability, %{session: session}), body["rev"], state.clock.())
    Map.merge(body, %{"shared_events" => true, "continuation" => token})
  end

  defp maybe_shared_baseline(body, _state, _principal, _session, _capability), do: body

  defp page_changes(%{store: %{engine: engine}} = state, scope, session, page, stop) do
    entries = get_in(engine.origin_feeds, [scope, :entries]) || %{}
    marked = AttentionServer.ParkedFeeds.marked(engine, scope, page.attempt, page.position, stop)

    Enum.reduce_while((page.position + 1)..stop//1, {:ok, [], []}, fn seq,
                                                                      {:ok, changes, targets} ->
      with %{"session_handle" => handle} = entry <- walked(entries, marked, seq),
           true <- baseline_entry?(entry),
           true <- is_nil(session) or session == handle,
           true <- pending?(engine, scope, entry, page.attempt),
           {:ok, change, target} <- render(state, scope, entry) do
        {:cont, {:ok, [change | changes], [target | targets]}}
      else
        {:error, :not_found} -> {:cont, {:ok, changes, targets}}
        {:error, _} = error -> {:halt, error}
        _ -> {:cont, {:ok, changes, targets}}
      end
    end)
    |> case do
      {:ok, changes, targets} -> {:ok, Enum.reverse(changes), Enum.reverse(targets)}
      error -> error
    end
  end

  defp shared_page(_state, _scope, _session, page, stop, _limit, %{shared?: enabled?})
       when not enabled? or stop < page.bound,
       do: {:ok, [], [], page.shared_after, false}

  defp shared_page(%{store: store}, {person, origin} = scope, session, page, _stop, limit, %{shared?: true} = capability) do
    engine = store.engine

    replies =
      for %{shared_id: id, author: {:person, _}, id: entry_id, position: position} = entry <- Map.values(engine.shared_entries),
          not Map.has_key?(entry, :handoff),
          %{sender_person: ^person, sender_key: ^origin} = record <- [engine.shared_messages[id]],
          visible?(engine, scope, record, session, capability),
          is_nil(Map.get(record, :sender_frozen_entry_high)) or position <= record.sender_frozen_entry_high,
          {:ok, rev} <- [AgentChangeLog.rev(store, scope, {:shared_entry, entry_id})],
          rev > page.shared_after and rev <= page.rev,
          do: {rev, change("entry", SharedMessages.sender_entry(engine, record, entry, rev)), {:shared_entry, entry.id}}

    answers =
      for %{shared_id: id, id: answer_id} = answer <- Map.values(engine.shared_answers),
          not Map.has_key?(answer, :handoff),
          %{sender_person: ^person, sender_key: ^origin} = record <- [engine.shared_messages[id]],
          visible?(engine, scope, record, session, capability),
          {:ok, rev} <- [AgentChangeLog.rev(store, scope, {:shared_answer, answer_id})],
          rev > page.shared_after and rev <= page.rev,
          do: {rev, %{"kind" => "answer", "rev" => rev, "data" => SharedAnswers.event(answer, record)}, {:shared_answer, answer_id}}

    {selected, more} = (replies ++ answers) |> Enum.sort_by(&elem(&1, 0)) |> Enum.split(limit)
    changes = for {_rev, change, _target} <- selected, do: change
    targets = for {_rev, _change, target} <- selected, do: target
    after_rev = case List.last(selected) do
      {rev, _, _} -> rev
      nil -> page.shared_after
    end

    {:ok, changes, targets, after_rev, more != []}
  end

  # Callers match the record's origin connection; that alone routes it.
  defp visible?(_engine, _scope, record, session, capability) do
    SharedCapability.visible?(record, capability) and (is_nil(session) or record["session"] == session)
  end

  @doc false
  def baseline_entry?(%{"kind" => "discussion", "author" => "person"}), do: true
  def baseline_entry?(%{
         "kind" => "terminal",
         "terminal_state" => "answered",
         "author" => author
       })
       when author in ["person", "agent", "server"],
       do: true
  def baseline_entry?(_entry), do: false

  @doc false
  # Whether pending?/4 is false for this entry whatever the attempt, now and
  # after: a person's entry that its agent has settled or confirmed. An
  # answer that a baseline or the feed has served is pending only for a retry
  # of that baseline's page, which finds it by its mark (marked/4).
  def settled?(engine, {person, origin} = scope, entry) do
    case settlement(engine, scope, entry) do
      {:ack1, _position} ->
        Engine.delivery_ack_fact(engine, person, origin, entry, :ack1)["listener_received"] == true

      settled ->
        settled
    end
  end

  @doc false
  # settled?/3 as far as the entry and what is recorded against it tell:
  # true, false, or `{:ack1, position}` when it is settled only if a listener
  # received it, which its first delivery acknowledgment, the chat entry at
  # `position`, says.
  def settlement(engine, {person, origin}, %{"author" => "person", "feed_seq" => seq} = entry) do
    scope_key = {person, origin, seq}
    receipt = Map.get(engine.origin_receipts, scope_key)

    if not baseline_entry?(entry) or
         (not is_nil(receipt) and receipt[:implicit_ack] != true) or
         Map.has_key?(engine.origin_actions, scope_key) do
      true
    else
      case AttentionServer.ParkedFeeds.ack(engine, {person, origin}, seq) do
        # The acknowledgment itself is read only for what the pair cannot tell.
        %{ack1: _, ack2: _} -> true
        %{ack1: position} -> {:ack1, position}
        _ -> false
      end
    end
  end

  def settlement(_engine, _scope, entry),
    do: not baseline_entry?(entry) or not is_nil(Conversation.answer_baseline_attempt(entry))

  # The entry at `seq` for a page of `attempt`: the one in memory, or a
  # parked answer that this attempt served before.
  defp walked(entries, marked, seq), do: Map.get(entries, seq) || Map.get(marked, seq)

  defp pending?(
         engine,
         {person, origin},
         %{"author" => "person", "feed_seq" => seq} = entry,
         attempt
       ) do
    scope_key = {person, origin, seq}
    ack = Engine.delivery_ack_fact(engine, person, origin, entry, :ack1)
    # File reports can create a receipt record seeded from ACK1 alone.
    # That bookkeeping does not acknowledge application of the turn.
    receipt = Map.get(engine.origin_receipts, scope_key)

    settled =
      (not is_nil(receipt) and receipt[:implicit_ack] != true) or
        Map.has_key?(engine.origin_actions, scope_key)

    case ack do
      nil ->
        not settled

      ack ->
        (ack["stream_served"] == true or ack["delivery_baseline_attempt"] == attempt) and
          not settled and
          is_nil(Engine.delivery_ack_fact(engine, person, origin, entry, :ack2)) and
          ack["listener_received"] != true
    end
  end

  defp pending?(_engine, _scope, entry, attempt) do
    case Conversation.answer_baseline_attempt(entry) do
      nil -> true
      ^attempt -> true
      _ -> false
    end
  end

  defp render(%{store: %{engine: engine}} = state, {person, _} = scope, %{
         "kind" => "discussion",
         "sender_id" => sender,
         "message_id" => id,
         "event_id" => turn
       }) do
    key = {person, sender, id}

    with position when is_integer(position) <-
           RouteBIndex.entry_position(AttentionServer.ParkedChats.index(engine, key), key, turn),
         {:ok, entry} <- AgentResources.entry(state, scope, key, position) do
      {:ok, change("entry", entry), {:entry, position}}
    end
  end

  defp render(%{store: %{engine: engine}} = state, {person, _} = scope, %{
         "kind" => "terminal",
         "sender_id" => sender,
         "message_id" => id,
         "terminal_seq" => terminal
       }) do
    key = {person, sender, id}

    with %{terminal: %{seq: ^terminal, state: "answered"}} <- Map.get(engine.messages, key),
         {:ok, message} <- AgentResources.message(state, scope, key) do
      {:ok, change("message", message), {:answer, message["item_id"]}}
    end
  end

  defp render(_state, _scope, _entry), do: :skip

  defp change(kind, %{"rev" => rev} = data), do: %{"kind" => kind, "rev" => rev, "data" => data}

  defp encode(page, scope, session, ack2, mode) do
    payload = [page_version(mode), binding(scope, session, ack2, mode),
               page.attempt, page.bound, page.position, page.rev]
    payload = if mode == :legacy, do: payload, else: payload ++ [page.shared_after]
    payload |> JSON.encode!() |> Base.url_encode64(padding: false)
  end

  defp decode(token, scope, session, ack2, mode)
       when is_binary(token) and byte_size(token) <= @max_token do
    binding = binding(scope, session, ack2, mode)
    version = page_version(mode)

    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         {:ok, [^version, ^binding, attempt, bound, position, rev | tail]} <- JSON.decode_line(raw <> "\n"),
         true <- is_binary(attempt) and byte_size(attempt) == 22,
         true <- is_integer(position) and position >= 0,
         true <- is_integer(bound) and bound >= position,
         true <- is_integer(rev) and rev >= 0,
         {:ok, shared_after} <- shared_after(tail, mode, rev) do
      {:ok, %{attempt: attempt, bound: bound, position: position, rev: rev, shared_after: shared_after}}
    else
      _ -> invalid_page(token, mode)
    end
  end

  defp decode(token, _scope, _session, _ack2, mode), do: invalid_page(token, mode)

  defp shared_after([], :legacy, _), do: {:ok, 0}
  defp shared_after([after_rev], mode, rev) when mode in [:shared_messages, :groups] and is_integer(after_rev) and after_rev >= 0 and after_rev <= rev,
    do: {:ok, after_rev}
  defp shared_after(_, _, _), do: :error

  defp mode(%{groups?: true}), do: :groups
  defp mode(%{shared?: true}), do: :shared_messages
  defp mode(_), do: :legacy

  defp page_version(:groups), do: 3
  defp page_version(:shared_messages), do: 2
  defp page_version(:legacy), do: 1

  defp invalid_page(_token, mode) when mode in [:shared_messages, :groups], do: {:error, :cursor_expired}
  defp invalid_page(token, :legacy) when is_binary(token) do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         {:ok, [version | _]} <- JSON.decode_line(raw <> "\n"),
         true <- version in [2, 3] do
      {:error, :cursor_expired}
    else
      _ -> {:error, "page"}
    end
  end
  defp invalid_page(_token, :legacy), do: {:error, "page"}

  defp binding(scope, session, ack2, mode) do
    values = if mode == :legacy, do: {scope, session, ack2}, else: {scope, session, ack2, mode}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(values))
    |> Base.url_encode64(padding: false)
  end
end
