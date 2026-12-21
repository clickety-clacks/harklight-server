defmodule AttentionServer.Repository.Postgres.SharedCounts do
  @moduledoc false

  alias AttentionServer.{SharedAnswers, SharedReminders}
  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  @family "shared_inbox_counts_v1"
  @scope_sql """
  FROM harklight.people AS person
  LEFT JOIN harklight.compatibility_facts AS summary ON summary.family = '#{@family}' AND summary.address = $2
  LEFT JOIN harklight.stream_resource_revisions AS grouped
    ON grouped.person_id = person.id AND grouped.origin_key = ''
      AND grouped.resource_kind = 'counts' AND grouped.resource_id = 'group-counts'
  LEFT JOIN harklight.stream_resource_revisions AS direct
    ON direct.person_id = person.id AND direct.origin_key = ''
      AND direct.resource_kind = 'counts' AND direct.resource_id = 'shared-counts'
  WHERE person.id = $1
  """

  def family, do: @family

  def read(person, groups?, organizations) do
    with {:ok, body, revisions} <- metadata(person) do
      case verified(body, revisions) do
        {:ok, buckets} -> {:ok, visible_total(buckets, organizations, groups?)}
        :missing -> scan(person, groups?, organizations)
      end
    end
  end

  # The old projection is also the fallback and the initializer's oracle.
  def scan(person, groups?, organizations) do
    fold_history(&Transaction.query/2, person, groups?, 0, fn _grouped?, record, recipient, total ->
      if MapSet.member?(organizations, record.organization_id),
        do: total + contribution(record, recipient, person),
        else: total
    end)
  end

  def contribution(nil, _recipient, _person), do: 0

  def contribution(record, recipient, person) do
    ids = [record[:answer_id], recipient[:answer_id]] |> Enum.reject(&is_nil/1)
    scope = %{shared_answers: Map.new(ids, &{&1, true})}

    if not Map.has_key?(recipient, :frozen) and not SharedReminders.bounced?(recipient) and
         SharedAnswers.available?(scope, record, recipient, person),
      do: 1,
      else: 0
  end

  # The caller already holds the person's stream lock. Older writers only
  # advance the resource revision, so we never apply a delta to a stale base.
  def append(heads, {person, ""} = scope, changes, resource, delta) do
    with {:ok, body, revisions} <- metadata(person),
         {:ok, head} <- Transaction.append(heads, scope, changes),
         :ok <- advance(person, body, revisions, updated_revision(revisions, resource, head), delta) do
      {:ok, head}
    end
  end

  def capture(person) do
    with {:ok, body, revisions} <- metadata(person) do
      case verified(body, revisions) do
        {:ok, _} -> {:ok, :ready}
        :missing ->
          with {:ok, buckets} <- scan_buckets(&Transaction.query/2, person),
               do: {:ok, {body, revisions, buckets}}
      end
    end
  end

  def publish(person, {prior, {grouped, direct} = revisions, buckets}) do
    # Both the source revisions and the previously observed summary must
    # still match. A live commit that wins a race advances a revision and
    # makes any published old result ineligible in the reader's snapshot.
    with {:ok, %{num_rows: count}} <-
           Transaction.query(
             """
             INSERT INTO harklight.compatibility_facts AS target (family, address, body)
             SELECT '#{@family}', $2, $3
             FROM (SELECT summary.body, grouped.revision AS grouped, direct.revision AS direct #{@scope_sql}) AS current
             WHERE current.grouped IS NOT DISTINCT FROM $4::bigint
               AND current.direct IS NOT DISTINCT FROM $5::bigint
               AND current.body IS NOT DISTINCT FROM $6::jsonb
               AND EXISTS (SELECT 1 FROM harklight.import_state WHERE singleton AND phase IN ('validated', 'active'))
             ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
             WHERE target.body IS NOT DISTINCT FROM $6::jsonb
             """,
             [person, Attributes.key(person), Attributes.encode({revisions, buckets}), grouped, direct, prior]
           ) do
      {:ok, if(count == 1, do: :published, else: :retry)}
    end
  end

  # Optional derived facts do not change the sealed source report. If present
  # in a staged store, each must still match the authoritative staged rows.
  def verify_staged(query) do
    with {:ok, %{rows: rows}} <-
           query.("SELECT address FROM harklight.compatibility_facts WHERE family = $1", [@family]) do
      Enum.reduce_while(rows, :ok, fn [address], :ok ->
        with {:ok, person} when is_binary(person) <-
               Attributes.decode(%{"encoding" => "erlang-etf-v1", "data" => Base.encode64(address)}),
             ^address <- Attributes.key(person),
             {:ok, body, revisions} <- metadata(person, query),
             {:ok, buckets} <- verified(body, revisions),
             {:ok, ^buckets} <- scan_buckets(query, person) do
          {:cont, :ok}
        else
          _ -> {:halt, {:error, :shared_count_coverage_mismatch}}
        end
      end)
    end
  end

  defp metadata(person, query \\ &Transaction.query/2) do
    case query.(
           "SELECT summary.body, grouped.revision, direct.revision #{@scope_sql}",
           [person, Attributes.key(person)]
         ) do
      {:ok, %{rows: [[body, grouped, direct]]}} -> {:ok, body, {grouped, direct}}
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp verified(body, revisions) do
    with {:ok, {^revisions, buckets}} when is_map(buckets) <- Attributes.decode(body),
         true <- Enum.all?(buckets, fn
           {{organization, grouped?}, total} ->
             is_binary(organization) and is_boolean(grouped?) and is_integer(total) and total > 0
           _ ->
             false
         end) do
      {:ok, buckets}
    else
      _ -> :missing
    end
  end

  defp updated_revision({_grouped, direct}, "group-counts", head), do: {head, direct}
  defp updated_revision({grouped, _direct}, "shared-counts", head), do: {grouped, head}

  defp advance(person, body, revisions, next_revisions, delta) do
    with {:ok, buckets} <- verified(body, revisions),
         {:ok, next} <- adjust(buckets, delta),
         {:ok, _} <-
           Transaction.query(
             """
             UPDATE harklight.compatibility_facts SET body = $3
             WHERE family = '#{@family}' AND address = $1 AND body = $2
             """,
             [Attributes.key(person), body, Attributes.encode({next_revisions, next})]
           ) do
      :ok
    else
      # An unavailable base remains unavailable after the feed is appended.
      :missing -> :ok
      {:error, _} = error -> error
    end
  end

  defp adjust(buckets, nil), do: {:ok, buckets}

  defp adjust(buckets, {bucket, delta}) do
    case Map.get(buckets, bucket, 0) + delta do
      0 -> {:ok, Map.delete(buckets, bucket)}
      total when total > 0 -> {:ok, Map.put(buckets, bucket, total)}
      _ -> :missing
    end
  end

  defp visible_total(buckets, organizations, groups?) do
    Enum.reduce(buckets, 0, fn {{organization, grouped?}, total}, sum ->
      if (groups? or not grouped?) and MapSet.member?(organizations, organization),
        do: sum + total,
        else: sum
    end)
  end

  defp scan_buckets(query, person) do
    fold_history(query, person, true, %{}, fn grouped?, record, recipient, buckets ->
      case contribution(record, recipient, person) do
        0 -> buckets
        1 -> Map.update(buckets, {record.organization_id, grouped?}, 1, &(&1 + 1))
      end
    end)
  end

  defp fold_history(query, person, groups?, initial, reduce) do
    with {:ok, %{rows: rows}} <-
           query.(
             """
             SELECT message.group_id IS NOT NULL, message.attributes, recipient.attributes
             FROM harklight.message_recipients AS recipient
             JOIN harklight.messages AS message ON message.id = recipient.message_id AND message.kind = 'shared'
             WHERE recipient.person_id = $1 AND ($2 OR message.group_id IS NULL)
             """,
             [person, groups?]
           ) do
      fold_rows(rows, initial, reduce)
    end
  end

  defp fold_rows([], initial, _reduce), do: {:ok, initial}

  defp fold_rows(rows, initial, reduce) do
    decode = Attributes.batch_decoder()

    Enum.reduce_while(rows, {:ok, initial}, fn [grouped?, body, attrs], {:ok, acc} ->
      with {:ok, %{organization_id: _} = record} <- decode.(body),
           {:ok, %{} = recipient} <- decode.(attrs) do
        {:cont, {:ok, reduce.(grouped?, record, recipient, acc)}}
      else
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end
end
