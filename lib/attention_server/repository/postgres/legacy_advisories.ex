defmodule AttentionServer.Repository.Postgres.LegacyAdvisories do
  @moduledoc false

  alias AttentionServer.RouteBIndex
  alias AttentionServer.Repository.Postgres.{Attributes, LegacyAdvisoryIndex, Transaction}

  # The feed has a session index. A complete bounded session is needed to
  # distinguish no advisories for this item from an incomplete projection.
  @session_limit 256

  def facts({_person, _origin, nil}, _key), do: {:ok, %{}}

  def facts({person, origin, handle} = scope, {person, _, _} = key) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT entry.position, entry.body, allocation.high
             FROM (VALUES (1)) AS anchor(value)
             LEFT JOIN harklight.allocation_highs AS allocation
               ON allocation.person_id=$1 AND allocation.origin_key=$2
               AND allocation.session_handle=$3 AND allocation.kind='advisory_feed'
             LEFT JOIN LATERAL (
               SELECT position, body FROM harklight.advisory_feed_entries
               WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3
                 AND coalesce(allocation.high, 0) <= $4
               ORDER BY position LIMIT ($4 + 1)
             ) AS entry ON true
             ORDER BY entry.position
             """,
             [person, origin, handle, @session_limit]
           ),
         {:ok, entries, high} <- entries(rows, scope, key),
         {:ok, receipts} <- receipts(scope, entries) do
      if map_size(entries) == 0 do
        {:ok, %{}}
      else
        index = %{RouteBIndex.new() | agent_feed?: true}
        index = Enum.reduce(Map.keys(entries), index, &RouteBIndex.put_advisory(&2, key, &1))

        {:ok,
         %{
           advisory_feeds: %{scope => %{high: high, entries: entries, receipts: receipts}},
           route_b_index: index
         }}
      end
    end
  end

  defp entries([[nil, nil, high]], _scope, _key) when high in [nil, 0], do: {:ok, %{}, 0}

  defp entries([[nil, nil, high]], scope, {_, sender, message})
       when is_integer(high) and high > @session_limit do
    with {:ok, entries} <- LegacyAdvisoryIndex.entries(scope, sender, message, high),
         do: {:ok, entries, high}
  end

  defp entries([[_, _, high] | _] = rows, {_, _, handle}, {_, sender, message})
       when high in 1..@session_limit and length(rows) == high do
    Enum.reduce_while(Enum.with_index(rows, 1), {:ok, %{}, high}, fn
      {[position, body, ^high], position}, {:ok, entries, ^high} ->
        case Attributes.decode(body) do
          {:ok,
           %{
             "kind" => "advisory",
             "session_handle" => ^handle,
             "advisory_seq" => ^position,
             "advisory_id" => id,
             "sender_id" => entry_sender,
             "message_id" => entry_message,
             "request_revision" => rev
           } = entry}
          when is_binary(id) and is_binary(entry_sender) and is_binary(entry_message) and
                 is_integer(rev) and rev > 0 ->
            entries =
              if {entry_sender, entry_message} == {sender, message},
                do: Map.put(entries, position, entry),
                else: entries

            {:cont, {:ok, entries, high}}

          _ ->
            {:halt, {:error, :storage_unavailable}}
        end

      _, _ ->
        {:halt, {:error, :storage_unavailable}}
    end)
  end

  defp entries(_rows, _key, _handle), do: {:error, :storage_unavailable}

  defp receipts(_scope, entries) when map_size(entries) == 0, do: {:ok, MapSet.new()}

  defp receipts({person, origin, handle}, entries) do
    ids = Enum.map(entries, fn {_, entry} -> entry["advisory_id"] end)

    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT advisory_id FROM harklight.advisory_feed_receipts
             WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND advisory_id=ANY($4)
             """,
             [person, origin, handle, ids]
           ) do
      {:ok, MapSet.new(rows, &hd/1)}
    end
  end
end
