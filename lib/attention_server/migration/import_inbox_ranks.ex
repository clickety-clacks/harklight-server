defmodule AttentionServer.Migration.ImportInboxRanks do
  @moduledoc false

  alias AttentionServer.JSON
  alias AttentionServer.Migration.{Bundle, Frames, ImportRows, ImportSession}
  alias AttentionServer.Repository.Postgres.InboxRanks

  def run(db, identity, root) do
    with {:ok, manifest, summary} <- Bundle.verify(root),
         true <- identity.source == Base.decode16!(summary.sha256, case: :lower) do
      each_projection(fn {table, _family, fact} -> project(db, identity, root, manifest, table, fact) end)
    else
      false -> {:error, :import_source_mismatch}
      {:error, _} = error -> error
    end
  end

  def fact_families, do: Enum.map(projections(), &elem(&1, 1))
  def checkpoint_families, do: Enum.map(projections(), fn {table, _, _} -> checkpoint_family(table) end)

  # The v1 report is immutable. This versioned, derived extension is checked
  # in the same snapshot, but its presence cannot change the old report hash.
  # Older validated imports have no extension and cannot page indexed ranks.
  def verify(db, identity, root, manifest) do
    case ImportSession.query(db, """
           SELECT EXISTS (SELECT 1 FROM harklight.compatibility_facts WHERE family=ANY($1::text[]))
               OR EXISTS (SELECT 1 FROM harklight.import_checkpoints
                          WHERE import_id=$2 AND family=ANY($3::text[]))
           """, [fact_families(), identity.id, checkpoint_families()]) do
      {:ok, %{rows: [[false]]}} ->
        :ok

      {:ok, %{rows: [[true]]}} ->
        each_projection(fn projection -> verify_projection(db, identity, root, manifest, projection) end)

      {:error, _} = error ->
        error
    end
  end

  defp projections do
    # Publish readiness only after all the rank batches are committed.
    [{"client_ranks", InboxRanks.order_family(), &InboxRanks.ordered_fact/1},
     {"client_rank_state", InboxRanks.state_family(), &InboxRanks.ready_fact/1}]
  end

  defp each_projection(operation) do
    Enum.reduce_while(projections(), :ok, fn projection, :ok ->
      case operation.(projection) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp checkpoint_family(table), do: "ordinary-inbox/" <> table <> "/v1"

  defp project(db, identity, root, manifest, table, fact) do
    case Map.fetch(manifest.data.tables, table) do
      {:ok, source} ->
        case ImportRows.run(db, identity, checkpoint_family(table),
               Path.join(root, source.file), source.summary, fn _ -> true end,
               fn connection, rows -> write(connection, rows, fact) end) do
          {:ok, _checkpoint} -> :ok
          {:error, _} = error -> error
        end

      :error ->
        :ok
    end
  end

  defp verify_projection(db, identity, root, manifest, {table, family, fact}) do
    initial = %{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}

    expected = case Map.fetch(manifest.data.tables, table) do
      {:ok, source} ->
        Frames.fold(Path.join(root, source.file), source.summary, initial, fn row, position ->
          with {:ok, {^family, address, body}} <- fact.(row),
               {:ok, %{rows: [[^body]]}} <- ImportSession.query(db,
                 "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
                 [family, address]) do
            {:ok, ImportSession.advance(position, [row])}
          else
            {:error, _} = error -> error
            _ -> {:error, :inbox_rank_fact_mismatch}
          end
        end)

      :error ->
        {:ok, initial}
    end

    with {:ok, %{ordinal: count, digest: digest}} <- expected,
         checkpoints = if(count == 0, do: [], else: [[count, digest]]),
         {:ok, %{rows: ^checkpoints}} <- ImportSession.query(db, """
           SELECT last_ordinal,cumulative_sha256 FROM harklight.import_checkpoints
           WHERE import_id=$1 AND family=$2
           """, [identity.id, checkpoint_family(table)]),
         {:ok, %{rows: [[^count]]}} <- ImportSession.query(db,
           "SELECT count(*) FROM harklight.compatibility_facts WHERE family=$1", [family]) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :inbox_rank_coverage_mismatch}
    end
  end

  defp write(db, rows, fact) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      with {:ok, {family, address, body}} <- fact.(row),
           {:ok, %{num_rows: 1}} <- ImportSession.query(db,
             "INSERT INTO harklight.compatibility_facts(family,address,body) VALUES ($1,$2,$3::text::jsonb)",
             [family, address, JSON.encode!(body)]) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :import_row_count_mismatch}}
      end
    end)
  end
end
