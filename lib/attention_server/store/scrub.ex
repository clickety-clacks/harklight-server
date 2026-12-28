defmodule AttentionServer.Store.Scrub do
  @moduledoc false

  # Compares the Relay's memory with the saved records a small range at a time
  # and saves again whatever differs. A commit writes only the records it was
  # told about, so a change nobody marked stays in memory alone; this finds it.
  #
  # The first walk reads the saved rows in key order and compares their values
  # with memory. The second goes through memory and looks for records that were
  # never saved, which the first walk cannot see. A step runs inside the Relay
  # between requests, so no commit is ever half finished while it compares.

  require Logger

  alias AttentionServer.{Diagnostics, Engine, LargeData, ParkedChats, RouteBIndex, Store}
  alias AttentionServer.Store.{KeyedReference, RecordCodec, RecordTable}

  @range_size 200
  # Sorts before every encoded key.
  @first_key <<0>>

  def new, do: {:saved, @first_key}

  @doc """
  Compares one range and repairs what differs in it, with at most one durable
  commit. Returns the store and where to resume.
  """
  def step(%Store{mode: :keyed} = store, {:repair, batches, next}),
    do: repair(store, batches, next)

  def step(%Store{mode: :keyed} = store, cursor) do
    case range(store, cursor) do
      {:ok, [], next} -> {store, next}
      {:ok, differing, next} -> repair(store, [differing], next)
      {:error, reason} -> failed(store, cursor, reason)
    end
  end

  def step(store, cursor), do: {store, cursor}

  defp failed(store, cursor, reason) do
    Diagnostics.failure(:server_storage, :periodic_cleanup, reason, :retry)
    {store, cursor}
  end

  defp range(store, {:saved, last_key}) do
    with {:ok, rows} <-
           RecordTable.select(
             store.db,
             "SELECT key, payload, checksum FROM relay_records WHERE key > ? ORDER BY key LIMIT ?",
             [{:blob, last_key}, @range_size]
           ) do
      differing =
        for [key, payload, checksum] <- rows,
            {saved, address} = read_row(key, payload, checksum),
            not RecordCodec.retired?(address),
            differs?(store.engine, address, saved),
            do: address

      next =
        if length(rows) < @range_size,
          do: {:memory, memory_walk()},
          else: {:saved, rows |> List.last() |> hd()}

      {:ok, differing, next}
    end
  end

  defp range(store, {:memory, walk}) do
    {addresses, walk} = take(walk, store.engine, @range_size, [])

    keys = Map.new(addresses, &{RecordCodec.encode_key(&1), &1})

    with {:ok, rows} <- rows(store, "key", Map.keys(keys)) do
      missing = keys |> Map.drop(List.flatten(rows)) |> Map.values()
      {:ok, missing, if(walk == [], do: new(), else: {:memory, walk})}
    end
  end

  # A walk is a stack of collections still to visit. Each one keeps an
  # iterator over the map as it was when the walk reached it, so a step does
  # not list the whole collection and a later change does not disturb it.
  defp memory_walk do
    for({kind, field} <- RecordCodec.collections(), do: {:open, kind, field}) ++
      [{:open, :feeds, :origin_feeds}, {:open, :feeds, :advisory_feeds}]
  end

  defp take([], _engine, _count, found), do: {found, []}
  defp take(walk, _engine, 0, found), do: {found, walk}

  defp take([{:open, :field, field} | rest], engine, count, found),
    do: take(rest, engine, count - 1, [{:field, field} | found])

  defp take([{:open, kind, field} | rest], engine, count, found),
    do: take([{kind, field, iterator(Map.fetch!(engine, field))} | rest], engine, count, found)

  defp take([{kind, name, iterator} | rest], engine, count, found) do
    case :maps.next(iterator) do
      :none ->
        take(rest, engine, count, found)

      {key, value, iterator} ->
        walk = [{kind, name, iterator} | rest]

        case {kind, name} do
          {:feeds, :origin_feeds} ->
            acks = Map.get(value, :delivery_acks, %{})
            walk = facts(:origin_feed, key, entry: value.entries, delivery_ack: acks) ++ walk
            take(walk, engine, count - 1, [{:origin_feed, key, :high} | found])

          {:feeds, :advisory_feeds} ->
            walk = facts(:advisory, key, entry: value.entries, receipt: value.receipts) ++ walk
            take(walk, engine, count - 1, [{:advisory, key, :high} | found])

          {:fact, {family, scope, fact}} ->
            take(walk, engine, count - 1, [{family, scope, {fact, key}} | found])

          _ ->
            take(walk, engine, count - 1, [{kind, name, key} | found])
        end
    end
  end

  defp facts(family, scope, collections),
    do: for({fact, rows} <- collections, do: {:fact, {family, scope, fact}, iterator(rows)})

  # MapSet has no resumable walk of its own.
  defp iterator(%MapSet{} = members), do: members |> Map.fetch!(:map) |> :maps.iterator()
  defp iterator(rows), do: :maps.iterator(rows)

  # Saves everything that differs in the first batch with one commit. If the
  # commit is refused, the next steps try each half, so one bad record is found
  # without holding back the others and a step still makes one attempt. Reads
  # the records again first: an earlier repair may have settled them.
  defp repair(store, [batch | rest], next) do
    resume = if rest == [], do: next, else: {:repair, rest, next}

    with {:ok, generation} <- RecordTable.generation(store.db),
         {:ok, differing} <- differing(store, batch),
         {blocked, differing} = Map.split_with(differing, &blocked?(store, &1)),
         {:ok, group} <- with_counters(store, differing) do
      cond do
        generation != store.version ->
          log(store, Map.merge(blocked, differing), "saved_is_newer")
          {store, resume}

        group == %{} ->
          log(store, blocked, "not_repaired")
          {store, resume}

        true ->
          log(store, blocked, "not_repaired")

          case {commit(store, group), Map.keys(differing)} do
            {{:ok, repaired}, _} ->
              log(store, group, "repaired")
              {repaired, resume}

            {_, [_]} ->
              log(store, differing, "not_repaired")
              {store, resume}

            {_, addresses} ->
              {first, second} = Enum.split(addresses, div(length(addresses), 2))
              {store, {:repair, [first, second | rest], next}}
          end
      end
    else
      {:error, reason} -> failed(store, {:repair, [batch | rest], next}, reason)
    end
  end

  # The records among these that differ, with what is saved for each.
  defp differing(store, addresses) do
    with {:ok, saved} <- saved(store, addresses) do
      {:ok, Map.filter(saved, fn {address, saved} -> differs?(store.engine, address, saved) end)}
    end
  end

  # A parked chat's entries, its agent-feed entries, and parked receipts are
  # saved and deliberately absent from memory. Saving memory over them would
  # delete them.
  defp differs?(engine, address, saved) do
    case in_memory(engine, address) do
      ^saved -> false
      :error -> not parked?(engine, address, saved)
      _ -> true
    end
  end

  defp parked?(engine, {:row, :conversation_events, _}, {:ok, %{key: key}}),
    do: ParkedChats.parked?(engine, key)

  # A saved receipt that cannot be read is reported, parked or not.
  defp parked?(engine, {:row, :receipts, _}, {:ok, _}),
    do: AttentionServer.ParkedReceipts.parked?(engine)

  # An item's agent-feed entries, and their delivery acknowledgments, leave
  # memory with its chat.
  defp parked?(engine, {:origin_feed, scope, {fact, seq}}, {:ok, _})
       when fact in [:entry, :delivery_ack],
       do: AttentionServer.ParkedFeeds.parked_at?(engine, scope, seq)

  defp parked?(_engine, _address, _saved), do: false

  # An unreadable saved row can only be written again from memory.
  defp blocked?(store, {address, saved}),
    do: saved == :unreadable and in_memory(store.engine, address) == :error

  # The commit works out every index, reference and change-log row from the old
  # and the new state, so the old one has to hold what is saved.
  defp commit(store, group) do
    touched = MapSet.new(Map.keys(group))

    old =
      Enum.reduce(group, store.engine, fn
        {_address, :unreadable}, engine ->
          engine

        {address, saved}, engine ->
          RecordCodec.replace(engine, address, with_references(store, address, saved))
      end)

    old = update_in(old.route_b_index, &RouteBIndex.rewind(&1, old, store.engine, touched))
    audit = %{person: "system", actor: "server", action: "store_repair", store_repair: true}

    with {:error, _, _} <- Store.commit(%{store | engine: old}, {store.engine, touched}, audit),
         do: :refused
  rescue
    error ->
      # If the save did land, memory is now behind it and no later save would
      # be accepted. Failing restarts the Relay from the saved store.
      if RecordTable.generation(store.db) == {:ok, store.version},
        do: :refused,
        else: reraise(error, __STACKTRACE__)
  end

  # A saved row holds a marker where memory holds a reference to large content.
  # The commit finds the rows and files to release through the references.
  defp with_references(_store, _address, :error), do: :error

  defp with_references(store, address, {:ok, value}),
    do:
      {:ok, KeyedReference.attach(address, value, store.upload_dir, &reference_row(store.db, &1))}

  defp reference_row(db, path) do
    sql = "SELECT path, marker, id, size, sha256 FROM relay_large_data_refs WHERE path = ?"
    {:ok, rows} = RecordTable.select(db, sql, [{:blob, path}])
    rows
  end

  # A commit accepts new events only together with the counter that numbers
  # them, and a feed whose high has no entry does not open. So what a counter
  # numbers past its saved value is saved with it.
  defp with_counters(store, differing) do
    counters =
      differing |> Map.keys() |> Enum.map(&counter/1) |> Enum.uniq() |> Enum.reject(&is_nil/1)

    with {:ok, saved} <- saved(store, counters),
         related =
           Enum.flat_map(counters, fn counter ->
             unsaved = (count(saved[counter]) + 1)..count(in_memory(store.engine, counter))//1
             [counter | Enum.map(unsaved, &numbered(counter, &1))]
           end),
         {:ok, related} <- differing(store, related),
         do: {:ok, Map.merge(differing, related)}
  end

  defp counter({:row, :conversation_events, {person, _}}), do: {:row, :conversation_highs, person}
  defp counter({:row, :events, {person, _}}), do: {:row, :persons, person}

  defp counter({:row, highs, _} = counter) when highs in [:conversation_highs, :persons],
    do: counter

  defp counter({feed, scope, {:entry, _}}) when feed in [:advisory, :origin_feed],
    do: {feed, scope, :high}

  defp counter({feed, _scope, :high} = counter) when feed in [:advisory, :origin_feed],
    do: counter

  defp counter(_address), do: nil

  defp numbered({:row, :conversation_highs, person}, seq),
    do: {:row, :conversation_events, {person, seq}}

  defp numbered({:row, :persons, person}, seq), do: {:row, :events, {person, seq}}
  defp numbered({feed, scope, :high}, seq), do: {feed, scope, {:entry, seq}}

  defp count({:ok, high}) when is_integer(high), do: high
  defp count(_), do: 0

  defp saved(store, addresses) do
    {unknown, known} = Enum.split_with(addresses, &match?({:unknown, _key}, &1))
    keys = Map.new(known, &{RecordCodec.encode_key(&1), &1})

    with {:ok, rows} <- rows(store, "key, payload, checksum", Map.keys(keys)) do
      found =
        Map.new(rows, fn [key, payload, checksum] ->
          {keys[key], key |> read_row(payload, checksum) |> elem(0)}
        end)

      {:ok,
       known
       |> Map.new(&{&1, :error})
       |> Map.merge(found)
       |> Map.merge(Map.new(unknown, &{&1, :unreadable}))}
    end
  end

  defp rows(store, columns, keys) do
    keys
    |> Enum.chunk_every(@range_size)
    |> Enum.reduce_while({:ok, []}, fn keys, {:ok, rows} ->
      places = Enum.map_join(keys, ", ", fn _ -> "?" end)
      sql = "SELECT #{columns} FROM relay_records WHERE key IN (#{places})"

      case RecordTable.select(store.db, sql, Enum.map(keys, &{:blob, &1})) do
        {:ok, found} -> {:cont, {:ok, found ++ rows}}
        error -> {:halt, error}
      end
    end)
  end

  defp read_row(key, payload, checksum) do
    case RecordCodec.decode_row({key, payload, checksum}) do
      {:ok, address, value} ->
        {{:ok, value}, address}

      _ ->
        case RecordCodec.decode_key(key) do
          {:ok, address} -> {:unreadable, address}
          _ -> {:unreadable, {:unknown, key}}
        end
    end
  end

  # What a commit would save for the record now in memory.
  defp in_memory(_engine, {:unknown, _key}), do: :error

  defp in_memory(%Engine{} = engine, address) do
    with {:ok, value} <- RecordCodec.lookup(engine, address),
         do: {:ok, LargeData.persist_refs(value)}
  rescue
    # A saved row of a field this version does not have.
    KeyError -> :error
  end

  defp log(store, records, outcome) do
    for {address, saved} <- records do
      memory = in_memory(store.engine, address)

      Logger.warning(
        "event=harklight_store_mismatch record=#{record_kind(address)}#{resource(address, memory, saved)} " <>
          "key=#{key_digest(address)} difference=#{difference(saved, memory)} outcome=#{outcome}"
      )
    end
  end

  defp difference(:error, _memory), do: "not_saved"
  defp difference(_saved, :error), do: "only_saved"
  defp difference(:unreadable, _memory), do: "unreadable"
  defp difference(_saved, _memory), do: "changed"

  defp record_kind({:field, field}), do: field
  defp record_kind({:row, field, _key}), do: field
  defp record_kind({:member, field, _key}), do: field
  defp record_kind({family, _scope, :high}), do: "#{family}_high"
  defp record_kind({family, _scope, {fact, _key}}), do: "#{family}_#{fact}"
  defp record_kind({:unknown, _key}), do: "unknown"

  # The item and entry numbers that the client API logs for a failing resource.
  defp resource({:row, :messages, _key}, memory, saved) do
    case {memory, saved} do
      {{:ok, %{accepted_seq: seq}}, _} when is_integer(seq) -> " resource=item:i#{seq}"
      {_, {:ok, %{accepted_seq: seq}}} when is_integer(seq) -> " resource=item:i#{seq}"
      _ -> ""
    end
  end

  defp resource({:row, :conversation_events, {_person, seq}}, _memory, _saved),
    do: " resource=entry:e#{seq}"

  defp resource(_address, _memory, _saved), do: ""

  # Server logs do not name people or their keys, so the record is named by the
  # SHA-256 of its relay_records key. docs/relay-memory.md finds the row.
  defp key_digest({:unknown, key}), do: digest(key)
  defp key_digest(address), do: address |> RecordCodec.encode_key() |> digest()

  defp digest(key), do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)
end
