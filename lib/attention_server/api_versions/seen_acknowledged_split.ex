defmodule AttentionServer.ApiVersions.SeenAcknowledgedSplit do
  @moduledoc """
  Seen is split in two (docs/progress-seen.md, "Versions").

  At this version the checkmark is Acknowledged: `acknowledged` on items and
  sent messages, answer outcome kind `acknowledged`, the shared items' agent
  change kind `acknowledged`, `POST /v2/items/{id}/acknowledge` and
  `POST /v2/items/acknowledge` with bulk outcome `already_acknowledged`, and
  the `/v2/me` feature `bulk_acknowledge`. `seen` now means the person viewed
  the item: `Item.seen`, `POST /v2/items/{id}/seen`, `POST /v2/items/seen` and
  `features.seen`. It is never sent to agents. The push badge counts unseen
  items.

  Before this version, `seen` was the checkmark, the viewed state did not
  exist, and the push badge counted open items. `Counts.unseen` is an added
  member, so it stays in every version. The Seen action stored inside
  messages (`id: "seen"`, value `{"acknowledgment":"seen"}`) is message
  content and is not renamed in any version.
  """

  @behaviour AttentionServer.ApiVersions.Change

  alias AttentionServer.ClientAPI.Writes

  @impl true
  def version, do: "2026-12-12"

  @impl true
  def summary,
    do:
      "Seen is split: the checkmark is `acknowledged`; `seen` now means the person viewed the item and is never sent to agents."

  # Before this version, these paths acknowledged.
  @impl true
  def older_routes,
    do: [
      {"POST", ["items", :item_id, "seen"], {Writes, :post_acknowledge}},
      {"POST", ["items", "seen"], {Writes, :post_bulk_acknowledge}}
    ]

  @impl true
  def older(:item, item) do
    item
    |> checkmark_as_seen()
    |> update_in_present(["terminal"], &outcome_as_seen(&1, "answer"))
    |> update_in_present(["shared", "answers"], &answers_as_seen(&1, "answer"))
  end

  def older(:sent_message, message) do
    message
    |> checkmark_as_seen()
    |> update_in_present(["terminal"], &outcome_as_seen(&1, "outcome"))
    |> update_in_present(["shared", "answers"], &answers_as_seen(&1, "outcome"))
  end

  def older(:change, %{"kind" => "acknowledged"} = change), do: %{change | "kind" => "seen"}

  def older(:change, %{"kind" => "answer", "data" => %{} = data} = change),
    do: %{change | "data" => update_in_present(data, ["terminal"], &outcome_as_seen(&1, "outcome"))}

  def older(:bulk_result, %{"outcome" => "already_acknowledged"} = row),
    do: %{row | "outcome" => "already_seen"}

  def older(:me, %{"features" => %{} = features} = me) do
    features =
      case Map.pop(features, "bulk_acknowledge") do
        {nil, features} -> features
        {value, features} -> Map.put(features, "bulk_seen", value)
      end

    %{me | "features" => features |> Map.delete("seen") |> Map.delete("unseen")}
  end

  def older(kind, %{"terminal" => %{} = terminal} = body) when kind in [:answer_result, :error] do
    %{body | "terminal" => terminal |> outcome_as_seen("answer") |> outcome_as_seen("outcome")}
  end

  # Before this version the badge was today's count of open items, which Seen
  # never changes.
  def older(:push, %{badge_counts: %{unresolved: unresolved}} = claim), do: %{claim | badge: unresolved}

  def older(_kind, resource), do: resource

  # `acknowledged` was `seen`; the viewed `seen` did not exist. A resource
  # without `acknowledged` is already in the older shape.
  defp checkmark_as_seen(%{"acknowledged" => acknowledged} = resource),
    do: resource |> Map.delete("acknowledged") |> Map.put("seen", acknowledged)

  defp checkmark_as_seen(resource), do: resource

  defp outcome_as_seen(%{} = terminal, member) do
    case terminal do
      %{^member => %{"kind" => "acknowledged"} = outcome} ->
        %{terminal | member => %{outcome | "kind" => "seen"}}

      _ ->
        terminal
    end
  end

  defp outcome_as_seen(terminal, _member), do: terminal

  defp answers_as_seen(answers, member) when is_list(answers) do
    Enum.map(answers, fn
      %{"terminal" => %{} = terminal} = answer -> %{answer | "terminal" => outcome_as_seen(terminal, member)}
      answer -> answer
    end)
  end

  defp answers_as_seen(answers, _member), do: answers

  defp update_in_present(%{} = map, [key], fun) do
    case map do
      %{^key => value} when not is_nil(value) -> %{map | key => fun.(value)}
      _ -> map
    end
  end

  defp update_in_present(%{} = map, [key | rest], fun) do
    case map do
      %{^key => %{} = inner} -> %{map | key => update_in_present(inner, rest, fun)}
      _ -> map
    end
  end
end
