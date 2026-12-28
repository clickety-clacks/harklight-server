defmodule AttentionServer.ParkedReceipts do
  @moduledoc """
  With closed chats parked (`AttentionServer.ParkedChats`), the receipts of
  past writes are parked too: they stay in the saved store and leave memory.
  A receipt answers one question, whether a write with this operation id was
  already taken, and that is asked by its exact key.

  The route index records under `parked_receipts` whether receipts have been
  left out of memory. While they have, a receipt that is not in memory is read
  from the saved store through the reader the Relay installs for the request.
  A change that needs every receipt in memory brings them all back first
  (`restore_all/1`).
  """

  alias AttentionServer.{Engine, ParkedChats}

  def parked?(%Engine{route_b_index: index}), do: Map.get(index, :parked_receipts, false) == true

  @doc "The receipt at `{person, actor, operation id}`, from memory or the saved store, or nil."
  def get(%Engine{receipts: receipts} = engine, key) do
    case receipts do
      %{^key => receipt} -> receipt
      _ -> if parked?(engine), do: ParkedChats.read({:receipt, key})
    end
  end

  @doc "Moves every receipt out of memory. They must already be saved."
  def park(%Engine{receipts: receipts} = engine) when map_size(receipts) == 0, do: engine
  def park(%Engine{} = engine), do: mark(%{engine | receipts: %{}}, true)

  @doc "Marks receipts as left out of memory by a start that did not load them."
  def left_out(%Engine{} = engine), do: mark(engine, true)

  @doc "The saved receipts that are not in memory."
  def saved(%Engine{} = engine) do
    if parked?(engine),
      do: Map.drop(ParkedChats.read(:receipts), Map.keys(engine.receipts)),
      else: %{}
  end

  @doc "Puts receipts read by `saved/1` back into memory."
  def put(%Engine{} = engine, rows),
    do: mark(%{engine | receipts: Map.merge(rows, engine.receipts)}, false)

  @doc "Brings every receipt back into memory."
  def restore_all(%Engine{} = engine),
    do: if(parked?(engine), do: put(engine, saved(engine)), else: engine)

  defp mark(engine, parked),
    do: %{engine | route_b_index: Map.put(engine.route_b_index, :parked_receipts, parked)}
end
