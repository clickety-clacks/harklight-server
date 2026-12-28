defmodule AttentionServer.ParkedChats do
  @moduledoc """
  A parked chat is the Chat of a closed item whose entries are kept in SQLite
  only. Its item record stays in memory; its `conversation_events` rows do
  not. The Engine remembers which chats are parked and how many entries each
  has saved, so everything that compares memory with the saved store can tell
  an entry that was parked from one that was lost.

  Nothing parks a chat yet. This module defines what parked means for the
  checks that must not mistake it for damage: the periodic comparison with the
  saved store (`Store.Scrub`) and the validators of a commit and of an open.
  """

  alias AttentionServer.Engine

  @doc "The parked chats, as `%{item key => number of saved entries}`."
  def chats(%Engine{route_b_index: index}), do: Map.get(index, :parked_chats, %{})

  @doc "Whether the item's Chat is parked."
  def parked?(%Engine{} = engine, key), do: is_map_key(chats(engine), key)

  @doc "How many entries are saved for parked chats and absent from memory."
  def entries(%Engine{} = engine), do: engine |> chats() |> Map.values() |> Enum.sum()

  @doc """
  Parks the item's Chat: its entries leave memory and stay saved. An item
  with no entries is left as it is.
  """
  def park(%Engine{} = engine, {person, _, _} = key) do
    seqs =
      engine.route_b_index.conversations_by_item
      |> Map.get(key, :gb_trees.empty())
      |> :gb_trees.values()

    case seqs do
      [] ->
        engine

      seqs ->
        events = Map.drop(engine.conversation_events, Enum.map(seqs, &{person, &1}))
        parked = Map.put(chats(engine), key, length(seqs))

        %{
          engine
          | conversation_events: events,
            route_b_index: Map.put(engine.route_b_index, :parked_chats, parked)
        }
    end
  end
end
