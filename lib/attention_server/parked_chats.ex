defmodule AttentionServer.ParkedChats do
  @moduledoc """
  A parked chat is a closed item's chat that is kept in the saved store
  only. Its item record stays in memory; its `conversation_events` rows and
  the index entries made from them do not. See docs/relay-memory.md.

  Which chats are parked is recorded in the route index, under
  `parked_chats`, as `item key => %{entries, newest_reply, reply_order, large}`:
  the number of entries left out of memory, the position and free order of
  the chat's newest agent reply, which ranking reads without the chat, and
  whether any entry holds stored large content, which a read has to attach.

  A read of a parked chat goes to the saved store through the reader the
  Relay installs for the request (`with_reader/2`), and changes nothing in
  memory. A write brings the whole chat back first (`restore/2`), so the
  transition runs on the same records it would have had.
  """

  alias AttentionServer.{BounceDecision, Engine, LargeData, ParkedFeeds, RouteBIndex}

  @reader {__MODULE__, :reader}
  @loaded {__MODULE__, :loaded}

  def chats(%Engine{route_b_index: index}), do: Map.get(index, :parked_chats, %{})

  def parked?(%Engine{} = engine, key), do: is_map_key(chats(engine), key)

  @doc "How many chat entries are parked."
  def entries(%Engine{} = engine),
    do: engine |> chats() |> Enum.reduce(0, fn {_, chat}, sum -> sum + chat.entries end)

  @doc """
  Runs `fun` with `reader` answering reads of parked chats. The reader takes
  `{:event, person, seq}` and returns that saved entry or nil, and takes
  `{:chat, person, item, large}`, the item's accepted position and whether
  the chat holds stored large content, and returns the chat's saved entries
  as `{seq, event}` in order. What it returns is kept until `fun` returns.
  """
  def with_reader(reader, fun) when is_function(reader, 1) do
    previous = {Process.put(@reader, reader), Process.put(@loaded, %{chats: %{}, events: %{}})}

    try do
      fun.()
    after
      put_or_delete(@reader, elem(previous, 0))
      put_or_delete(@loaded, elem(previous, 1))
    end
  end

  defp put_or_delete(name, nil), do: Process.delete(name)
  defp put_or_delete(name, value), do: Process.put(name, value)

  @doc """
  Moves a chat's entries out of memory. They must already be saved, and the
  chat's item, which says where they are saved, must be in memory.
  """
  def park(%Engine{} = engine, key) do
    case engine.messages do
      %{^key => %{accepted_seq: item}} when is_integer(item) -> park_chat(engine, key)
      _ -> engine
    end
  end

  defp park_chat(engine, {person, _, _} = key) do
    index = engine.route_b_index

    seqs =
      index.conversations_by_item
      |> Map.get(key, :gb_trees.empty())
      |> :gb_trees.values()
      |> Enum.sort()

    positions = Enum.map(seqs, &{person, &1})

    stored = Enum.map(positions, &LargeData.stored(engine.conversation_events[&1]))

    # A release of stored large content looks through memory for markers that
    # are not attached to their file, so a chat that holds one stays there.
    if seqs == [] or parked?(engine, key) or :marker in stored do
      engine
    else

      reply =
        seqs
        |> Enum.reverse()
        |> Enum.find_value(fn seq ->
          case engine.conversation_events[{person, seq}] do
            %{payload: %{"kind" => "reply", "author" => "origin"}} = event -> {seq, event}
            _ -> nil
          end
        end)

      reply = with {seq, event} <- reply, do: {seq, Map.get(event, :free_order)}
      %{newest_reply: newest} = chat = chat(length(seqs), reply, :reference in stored)
      forget(key)

      index =
        engine.conversation_events
        |> Map.take(positions)
        |> Enum.reduce(index, fn {_, event}, index ->
          RouteBIndex.drop_entry_position(index, key, event.payload)
        end)
        |> RouteBIndex.drop_chat(key)
        |> Map.put(:parked_chats, Map.put(chats(engine), key, chat))
        |> RouteBIndex.put_parked_reply(key, newest)

      %{
        engine
        | conversation_events: Map.drop(engine.conversation_events, positions),
          route_b_index: index
      }
    end
  end

  @doc """
  The chats in memory that can be parked at `now_ms`: the item closed at least
  `after_ms` ago, every agent reply in the chat has been read, and no bounce
  choice is waiting on it.
  """
  def due(%Engine{} = engine, now_ms, after_ms) do
    index = engine.route_b_index

    for {key, _} <- index.conversations_by_item,
        closed?(engine, key, now_ms, after_ms),
        read?(engine, key, get_in(index.conversation_summary_by_item, [key, :latest_origin_reply_seq])),
        do: key
  end

  @doc false
  # The item closed at least `after_ms` ago and no bounce choice is waiting on it.
  def closed?(%Engine{} = engine, key, now_ms, after_ms) do
    case Map.get(engine.messages, key) do
      %{terminal: %{at: at}} when is_integer(at) and at + after_ms <= now_ms ->
        not BounceDecision.pending_selection?(Map.get(engine.bounce_revisions, key))

      _ ->
        false
    end
  end

  @doc false
  # The chat's newest agent reply, at `newest` if it has one, has been read.
  def read?(%Engine{} = engine, key, newest),
    do: (newest || 0) <= Map.get(engine.chat_read_positions, key, 0)

  @doc false
  # What is kept of a parked chat with `entries` entries whose newest agent
  # reply is `{position, free order}`, or nil, and which holds stored large
  # content or not.
  def chat(entries, {newest, order}, large),
    do: %{entries: entries, newest_reply: newest, reply_order: order, large: large}

  def chat(entries, nil, large),
    do: %{entries: entries, newest_reply: nil, reply_order: nil, large: large}

  @doc """
  Brings a parked chat's entries back into memory, as they were, and with
  them the item's parked agent-feed entries (AttentionServer.ParkedFeeds).
  """
  def restore(%Engine{} = engine, key),
    do: engine |> restore_chat(key) |> ParkedFeeds.restore(key)

  defp restore_chat(engine, {person, _, _} = key) do
    case chats(engine) do
      %{^key => _} ->
        %{events: events} = load(engine, key)

        index =
          engine.route_b_index
          |> Map.put(:parked_chats, Map.delete(chats(engine), key))
          |> RouteBIndex.drop_chat(key)

        index =
          Enum.reduce(events, index, fn {seq, event}, index ->
            RouteBIndex.put_conversation_event(index, person, seq, key, event.payload)
          end)

        rows =
          Enum.reduce(events, engine.conversation_events, fn {seq, event}, rows ->
            Map.put(rows, {person, seq}, event)
          end)

        %{engine | conversation_events: rows, route_b_index: index}

      _ ->
        engine
    end
  end

  def restore_all(%Engine{} = engine) do
    engine
    |> chats()
    |> Map.keys()
    |> Enum.reduce(engine, &restore(&2, &1))
    |> ParkedFeeds.restore_all()
  end

  @doc """
  `old` with the chats restored that `next` has restored. A transition that
  wrote to a parked chat restored it on the way, so the commit compares the
  two with that chat present in both.
  """
  def base(%Engine{} = old, %Engine{} = next) do
    restored(chats(old), chats(next))
    |> Enum.concat(restored(ParkedFeeds.items(old), ParkedFeeds.items(next)))
    |> Enum.uniq()
    |> Enum.reduce(old, &restore(&2, &1))
  end

  # The keys parked in the old state that the next one has brought back.
  defp restored(parked, still) do
    if map_size(parked) == 0 or parked === still,
      do: [],
      else: parked |> Map.keys() |> Enum.reject(&is_map_key(still, &1))
  end

  @doc "The engine before a write to `field` at `key`, with the chat it belongs to in memory."
  def before_write(%Engine{} = engine, field, key, value \\ nil) do
    if map_size(chats(engine)) == 0 and map_size(ParkedFeeds.items(engine)) == 0,
      do: engine,
      else: restore_for(engine, field, key, value)
  end

  defp restore_for(engine, field, key, _value) when field in [:messages, :chat_read_positions],
    do: restore(engine, key)

  defp restore_for(engine, :conversation_events, _position, %{key: key}), do: restore(engine, key)

  defp restore_for(engine, :conversation_events, position, _value) do
    case event(engine, position) do
      %{key: key} -> restore(engine, key)
      _ -> engine
    end
  end

  # What an agent received or did is recorded against one feed entry.
  defp restore_for(engine, field, {person, origin, seq}, _value)
       when field in [:origin_receipts, :origin_actions],
       do: ParkedFeeds.before_write(engine, {person, origin}, seq)

  defp restore_for(engine, _field, _key, _value), do: engine

  @doc "The chat entry at `{person, seq}`, from memory or from a parked chat, or nil."
  def event(%Engine{conversation_events: events} = engine, {person, seq} = position) do
    case events do
      %{^position => event} ->
        event

      _ ->
        if is_integer(seq) and seq > 0 and map_size(chats(engine)) > 0 and
             seq <= Map.get(engine.conversation_highs, person, 0),
           do: parked_event(engine, position)
    end
  end

  def event!(%Engine{} = engine, position) do
    case event(engine, position) do
      nil -> raise KeyError, key: position, term: :conversation_events
      event -> event
    end
  end

  @doc "A chat's entry positions, oldest first."
  def positions(%Engine{} = engine, key) do
    case chats(engine) do
      %{^key => _} -> Enum.map(load(engine, key).events, &elem(&1, 0))
      _ -> engine.route_b_index.conversations_by_item |> Map.get(key) |> positions()
    end
  end

  defp positions(nil), do: []
  defp positions(tree), do: tree |> :gb_trees.values() |> Enum.reverse()

  @doc """
  The route index to read chat `key`'s entries from: the engine's own, or for
  a parked chat one made from its saved entries.
  """
  def index(%Engine{} = engine, key) do
    case chats(engine) do
      %{^key => _} -> chat_index(engine, key)
      _ -> engine.route_b_index
    end
  end

  # Made when a reader first asks for it, and kept with the chat for the
  # reader's scope. Most reads of a parked chat want its entries only.
  defp chat_index(engine, {person, _, _} = key) do
    case load(engine, key) do
      %{index: index} ->
        index

      %{events: events} = chat ->
        # Agent replies are indexed whether or not the engine has keyed
        # lookups on, so a parked chat's unread replies can always be split.
        start = %{
          RouteBIndex.new()
          | agent_feed?: Map.get(engine.route_b_index, :agent_feed?, false),
            request_keys_by_id: %{}
        }

        index =
          Enum.reduce(events, start, fn {seq, event}, index ->
            RouteBIndex.put_conversation_event(index, person, seq, key, event.payload)
          end)

        with %{chats: chats} = kept <- Process.get(@loaded) do
          chat = Map.put(chat, :index, index)
          Process.put(@loaded, %{kept | chats: Map.put(chats, key, chat)})
        end

        index
    end
  end

  @doc "A parked chat's entries as `conversation_events` rows."
  def rows(%Engine{} = engine, {person, _, _} = key),
    do: Map.new(load(engine, key).events, fn {seq, event} -> {{person, seq}, event} end)

  defp parked_event(engine, {person, seq} = position) do
    case Process.get(@loaded) do
      %{events: %{^position => event}} ->
        event

      _ ->
        case reader().({:event, person, seq}) do
          %{key: key} = event ->
            if parked?(engine, key), do: Map.fetch!(load(engine, key).by_seq, seq), else: event

          _ ->
            nil
        end
    end
  end

  # A parked chat's saved entries, read once for the reader's scope.
  defp load(engine, {person, _, _} = key) do
    case Process.get(@loaded) do
      %{chats: %{^key => chat}} ->
        chat

      kept ->
        %{entries: count, large: large} = Map.fetch!(chats(engine), key)
        item = Map.fetch!(engine.messages, key).accepted_seq
        events = reader().({:chat, person, item, large})
        ^count = length(events)

        chat = %{events: events, by_seq: Map.new(events)}

        with %{chats: chats, events: positions} <- kept do
          Process.put(@loaded, %{
            chats: Map.put(chats, key, chat),
            events:
              Enum.reduce(events, positions, fn {seq, event}, acc ->
                Map.put(acc, {person, seq}, event)
              end)
          })
        end

        chat
    end
  end

  # What was read of a chat before it was parked again may since have changed.
  defp forget({person, _, _} = key) do
    case Process.get(@loaded) do
      %{chats: %{^key => %{events: events}} = kept, events: positions} ->
        Process.put(@loaded, %{
          chats: Map.delete(kept, key),
          events: Map.drop(positions, Enum.map(events, fn {seq, _} -> {person, seq} end))
        })

      _ ->
        :ok
    end
  end

  @doc false
  # Asks the reader of the running request for something saved.
  def read(request), do: reader().(request)

  defp reader do
    Process.get(@reader) ||
      raise ArgumentError, "a parked chat was read where the saved store cannot be reached"
  end
end
