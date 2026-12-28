defmodule AttentionServer.Store.ParkedChatReader do
  @moduledoc false

  # Reads the saved entries of parked chats (AttentionServer.ParkedChats), of
  # their agent-feed copies (AttentionServer.ParkedFeeds) and saved receipts
  # (AttentionServer.ParkedReceipts), each as the Relay would hold it in memory.

  alias AttentionServer.Store.{KeyedReference, RecordCodec, RecordTable}

  @range_size 200

  def new(db, upload_dir), do: &read(db, upload_dir, &1)

  defp read(db, upload_dir, {:event, person, seq}) do
    case records(db, upload_dir, person, [seq], true) do
      [{^seq, event}] -> event
      [] -> nil
    end
  end

  # A chat that holds no stored large content has nothing to attach, so its
  # entries are not searched for markers.
  defp read(db, upload_dir, {:chat, person, item, large}) do
    sql = "SELECT seq FROM relay_entries WHERE person = ? AND item = ? ORDER BY seq"
    {:ok, rows} = RecordTable.select(db, sql, [person, item])
    records(db, upload_dir, person, Enum.map(rows, &hd/1), large)
  end

  defp read(db, upload_dir, {:receipt, key}), do: record(db, upload_dir, {:row, :receipts, key})

  # One entry of an agent feed, and the delivery acknowledgments of one.
  defp read(db, upload_dir, {:feed_entry, scope, seq}),
    do: record(db, upload_dir, {:origin_feed, scope, {:entry, seq}})

  defp read(db, upload_dir, {:feed_ack, scope, seq}),
    do: record(db, upload_dir, {:origin_feed, scope, {:delivery_ack, seq}})

  # The positions after `position` and up to `stop` of the entries of a feed
  # that the baseline `attempt` has marked. A page covers a bounded run of
  # positions, which are the table's own order.
  defp read(db, _upload_dir, {:feed_marked, {person, origin}, attempt, position, stop}) do
    sql = """
    SELECT seq FROM relay_feed
    WHERE person = ? AND origin = ? AND seq > ? AND seq <= ? AND baseline_attempt = ? ORDER BY seq
    """

    {:ok, rows} = RecordTable.select(db, sql, [person, origin, position, stop, attempt])
    Enum.map(rows, &hd/1)
  end

  # The agent-feed entries of the item at accepted position `item`, each as
  # `{feed scope, seq, entry, delivery acknowledgments or nil}`.
  defp read(db, upload_dir, {:feed, person, item}) do
    sql = "SELECT origin, seq FROM relay_feed WHERE person = ? AND item = ? ORDER BY origin, seq"
    {:ok, rows} = RecordTable.select(db, sql, [person, item])

    for [origin, seq] <- rows do
      scope = {person, origin}

      {scope, seq, record(db, upload_dir, {:origin_feed, scope, {:entry, seq}}),
       record(db, upload_dir, {:origin_feed, scope, {:delivery_ack, seq}})}
    end
  end

  # Every saved receipt, by its key.
  defp read(db, upload_dir, :receipts) do
    saved =
      RecordTable.scan(db, fn rows ->
        Enum.reduce(rows, [], fn {key, _payload, _checksum} = row, saved ->
          case RecordCodec.decode_key(key) do
            {:ok, {:row, :receipts, _} = address} ->
              {:ok, ^address, value} = RecordCodec.decode_row(row)
              [{address, value} | saved]

            {:ok, _other} ->
              saved
          end
        end)
      end)

    Map.new(saved, fn {{:row, :receipts, key} = address, value} ->
      {key, KeyedReference.attach(address, value, upload_dir, &reference_rows(db, &1))}
    end)
  end

  # The saved record at `address` as memory would hold it, or nil.
  defp record(db, upload_dir, address) do
    sql = "SELECT key, payload, checksum FROM relay_records WHERE key = ?"

    case RecordTable.select(db, sql, [{:blob, RecordCodec.encode_key(address)}]) do
      {:ok, [[key, payload, checksum]]} ->
        {:ok, ^address, value} = RecordCodec.decode_row({key, payload, checksum})
        KeyedReference.attach(address, value, upload_dir, &reference_rows(db, &1))

      {:ok, []} ->
        nil
    end
  end

  defp records(db, upload_dir, person, seqs, attach) do
    seqs
    |> Enum.chunk_every(@range_size)
    |> Enum.flat_map(fn seqs ->
      keys = Enum.map(seqs, &RecordCodec.encode_key({:row, :conversation_events, {person, &1}}))
      places = Enum.map_join(keys, ", ", fn _ -> "?" end)
      sql = "SELECT key, payload, checksum FROM relay_records WHERE key IN (#{places})"
      {:ok, rows} = RecordTable.select(db, sql, Enum.map(keys, &{:blob, &1}))

      Enum.map(rows, fn [key, payload, checksum] ->
        {:ok, {:row, :conversation_events, {^person, seq}} = address, value} =
          RecordCodec.decode_row({key, payload, checksum})

        if attach,
          do: {seq, KeyedReference.attach(address, value, upload_dir, &reference_rows(db, &1))},
          else: {seq, value}
      end)
    end)
    |> List.keysort(0)
  end

  defp reference_rows(db, path) do
    sql = "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs WHERE path = ?"
    {:ok, rows} = RecordTable.select(db, sql, [{:blob, path}])
    rows
  end
end
