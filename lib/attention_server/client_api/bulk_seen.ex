defmodule AttentionServer.ClientAPI.BulkSeen do
  @moduledoc false

  alias AttentionServer.Message
  alias AttentionServer.ClientAPI.Resources

  def snapshot(%{"items" => items} = body) when map_size(body) == 1 and is_list(items) do
    if Enum.all?(items, &snapshot_item?/1),
      do: {:ok, items},
      else: {:error, "invalid_field", "items"}
  end

  def snapshot(_body), do: {:error, "invalid_field", "items"}

  defp snapshot_item?(%{"item_id" => item, "request_revision" => revision} = row),
    do: map_size(row) == 2 and is_binary(item) and item != "" and is_integer(revision) and revision > 0

  defp snapshot_item?(_row), do: false

  def results(items, mark) do
    Enum.map(items, fn %{"item_id" => item, "request_revision" => revision} = row ->
      Map.put(row, "outcome", Atom.to_string(mark.(item, revision)))
    end)
  end

  def target("shared_" <> _), do: :shared
  def target(_), do: :ordinary

  def eligible(record, revision) do
    terminal = Map.get(record, :terminal)

    cond do
      not Message.fyi?(record.message) -> :ineligible
      Map.has_key?(record, "full_bounced_at_ms") -> :ineligible
      match?(%{state: "retracted"}, terminal) -> :ineligible
      match?(%{"state" => "retracted"}, terminal) -> :ineligible
      record.revision != revision -> :stale
      is_nil(terminal) -> :eligible
      acknowledged_answer?(record) -> :already_acknowledged
      true -> :ineligible
    end
  end

  def operation(%{message: message}) do
    if message["answer_ui"] == Message.seen_descriptor(),
      do: :answer,
      else: :seen
  end

  defp acknowledged_answer?(%{terminal: %{state: "answered"} = terminal} = record),
    do: match?(%{"kind" => "acknowledged"}, Resources.answer_outcome(record, terminal))

  defp acknowledged_answer?(_record), do: false

  def outcome({:ok, _}), do: :marked
  def outcome({:error, reason, _, _}) when reason in ["storage_unavailable", "retry_later"],
    do: :retryable
  def outcome({:error, "stale_revision", _, _}), do: :stale
  def outcome({:error, :storage_unavailable}), do: :retryable
  def outcome(_), do: :ineligible
end
