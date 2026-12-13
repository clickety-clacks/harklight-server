defmodule AttentionServer.ApiVersions.Walker do
  @moduledoc """
  Finds the typed resources inside a reply and hands each to one change's
  `older/2`.

  A reply is a response body, a list of feed changes, or one ephemeral feed
  event. The walk generalises the Progress projector's container walk
  (`AttentionServer.ClientAPI.ProgressKind`): it descends only through the
  container members below, and stops at a recognised resource, so sender
  content (`message`, answers, callbacks) is never inspected.

  Resources are recognised by their members (docs/client-api-v2.md §3, §9):

  | kind | recognised by |
  |---|---|
  | `:me` | the top-level body with `server`, `principal` and `features` |
  | `:error` | the top-level body with `error` and `request_id` |
  | `:answer_result` | the top-level body with `rev` and `terminal` (the reply to a shared answer) |
  | `:focus_result` | the top-level body with `rev` and `show` (the reply to a focus write) |
  | `:item` | `item_id` and `rank` (person Item) |
  | `:sent_message` | `item_id`, `revision` and `message` (Agent SentMessage) |
  | `:entry` | `entry_id` (person Entry and Agent entry) |
  | `:bulk_result` | `item_id` and `outcome` (a bulk Seen row) |
  | `:change` | `rev`, `kind` and `data` (person and Agent feed changes) |
  | `:counts` | the value of a `counts` member, or the data of a `counts` change |
  | `:event` | `%{"event" => name, "data" => data}` for an ephemeral feed event |

  Inner resources are translated before the resource that holds them: a
  change's `data` before the change, an item before a write result.
  """

  @containers ~w(item items entry entries message messages changes data results)

  @doc "Apply `change`'s `older/2` to every resource in `payload`."
  def walk(payload, change), do: top(payload, change)

  @doc "Apply `change`'s `older/2` to one ephemeral feed event."
  def event(%{"event" => _, "data" => data} = event, change),
    do: change.older(:event, %{event | "data" => node(data, change)})

  def event(nil, _change), do: nil

  defp top(%{"rev" => _, "show" => %{}} = map, change),
    do: change.older(:focus_result, map)

  defp top(%{} = map, change) when not is_struct(map) do
    cond do
      Map.has_key?(map, "server") and Map.has_key?(map, "principal") and
          Map.has_key?(map, "features") ->
        change.older(:me, containers(map, change))

      Map.has_key?(map, "error") and Map.has_key?(map, "request_id") ->
        change.older(:error, map)

      Map.has_key?(map, "rev") and Map.has_key?(map, "terminal") and not Map.has_key?(map, "kind") ->
        change.older(:answer_result, map)

      true ->
        node(map, change)
    end
  end

  defp top(payload, change), do: node(payload, change)

  defp node(list, change) when is_list(list), do: Enum.map(list, &node(&1, change))

  defp node(%{} = map, change) when not is_struct(map) do
    case resource(map) do
      :change ->
        data =
          case map do
            %{"kind" => "counts", "data" => %{} = counts} -> change.older(:counts, counts)
            %{"data" => data} -> node(data, change)
          end

        change.older(:change, %{map | "data" => data})

      nil ->
        containers(map, change)

      kind ->
        change.older(kind, map)
    end
  end

  defp node(value, _change), do: value

  defp containers(map, change) do
    Map.new(map, fn
      {"counts", %{} = counts} -> {"counts", change.older(:counts, counts)}
      {key, value} when key in @containers -> {key, node(value, change)}
      pair -> pair
    end)
  end

  defp resource(%{"item_id" => _, "rank" => _}), do: :item
  defp resource(%{"item_id" => _, "revision" => _, "message" => _}), do: :sent_message
  defp resource(%{"entry_id" => _}), do: :entry
  defp resource(%{"item_id" => _, "outcome" => _}), do: :bulk_result
  defp resource(%{"rev" => _, "kind" => kind, "data" => _}) when is_binary(kind), do: :change
  defp resource(_map), do: nil
end
