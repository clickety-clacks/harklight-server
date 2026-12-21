defmodule AttentionServer.Repository.Postgres.InboxRanks do
  @moduledoc false

  alias AttentionServer.{ChangeLog, JSON}
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Repository.Postgres.{Attributes, Repo, Transaction}

  @order_family "ordinary_inbox_rank_order"
  @state_family "ordinary_inbox_rank_state"
  @basis_family "ordinary_inbox_rank_basis"
  @retained_fallback_family "ordinary_inbox_retained_fallback"

  def order_family, do: @order_family
  def state_family, do: @state_family
  def basis_family, do: @basis_family
  def retained_fallback_family, do: @retained_fallback_family

  # Read only a projection covered by the final source comparisons.
  def verified_basis(person) do
    with true <- Repo.in_transaction?(),
         :ok <- source_ready(person),
         :ok <- require_order(person),
         {:ok, %{rows: [[source, encoded]]}} <-
           Transaction.query(
             """
             SELECT imported.source_sha256, coalesce(marker.body, fallback.body)
             FROM harklight.import_state AS imported
             LEFT JOIN harklight.compatibility_facts AS marker ON marker.family=$1 AND marker.address=$2
             LEFT JOIN harklight.compatibility_facts AS fallback ON fallback.family=$3 AND fallback.address=$2
             WHERE imported.singleton AND imported.phase IN ('validated', 'active')
             """,
             [@basis_family, Attributes.key(person), @retained_fallback_family]
           ),
         {:ok, [^source, generation, basis]} when is_integer(generation) and generation >= 0 <-
           Attributes.decode(encoded) do
      case basis do
        "baseline" -> {:ok, :baseline}
        "jev_fallback" -> {:ok, :jev_fallback}
        _ -> {:error, :rank_projection_unavailable}
      end
    else
      _ -> {:error, :rank_projection_unavailable}
    end
  end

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

  def require_order(person) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
           [@state_family, Attributes.key(person)]
         ) do
      {:ok, %{rows: [[body]]}} ->
        if Attributes.decode(body) == {:ok, true},
          do: :ok,
          else: {:error, :rank_projection_unavailable}

      {:error, _} = error ->
        error

      _ ->
        {:error, :rank_projection_unavailable}
    end
  end

  # The caller holds the person stream lock and has verified the prior rank
  # projection. Remove stale index entries before inserting the new keys.
  def replace(person, engine, prior, ranks, head, at) do
    ids = Enum.uniq(Map.keys(prior) ++ Map.keys(ranks))
    changed = Enum.filter(ids, &(JSON.encode!(prior[&1]) != JSON.encode!(ranks[&1])))
    prior_units = prior |> Map.take(changed) |> Resources.rank_unit_keys()
    next_units = ranks |> Map.take(changed) |> Resources.rank_unit_keys()

    with :ok <- each(changed, &remove_stale_rank(person, &1, prior[&1], ranks[&1])),
         :ok <- each(changed, &write_rank(person, &1, ranks[&1])),
         :ok <-
           each(
             Map.keys(prior_units) -- Map.keys(next_units),
             &delete_fact("client_rank_keys", Attributes.key({person, &1}))
           ),
         :ok <-
           each(next_units, fn {unit, key} ->
             if prior_units[unit] == key,
               do: :ok,
               else:
                 put_fact(
                   "client_rank_keys",
                   Attributes.key({person, unit}),
                   Attributes.encode([person, unit, key])
                 )
           end),
         :ok <- stamp_items(person, engine, changed, head, at) do
      :ok
    end
  end

  defp remove_stale_rank(person, item, %{"key" => old}, new) do
    if new && new["key"] == old do
      :ok
    else
      {prefix, _} = bounds(person)

      with :ok <- delete_fact(@order_family, prefix <> old) do
        if new, do: :ok, else: delete_fact("client_ranks", Attributes.key({person, item}))
      end
    end
  end

  defp remove_stale_rank(_person, _item, nil, _new), do: :ok

  defp write_rank(_person, _item, nil), do: :ok

  defp write_rank(person, item, %{"key" => key} = rank) do
    source = [person, item, key, JSON.encode!(rank)]

    with {:ok, {family, address, body}} <- ordered_fact(source),
         :ok <-
           put_fact("client_ranks", Attributes.key({person, item}), Attributes.encode(source)) do
      put_fact(family, address, body)
    end
  end

  defp stamp_items(_person, _engine, [], _head, _at), do: :ok

  defp stamp_items(person, engine, changed, head, at) do
    resources =
      Enum.flat_map(changed, fn item ->
        case Resources.person_item_key(engine, person, item) do
          {:ok, key} -> [ChangeLog.item_resource(key)]
          _ -> []
        end
      end)

    changes =
      resources
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(fn resource ->
        %{
          kind: "item",
          resource_id: resource,
          session_handle: nil,
          created_at_ms: at,
          first_seen_at_ms: nil
        }
      end)

    scope = {person, ""}
    with {:ok, _} <- Transaction.append(%{scope => head}, scope, changes), do: :ok
  end

  defp delete_fact(family, address) do
    write_one(
      "DELETE FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
      [family, address]
    )
  end

  defp put_fact(family, address, body) do
    write_one(
      """
      INSERT INTO harklight.compatibility_facts (family, address, body)
      VALUES ($1, $2, $3)
      ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
      """,
      [family, address, body]
    )
  end

  defp write_one(sql, params) do
    case Transaction.query(sql, params) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp each(rows, write) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case write.(row) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Page the underlying rank order before visibility is applied, just as the
  # FORMAT32 cursor advances through stored rows, even if an item is hidden.
  def page(person, after_key, limit)
      when is_binary(person) and (is_nil(after_key) or is_binary(after_key)) and limit in 1..200 do
    if Repo.in_transaction?() do
      case read(&Transaction.query/2, person, after_key || "", limit) do
        {:error, _} -> {:error, :storage_unavailable}
        result -> result
      end
    else
      {:error, :transaction_required}
    end
  end

  def offset_page(person, offset, limit), do: read(&Transaction.query/2, person, "", limit, offset)

  def count(person) do
    {prefix, upper} = bounds(person)

    with :ok <- require_order(person),
         {:ok, %{rows: [[count]]}} <-
           Transaction.query("SELECT count(*) FROM harklight.compatibility_facts WHERE family=$1 AND address>$2 AND address<$3",
             [@order_family, prefix, upper]) do
      {:ok, count}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  def verify_order(query, person, ranks) do
    expected =
      ranks
      |> Enum.map(fn {item, rank} -> {item, rank["key"]} end)
      |> Enum.sort_by(&elem(&1, 1))
    verify_order(query, person, "", expected)
  end

  defp verify_order(query, person, cursor, expected) do
    {page, remaining} = Enum.split(expected, 200)
    more? = remaining != []

    case read(query, person, cursor, 200) do
      {:ok, {^page, false}} when not more? -> :ok
      {:ok, {^page, true}} when more? ->
        verify_order(query, person, elem(List.last(page), 1), remaining)

      {:error, :storage_unavailable} -> {:error, :rank_projection_unavailable}
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp read(query, person, after_key, limit, offset \\ 0) do
    {prefix, upper} = bounds(person)

    case query.(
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
             ORDER BY address LIMIT $6 OFFSET $7
           ) AS ranked ON state.ready
           ORDER BY ranked.address
           """,
           [
             @state_family,
             Attributes.key(person),
             @order_family,
             prefix <> after_key,
             upper,
             limit + 1,
             offset
           ]
         ) do
      {:ok, %{rows: [[true, nil, nil]]}} ->
        {:ok, {[], false}}

      {:ok, %{rows: [[true, address, _] | _] = rows}} when is_binary(address) ->
        {page, lookahead} = Enum.split(rows, limit)
        decode(page, byte_size(prefix), lookahead != [], [])

      {:error, _} = error ->
        error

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
