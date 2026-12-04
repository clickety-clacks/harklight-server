defmodule AttentionServer.Repository.Postgres.SelectedRankView do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  @source_family "ordinary_inbox_selected_rank"
  @runtime_family "runtime_selected_rank_view"

  def source_family, do: @source_family

  def decode_source(payload) when is_binary(payload) do
    case :erlang.binary_to_term(payload, [:safe, :used]) do
      {{1, entries}, used} when is_list(entries) and used == byte_size(payload) -> {:ok, entries}
      _ -> {:error, :rank_projection_unavailable}
    end
  rescue
    ArgumentError -> {:error, :rank_projection_unavailable}
  end

  def decode_source(_), do: {:error, :rank_projection_unavailable}

  # The caller owns the person stream lock. The source order is a seed only.
  def read(person) do
    case Transaction.query(
           """
           SELECT imported.import_id, imported.source_sha256, runtime.body, sealed.body
           FROM harklight.import_state AS imported
           LEFT JOIN harklight.compatibility_facts AS runtime
             ON runtime.family=$1 AND runtime.address=$3
           LEFT JOIN harklight.compatibility_facts AS sealed
             ON sealed.family=$2 AND sealed.address=$3
           WHERE imported.singleton AND imported.phase IN ('validated','active')
             AND imported.manifest_sha256 IS NOT NULL
           """,
           [@runtime_family, @source_family, Attributes.key(person)]
         ) do
      {:ok, %{rows: [[id, source, nil, sealed]]}} ->
        with {:ok, [^source, generation, payload]} when is_integer(generation) and generation >= 0 <-
               Attributes.decode(sealed),
             {:ok, entries} <- decode_source(payload) do
          {:ok, %{person: person, import: id, source: source, revision: 0, entries: entries, body: nil}}
        else
          _ -> {:error, :rank_projection_unavailable}
        end

      {:ok, %{rows: [[id, source, body, _]]}} ->
        with {:ok, {^id, ^source, revision, entries}}
             when is_integer(revision) and revision > 0 and is_list(entries) <-
               Attributes.decode(body) do
          {:ok, %{person: person, import: id, source: source, revision: revision, entries: entries, body: body}}
        else
          _ -> {:error, :rank_projection_unavailable}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :rank_projection_unavailable}
    end
  end

  def replace(view, entries) when is_list(entries) or is_nil(entries) do
    next = Attributes.encode({view.import, view.source, view.revision + 1, entries})

    case Transaction.query(
           """
           INSERT INTO harklight.compatibility_facts AS current (family, address, body)
           VALUES ($1,$2,$3)
           ON CONFLICT (family,address) DO UPDATE SET body=excluded.body WHERE current.body=$4
           """,
           [@runtime_family, Attributes.key(view.person), next, view.body]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end
end
