defmodule AttentionServer.RouteBIndex do
  @moduledoc false

  alias AttentionServer.{BounceDecision, ParkedChats}

  def new do
    %{
      resolved_messages_by_person: %{},
      sent_messages_by_agent: %{},
      agent_entry_pages: %{},
      origin_reply_positions: %{},
      scored_reply_items_by_person: %{},
      agent_results: %{},
      conversations_by_item: %{},
      agent_feed?: false,
      entry_positions: %{},
      advisory_sequences: %{},
      messages_by_origin_session: %{},
      v2_origin_sessions: MapSet.new(),
      request_keys_by_id: nil,
      source_bindings: nil,
      covered_sessions_by_origin: %{},
      push_bindings: nil,
      pending_messages_by_person: %{},
      origin_replies_by_person: %{},
      push_badges: %{},
      conversation_summary_by_item: %{},
      parked_chats: %{},
      parked_receipts: false,
      parked_feeds: %{},
      parked_feed_uploads: %{},
      stress_reader: nil,
      unresolved_count_by_person: %{},
      progress_reminders: %{}
    }
  end

  def rebuild(engine) do
    # Which chats are parked, and what their entries summed up to, is not
    # something the records in memory can say.
    parked = Map.get(engine.route_b_index, :parked_chats, %{})

    index = %{
      new()
      | agent_feed?: Map.get(engine.route_b_index, :agent_feed?, false),
        parked_chats: parked,
        parked_receipts: Map.get(engine.route_b_index, :parked_receipts, false),
        parked_feeds: Map.get(engine.route_b_index, :parked_feeds, %{}),
        parked_feed_uploads: Map.get(engine.route_b_index, :parked_feed_uploads, %{}),
        stress_reader: Map.get(engine.route_b_index, :stress_reader),
        conversation_summary_by_item:
          engine.route_b_index
          |> Map.get(:conversation_summary_by_item, %{})
          |> Map.take(Map.keys(parked))
    }

    index =
      if is_map(engine.route_b_index[:request_keys_by_id]),
        do: %{index | request_keys_by_id: %{}},
        else: index

    index =
      Enum.reduce(engine.messages, index, fn {key, record}, current ->
        put_message(current, key, nil, record)
      end)

    index =
      Enum.reduce(engine.conversation_events, index, fn {{person, seq}, event}, current ->
        put_conversation_event(current, person, seq, event.key, event.payload)
      end)

    index
    |> put_parked_replies()
    |> index_advisories(engine.advisory_feeds)
    |> index_covered_sessions(engine.origin_sessions)
    |> index_push_bindings(engine)
    |> index_source_bindings(engine)
    |> index_reply_scores(engine.reply_group_history)
  end

  def enable_keyed_lookups(engine) do
    start = %{
      engine.route_b_index
      | request_keys_by_id: %{},
        pending_messages_by_person: %{},
        origin_replies_by_person: %{},
        push_badges: %{}
    }

    index =
      Enum.reduce(engine.messages, start, fn
        {key, record}, index ->
          index = put_request_key(index, key, nil)
          index = put_pending_message(index, key, nil, record)

          if index.agent_feed?, do: index, else: put_session_message(index, key, nil, record)
      end)

    index =
      Enum.reduce(engine.conversation_events, index, fn {{person, seq}, event}, acc ->
        put_origin_reply(acc, person, seq, event.key, event.payload)
      end)

    index =
      index
      |> put_parked_replies()
      |> index_covered_sessions(engine.origin_sessions)
      |> index_push_bindings(engine)
      |> index_source_bindings(engine)

    %{engine | route_b_index: index}
  end

  defp index_push_bindings(%{request_keys_by_id: lookup} = index, engine) when is_map(lookup) do
    %{
      index
      | push_bindings:
          AttentionServer.PushIndex.build(engine.push_bindings, engine.delivery_states)
    }
  end

  defp index_push_bindings(index, _engine), do: index

  defp index_source_bindings(%{request_keys_by_id: lookup} = index, engine) when is_map(lookup) do
    %{
      index
      | source_bindings: AttentionServer.Store.KeyedValidation.source_index(engine.messages)
    }
  end

  defp index_source_bindings(index, _engine), do: index

  defp index_covered_sessions(%{request_keys_by_id: lookup} = index, sessions)
       when is_map(lookup) do
    Enum.reduce(sessions, %{index | covered_sessions_by_origin: %{}}, fn {key, session}, acc ->
      put_origin_session(acc, key, nil, session)
    end)
  end

  defp index_covered_sessions(index, _sessions), do: index

  def put_origin_session(
        %{request_keys_by_id: lookup} = index,
        {person, origin, handle},
        prior,
        next
      )
      when is_map(lookup) do
    old? = get_in(prior, [:support, "origin_listener"]) == true
    new? = get_in(next, [:support, "origin_listener"]) == true

    if old? == new? do
      index
    else
      scope = {person, origin}
      covered = Map.get(index.covered_sessions_by_origin, scope, MapSet.new())
      updated = if new?, do: MapSet.put(covered, handle), else: MapSet.delete(covered, handle)

      scopes =
        if MapSet.size(updated) == 0,
          do: Map.delete(index.covered_sessions_by_origin, scope),
          else: Map.put(index.covered_sessions_by_origin, scope, updated)

      %{index | covered_sessions_by_origin: scopes}
    end
  end

  def put_origin_session(index, _key, _prior, _next), do: index

  defp put_request_key(%{request_keys_by_id: lookup} = index, {person, _, id} = key, nil)
       when is_map(lookup) do
    %{index | request_keys_by_id: Map.update(lookup, {person, id}, [key], &[key | &1])}
  end

  defp put_request_key(index, _key, _previous), do: index

  def enable_agent_feed(%{route_b_index: %{agent_feed?: true}} = engine), do: engine

  def enable_agent_feed(engine) do
    index = %{engine.route_b_index | agent_feed?: true}

    index =
      Enum.reduce(engine.messages, index, fn {key, record}, current ->
        current =
          if is_nil(current.request_keys_by_id),
            do: put_session_message(current, key, nil, record),
            else: current

        put_agent_message(current, key, nil, record)
      end)

    index =
      Enum.reduce(engine.conversation_events, index, fn {{_, seq}, event}, current ->
        current
        |> put_entry_position(event.key, seq, event.payload)
        |> put_agent_entry(event.key, seq, event.payload)
      end)

    index =
      index
      |> index_advisories(engine.advisory_feeds)
      |> index_reply_scores(engine.reply_group_history)

    %{engine | route_b_index: index}
  end

  defp index_reply_scores(%{agent_feed?: true} = index, history) do
    Enum.reduce(history, index, fn
      {key, %{scores: scores}}, current when map_size(scores) > 0 ->
        put_reply_scores(current, key, scores)

      _, current ->
        current
    end)
  end

  defp index_reply_scores(index, _history), do: index

  defp index_advisories(%{agent_feed?: true} = index, feeds) do
    Enum.reduce(feeds, index, fn {{person, _, _}, feed}, current ->
      Enum.reduce(feed.entries, current, fn {seq, item}, acc ->
        put_advisory(acc, {person, item["sender_id"], item["message_id"]}, seq)
      end)
    end)
  end

  defp index_advisories(index, _feeds), do: index

  # The two parts of the index the change log compares, as they were before the
  # records at `addresses` went from `old` to `next`. A repair uses it, because
  # the index already follows the change that was never saved.
  def rewind(index, old, next, addresses) do
    Enum.reduce(addresses, index, fn
      {:row, :messages, {person, _, _} = key}, index ->
        case unresolved_delta(Map.get(old.messages, key), Map.get(next.messages, key)) do
          0 -> index
          delta -> update_in(index, [:unresolved_count_by_person, person], &((&1 || 0) - delta))
        end

      # Every event moves its item's summary.
      {:row, :conversation_events, key}, index ->
        event = Map.get(next.conversation_events, key) || Map.get(old.conversation_events, key)
        update_in(index.conversation_summary_by_item, &Map.delete(&1, event.key))

      _, index ->
        index
    end)
  end

  def put_message(index, {person, sender, id} = key, previous, record) do
    index = put_request_key(index, key, previous)
    index = put_session_message(index, key, previous, record)
    index = put_v2_session(index, key, record)
    index = put_agent_message(index, key, previous, record)
    index = put_pending_message(index, key, previous, record)
    index = AttentionServer.ProgressReminders.put_index(index, key, record)
    previous_resolved? = visible_resolved?(previous)
    current_resolved? = visible_resolved?(record)

    index =
      case {previous_resolved?, current_resolved?} do
        {false, true} ->
          order = Map.get(index.resolved_messages_by_person, person, :gb_trees.empty())
          order_key = {-record.accepted_seq, sender, id}
          order = :gb_trees.enter(order_key, key, order)
          put_in(index, [:resolved_messages_by_person, person], order)

        {true, false} ->
          order = Map.get(index.resolved_messages_by_person, person, :gb_trees.empty())
          order_key = {-record.accepted_seq, sender, id}
          order = :gb_trees.delete_any(order_key, order)
          put_in(index, [:resolved_messages_by_person, person], order)

        _ ->
          index
      end

    delta = unresolved_delta(previous, record)

    if delta == 0 do
      index
    else
      count = Map.get(index.unresolved_count_by_person, person, 0) + delta
      count = max(count, 0)
      put_in(index, [:unresolved_count_by_person, person], count)
    end
  end

  defp visible_resolved?(%{terminal: terminal} = record) when not is_nil(terminal),
    do: BounceDecision.person_visible?(record)

  defp visible_resolved?(_), do: false

  def pending_messages(index, person, high \\ nil),
    do: ordered_candidates(index.pending_messages_by_person, person, high)

  def message_keys(index, person) do
    pending = index |> pending_messages(person) |> Stream.map(&elem(&1, 1))

    resolved =
      index.resolved_messages_by_person
      |> Map.get(person, :gb_trees.empty())
      |> :gb_trees.values()

    Stream.concat(pending, resolved)
  end

  # A person's own records, read through the per-person lists once keyed
  # lookups are on (a keyed store enables them at open), so the work follows
  # that person's records and not everyone's. Without them, a scan.
  @doc "The person's open items, as `{key, record}`."
  def open_messages(%{route_b_index: %{request_keys_by_id: ids} = index} = engine, person)
      when is_map(ids) do
    for {_order, key} <- pending_messages(index, person),
        %{} = record <- [Map.get(engine.messages, key)],
        do: {key, record}
  end

  def open_messages(engine, person) do
    for {{^person, _sender, _id} = key, record} <- engine.messages,
        BounceDecision.inbox_open?(record),
        do: {key, record}
  end

  @doc "The person's open and resolved items that they can see, as `{key, record}`."
  def visible_messages(%{route_b_index: %{request_keys_by_id: ids} = index} = engine, person)
      when is_map(ids) do
    for key <- message_keys(index, person),
        %{} = record <- [Map.get(engine.messages, key)],
        do: {key, record}
  end

  def visible_messages(engine, person) do
    for {{^person, _sender, _id} = key, record} <- engine.messages,
        BounceDecision.person_visible?(record),
        do: {key, record}
  end

  @doc """
  The person's chats that have agent replies, as `{key, replies}`. Read a
  chat's `replies` with `split_origin_replies/4`.
  """
  def origin_reply_chats(%{route_b_index: %{request_keys_by_id: ids} = index}, person)
      when is_map(ids),
      do: Map.get(index.origin_replies_by_person, person, %{})

  def origin_reply_chats(engine, person) do
    parked =
      for {{^person, _, _} = key, %{newest_reply: newest}} <- ParkedChats.chats(engine),
          is_integer(newest),
          into: %{},
          do: {key, {:parked, newest}}

    for {{^person, seq}, %{key: key, payload: %{"kind" => "reply", "author" => "origin"}}} <-
          engine.conversation_events,
        reduce: parked do
      chats ->
        Map.update(chats, key, :gb_sets.singleton(-seq), &:gb_sets.add_element(-seq, &1))
    end
  end

  @doc """
  One chat's agent replies around the person's read position: the positions
  after it, newest first, and the newest one at or before it (nil when there
  is none). It visits the replies after the read position and one more, so
  the work follows what is unread and not the chat's length.
  """
  def split_origin_replies(engine, key, read_through),
    do: split_origin_replies(engine, key, chat_origin_replies(engine, key), read_through)

  # A parked chat is read through, so its newest reply answers without the chat.
  def split_origin_replies(_engine, _key, {:parked, newest}, read_through)
      when newest <= read_through,
      do: {[], newest}

  def split_origin_replies(engine, {person, _, _} = key, {:parked, _newest}, read_through) do
    replies =
      ParkedChats.index(engine, key).origin_replies_by_person
      |> Map.get(person, %{})
      |> Map.get(key, :gb_sets.empty())

    split_replies(
      :gb_sets.iterator(replies),
      ParkedChats.rows(engine, key),
      person,
      read_through,
      []
    )
  end

  def split_origin_replies(engine, {person, _, _}, replies, read_through) do
    split_replies(
      :gb_sets.iterator(replies),
      engine.conversation_events,
      person,
      read_through,
      []
    )
  end

  defp split_replies(iterator, events, person, read_through, unseen) do
    case :gb_sets.next(iterator) do
      :none ->
        {Enum.reverse(unseen), nil}

      {order, next} ->
        seq = -order

        cond do
          not is_map_key(events, {person, seq}) ->
            split_replies(next, events, person, read_through, unseen)

          seq > read_through ->
            split_replies(next, events, person, read_through, [seq | unseen])

          true ->
            {Enum.reverse(unseen), seq}
        end
    end
  end

  defp chat_origin_replies(
         %{route_b_index: %{request_keys_by_id: ids} = index},
         {person, _, _} = key
       )
       when is_map(ids) do
    index.origin_replies_by_person |> Map.get(person, %{}) |> Map.get(key, :gb_sets.empty())
  end

  defp chat_origin_replies(%{route_b_index: %{parked_chats: parked}}, key)
       when is_map_key(parked, key) do
    case parked do
      %{^key => %{newest_reply: newest}} when is_integer(newest) -> {:parked, newest}
      _ -> :gb_sets.empty()
    end
  end

  defp chat_origin_replies(engine, {person, _, _} = key) do
    engine.route_b_index.conversations_by_item
    |> Map.get(key, :gb_trees.empty())
    |> :gb_trees.values()
    |> Enum.filter(fn seq ->
      match?(
        %{payload: %{"kind" => "reply", "author" => "origin"}},
        Map.get(engine.conversation_events, {person, seq})
      )
    end)
    |> Enum.map(&(-&1))
    |> :gb_sets.from_ordset()
  end

  @doc false
  # Removes what the index holds per entry for one chat. Its summary stays.
  def drop_chat(index, {person, _, _} = key) do
    chats = index.origin_replies_by_person |> Map.get(person, %{}) |> Map.delete(key)

    replies =
      if map_size(chats) == 0,
        do: Map.delete(index.origin_replies_by_person, person),
        else: Map.put(index.origin_replies_by_person, person, chats)

    %{
      index
      | conversations_by_item: Map.delete(index.conversations_by_item, key),
        agent_entry_pages: Map.delete(index.agent_entry_pages, key),
        agent_results: Map.delete(index.agent_results, key),
        origin_reply_positions: Map.delete(index.origin_reply_positions, key),
        origin_replies_by_person: replies
    }
  end

  @doc false
  def drop_entry_position(index, key, %{"kind" => kind, "event_id" => id})
      when kind in ["discussion", "reply", "revision"] and is_binary(id),
      do: %{index | entry_positions: Map.delete(index.entry_positions, {key, id})}

  def drop_entry_position(index, _key, _payload), do: index

  @doc false
  # A parked chat stays among its person's chats with agent replies, as the
  # position of its newest one.
  def put_parked_reply(%{request_keys_by_id: lookup} = index, {person, _, _} = key, newest)
      when is_map(lookup) and is_integer(newest) do
    chats = Map.get(index.origin_replies_by_person, person, %{})
    put_in(index.origin_replies_by_person[person], Map.put(chats, key, {:parked, newest}))
  end

  def put_parked_reply(index, _key, _newest), do: index

  defp put_parked_replies(index) do
    Enum.reduce(index.parked_chats, index, fn {key, chat}, index ->
      put_parked_reply(index, key, chat.newest_reply)
    end)
  end

  def push_badge(index, person), do: Map.get(index.push_badges, person, 0)

  defp ordered_candidates(trees, person, high) do
    tree = Map.get(trees, person, :gb_trees.empty())

    iter =
      if is_integer(high),
        do: :gb_trees.iterator_from(-high, tree),
        else: :gb_trees.iterator(tree)

    Stream.unfold(iter, fn current ->
      case :gb_trees.next(current) do
        {order, key, next} -> {{-order, key}, next}
        :none -> nil
      end
    end)
  end

  defp put_pending_message(%{request_keys_by_id: nil} = index, _key, _old, _new), do: index

  defp put_pending_message(index, {person, _, _} = key, old, new) do
    old_open? = BounceDecision.inbox_open?(old)
    new_open? = BounceDecision.inbox_open?(new)

    index =
      if old_open? == new_open? do
        index
      else
        tree = Map.get(index.pending_messages_by_person, person, :gb_trees.empty())
        order = -new.accepted_seq

        next =
          if new_open?,
            do: :gb_trees.enter(order, key, tree),
            else: :gb_trees.delete_any(order, tree)

        trees =
          if :gb_trees.is_empty(next),
            do: Map.delete(index.pending_messages_by_person, person),
            else: Map.put(index.pending_messages_by_person, person, next)

        %{index | pending_messages_by_person: trees}
      end

    delta = counts_for_badge(new) - counts_for_badge(old)
    count = push_badge(index, person) + delta

    cond do
      delta == 0 -> index
      count == 0 -> %{index | push_badges: Map.delete(index.push_badges, person)}
      true -> put_in(index.push_badges[person], count)
    end
  end

  defp counts_for_badge(%{message: message} = record) do
    if BounceDecision.inbox_open?(record) and
         not AttentionServer.Message.progress_message?(message),
       do: 1,
       else: 0
  end

  defp counts_for_badge(_), do: 0

  def message_page(index, scope, filters),
    do: Map.get(index.sent_messages_by_agent, {scope, filters}, :gb_trees.empty())

  def entry_page(index, key),
    do: Map.get(index.agent_entry_pages, key, :gb_trees.empty())

  def origin_reply_positions(index, key), do: Map.get(index.origin_reply_positions, key, [])

  def scored_reply_items(index, person),
    do: Map.get(index.scored_reply_items_by_person, person, MapSet.new())

  def put_reply_scores(%{agent_feed?: true} = index, {person, _, _} = key, scores) do
    items = scored_reply_items(index, person)

    if map_size(scores) == 0 do
      remaining = MapSet.delete(items, key)

      if MapSet.size(remaining) == 0,
        do: update_in(index.scored_reply_items_by_person, &Map.delete(&1, person)),
        else: put_in(index.scored_reply_items_by_person[person], remaining)
    else
      put_in(index.scored_reply_items_by_person[person], MapSet.put(items, key))
    end
  end

  def put_reply_scores(index, _key, _scores), do: index

  def result_revision(index, key, position),
    do: Enum.count(Map.get(index.agent_results, key, []), &(&1 <= position))

  defp put_agent_message(
         %{agent_feed?: true} = index,
         {person, sender, id} = key,
         nil,
         %{origin: agent} = record
       )
       when is_binary(agent) do
    dimensions = [{"sender", sender}]

    dimensions =
      case Map.get(record, :session_handle) do
        session when is_binary(session) -> [{"session", session} | dimensions]
        _ -> dimensions
      end

    dimensions =
      if Map.get(record, :agent_api_v2, false),
        do: dimensions,
        else: [{"legacy_message_id", id} | dimensions]

    filters =
      Enum.reduce(dimensions, [%{}], fn {name, value}, sets ->
        sets ++ Enum.map(sets, &Map.put(&1, name, value))
      end)

    pages =
      Enum.reduce(filters, index.sent_messages_by_agent, fn filter, pages ->
        page = {{person, agent}, filter}
        tree = Map.get(pages, page, :gb_trees.empty())
        Map.put(pages, page, :gb_trees.enter(-record.accepted_seq, key, tree))
      end)

    %{index | sent_messages_by_agent: pages}
  end

  defp put_agent_message(index, _key, _previous, _record), do: index

  defp put_agent_entry(%{agent_feed?: true} = index, key, seq, %{"kind" => kind} = payload)
       when kind in ~w(discussion reply revision result availability retraction) do
    page = Map.get(index.agent_entry_pages, key, :gb_trees.empty())
    index = put_in(index.agent_entry_pages[key], :gb_trees.enter(-seq, seq, page))

    case payload do
      %{"kind" => "result"} ->
        update_in(index.agent_results, &Map.update(&1, key, [seq], fn seqs -> [seq | seqs] end))

      %{"kind" => "reply", "author" => "origin"} ->
        update_in(index.origin_reply_positions, fn replies ->
          Map.update(replies, key, [seq], fn positions -> [seq | positions] end)
        end)

      _ ->
        index
    end
  end

  defp put_agent_entry(index, _key, _seq, _payload), do: index

  def put_conversation_event(index, person, seq, {row_person, _sender, _id} = key, payload)
      when row_person == person do
    tree = Map.get(index.conversations_by_item, key, :gb_trees.empty())
    tree = :gb_trees.enter({-seq, seq}, seq, tree)
    index = put_in(index, [:conversations_by_item, key], tree)

    index = put_entry_position(index, key, seq, payload)
    index = put_agent_entry(index, key, seq, payload)
    index = put_origin_reply(index, person, seq, key, payload)

    summary = summarize(Map.get(index.conversation_summary_by_item, key), seq, payload)
    put_in(index, [:conversation_summary_by_item, key], summary)
  end

  @doc false
  # A chat's summary with the entry at `seq` counted in. The order the entries
  # come in does not matter.
  def summarize(nil, seq, payload) do
    summarize(
      %{latest_seq: 0, latest_origin_reply_seq: nil, chat_started: false, availability: nil},
      seq,
      payload
    )
  end

  def summarize(summary, seq, payload) do
    summary = %{summary | latest_seq: max(summary.latest_seq, seq)}

    summary =
      if payload["kind"] == "reply" and payload["author"] == "origin" do
        %{summary | latest_origin_reply_seq: max(summary.latest_origin_reply_seq || 0, seq)}
      else
        summary
      end

    summary =
      if payload["kind"] in ["discussion", "reply"] do
        %{summary | chat_started: true}
      else
        summary
      end

    if payload["kind"] == "availability" do
      case summary.availability do
        %{seq: previous_seq} when previous_seq >= seq -> summary
        _ -> %{summary | availability: %{seq: seq, payload: payload}}
      end
    else
      summary
    end
  end

  defp put_origin_reply(
         %{request_keys_by_id: lookup} = index,
         person,
         seq,
         key,
         %{"kind" => "reply", "author" => "origin"}
       )
       when is_map(lookup) do
    chats = Map.get(index.origin_replies_by_person, person, %{})
    replies = :gb_sets.add_element(-seq, Map.get(chats, key, :gb_sets.empty()))
    put_in(index.origin_replies_by_person[person], Map.put(chats, key, replies))
  end

  defp put_origin_reply(index, _person, _seq, _key, _payload), do: index

  def put_advisory(%{agent_feed?: true} = index, item, seq),
    do:
      update_in(
        index.advisory_sequences,
        &Map.update(&1, item, [seq], fn seqs -> [seq | seqs] end)
      )

  def put_advisory(index, _item, _seq), do: index

  def advisory_sequences(index, item), do: Map.get(index.advisory_sequences, item, [])

  def entry_position(index, key, id), do: Map.get(index.entry_positions, {key, id})

  def session_messages(index, {person, origin, session}),
    do: get_in(index.messages_by_origin_session, [{person, origin}, session]) || []

  def origin_sessions(index, person, origin),
    do: index.messages_by_origin_session |> Map.get({person, origin}, %{}) |> Map.keys()

  defp put_entry_position(%{agent_feed?: true} = index, key, seq, %{
         "kind" => kind,
         "event_id" => id
       })
       when kind in ["discussion", "reply", "revision"] and is_binary(id),
       do: put_in(index.entry_positions[{key, id}], seq)

  defp put_entry_position(index, _key, _seq, _payload), do: index

  def v2_session?(index, scope), do: MapSet.member?(index.v2_origin_sessions, scope)

  defp put_v2_session(index, {person, _, _}, %{
         agent_api_v2: true,
         origin: origin,
         session_handle: handle
       })
       when is_binary(handle),
       do: update_in(index.v2_origin_sessions, &MapSet.put(&1, {person, origin, handle}))

  defp put_v2_session(index, _, _), do: index

  # Message ownership and session are fixed at acceptance.
  defp put_session_message(
         %{agent_feed?: agent_feed?, request_keys_by_id: request_keys} = index,
         {person, _, _} = key,
         nil,
         %{origin: origin, session_handle: session}
       )
       when (agent_feed? or is_map(request_keys)) and is_binary(origin) and is_binary(session) do
    update_in(index.messages_by_origin_session, fn sessions ->
      Map.update(sessions, {person, origin}, %{session => [key]}, fn own ->
        Map.update(own, session, [key], &[key | &1])
      end)
    end)
  end

  defp put_session_message(index, _key, _previous, _record), do: index

  defp unresolved_delta(previous, record) do
    previous_unresolved? = BounceDecision.inbox_open?(previous)
    current_unresolved? = BounceDecision.inbox_open?(record)

    cond do
      current_unresolved? and not previous_unresolved? -> 1
      previous_unresolved? and not current_unresolved? -> -1
      true -> 0
    end
  end
end
