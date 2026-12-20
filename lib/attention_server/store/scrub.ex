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

  alias AttentionServer.{Diagnostics, Engine, LargeData, Store}
  alias AttentionServer.Store.{RecordCodec, RecordTable}

  @range_size 200
  # Sorts before every encoded key.
  @first_key <<0>>

  def new, do: {:saved, @first_key}

  @doc "Compares one range and repairs it. Returns the store and where to resume."
  def step(%Store{mode: :keyed} = store, cursor) do
    case range(store, cursor) do
      {:ok, differing, next} ->
        {Enum.reduce(differing, store, &reconcile(&2, &1)), next}

      {:error, reason} ->
        Diagnostics.failure(:server_storage, :periodic_cleanup, reason, :retry)
        {store, cursor}
    end
  end

  def step(store, cursor), do: {store, cursor}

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
            saved !== in_memory(store.engine, address),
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

    missing =
      Enum.reduce_while(addresses, {:ok, []}, fn address, {:ok, missing} ->
        key = {:blob, RecordCodec.encode_key(address)}

        case RecordTable.select(store.db, "SELECT 1 FROM relay_records WHERE key = ?", [key]) do
          {:ok, [_]} -> {:cont, {:ok, missing}}
          {:ok, []} -> {:cont, {:ok, [address | missing]}}
          error -> {:halt, error}
        end
      end)

    with {:ok, missing} <- missing,
         do: {:ok, missing, if(walk == [], do: new(), else: {:memory, walk})}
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

  # Reads the record again, because repairing an earlier one in the range may
  # have settled it, and a record the walk remembers may be gone.
  defp reconcile(store, address) do
    with {:ok, saved} <- saved(store, address),
         memory = in_memory(store.engine, address),
         false <- saved === memory do
      {result, store} = repair(store, address, saved, memory)

      Logger.warning(
        "event=harklight_store_mismatch record=#{record_kind(address)}#{resource(address, memory, saved)} " <>
          "key=#{key_digest(address)} " <>
          "difference=#{difference(saved, memory)} outcome=#{result}"
      )

      store
    else
      _ -> store
    end
  end

  defp repair(store, address, saved, memory) do
    with {:ok, generation} when generation == store.version <- RecordTable.generation(store.db),
         true <- repairable?(address, saved, memory),
         {:ok, group} <- group(store, address, saved) do
      commit(store, group)
    else
      {:ok, _newer_generation} -> {"saved_is_newer", store}
      _ -> {"not_repaired", store}
    end
  end

  # The commit works out every index, reference and change-log row from the old
  # and the new state, so the old one has to hold what is saved.
  defp commit(store, group) do
    old =
      Enum.reduce(group, store.engine, fn
        {_address, :unreadable}, engine -> engine
        {address, saved}, engine -> RecordCodec.replace(engine, address, saved)
      end)

    touched = MapSet.new(group, &elem(&1, 0))
    audit = %{person: "system", actor: "server", action: "store_repair", store_repair: true}

    case Store.commit(%{store | engine: old}, {store.engine, touched}, audit) do
      {:ok, store} -> {"repaired", store}
      _ -> {"not_repaired", store}
    end
  rescue
    error ->
      # If the save did land, memory is now behind it and no later save would
      # be accepted. Failing restarts the Relay from the saved store.
      if RecordTable.generation(store.db) == {:ok, store.version},
        do: {"not_repaired", store},
        else: reraise(error, __STACKTRACE__)
  end

  # An unreadable saved row can only be written again from memory.
  defp repairable?({:unknown, _key}, _saved, _memory), do: false
  defp repairable?(_address, :unreadable, :error), do: false
  defp repairable?(_address, _saved, _memory), do: true

  # A commit accepts new events only together with the counter that numbers
  # them, so a missing event and its counter are repaired as one.
  defp group(store, address, saved) do
    case counter(address) do
      nil ->
        {:ok, [{address, saved}]}

      {events, highs, person} ->
        counter = {:row, highs, person}

        with {:ok, saved_counter} <- saved(store, counter) do
          saved_high = count(saved_counter)
          high = count(in_memory(store.engine, counter))
          unsaved = for seq <- (saved_high + 1)..high//1, do: {:row, events, {person, seq}}

          [counter, address | unsaved]
          |> Enum.uniq()
          |> Enum.reduce_while({:ok, []}, fn address, {:ok, group} ->
            case saved(store, address) do
              {:ok, saved} ->
                same? = saved === in_memory(store.engine, address)
                {:cont, {:ok, if(same?, do: group, else: [{address, saved} | group])}}

              error ->
                {:halt, error}
            end
          end)
        end
    end
  end

  defp counter({:row, :conversation_events, {person, _}}),
    do: {:conversation_events, :conversation_highs, person}

  defp counter({:row, :conversation_highs, person}),
    do: {:conversation_events, :conversation_highs, person}

  defp counter({:row, :events, {person, _}}), do: {:events, :persons, person}
  defp counter({:row, :persons, person}), do: {:events, :persons, person}
  defp counter(_), do: nil

  defp count({:ok, high}) when is_integer(high), do: high
  defp count(_), do: 0

  defp saved(_store, {:unknown, _key}), do: {:ok, :unreadable}

  defp saved(store, address) do
    key = RecordCodec.encode_key(address)

    case RecordTable.select(
           store.db,
           "SELECT payload, checksum FROM relay_records WHERE key = ?",
           [{:blob, key}]
         ) do
      {:ok, []} -> {:ok, :error}
      {:ok, [[payload, checksum]]} -> {:ok, key |> read_row(payload, checksum) |> elem(0)}
      error -> error
    end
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
