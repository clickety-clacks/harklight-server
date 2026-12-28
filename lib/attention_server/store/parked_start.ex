defmodule AttentionServer.Store.ParkedStart do
  @moduledoc false

  # Loads the saved records for a start that leaves parked chats where they
  # are saved (AttentionServer.ParkedChats). The chats the Relay's park step
  # would park straight after a full load are not loaded: their entries are
  # read once, checked as a load checks them, and summed up into what a
  # parked chat keeps in memory. An item's agent-feed entries are left out
  # with its chat under the park step's own rule (AttentionServer.ParkedFeeds),
  # checked and summed up the same way. Receipts are left out too
  # (AttentionServer.ParkedReceipts), all but those of browser sessions, which
  # a start goes through and removes.
  #
  # The records are read up to three times. The first reading takes
  # everything but chat entries, feed entries and the receipts left out, which
  # says which items have been closed long enough. The second takes the chat
  # entries and the feed entries, keeping those of every other item and
  # summing up the rest, and checks the receipts left out. A closed chat that
  # turns out to have an unread agent reply, or a large-content marker without
  # its file, stays in memory, and so do the feed entries of an item whose
  # chat does or whose agent has not confirmed them all, so a third reading
  # brings those entries in.

  alias AttentionServer.{
    BounceDecision,
    BrowserRecipient,
    Conversation,
    LargeData,
    ParkedChats,
    ParkedFeeds,
    ParkedReceipts,
    RouteBIndex,
    Store
  }

  alias AttentionServer.AgentAPI.DeliveryBaseline
  alias AttentionServer.Store.{KeyedReference, RecordCodec, RecordTable, StoredTerms}

  @references "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs"

  def load(db, upload_dir, {now_ms, after_ms}) do
    :ok = StoredTerms.load_atoms()

    with {:ok, engine} <- RecordTable.scan(db, &load_others/1),
         {:ok, rows} <- RecordTable.select(db, @references),
         references = Enum.group_by(rows, &hd/1),
         attach = fn address, value ->
           KeyedReference.attach(address, value, upload_dir, &Map.get(references, &1, []))
         end,
         closed = closed(engine, now_ms, after_ms),
         {:ok, read} <- RecordTable.scan(db, &sum_entries(&1, engine, closed, attach)),
         {parked, back} = Enum.split_with(read.sums, fn {key, sum} -> parks?(engine, key, sum) end),
         back = Map.new(back, fn {key, _} -> {key, true} end),
         {left, feeds_back} =
           Enum.split_with(read.feed_sums, fn {key, sum} -> feed_parks?(engine, key, sum, read, back) end),
         feeds_back = Map.new(feeds_back, fn {key, _} -> {key, true} end),
         {:ok, kept, feeds} <- bring_back(db, read.kept, read.feeds, back, feeds_back) do
      engine =
        %{engine | conversation_events: kept}
        |> put_parked(parked)
        |> put_feeds(feeds, left, read.members)

      {:ok, if(read.receipts > 0, do: ParkedReceipts.left_out(engine), else: engine)}
    end
  rescue
    _ -> {:error, :invalid_state}
  end

  defp load_others(rows), do: rows |> Stream.reject(&left_out?/1) |> RecordCodec.decode()

  # A chat entry, an agent-feed entry, or a receipt that is not a browser
  # session's.
  defp left_out?({key, _payload, _checksum}) when is_binary(key) do
    case RecordCodec.decode_key(key) do
      {:ok, {:row, :conversation_events, _position}} -> true
      {:ok, {:origin_feed, _scope, {:entry, _seq}}} -> true
      {:ok, {:row, :receipts, {_person, actor, _operation}}} -> BrowserRecipient.person(actor) == :error
      _ -> false
    end
  end

  defp left_out?(_row), do: false

  # A saved record that the first reading left out, decoded; `:other` for any
  # other record; or an error.
  defp entry({key, _payload, _checksum} = row) when is_binary(key),
    do: if(left_out?(row), do: RecordCodec.decode_row(row), else: :other)

  defp entry(_row), do: {:error, :invalid_state}

  defp closed(engine, now_ms, after_ms) do
    for {key, _record} <- engine.messages,
        ParkedChats.closed?(engine, key, now_ms, after_ms),
        into: %{},
        do: {key, true}
  end

  defp sum_entries(rows, engine, closed, attach) do
    start = %{
      kept: %{},
      sums: %{},
      receipts: 0,
      feeds: %{},
      feed_sums: %{},
      listened: MapSet.new(),
      members: MapSet.new()
    }

    Enum.reduce_while(rows, {:ok, start}, fn row, {:ok, read} ->
      case entry(row) do
        {:ok, {:row, :conversation_events, position} = address, %{key: key} = event}
        when is_map_key(closed, key) ->
          if sound?(engine, position, event) do
            sum = sum(Map.get(read.sums, key), position, attach.(address, event))
            listened = listened(read.listened, position, event)
            {:cont, {:ok, %{read | sums: Map.put(read.sums, key, sum), listened: listened}}}
          else
            {:halt, {:error, :invalid_state}}
          end

        {:ok, {:row, :conversation_events, position}, event} ->
          {:cont, {:ok, %{read | kept: Map.put(read.kept, position, event)}}}

        # What a load checks of each receipt it holds in memory.
        {:ok, {:row, :receipts, {person, actor, _operation}}, _receipt} ->
          if Store.receipt_actor?(engine, person, actor),
            do: {:cont, {:ok, %{read | receipts: read.receipts + 1}}},
            else: {:halt, {:error, :invalid_state}}

        {:ok, {:origin_feed, {person, _origin} = scope, {:entry, seq}} = address, entry} ->
          key = item(person, entry)

          cond do
            not is_map_key(closed, key) ->
              {:cont, {:ok, %{read | feeds: keep(read.feeds, scope, seq, entry)}}}

            sound_entry?(engine, scope, seq, entry) ->
              {:cont, {:ok, sum_feed(read, engine, key, scope, seq, entry, attach.(address, entry))}}

            true ->
              {:halt, {:error, :invalid_state}}
          end

        :other ->
          {:cont, {:ok, read}}

        _ ->
          {:halt, {:error, :invalid_state}}
      end
    end)
  end

  # The item a feed entry belongs to, if it names one.
  defp item(person, %{"sender_id" => sender, "message_id" => id}), do: {person, sender, id}
  defp item(_person, _entry), do: nil

  defp keep(feeds, scope, seq, entry),
    do: Map.update(feeds, scope, %{seq => entry}, &Map.put(&1, seq, entry))

  # The positions of the chat entries that say a listener received what they
  # acknowledge, which settles a feed entry that has no second acknowledgment
  # (DeliveryBaseline.settled?/3).
  defp listened(listened, position, %{payload: %{"listener_received" => true}}),
    do: MapSet.put(listened, position)

  defp listened(listened, _position, _event), do: listened

  # What a load checks of each chat entry it holds in memory.
  defp sound?(engine, {person, seq}, event) do
    is_integer(seq) and seq > 0 and seq <= Map.get(engine.conversation_highs, person, 0) and
      event.kind == :conversation and elem(event.key, 0) == person and
      arrival?(Map.get(event, :free_order), Map.get(engine.free_order_highs, person, 0))
  end

  defp arrival?(nil, _high), do: true
  defp arrival?(order, high), do: is_integer(order) and order > 0 and order <= high

  defp sum(nil, position, event) do
    sum(
      %{entries: 0, reply: nil, summary: nil, discussed: false, marker: false, large: false},
      position,
      event
    )
  end

  defp sum(sum, {_person, seq}, %{payload: payload} = event) do
    reply =
      case {payload, sum.reply} do
        {%{"kind" => "reply", "author" => "origin"}, {newest, _order}} when newest > seq ->
          sum.reply

        {%{"kind" => "reply", "author" => "origin"}, _} ->
          {seq, Map.get(event, :free_order)}

        _ ->
          sum.reply
      end

    stored = LargeData.stored(event)

    %{
      entries: sum.entries + 1,
      reply: reply,
      summary: RouteBIndex.summarize(sum.summary, seq, payload),
      discussed: sum.discussed or BounceDecision.discussion_event?(event),
      marker: sum.marker or stored == :marker,
      large: sum.large or stored == :reference
    }
  end

  defp parks?(engine, key, sum),
    do: not sum.marker and ParkedChats.read?(engine, key, sum.summary.latest_origin_reply_seq)

  # What a load checks of each feed entry it holds in memory, and of what is
  # recorded against it. The entry's delivery acknowledgments are entries of
  # its item's chat, which is parked unless the entry comes back with it, so
  # they are checked as those of a parked chat are.
  defp sound_entry?(engine, {person, origin} = scope, seq, entry) do
    feed = Map.fetch!(engine.origin_feeds, scope)
    stages = Map.fetch(Map.get(feed, :delivery_acks, %{}), seq)
    acknowledged? = fn -> match?({:ok, %{ack1: position}} when is_integer(position), stages) end

    Conversation.valid_origin_entry?(seq, feed.high, entry) and
      Store.valid_entry_uploads?(engine, person, entry) and
      recorded?(stages, &Conversation.acknowledged_entry?(entry, &1)) and
      recorded?(
        Map.fetch(engine.origin_receipts, {person, origin, seq}),
        &Conversation.valid_receipt?(entry, &1, acknowledged?)
      ) and
      recorded?(
        Map.fetch(engine.origin_actions, {person, origin, seq}),
        &Conversation.valid_action?(entry, &1)
      )
  end

  # Nothing is recorded, or what is recorded passes the check. A record that
  # is saved without a value is recorded, and no check passes it.
  defp recorded?(:error, _check), do: true
  defp recorded?({:ok, value}, check), do: is_map(value) and check.(value)

  # What is kept of an item's feed entries, and what says whether the park
  # step would park them (ParkedFeeds.due/3 and park/2).
  defp sum_feed(read, engine, key, {person, origin} = scope, seq, entry, attached) do
    sum =
      Map.get(read.feed_sums, key, %{
        counts: %{},
        acks: %{},
        uploads: [],
        settled: true,
        waits: [],
        marker: false
      })

    settlement = DeliveryBaseline.settlement(engine, scope, entry)
    acked? = is_map_key(Map.get(engine.origin_feeds[scope], :delivery_acks, %{}), seq)

    sum = %{
      counts: Map.update(sum.counts, origin, 1, &(&1 + 1)),
      acks: if(acked?, do: Map.update(sum.acks, origin, 1, &(&1 + 1)), else: sum.acks),
      uploads:
        case ParkedFeeds.uploaded(attached) do
          [] -> sum.uploads
          files -> [{origin, seq, files} | sum.uploads]
        end,
      settled: sum.settled and settlement != false,
      waits:
        case settlement do
          {:ack1, position} -> [{person, position} | sum.waits]
          _ -> sum.waits
        end,
      marker: sum.marker or LargeData.unattached_marker?(attached)
    }

    members =
      case BounceDecision.origin_entry_member(person, origin, entry) do
        nil -> read.members
        member -> MapSet.put(read.members, member)
      end

    %{read | feed_sums: Map.put(read.feed_sums, key, sum), members: members}
  end

  # The item's chat is not in memory, its agent has confirmed every entry, and
  # no entry holds a large-content marker without its file. Acknowledgments
  # are checked as a parked chat's, so entries that have any are left out
  # only with a chat that is parked.
  defp feed_parks?(engine, key, sum, read, back) do
    not is_map_key(back, key) and sum.settled and not sum.marker and
      (map_size(sum.acks) == 0 or is_map_key(read.sums, key)) and
      match?(%{accepted_seq: item} when is_integer(item), engine.messages[key]) and
      Enum.all?(sum.waits, &MapSet.member?(read.listened, &1))
  end

  defp bring_back(_db, kept, feeds, back, feeds_back)
       when map_size(back) == 0 and map_size(feeds_back) == 0,
       do: {:ok, kept, feeds}

  defp bring_back(db, kept, feeds, back, feeds_back) do
    RecordTable.scan(db, fn rows ->
      Enum.reduce_while(rows, {:ok, kept, feeds}, fn row, {:ok, kept, feeds} ->
        case entry(row) do
          {:ok, {:row, :conversation_events, position}, %{key: key} = event}
          when is_map_key(back, key) ->
            {:cont, {:ok, Map.put(kept, position, event), feeds}}

          {:ok, {:origin_feed, {person, _origin} = scope, {:entry, seq}}, entry} ->
            if is_map_key(feeds_back, item(person, entry)),
              do: {:cont, {:ok, kept, keep(feeds, scope, seq, entry)}},
              else: {:cont, {:ok, kept, feeds}}

          {:error, _} ->
            {:halt, {:error, :invalid_state}}

          _ ->
            {:cont, {:ok, kept, feeds}}
        end
      end)
    end)
  end

  # The feeds with the entries that stay in memory, and what is kept of the
  # entries left out. An entry's acknowledgments are left out with it; every
  # other acknowledgment has to belong to an entry in memory, as a load checks.
  defp put_feeds(engine, feeds, left, members) do
    left_acks =
      for {{person, _, _}, %{acks: acks}} <- left, {origin, count} <- acks, reduce: %{} do
        sums -> Map.update(sums, {person, origin}, count, &(&1 + count))
      end

    origin_feeds =
      Map.new(engine.origin_feeds, fn {scope, feed} ->
        feed = %{feed | entries: Map.get(feeds, scope, %{})}

        case feed do
          %{delivery_acks: acks} ->
            held = Map.take(acks, Map.keys(feed.entries))
            true = map_size(acks) == map_size(held) + Map.get(left_acks, scope, 0)
            {scope, %{feed | delivery_acks: held}}

          _ ->
            {scope, feed}
        end
      end)

    # An entry of a feed that was not loaded belongs to no known feed.
    true = Enum.all?(feeds, fn {scope, _entries} -> is_map_key(origin_feeds, scope) end)

    counts = Map.new(left, fn {key, sum} -> {key, sum.counts} end)
    uploads = for {key, %{uploads: [_ | _] = uploads}} <- left, into: %{}, do: {key, uploads}

    ParkedFeeds.leave_out(
      %{engine | origin_feeds: origin_feeds, bounce_origin_entries: members},
      counts,
      uploads
    )
  end

  defp put_parked(engine, parked) do
    index = %{
      RouteBIndex.new()
      | parked_chats:
          Map.new(parked, fn {key, sum} -> {key, ParkedChats.chat(sum.entries, sum.reply, sum.large)} end),
        conversation_summary_by_item: Map.new(parked, fn {key, sum} -> {key, sum.summary} end)
    }

    discussed = for {key, %{discussed: true}} <- parked, into: MapSet.new(), do: key
    %{engine | route_b_index: index, bounce_discussed_messages: discussed}
  end
end
