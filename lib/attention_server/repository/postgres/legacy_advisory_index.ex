defmodule AttentionServer.Repository.Postgres.LegacyAdvisoryIndex do
  @moduledoc false

  alias AttentionServer.Migration.AdvisoryPositions
  alias AttentionServer.Repository.Postgres.{Attributes, LegacyAdvisoryEntry, Transaction}

  @positions "runtime_legacy_advisory_positions"
  @coverage "runtime_legacy_advisory_coverage"
  @by_id "runtime_legacy_advisory_ids"
  @page_size 256
  @max_position 9_223_372_036_854_775_807

  # SeenMarker holds the person and origin stream locks. Advance coverage
  # with the normalized entry and allocation in the caller's transaction.
  def append(scope, previous_high, entry) do
    position = previous_high + 1

    with :ok <- verify_no_entries_after(scope, position),
         {:ok, prefix} <- covered_prefix(scope, previous_high),
         :ok <- seed_unindexed_prefix(scope, prefix, previous_high),
         {:ok, address, body} <- LegacyAdvisoryEntry.locator(scope, position, entry),
         :ok <- put_position(address, body),
         :ok <- put_id(scope, entry) do
      publish(scope, prefix || 0, position)
    end
  end

  # The Agent log carries only this ID and the session. Runtime writes keep
  # its message address so replay need not walk the session to find it.
  def message_for_id(scope, id) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [@by_id, Attributes.key({scope, id})]
         ) do
      {:ok, %{rows: [[body]]}} ->
        case Attributes.decode(body) do
          {:ok, {sender, message}} when is_binary(sender) and is_binary(message) ->
            {:ok, {sender, message}}

          _ ->
            {:error, :storage_unavailable}
        end

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp put_id(scope, %{"advisory_id" => id, "sender_id" => sender, "message_id" => message}) do
    case Transaction.query(
           "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
           [@by_id, Attributes.key({scope, id}), Attributes.encode({sender, message})]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
    end
  end

  def entries(scope, sender, message, high) do
    case covered_prefix(scope, high) do
      {:ok, nil} ->
        with :ok <- verify_no_entries_after(scope, high) do
          walk_session(scope, high, 0, %{}, fn position, entry, _, _, acc ->
            if {entry["sender_id"], entry["message_id"]} == {sender, message},
              do: {:ok, Map.put(acc, position, entry)},
              else: {:ok, acc}
          end)
        end

      {:ok, prefix} ->
        key = LegacyAdvisoryEntry.prefix(scope, sender, message)
        read_page(scope, sender, message, key, prefix, high, 0, %{})

      {:error, _} = error ->
        error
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
          {:ok, nil} -> {:ok, nil}
          {:ok, _} -> {:error, :advisory_positions_unavailable}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  # Older validated imports may have no sealed index. Verify their normalized
  # feed once under the writer locks before publishing coverage for it.
  defp seed_unindexed_prefix(scope, nil, high) do
    case walk_session(scope, high, 0, :ok, fn _, _, address, body, :ok ->
           with :ok <- put_position(address, body), do: {:ok, :ok}
         end) do
      {:ok, :ok} -> :ok
      {:error, _} = error -> error
    end
  end

  defp seed_unindexed_prefix(_scope, _prefix, _high), do: :ok

  defp verify_no_entries_after({person, origin, handle}, high) do
    case Transaction.query(
           """
           SELECT 1 FROM harklight.advisory_feed_entries
           WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND position>$4
           LIMIT 1
           """,
           [person, origin, handle, high]
         ) do
      {:ok, %{rows: []}} -> :ok
      {:ok, _} -> {:error, :advisory_positions_unavailable}
      {:error, _} = error -> error
    end
  end

  defp walk_session(_scope, high, high, acc, _visit), do: {:ok, acc}

  defp walk_session({person, origin, handle} = scope, high, after_position, acc, visit) do
    with {:ok, %{rows: [_ | _] = rows}} <-
           Transaction.query(
             """
             SELECT position,body FROM harklight.advisory_feed_entries
             WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3
               AND position>$4 AND position<=$5
             ORDER BY position LIMIT $6
             """,
             [person, origin, handle, after_position, high, @page_size]
           ),
         {:ok, position, acc} <- visit_entries(rows, scope, after_position, acc, visit) do
      walk_session(scope, high, position, acc, visit)
    else
      {:error, _} = error -> error
      _ -> {:error, :advisory_positions_unavailable}
    end
  end

  defp visit_entries(rows, scope, after_position, acc, visit) do
    Enum.reduce_while(rows, {:ok, after_position, acc}, fn
      [position, body], {:ok, previous, acc} when position == previous + 1 ->
        with {:ok, entry} <- Attributes.decode(body),
             {:ok, address, locator} <- LegacyAdvisoryEntry.locator(scope, position, entry),
             {:ok, acc} <- visit.(position, entry, address, locator, acc) do
          {:cont, {:ok, position, acc}}
        else
          {:error, _} = error -> {:halt, error}
        end

      _, _ ->
        {:halt, {:error, :advisory_positions_unavailable}}
    end)
  end

  defp put_position(address, body) do
    with {:ok, _} <-
           Transaction.query(
             "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
             [@positions, address, body]
           ),
         do: :ok
  end

  defp publish(scope, prefix, position) do
    with {:ok, _} <-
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
