defmodule AttentionServer.Repository.Postgres.SelectedRankView do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  @source_family "ordinary_inbox_selected_rank"
  @runtime_family "runtime_selected_rank_view"

  def source_family, do: @source_family
  def runtime_family, do: @runtime_family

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
    case state(person) do
      {:ok, %{entries: entries} = view} when is_list(entries) -> {:ok, view}
      {:ok, _} -> {:error, :rank_projection_unavailable}
      {:error, _} = error -> error
    end
  end

  def state(person) do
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
      {:ok, %{rows: [[id, source, body, sealed]]}} ->
        identity = %{person: person, import: id, source: source, body: body}
        decode_state(identity, sealed)

      {:error, _} = error ->
        error

      _ ->
        {:error, :rank_projection_unavailable}
    end
  end

  defp decode_state(%{body: nil} = identity, nil),
    do: {:ok, Map.merge(identity, %{revision: 0, entries: nil})}

  defp decode_state(%{body: nil, source: source} = identity, sealed) do
    with {:ok, [^source, generation, payload]} when is_integer(generation) and generation >= 0 <-
           Attributes.decode(sealed),
         {:ok, entries} <- decode_source(payload) do
      {:ok, Map.merge(identity, %{revision: 0, entries: entries})}
    else
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp decode_state(%{body: body, import: id, source: source} = identity, _sealed) do
    case Attributes.decode(body) do
      {:ok, {^id, ^source, revision, entries}}
      when is_integer(revision) and revision > 0 and
             (is_list(entries) or entries in [nil, :baseline, :jev_fallback]) ->
        {:ok, Map.merge(identity, %{revision: revision, entries: entries})}

      _ ->
        {:error, :rank_projection_unavailable}
    end
  end

  def record_basis(view, basis) when basis in [:baseline, :jev_fallback], do: write(view, basis)

  def replace(view, entries) when is_list(entries) or is_nil(entries) do
    write(view, entries)
  end

  defp write(view, entries) do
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
