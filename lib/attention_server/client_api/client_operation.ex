defmodule AttentionServer.ClientAPI.ClientOperation do
  @moduledoc false

  alias AttentionServer.ClientAPI.{Reads, Resources}

  # Project only at the last person-facing boundary. Stored response bodies and
  # the agent's origin feed never need to carry the operation key.
  def project(%{"kind" => "reply", "author" => "person"} = entry, engine, principal) do
    case binding(entry, engine, principal.person) do
      [person, actor, key] when is_binary(key) ->
        if {person, actor} == {principal.person, Map.get(principal, :client_actor, principal.key)},
          do: Map.put(entry, "client_operation_id", key),
          else: Map.delete(entry, "client_operation_id")

      _ ->
        Map.delete(entry, "client_operation_id")
    end
  end

  def project(entry, _engine, _principal), do: Map.delete(entry, "client_operation_id")

  defp binding(%{"shared_entry_id" => id}, engine, _person),
    do: get_in(engine.shared_entries, [id, "client_operation"])

  defp binding(%{"entry_id" => id}, engine, person) do
    with {:ok, seq} <- Resources.entry_seq(id) do
      # A closed chat's entries may be parked out of memory (ParkedChats).
      case AttentionServer.ParkedChats.event(engine, {person, seq}) do
        %{} = event -> Map.get(event, "client_operation")
        _ -> nil
      end
    end
  end

  defp binding(_entry, _engine, _person), do: nil

  def response(relay, who, {:ok, status, %{"entry" => %{} = entry} = body, replayed?}) do
    entry = GenServer.call(relay, {:client_api, __MODULE__, {who, entry}}, :infinity)
    {:ok, status, Map.put(body, "entry", entry), replayed?}
  end

  def response(_relay, _who, result), do: result

  def handle_call({who, entry}, _from, state) do
    engine = state.store.engine

    entry =
      case Reads.client_principal(engine, who) do
        {:ok, principal} -> project(entry, engine, principal)
        _ -> Map.delete(entry, "client_operation_id")
      end

    {:reply, entry, state}
  end
end
