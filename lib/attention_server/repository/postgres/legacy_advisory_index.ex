defmodule AttentionServer.Repository.Postgres.LegacyAdvisoryIndex do
  @moduledoc false

  alias AttentionServer.Migration.AdvisoryPositions
  alias AttentionServer.Repository.Postgres.{Attributes, LegacyAdvisoryEntry, Transaction}

  @positions "runtime_legacy_advisory_positions"
  @coverage "runtime_legacy_advisory_coverage"
  @page_size 256
  @max_position 9_223_372_036_854_775_807

  # SeenMarker holds the person and origin stream locks. Advance coverage
  # with the normalized entry and allocation in the caller's transaction.
  def append(scope, previous_high, entry) do
    position = previous_high + 1

    with {:ok, prefix} <- covered_prefix(scope, previous_high),
         {:ok, address, body} <- LegacyAdvisoryEntry.locator(scope, position, entry) do
      case prefix do
        nil -> :ok
        prefix -> publish(scope, prefix, position, address, body)
      end
    end
  end

  def entries(scope, sender, message, high) do
    with {:ok, prefix} when is_integer(prefix) <- covered_prefix(scope, high) do
      key = LegacyAdvisoryEntry.prefix(scope, sender, message)
      read_page(scope, sender, message, key, prefix, high, 0, %{})
    else
      {:ok, nil} -> {:error, :advisory_positions_unavailable}
      {:error, _} = error -> error
    end
  end

  defp read_page(scope, sender, message, key, prefix, high, after_position, acc) do
    {person, origin, handle} = scope
    after_key = <<key::binary, after_position::64>>
    prefix_end = <<key::binary, prefix::64>>
    high_key = <<key::binary, high::64>>

    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT address, body FROM (
               SELECT address, body FROM harklight.compatibility_facts
               WHERE family=$1 AND address>$3 AND address<=$4
               UNION ALL
               SELECT address, body FROM harklight.compatibility_facts
               WHERE family=$2 AND address>GREATEST($3,$4) AND address<=$5
             ) AS positions ORDER BY address LIMIT $6
             """,
             [AdvisoryPositions.positions_family(), @positions, after_key, prefix_end, high_key,
              @page_size]
           ),
         {:ok, positions} <- decode_positions(rows, key, scope, sender, message),
         {:ok, %{rows: entries}} <-
           Transaction.query(
             """
             SELECT position, body FROM harklight.advisory_feed_entries
             WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3
               AND position=ANY($4::bigint[])
             ORDER BY position
             """,
             [person, origin, handle, positions]
           ),
         {:ok, acc} <- merge_entries(entries, positions, scope, sender, message, acc) do
      if length(positions) == @page_size do
        read_page(scope, sender, message, key, prefix, high, List.last(positions), acc)
      else
        {:ok, acc}
      end
    end
  end

  defp decode_positions(rows, key, scope, sender, message) do
    Enum.reduce_while(Enum.reverse(rows), {:ok, []}, fn [address, body], {:ok, acc} ->
      case Attributes.decode(body) do
        {:ok, {^scope, ^sender, ^message, position}}
        when position in 1..@max_position and address == <<key::binary, position::64>> ->
          {:cont, {:ok, [position | acc]}}

        _ ->
          {:halt, {:error, :advisory_positions_unavailable}}
      end
    end)
  end

  defp merge_entries([], [], _scope, _sender, _message, acc), do: {:ok, acc}

  defp merge_entries([[position, body] | rows], [position | positions], scope, sender, message, acc) do
    with {:ok, %{"sender_id" => ^sender, "message_id" => ^message} = entry} <-
           Attributes.decode(body),
         {:ok, _, _} <- LegacyAdvisoryEntry.locator(scope, position, entry) do
      merge_entries(rows, positions, scope, sender, message, Map.put(acc, position, entry))
    else
      _ -> {:error, :advisory_positions_unavailable}
    end
  end

  defp merge_entries(_, _, _, _, _, _), do: {:error, :advisory_positions_unavailable}

  defp covered_prefix(scope, previous_high) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [@coverage, Attributes.key(scope)]
         ) do
      {:ok, %{rows: [[body]]}} ->
        case Attributes.decode(body) do
          {:ok, {prefix, ^previous_high}} when is_integer(prefix) and prefix in 0..previous_high ->
            {:ok, prefix}

          _ ->
            {:error, :advisory_positions_unavailable}
        end

      {:ok, %{rows: []}} when previous_high == 0 ->
        {:ok, 0}

      {:ok, %{rows: []}} ->
        case AdvisoryPositions.sealed_prefix(&Transaction.query/2, scope) do
          {:ok, ^previous_high} -> {:ok, previous_high}
          {:ok, _} -> {:ok, nil}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  defp publish(scope, prefix, position, address, body) do
    with {:ok, _} <-
           Transaction.query(
             "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
             [@positions, address, body]
           ),
         {:ok, _} <-
           Transaction.query(
             """
             INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)
             ON CONFLICT (family,address) DO UPDATE SET body=excluded.body
             """,
             [@coverage, Attributes.key(scope), Attributes.encode({prefix, position})]
           ) do
      :ok
    end
  end
end
