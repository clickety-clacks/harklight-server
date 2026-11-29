defmodule AttentionServer.Migration.ImportInboxRanks do
  @moduledoc false

  alias AttentionServer.JSON
  alias AttentionServer.Migration.{Bundle, ImportRows, ImportSession}
  alias AttentionServer.Repository.Postgres.InboxRanks

  def run(db, identity, root) do
    with {:ok, manifest, summary} <- Bundle.verify(root),
         true <- identity.source == Base.decode16!(summary.sha256, case: :lower),
         :ok <- project(db, identity, root, manifest, "client_ranks", &InboxRanks.ordered_fact/1) do
      # Publish readiness only after all the rank batches are committed.
      project(db, identity, root, manifest, "client_rank_state", &InboxRanks.ready_fact/1)
    else
      false -> {:error, :import_source_mismatch}
      {:error, _} = error -> error
    end
  end

  defp project(db, identity, root, manifest, table, fact) do
    case Map.fetch(manifest.data.tables, table) do
      {:ok, source} ->
        case ImportRows.run(db, identity, "ordinary-inbox/" <> table <> "/v1",
               Path.join(root, source.file), source.summary, fn _ -> true end,
               fn connection, rows -> write(connection, rows, fact) end) do
          {:ok, _checkpoint} -> :ok
          {:error, _} = error -> error
        end

      :error ->
        :ok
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
