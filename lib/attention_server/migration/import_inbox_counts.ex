defmodule AttentionServer.Migration.ImportInboxCounts do
  @moduledoc false

  alias AttentionServer.{BounceDecision, JSON}
  alias AttentionServer.Migration.{Bundle, Frames, ImportRows, ImportSession}
  alias AttentionServer.Repository.Postgres.{Attributes, InboxCounts}

  @checkpoint "ordinary-inbox/counts/v1"

  def checkpoint_family, do: @checkpoint

  def run(db, identity, root) do
    source = Path.join(root, "records.frames")

    with {:ok, manifest, seal} <- Bundle.verify(root),
         true <- identity.source == Base.decode16!(seal.sha256, case: :lower),
         summary = manifest.data.records,
         {:ok, counts} <- source_counts(source, summary),
         {:ok, _} <-
           ImportRows.run(db, identity, @checkpoint, source, summary, &person_row?/1, fn tx, rows ->
             write(tx, rows, counts)
           end) do
      :ok
    else
      false -> {:error, :import_source_mismatch}
      {:error, _} = error -> error
    end
  end

  # An old validated import can lack this entire optional projection. Any
  # partially present projection must pass the same closure as a full one.
  def verify(db, identity, root, manifest) do
    case ImportSession.query(db, """
           SELECT (SELECT count(*) FROM harklight.compatibility_facts WHERE family=$1),
                  checkpoint.last_ordinal, checkpoint.cumulative_sha256
           FROM (SELECT 1) AS seed
           LEFT JOIN harklight.import_checkpoints AS checkpoint
             ON checkpoint.import_id=$2 AND checkpoint.family=$3
           """, [InboxCounts.family(), identity.id, @checkpoint]) do
      {:ok, %{rows: [[0, nil, nil]]}} ->
        :ok

      {:ok, %{rows: [[count, ordinal, digest]]}} when count == ordinal and count > 0 ->
        verify_counts(db, root, manifest.data.records, count, digest)

      {:error, _} = error ->
        error

      _ ->
        {:error, :inbox_count_coverage_mismatch}
    end
  end

  defp source_counts(source, summary) do
    # Only one integer per person with an open ordinary message is retained.
    Frames.fold(source, summary, %{}, fn
      {{:row, :messages, {person, _, _}}, record}, counts ->
        next =
          if BounceDecision.inbox_open?(record),
            do: Map.update(counts, person, 1, &(&1 + 1)),
            else: counts

        {:ok, next}

      _, counts ->
        {:ok, counts}
    end)
  end

  defp person_row?({{:row, :persons, _}, _}), do: true
  defp person_row?(_), do: false

  defp write(db, rows, counts) do
    Enum.reduce_while(rows, :ok, fn {{:row, :persons, person}, _}, :ok ->
      case ImportSession.query(db, """
             INSERT INTO harklight.compatibility_facts (family,address,body)
             VALUES ($1,$2,$3::text::jsonb)
             """, [InboxCounts.family(), Attributes.key(person), JSON.encode!(body(counts, person))]) do
        {:ok, %{num_rows: 1}} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :import_row_count_mismatch}}
      end
    end)
  end

  defp verify_counts(db, root, summary, count, digest) do
    source = Path.join(root, "records.frames")
    initial = %{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}

    with {:ok, counts} <- source_counts(source, summary),
         {:ok, %{ordinal: ^count, digest: ^digest}} <-
           Frames.fold(source, summary, initial, fn row, checkpoint ->
             verify_person(db, row, checkpoint, counts)
           end) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :inbox_count_coverage_mismatch}
    end
  end

  defp verify_person(db, {{:row, :persons, person}, _} = row, checkpoint, counts) do
    expected = body(counts, person)

    case ImportSession.query(db,
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [InboxCounts.family(), Attributes.key(person)]) do
      {:ok, %{rows: [[^expected]]}} -> {:ok, ImportSession.advance(checkpoint, [row])}
      {:error, _} = error -> error
      _ -> {:error, :inbox_count_fact_mismatch}
    end
  end

  defp verify_person(_db, _row, checkpoint, _counts), do: {:ok, checkpoint}

  defp body(counts, person), do: Attributes.encode(Map.get(counts, person, 0))
end
