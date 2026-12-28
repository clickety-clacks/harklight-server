defmodule AttentionServer.Store.ParkedStart do
  @moduledoc false

  # Loads the saved records for a start that leaves parked chats where they
  # are saved (AttentionServer.ParkedChats). The chats the Relay's park step
  # would park straight after a full load are not loaded: their entries are
  # read once, checked as a load checks them, and summed up into what a
  # parked chat keeps in memory. Receipts are left out the same way
  # (AttentionServer.ParkedReceipts), all but those of browser sessions, which
  # a start goes through and removes.
  #
  # The records are read up to three times. The first reading takes
  # everything but chat entries and the receipts left out, which says which
  # items have been closed long enough. The second takes the chat entries,
  # keeping those of every other chat and summing up the rest, and checks the
  # receipts left out. A closed chat that turns out to have an unread agent
  # reply, or a large-content marker without its file, stays in memory, so a
  # third reading brings those chats' entries in.

  alias AttentionServer.{
    BounceDecision,
    BrowserRecipient,
    LargeData,
    ParkedChats,
    ParkedReceipts,
    RouteBIndex,
    Store
  }

  alias AttentionServer.Store.{KeyedReference, RecordCodec, RecordTable, StoredTerms}

  @references "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs"

  def load(db, upload_dir, {now_ms, after_ms}) do
    :ok = StoredTerms.load_atoms()

    with {:ok, engine} <- RecordTable.scan(db, &load_others/1),
         {:ok, rows} <- RecordTable.select(db, @references),
         references = Enum.group_by(rows, &hd/1),
         attach = fn address, event ->
           KeyedReference.attach(address, event, upload_dir, &Map.get(references, &1, []))
         end,
         closed = closed(engine, now_ms, after_ms),
         {:ok, kept, sums, receipts} <-
           RecordTable.scan(db, &sum_entries(&1, engine, closed, attach)),
         {parked, back} = Enum.split_with(sums, fn {key, sum} -> parks?(engine, key, sum) end),
         {:ok, kept} <- bring_back(db, kept, Map.new(back, fn {key, _} -> {key, true} end)) do
      engine = put_parked(%{engine | conversation_events: kept}, parked)
      {:ok, if(receipts > 0, do: ParkedReceipts.left_out(engine), else: engine)}
    end
  rescue
    _ -> {:error, :invalid_state}
  end

  defp load_others(rows), do: rows |> Stream.reject(&left_out?/1) |> RecordCodec.decode()

  # A chat entry, or a receipt that is not a browser session's.
  defp left_out?({key, _payload, _checksum}) when is_binary(key) do
    case RecordCodec.decode_key(key) do
      {:ok, {:row, :conversation_events, _position}} -> true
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
    Enum.reduce_while(rows, {:ok, %{}, %{}, 0}, fn row, {:ok, kept, sums, receipts} ->
      case entry(row) do
        {:ok, {:row, :conversation_events, position} = address, %{key: key} = event}
        when is_map_key(closed, key) ->
          if sound?(engine, position, event) do
            sum = sum(Map.get(sums, key), position, attach.(address, event))
            {:cont, {:ok, kept, Map.put(sums, key, sum), receipts}}
          else
            {:halt, {:error, :invalid_state}}
          end

        {:ok, {:row, :conversation_events, position}, event} ->
          {:cont, {:ok, Map.put(kept, position, event), sums, receipts}}

        # What a load checks of each receipt it holds in memory.
        {:ok, {:row, :receipts, {person, actor, _operation}}, _receipt} ->
          if Store.receipt_actor?(engine, person, actor),
            do: {:cont, {:ok, kept, sums, receipts + 1}},
            else: {:halt, {:error, :invalid_state}}

        :other ->
          {:cont, {:ok, kept, sums, receipts}}

        _ ->
          {:halt, {:error, :invalid_state}}
      end
    end)
  end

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

  defp bring_back(_db, kept, back) when map_size(back) == 0, do: {:ok, kept}

  defp bring_back(db, kept, back) do
    RecordTable.scan(db, fn rows ->
      Enum.reduce_while(rows, {:ok, kept}, fn row, {:ok, kept} ->
        case entry(row) do
          {:ok, {:row, :conversation_events, position}, %{key: key} = event}
          when is_map_key(back, key) ->
            {:cont, {:ok, Map.put(kept, position, event)}}

          {:error, _} ->
            {:halt, {:error, :invalid_state}}

          _ ->
            {:cont, {:ok, kept}}
        end
      end)
    end)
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
