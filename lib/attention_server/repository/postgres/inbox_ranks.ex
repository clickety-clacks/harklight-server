defmodule AttentionServer.Repository.Postgres.InboxRanks do
  @moduledoc false

  alias AttentionServer.JSON
  alias AttentionServer.Repository.Postgres.{Attributes, Repo, Transaction}

  @order_family "ordinary_inbox_rank_order"
  @state_family "ordinary_inbox_rank_state"

  def order_family, do: @order_family
  def state_family, do: @state_family

  def source_ready(person) do
    case Transaction.query(
           "SELECT 1 FROM harklight.compatibility_facts WHERE family = 'client_rank_state' AND address = $1",
           [Attributes.key(person)]
         ) do
      {:ok, %{rows: [[1]]}} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  def ordered_fact([person, "i" <> _ = item, key, json])
      when is_binary(person) and person != "" and is_binary(key) and key != "" and is_binary(json) do
    with {:ok, %{"key" => ^key}} <- JSON.decode_line(json <> "\n") do
      {prefix, _upper} = bounds(person)
      {:ok, {@order_family, prefix <> key, Attributes.encode(item)}}
    else
      _ -> {:error, :invalid_inbox_rank}
    end
  end

  def ordered_fact(_row), do: {:error, :invalid_inbox_rank}

  def ready_fact([person]) when is_binary(person) and person != "",
    do: {:ok, {@state_family, Attributes.key(person), Attributes.encode(true)}}

  def ready_fact(_row), do: {:error, :invalid_inbox_rank_state}

  # Page the underlying rank order before visibility is applied, just as the
  # FORMAT32 cursor advances through stored rows, even if an item is hidden.
  def page(person, after_key, limit)
      when is_binary(person) and (is_nil(after_key) or is_binary(after_key)) and limit in 1..200 do
    if Repo.in_transaction?() do
      read(person, after_key || "", limit)
    else
      {:error, :transaction_required}
    end
  end

  defp read(person, after_key, limit) do
    {prefix, upper} = bounds(person)

    case Transaction.query(
           """
           WITH state AS (
             SELECT EXISTS (
               SELECT 1 FROM harklight.compatibility_facts
               WHERE family = $1 AND address = $2
             ) AS ready
           )
           SELECT state.ready, ranked.address, ranked.body
           FROM state
           LEFT JOIN LATERAL (
             SELECT address, body FROM harklight.compatibility_facts
             WHERE family = $3 AND address > $4 AND address < $5
             ORDER BY address LIMIT $6
           ) AS ranked ON state.ready
           ORDER BY ranked.address
           """,
           [@state_family, Attributes.key(person), @order_family, prefix <> after_key, upper, limit + 1]
         ) do
      {:ok, %{rows: [[true, nil, nil]]}} ->
        {:ok, {[], false}}

      {:ok, %{rows: [[true, address, _] | _] = rows}} when is_binary(address) ->
        {page, lookahead} = Enum.split(rows, limit)
        decode(page, byte_size(prefix), lookahead != [], [])

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp decode([], _prefix_size, more?, items), do: {:ok, {Enum.reverse(items), more?}}

  defp decode([[true, address, body] | rows], prefix_size, more?, items)
       when is_binary(address) and byte_size(address) > prefix_size do
    case Attributes.decode(body) do
      {:ok, "i" <> _ = item} ->
        key = binary_part(address, prefix_size, byte_size(address) - prefix_size)
        decode(rows, prefix_size, more?, [{item, key} | items])

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp decode(_rows, _prefix_size, _more?, _items), do: {:error, :storage_unavailable}

  # The marker leaves an exclusive upper bound for every key in this person's
  # range. The primary index on (family, address) serves the bytewise seek.
  defp bounds(person) do
    namespace = <<byte_size(person)::32, person::binary>>
    {namespace <> <<0>>, namespace <> <<1>>}
  end
end
