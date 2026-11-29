defmodule AttentionServer.Repository.Postgres.DeviceInbox do
  @moduledoc false

  alias AttentionServer.Repository.RecipientItems
  alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks, Transaction}

  # The caller authorizes the device and holds the committed read snapshot.
  # The rank seek bounds the number of item projections, including hidden rows.
  def read(%{kind: :device, person: person} = principal, after_key, limit) do
    with {:ok, head} <- head(person),
         {:ok, counts} <- InboxCounts.read(person),
         {:ok, {ranked, more?}} <- InboxRanks.page(person, after_key, limit),
         {:ok, items} <- items(principal, head, ranked) do
      next_key = if more?, do: ranked |> List.last() |> elem(1)
      {:ok, {head, items, counts, next_key}}
    end
  end

  defp head(person) do
    # Import materializes implicit epoch heads for accounts with retained data.
    # With neither explicit nor implicit metadata, FORMAT32 starts at zero.
    case Transaction.query(
           "SELECT head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=''",
           [person]
         ) do
      {:ok, %{rows: [[revision]]}} -> {:ok, revision}
      {:ok, %{rows: []}} -> {:ok, 0}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  defp items(principal, head, ranked) do
    Enum.reduce_while(ranked, {:ok, []}, fn {id, key}, {:ok, acc} ->
      case RecipientItems.item(:postgres, principal, id) do
        {:ok, %{"rev" => ^head, "item" => %{"rank" => %{"key" => ^key}} = item}} ->
          {:cont, {:ok, [item | acc]}}

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        _ ->
          {:halt, {:error, :storage_unavailable}}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end
end
