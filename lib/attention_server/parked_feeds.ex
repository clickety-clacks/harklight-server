defmodule AttentionServer.ParkedFeeds do
  @moduledoc """
  The agent-feed copies of a closed item's chat, kept in the saved store only.

  Every agent connected to a person has a feed (`origin_feeds`): a numbered
  log of the entries it was told or said, and for each entry the delivery
  acknowledgments recorded for it. An entry names its item, so an item's feed
  entries can leave memory with its chat (AttentionServer.ParkedChats). See
  docs/relay-memory.md.

  Which items have feed entries out of memory is recorded in the route index,
  under `parked_feeds`, as `item key => %{agent => entries}`. Each feed counts
  its own under `parked`, a derived member like its per-session lookup, so the
  entries in memory and the parked ones add up to the feed's high position.

  A read of one parked entry, or of its acknowledgments, goes to the saved
  store through the reader of the running request. A write that concerns a
  parked entry brings the item's entries back first, with its chat.

  An item's entries are parked once its chat is out of memory and no new
  baseline would serve any of them to its agent again (`due/3`), so an
  agent's baseline passes over parked entries. The uploaded files that parked
  entries name are kept under `parked_feed_uploads`, for the indexes of which
  files are referenced. A start leaves out the entries that `due/3` would
  name (`leave_out/3`).
  """

  alias AttentionServer.{Engine, LargeData, ParkedChats}
  alias AttentionServer.AgentAPI.DeliveryBaseline

  def items(%Engine{route_b_index: index}), do: Map.get(index, :parked_feeds, %{})

  def parked?(%Engine{} = engine, key), do: is_map_key(items(engine), key)

  @doc "How many feed entries are parked."
  def entries(%Engine{} = engine) do
    for {_key, counts} <- items(engine), {_origin, count} <- counts, reduce: 0 do
      sum -> sum + count
    end
  end

  @doc "Whether the feed `{person, agent}` has an entry at `seq` that is parked."
  def parked_at?(%Engine{origin_feeds: feeds}, scope, seq) do
    case feeds do
      %{^scope => %{entries: %{^seq => _}}} -> false
      %{^scope => %{high: high, parked: parked}} -> parked > 0 and seq in 1..high//1
      _ -> false
    end
  end

  @doc """
  The items whose feed entries can be parked at `now_ms`: the item closed at
  least `after_ms` ago, its chat is not in memory, and no new baseline would
  serve any entry of it to its agent again (DeliveryBaseline.settled?/3).
  """
  def due(%Engine{} = engine, now_ms, after_ms) do
    chats = engine.route_b_index.conversations_by_item

    verdicts =
      for {{person, _origin} = scope, feed} <- engine.origin_feeds,
          {_seq, %{"sender_id" => sender, "message_id" => id} = entry} <- feed.entries,
          reduce: %{} do
        verdicts ->
          key = {person, sender, id}

          case verdicts do
            %{^key => false} ->
              verdicts

            %{^key => true} ->
              if DeliveryBaseline.settled?(engine, scope, entry),
                do: verdicts,
                else: %{verdicts | key => false}

            _ ->
              due? =
                not is_map_key(chats, key) and ParkedChats.closed?(engine, key, now_ms, after_ms) and
                  DeliveryBaseline.settled?(engine, scope, entry)

              Map.put(verdicts, key, due?)
          end
      end

    for {key, true} <- verdicts, do: key
  end

  @doc """
  The parked entries of the feed `{person, agent}` after `position` and up to
  `stop` that the baseline `attempt` has served, by position. A retry of that
  baseline's page serves them again.
  """
  def marked(%Engine{origin_feeds: feeds} = engine, scope, attempt, position, stop) do
    case feeds do
      %{^scope => %{parked: parked}} when parked > 0 and stop > position ->
        for seq <- ParkedChats.read({:feed_marked, scope, attempt, position, stop}),
            parked_at?(engine, scope, seq),
            into: %{},
            do: {seq, ParkedChats.read({:feed_entry, scope, seq})}

      _ ->
        %{}
    end
  end

  @doc """
  The parked entries that name uploaded files, as `{feed scope, seq, entry}`
  with only the entry's files in it.
  """
  def uploads(%Engine{route_b_index: index}) do
    for {{person, _, _}, entries} <- Map.get(index, :parked_feed_uploads, %{}),
        {origin, seq, files} <- entries,
        do: {{person, origin}, seq, %{"files" => files}}
  end

  defp put_uploads(uploads, found) do
    Enum.reduce(found, uploads, fn {key, _scope, origin, seq, entry}, uploads ->
      case uploaded(entry) do
        [] -> uploads
        files -> Map.update(uploads, key, [{origin, seq, files}], &[{origin, seq, files} | &1])
      end
    end)
  end

  @doc false
  # The files of a feed entry that are uploads.
  def uploaded(entry),
    do: Enum.filter(Map.get(entry, "files", []), &is_binary(Map.get(&1, "upload_id")))

  @doc """
  Records the feed entries a start left out of memory (Store.ParkedStart), as
  `park/2` would have: `counts` is `item key => %{agent => entries}` and
  `uploads` is `item key => [{agent, seq, files}]` for the entries that name
  uploaded files.
  """
  def leave_out(%Engine{} = engine, counts, uploads) when map_size(counts) > 0 do
    parked =
      for {{person, _, _}, agents} <- counts, {origin, count} <- agents, reduce: %{} do
        parked -> Map.update(parked, {person, origin}, count, &(&1 + count))
      end

    feeds =
      Enum.reduce(parked, engine.origin_feeds, fn {scope, count}, feeds ->
        Map.update!(feeds, scope, &Map.put(&1, :parked, count))
      end)

    index =
      engine.route_b_index
      |> Map.put(:parked_feeds, counts)
      |> Map.put(:parked_feed_uploads, uploads)

    %{engine | origin_feeds: feeds, route_b_index: index}
  end

  def leave_out(%Engine{} = engine, _counts, _uploads), do: engine

  @doc "The feed entry at `seq` of the feed `{person, agent}`, from memory or a parked one, or nil."
  def entry(%Engine{origin_feeds: feeds}, scope, seq) do
    case feeds do
      %{^scope => %{entries: %{^seq => entry}}} ->
        entry

      %{^scope => %{high: high, parked: parked}}
      when parked > 0 and is_integer(seq) and seq > 0 and seq <= high ->
        ParkedChats.read({:feed_entry, scope, seq})

      _ ->
        nil
    end
  end

  @doc "The delivery acknowledgments recorded for the feed entry at `seq`, or nil."
  def ack(%Engine{origin_feeds: feeds}, scope, seq) do
    case feeds do
      %{^scope => %{delivery_acks: %{^seq => stages}}} ->
        stages

      %{^scope => %{entries: %{^seq => _}}} ->
        nil

      %{^scope => %{high: high, parked: parked}}
      when parked > 0 and is_integer(seq) and seq > 0 and seq <= high ->
        ParkedChats.read({:feed_ack, scope, seq})

      _ ->
        nil
    end
  end

  @doc """
  Moves the feed entries of these items out of memory, with their delivery
  acknowledgments. They must already be saved, and each item, which says where
  they are saved, must be in memory.
  """
  def park(%Engine{} = engine, keys) when is_list(keys) do
    wanted = MapSet.new(keys)

    found =
      for {{person, origin} = scope, feed} <- engine.origin_feeds,
          {seq, %{"sender_id" => sender, "message_id" => id} = entry} <- feed.entries,
          key = {person, sender, id},
          MapSet.member?(wanted, key),
          do: {key, scope, origin, seq, entry}

    # A release of stored large content looks through memory for markers that
    # are not attached to their file, so an item that holds one stays there.
    held =
      for {key, _scope, _origin, _seq, entry} <- found,
          not match?(%{accepted_seq: item} when is_integer(item), engine.messages[key]) or
            LargeData.unattached_marker?(entry),
          into: MapSet.new(),
          do: key

    found = Enum.reject(found, fn {key, _, _, _, _} -> MapSet.member?(held, key) end)

    if found == [] do
      engine
    else
      feeds =
        found
        |> Enum.group_by(&elem(&1, 1), &elem(&1, 3))
        |> Enum.reduce(engine.origin_feeds, fn {scope, seqs}, feeds ->
          Map.update!(feeds, scope, &drop(&1, seqs))
        end)

      parked =
        Enum.reduce(found, items(engine), fn {key, _scope, origin, _seq, _entry}, parked ->
          counts = Map.get(parked, key, %{})
          Map.put(parked, key, Map.update(counts, origin, 1, &(&1 + 1)))
        end)

      index =
        engine.route_b_index
        |> Map.put(:parked_feeds, parked)
        |> Map.update(:parked_feed_uploads, put_uploads(%{}, found), &put_uploads(&1, found))

      %{engine | origin_feeds: feeds, route_b_index: index}
    end
  end

  defp drop(feed, seqs) do
    feed
    |> unlist(seqs)
    |> Map.put(:entries, Map.drop(feed.entries, seqs))
    |> drop_acks(seqs)
    |> Map.put(:parked, Map.get(feed, :parked, 0) + length(seqs))
  end

  defp drop_acks(%{delivery_acks: acks} = feed, seqs),
    do: %{feed | delivery_acks: Map.drop(acks, seqs)}

  defp drop_acks(feed, _seqs), do: feed

  # Takes entries out of the per-session lookup (Conversation.index_origin_feeds/1).
  defp unlist(%{entry_seqs_by_handle: by_handle} = feed, seqs) do
    by_handle =
      Enum.reduce(seqs, by_handle, fn seq, by_handle ->
        handle = feed.entries[seq]["session_handle"]

        case by_handle do
          %{^handle => listed} ->
            listed = MapSet.delete(listed, seq)

            if MapSet.size(listed) == 0,
              do: Map.delete(by_handle, handle),
              else: Map.put(by_handle, handle, listed)

          _ ->
            by_handle
        end
      end)

    %{feed | entry_seqs_by_handle: by_handle}
  end

  defp unlist(feed, _seqs), do: feed

  @doc "Brings an item's parked feed entries back into memory, as they were."
  def restore(%Engine{} = engine, {person, _, _} = key) do
    case items(engine) do
      %{^key => counts} ->
        item = Map.fetch!(engine.messages, key).accepted_seq

        rows =
          for {scope, seq, entry, _ack} = row <- ParkedChats.read({:feed, person, item}),
              not is_nil(entry),
              not is_map_key(engine.origin_feeds[scope].entries, seq),
              do: row

        ^counts = Enum.frequencies_by(rows, fn {{_person, origin}, _, _, _} -> origin end)

        feeds =
          Enum.reduce(rows, engine.origin_feeds, fn {scope, seq, entry, ack}, feeds ->
            Map.update!(feeds, scope, &put(&1, seq, entry, ack))
          end)

        index =
          engine.route_b_index
          |> Map.put(:parked_feeds, Map.delete(items(engine), key))
          |> Map.update(:parked_feed_uploads, %{}, &Map.delete(&1, key))

        %{engine | origin_feeds: feeds, route_b_index: index}

      _ ->
        engine
    end
  end

  defp put(feed, seq, entry, ack) do
    feed
    |> Map.put(:entries, Map.put(feed.entries, seq, entry))
    |> list(seq, entry)
    |> put_ack(seq, ack)
    |> count_restored()
  end

  defp list(%{entry_seqs_by_handle: by_handle} = feed, seq, entry) do
    listed = Map.update(by_handle, entry["session_handle"], MapSet.new([seq]), &MapSet.put(&1, seq))
    %{feed | entry_seqs_by_handle: listed}
  end

  defp list(feed, _seq, _entry), do: feed

  defp put_ack(feed, _seq, nil), do: feed

  defp put_ack(feed, seq, stages),
    do: Map.put(feed, :delivery_acks, Map.put(Map.get(feed, :delivery_acks, %{}), seq, stages))

  defp count_restored(%{parked: 1} = feed), do: Map.delete(feed, :parked)
  defp count_restored(%{parked: parked} = feed), do: %{feed | parked: parked - 1}

  @doc """
  The feed `scope` with the entries of item `key` in it, parked or not. The
  engine is not changed.
  """
  def feed(%Engine{} = engine, scope, key) do
    if parked?(engine, key),
      do: Map.fetch!(restore(engine, key).origin_feeds, scope),
      else: Map.fetch!(engine.origin_feeds, scope)
  end

  @doc "Brings back every parked feed entry."
  def restore_all(%Engine{} = engine),
    do: engine |> items() |> Map.keys() |> Enum.reduce(engine, &restore(&2, &1))

  @doc "Brings back the parked entries of the feed `{person, agent}`."
  def restore_feed(%Engine{} = engine, {person, origin}) do
    for {{^person, _, _} = key, %{^origin => _}} <- items(engine), reduce: engine do
      engine -> restore(engine, key)
    end
  end

  @doc """
  The engine before a write that concerns the feed entry at `seq` of `scope`,
  with the entries and the chat of that entry's item in memory. `entry` is the
  entry when the write carries it.
  """
  def before_write(%Engine{} = engine, {person, _origin} = scope, seq, entry \\ nil) do
    if map_size(items(engine)) == 0 do
      engine
    else
      case entry || entry(engine, scope, seq) do
        %{"sender_id" => sender, "message_id" => id} ->
          key = {person, sender, id}
          if parked?(engine, key), do: ParkedChats.restore(engine, key), else: engine

        _ ->
          engine
      end
    end
  end
end
