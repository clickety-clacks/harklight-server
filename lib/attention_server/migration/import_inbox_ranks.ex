defmodule AttentionServer.Migration.ImportInboxRanks do
  @moduledoc false

  alias AttentionServer.JSON
  alias AttentionServer.Migration.{Bundle, Frames, ImportRows, ImportSession}
  alias AttentionServer.Placement.JevSet
  alias AttentionServer.Repository.Postgres.{Attributes, BaselineRanks, InboxRanks, SelectedRankView}

  @basis_table "client_rank_basis"
  @selected_table "client_selected_ranks"
  @retained_fallback {@basis_table, :retained_fallback}
  @scoped_selected {@selected_table, :scoped}

  def run(db, identity, root) do
    with {:ok, manifest, summary} <- Bundle.verify(root),
         true <- identity.source == Base.decode16!(summary.sha256, case: :lower),
         :ok <- each_projection(projections(), &project(db, identity, root, manifest, &1)),
         :ok <- project(db, identity, root, manifest, basis_projection(identity, manifest)),
         :ok <- each_projection(selected_projections(identity, manifest), &project(db, identity, root, manifest, &1)),
         {:ok, fallback} <- retained_fallback_projection(identity, root, manifest) do
      project(db, identity, root, manifest, fallback)
    else
      false -> {:error, :import_source_mismatch}
      {:error, _} = error -> error
    end
  end

  def fact_families do
    [InboxRanks.basis_family(), selected_family(), SelectedRankView.scoped_family(), InboxRanks.retained_fallback_family() |
     Enum.map(projections(), &elem(&1, 1))]
  end

  def selected_family, do: SelectedRankView.source_family()

  def checkpoint_families do
    Enum.map([@basis_table, @selected_table, @scoped_selected, @retained_fallback | Enum.map(projections(), &elem(&1, 0))],
      &checkpoint_family/1)
  end

  # The v1 report is immutable. This versioned, derived extension is checked
  # in the same snapshot, but its presence cannot change the old report hash.
  # Older validated imports have no extension and cannot page indexed ranks.
  def verify(db, identity, root, manifest) do
    with :ok <- verify_projections(db, identity, root, manifest, projections()),
         :ok <- verify_projections(db, identity, root, manifest, [basis_projection(identity, manifest)]),
         :ok <- each_projection(selected_projections(identity, manifest),
           &verify_projections(db, identity, root, manifest, [&1])),
         {:ok, fallback} <- retained_fallback_projection(identity, root, manifest) do
      verify_projections(db, identity, root, manifest, [fallback])
    end
  end

  defp verify_projections(db, identity, root, manifest, projections) do
    families = Enum.map(projections, &elem(&1, 1))
    checkpoints = Enum.map(projections, fn {table, _, _} -> checkpoint_family(table) end)

    case ImportSession.query(
           db,
           """
           SELECT EXISTS (SELECT 1 FROM harklight.compatibility_facts WHERE family=ANY($1::text[]))
               OR EXISTS (SELECT 1 FROM harklight.import_checkpoints
                          WHERE import_id=$2 AND family=ANY($3::text[]))
           """,
           [families, identity.id, checkpoints]
         ) do
      {:ok, %{rows: [[false]]}} ->
        :ok

      {:ok, %{rows: [[true]]}} ->
        each_projection(projections, &verify_projection(db, identity, root, manifest, &1))

      {:error, _} = error ->
        error
    end
  end

  defp projections do
    # Publish readiness only after all the rank batches are committed.
    [
      {"client_ranks", InboxRanks.order_family(), fn _, row -> InboxRanks.ordered_fact(row) end},
      {"client_rank_state", InboxRanks.state_family(),
       fn _, row -> InboxRanks.ready_fact(row) end}
    ]
  end

  defp basis_projection(identity, manifest) do
    generation = get_in(manifest, [:source, :anchor, :generation])
    {@basis_table, InboxRanks.basis_family(), &basis_fact(&1, &2, generation, identity.source)}
  end

  defp basis_fact(db, [person, basis, generation], generation, source)
       when is_binary(person) and person != "" and basis in ["baseline", "jev_fallback"] and
              is_integer(generation) and generation >= 0 do
    with :ok <- rank_ready(db, person) do
      {:ok, {InboxRanks.basis_family(), Attributes.key(person), Attributes.encode([source, generation, basis])}}
    end
  end

  defp basis_fact(_db, _row, _generation, _source), do: :skip

  defp rank_ready(db, person) do
    address = Attributes.key(person)
    ready = Attributes.encode(true)
    raw = Attributes.encode([person])

    with {:ok, %{rows: [[^ready, ^raw]]}} <-
           ImportSession.query(
             db,
             """
             SELECT projected.body, source.body
             FROM harklight.compatibility_facts AS projected
             JOIN harklight.compatibility_facts AS source ON source.address=$1 AND source.family='client_rank_state'
             WHERE projected.address=$1 AND projected.family=$2
             """,
             [address, InboxRanks.state_family()]
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :inbox_rank_basis_not_ready}
    end
  end

  # The SQLite generation covers the whole store. An older fallback marker
  # remains usable if this person's sealed ranks exactly reconstruct from it.
  # A selected order needs its own scoped provenance, even if its public ranks match.
  # Keep separate coverage so older validated imports can still revalidate.
  defp retained_fallback_projection(identity, root, manifest) do
    generation = get_in(manifest, [:source, :anchor, :generation])

    with {:ok, selected_people} <- selected_source_people(root, manifest) do
      fact = &retained_fallback_fact(&1, &2, generation, identity.source, selected_people)
      {:ok, {@retained_fallback, InboxRanks.retained_fallback_family(), fact}}
    end
  end

  defp selected_source_people(root, manifest) do
    case Map.fetch(manifest.data.tables, @selected_table) do
      {:ok, source} ->
        Frames.fold(Path.join(root, source.file), source.summary, MapSet.new(), fn
          [person, _, _], people when is_binary(person) -> {:ok, MapSet.put(people, person)}
          _, _ -> {:error, :inbox_rank_coverage_mismatch}
        end)

      :error -> {:ok, MapSet.new()}
    end
  end

  defp retained_fallback_fact(db, [person, "jev_fallback", generation], anchor, source, selected_people)
       when is_binary(person) and person != "" and is_integer(anchor) and
              is_integer(generation) and generation >= 0 and generation < anchor do
    with false <- MapSet.member?(selected_people, person),
         :ok <- rank_ready(db, person),
         :ok <- BaselineRanks.verify_fallback(&ImportSession.query(db, &1, &2), person) do
      {:ok, {InboxRanks.retained_fallback_family(), Attributes.key(person),
             Attributes.encode([source, generation, "jev_fallback"])}}
    else
      true -> :skip
      {:error, reason} when reason in [:inbox_rank_basis_not_ready, :rank_projection_unavailable] -> :skip
      {:error, _} = error -> error
    end
  end

  defp retained_fallback_fact(_db, _row, _anchor, _source, _selected_people), do: :skip

  defp selected_projections(identity, manifest) do
    generation = get_in(manifest, [:source, :anchor, :generation])

    [
      {@selected_table, selected_family(), &selected_fact(&1, &2, generation, identity.source)},
      {@scoped_selected, SelectedRankView.scoped_family(), &scoped_selected_fact(&1, &2, generation, identity.source)}
    ]
  end

  defp selected_fact(db, [person, generation, payload], generation, source)
       when is_binary(person) and person != "" and is_integer(generation) and generation >= 0 and
              is_binary(payload) do
    query = &ImportSession.query(db, &1, &2)
    address = Attributes.key(person)

    with {:ok, entries} <- SelectedRankView.decode_source(payload),
         :ok <- selected_person(query, address, person),
         {:ok, _verified} <- BaselineRanks.verify_selected(query, person, entries) do
      {:ok, {selected_family(), address, Attributes.encode([source, generation, payload])}}
    else
      :skip -> :skip
      {:error, :rank_projection_unavailable} -> :skip
      {:error, _} = error -> error
    end
  end

  defp selected_fact(_db, _row, _generation, _source), do: :skip

  # New selected records seal the person's own stream head after the rank write.
  # Advancing the store generation for another person leaves that evidence valid.
  defp scoped_selected_fact(db, [person, generation, payload], anchor, source)
       when is_binary(person) and person != "" and is_integer(generation) and is_integer(anchor) and
              generation >= 0 and generation <= anchor do
    query = &ImportSession.query(db, &1, &2)
    address = Attributes.key(person)

    with {:ok, head, connection, entries} <- SelectedRankView.decode_scoped_source(payload),
         :ok <- selected_person(query, address, person),
         :ok <- selected_basis(query, person, head, connection),
         {:ok, _verified} <- BaselineRanks.verify_selected(query, person, entries) do
      {:ok, {SelectedRankView.scoped_family(), address, Attributes.encode([source, generation, payload])}}
    else
      :skip -> :skip
      {:error, :rank_projection_unavailable} -> :skip
      {:error, _} = error -> error
    end
  end

  defp scoped_selected_fact(_db, _row, _anchor, _source), do: :skip

  defp selected_basis(query, person, head, connection) do
    with {:ok, %{rows: [[^head, settings, endpoint, model]]}} <-
           query.(
             """
             SELECT stream.head, person.settings, endpoint.body, model.body
             FROM harklight.people AS person
             JOIN harklight.stream_heads AS stream
               ON stream.person_id=person.id AND stream.origin_key=''
             LEFT JOIN harklight.compatibility_facts AS endpoint
               ON endpoint.family='jev_endpoint' AND endpoint.address=$2
             LEFT JOIN harklight.compatibility_facts AS model
               ON model.family='jev_model' AND model.address=$3
             WHERE person.id=$1
             """,
             [person, Attributes.key({:field, :jev_endpoint}), Attributes.key({:field, :jev_model})]
           ),
         {:ok, %{algorithm_choices: "jev-set"}} <- Attributes.decode(settings),
         {:ok, endpoint} <- decode_optional_scalar(endpoint),
         {:ok, model} <- decode_optional_scalar(model),
         ^connection <- JevSet.connection_digest(endpoint, model) do
      :ok
    else
      {:error, _} = error -> error
      _ -> :skip
    end
  end

  defp decode_optional_scalar(nil), do: {:ok, nil}
  defp decode_optional_scalar(body), do: Attributes.decode(body)

  defp selected_person(query, address, person) do
    ready = Attributes.encode(true)
    source = Attributes.encode([person])

    case query.(
           """
           SELECT ranked.body, source.body
           FROM harklight.people AS person
           JOIN harklight.compatibility_facts AS ranked ON ranked.address=$1 AND ranked.family=$2
           JOIN harklight.compatibility_facts AS source ON source.address=$1 AND source.family='client_rank_state'
           WHERE person.id=$3 AND NOT EXISTS (
             SELECT 1 FROM harklight.compatibility_facts WHERE address=$1 AND family=$4
           )
           """,
           [address, InboxRanks.state_family(), person, InboxRanks.basis_family()]
         ) do
      {:ok, %{rows: [[^ready, ^source]]}} -> :ok
      {:ok, _} -> :skip
      {:error, _} = error -> error
    end
  end

  defp each_projection(projections, operation) do
    Enum.reduce_while(projections, :ok, fn projection, :ok ->
      case operation.(projection) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp checkpoint_family(@retained_fallback), do: "ordinary-inbox/client_rank_basis_fallback/v1"
  defp checkpoint_family(@scoped_selected), do: "ordinary-inbox/client_selected_ranks_scoped/v1"
  defp checkpoint_family(table), do: "ordinary-inbox/" <> table <> "/v1"

  defp source_table(@retained_fallback), do: @basis_table
  defp source_table(@scoped_selected), do: @selected_table
  defp source_table(table), do: table

  defp project(db, identity, root, manifest, {table, _family, fact}) do
    case Map.fetch(manifest.data.tables, source_table(table)) do
      {:ok, source} ->
        case ImportRows.run(
               db,
               identity,
               checkpoint_family(table),
               Path.join(root, source.file),
               source.summary,
               fn _ -> true end,
               fn connection, rows -> write(connection, rows, fact) end
             ) do
          {:ok, _checkpoint} -> :ok
          {:error, _} = error -> error
        end

      :error ->
        :ok
    end
  end

  defp verify_projection(db, identity, root, manifest, {table, family, fact}) do
    initial = %{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}

    expected =
      case Map.fetch(manifest.data.tables, source_table(table)) do
        {:ok, source} ->
          Frames.fold(Path.join(root, source.file), source.summary, {initial, 0}, fn row,
                                                                                     {position,
                                                                                      count} ->
            position = ImportSession.advance(position, [row])

            case fact.(db, row) do
              {:ok, {^family, address, body}} ->
                case ImportSession.query(
                       db,
                       "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
                       [family, address]
                     ) do
                  {:ok, %{rows: [[^body]]}} -> {:ok, {position, count + 1}}
                  {:error, _} = error -> error
                  _ -> {:error, :inbox_rank_fact_mismatch}
                end

              :skip ->
                {:ok, {position, count}}

              {:error, _} = error ->
                error
            end
          end)

        :error ->
          {:ok, {initial, 0}}
      end

    with {:ok, {%{ordinal: ordinal, digest: digest}, count}} <- expected,
         checkpoints = if(ordinal == 0, do: [], else: [[ordinal, digest]]),
         {:ok, %{rows: ^checkpoints}} <-
           ImportSession.query(
             db,
             """
             SELECT last_ordinal,cumulative_sha256 FROM harklight.import_checkpoints
             WHERE import_id=$1 AND family=$2
             """,
             [identity.id, checkpoint_family(table)]
           ),
         {:ok, %{rows: [[^count]]}} <-
           ImportSession.query(
             db,
             "SELECT count(*) FROM harklight.compatibility_facts WHERE family=$1",
             [family]
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :inbox_rank_coverage_mismatch}
    end
  end

  defp write(db, rows, fact) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fact.(db, row) do
        {:ok, {family, address, body}} ->
          case ImportSession.query(
                 db,
                 "INSERT INTO harklight.compatibility_facts(family,address,body) VALUES ($1,$2,$3::text::jsonb)",
                 [family, address, JSON.encode!(body)]
               ) do
            {:ok, %{num_rows: 1}} -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
            _ -> {:halt, {:error, :import_row_count_mismatch}}
          end

        :skip ->
          {:cont, :ok}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end
end
