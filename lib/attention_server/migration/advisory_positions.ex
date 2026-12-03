defmodule AttentionServer.Migration.AdvisoryPositions do
  @moduledoc false

  alias AttentionServer.Migration.{Bundle, Frames, ImportRows, ImportSession}
  alias AttentionServer.Repository.Postgres.Attributes

  @positions "legacy_advisory_item_positions"
  @ready "legacy_advisory_item_positions_ready"
  @entries_checkpoint "legacy-advisory-item-positions/entries/v1"
  @ready_checkpoint "legacy-advisory-item-positions/ready/v1"
  @empty %{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}
  @max_position 9_223_372_036_854_775_807
  @limit 256

  def fact_families, do: [@positions, @ready]
  def checkpoint_families, do: [@entries_checkpoint, @ready_checkpoint]

  def run(db, identity, root) do
    file = Path.join(root, "records.frames")

    with {:ok, manifest, seal} <- Bundle.verify(root),
         true <- identity.source == Base.decode16!(seal.sha256, case: :lower),
         {:ok, entries} <-
           ImportRows.run(
             db,
             identity,
             @entries_checkpoint,
             file,
             manifest.data.records,
             &entry?/1,
             &write_entries/2
           ),
         {:ok, ^manifest, ^seal} <- Bundle.verify(root) do
      publish_ready(db, identity, entries)
    else
      {:error, _} = error -> error
      _ -> {:error, :import_source_mismatch}
    end
  end

  def verify(db, identity, root, manifest) do
    with {:ok, checkpoints} <- checkpoints(db, identity.id),
         {:ok, ready} <- ready_row(db, identity.id),
         {:ok, %{rows: [[positions, markers]]}} <-
           ImportSession.query(
             db,
             """
             SELECT count(*) FILTER (WHERE family=$1), count(*) FILTER (WHERE family=$2)
             FROM harklight.compatibility_facts WHERE family IN ($1,$2)
             """,
             [@positions, @ready]
           ) do
      case {checkpoints, ready, positions, markers} do
        {[], nil, 0, 0} ->
          :ok

        {_, ready, count, 1} when not is_nil(ready) ->
          with {:ok, %{ordinal: ^count} = entries} <-
                 Frames.fold(
                   Path.join(root, "records.frames"),
                   manifest.data.records,
                   @empty,
                   &verify_entry(db, &1, &2)
                 ),
               :ok <- verify_ready(identity, entries, checkpoints, ready) do
            :ok
          else
            {:error, _} = error -> error
            _ -> {:error, :advisory_position_coverage_mismatch}
          end

        _ ->
          {:error, :advisory_position_coverage_mismatch}
      end
    end
  end

  # This snapshot is for sealed staged imports. Runtime appends do not
  # maintain this projection, so the Agent reader must keep its current path.
  def read_staged(
        db,
        %{id: id, source: source, schema: schema} = identity,
        scope,
        sender,
        message
      ) do
    Postgrex.transaction(db, fn tx ->
      with {:ok, _} <-
             ImportSession.query(
               tx,
               "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY",
               []
             ),
           {:ok, %{rows: [[1]]}} <-
             ImportSession.query(
               tx,
               """
               SELECT 1 FROM harklight.import_state
               WHERE singleton AND phase='validated' AND import_id=$1
                 AND source_sha256=$2 AND schema_sha256=$3 AND manifest_sha256 IS NOT NULL
               """,
               [id, source, schema]
             ),
           {:ok, checkpoints} <- checkpoints(tx, id),
           {:ok, ready} <- ready_row(tx, id),
           entries = entry_checkpoint(checkpoints),
           :ok <- verify_ready(identity, entries, checkpoints, ready),
           {:ok, facts} <- read_item(tx, scope, sender, message) do
        facts
      else
        {:error, reason} -> Postgrex.rollback(tx, reason)
        _ -> Postgrex.rollback(tx, :advisory_positions_unavailable)
      end
    end)
  end

  defp entry?({{:advisory, _, {:entry, _}}, _}), do: true
  defp entry?(_), do: false

  defp position(
         {{:advisory, {_, _, handle} = scope, {:entry, position}},
          %{
            "kind" => "advisory",
            "session_handle" => entry_handle,
            "advisory_seq" => sequence,
            "sender_id" => sender,
            "message_id" => message,
            "advisory_id" => id,
            "request_revision" => revision
          }}
       )
       when position in 1..@max_position and entry_handle === handle and sequence === position and
              is_binary(sender) and is_binary(message) and is_binary(id) and
              is_integer(revision) and revision > 0 do
    key = prefix(scope, sender, message)
    {:ok, <<key::binary, position::64>>, Attributes.encode({scope, sender, message, position})}
  end

  defp position(_), do: {:error, :advisory_position_fact_mismatch}

  defp prefix(scope, sender, message),
    do: :crypto.hash(:sha256, Attributes.key({scope, sender, message}))

  defp write_entries(db, rows) do
    Enum.reduce_while(rows, :ok, fn {{:advisory, scope, {:entry, seq}}, entry} = row, :ok ->
      with {:ok, address, body} <- position(row),
           {:ok, %{rows: [[true]]}} <- normalized_entry(db, scope, seq, entry),
           :ok <- put_fact(db, @positions, address, body) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :advisory_position_fact_mismatch}}
      end
    end)
  end

  defp normalized_entry(db, {person, origin, handle}, seq, entry) do
    ImportSession.query(
      db,
      """
      SELECT entry.body=$5 FROM harklight.advisory_feed_entries AS entry
      JOIN harklight.allocation_highs AS allocation
        USING (person_id, origin_key, session_handle)
      WHERE entry.person_id=$1 AND entry.origin_key=$2 AND entry.session_handle=$3
        AND entry.position=$4 AND allocation.kind='advisory_feed' AND allocation.high >= $4
      """,
      [person, origin, handle, seq, Attributes.encode(entry)]
    )
  end

  defp verify_entry(db, {{:advisory, _, {:entry, _}}, _} = row, checkpoint) do
    with {:ok, address, body} <- position(row),
         {:ok, %{rows: [[^body]]}} <-
           ImportSession.query(
             db,
             """
             SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
             """,
             [@positions, address]
           ) do
      {:ok, ImportSession.advance(checkpoint, [row])}
    else
      {:error, _} = error -> error
      _ -> {:error, :advisory_position_fact_mismatch}
    end
  end

  defp verify_entry(_db, _row, checkpoint), do: {:ok, checkpoint}

  defp publish_ready(db, identity, entries) do
    {address, body} = ready_fact(identity, entries)

    with {:ok, checkpoint} <- ImportSession.checkpoint(db, identity, @ready_checkpoint) do
      if checkpoint == @empty do
        case ImportSession.batch(
               db,
               identity,
               @ready_checkpoint,
               checkpoint,
               [{address, body}],
               fn tx, [{address, body}] ->
                 with {:ok, checkpoints} <- checkpoints(tx, identity.id),
                      true <- entry_checkpoint(checkpoints) == entries do
                   put_fact(tx, @ready, address, body)
                 else
                   false -> {:error, :advisory_position_coverage_mismatch}
                   {:error, _} = error -> error
                 end
               end
             ) do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end
      else
        with {:ok, checkpoints} <- checkpoints(db, identity.id),
             {:ok, ready} <- ready_row(db, identity.id) do
          verify_ready(identity, entries, checkpoints, ready)
        end
      end
    end
  end

  defp put_fact(db, family, address, body) do
    case ImportSession.query(
           db,
           """
           INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)
           """,
           [family, address, body]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
    end
  end

  defp ready_fact(identity, entries),
    do:
      {Attributes.key(identity.id),
       Attributes.encode({identity.source, identity.schema, entries})}

  defp checkpoints(db, id) do
    with {:ok, %{rows: rows}} <-
           ImportSession.query(
             db,
             """
             SELECT family,last_ordinal,cumulative_sha256 FROM harklight.import_checkpoints
             WHERE import_id=$1 AND family=ANY($2::text[])
             ORDER BY family
             """,
             [id, checkpoint_families()]
           ) do
      {:ok, rows}
    end
  end

  defp ready_row(db, id) do
    case ImportSession.query(
           db,
           """
           SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
           """,
           [@ready, Attributes.key(id)]
         ) do
      {:ok, %{rows: [[body]]}} -> {:ok, body}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp entry_checkpoint([[@entries_checkpoint, ordinal, digest] | _]),
    do: %{ordinal: ordinal, digest: digest}

  defp entry_checkpoint(_), do: @empty

  defp verify_ready(identity, entries, checkpoints, ready) do
    {_, body} = fact = ready_fact(identity, entries)
    ready_checkpoint = ImportSession.advance(@empty, [fact])
    terminal = [[@ready_checkpoint, ready_checkpoint.ordinal, ready_checkpoint.digest]]

    expected =
      if entries == @empty,
        do: terminal,
        else: [[@entries_checkpoint, entries.ordinal, entries.digest] | terminal]

    if ready == body and checkpoints == expected,
      do: :ok,
      else: {:error, :advisory_position_coverage_mismatch}
  end

  defp read_item(db, {person, origin, handle} = scope, sender, message) do
    key = prefix(scope, sender, message)

    with {:ok, %{rows: rows}} <-
           ImportSession.query(
             db,
             """
             SELECT address,body FROM harklight.compatibility_facts
             WHERE family=$1 AND address BETWEEN $2 AND $3
             ORDER BY address LIMIT $4
             """,
             [@positions, <<key::binary, 1::64>>, <<key::binary, @max_position::64>>, @limit + 1]
           ),
         true <- length(rows) <= @limit,
         {:ok, positions} <- decode_positions(rows, key, scope, sender, message),
         {:ok, %{rows: entry_rows}} <-
           ImportSession.query(
             db,
             """
             SELECT entry.position,entry.body
             FROM harklight.advisory_feed_entries AS entry
             JOIN harklight.allocation_highs AS allocation
               USING (person_id, origin_key, session_handle)
             WHERE entry.person_id=$1 AND entry.origin_key=$2 AND entry.session_handle=$3
               AND entry.position=ANY($4::bigint[])
               AND allocation.kind='advisory_feed' AND allocation.high >= entry.position
             ORDER BY entry.position
             """,
             [person, origin, handle, positions]
           ),
         {:ok, entries} <- decode_entries(entry_rows, positions, scope, sender, message),
         {:ok, %{rows: receipts}} <-
           ImportSession.query(
             db,
             """
             SELECT advisory_id FROM harklight.advisory_feed_receipts
             WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND advisory_id=ANY($4::text[])
             """,
             [person, origin, handle, Enum.map(entries, & &1["advisory_id"])]
           ) do
      {:ok, %{entries: entries, receipts: MapSet.new(receipts, &hd/1)}}
    else
      false -> {:error, :advisory_position_overflow}
      {:error, _} = error -> error
    end
  end

  defp decode_positions(rows, key, scope, sender, message) do
    Enum.reduce_while(rows, {:ok, []}, fn [address, body], {:ok, positions} ->
      case Attributes.decode(body) do
        {:ok, {^scope, ^sender, ^message, seq}}
        when seq in 1..@max_position and address == <<key::binary, seq::64>> ->
          {:cont, {:ok, [seq | positions]}}

        _ ->
          {:halt, {:error, :advisory_position_fact_mismatch}}
      end
    end)
    |> reverse_result()
  end

  defp decode_entries(rows, positions, scope, sender, message) do
    if Enum.map(rows, &hd/1) == positions do
      Enum.reduce_while(rows, {:ok, []}, fn [seq, body], {:ok, entries} ->
        with {:ok, %{"sender_id" => ^sender, "message_id" => ^message} = entry} <-
               Attributes.decode(body),
             {:ok, _, _} <- position({{:advisory, scope, {:entry, seq}}, entry}) do
          {:cont, {:ok, [entry | entries]}}
        else
          _ -> {:halt, {:error, :advisory_position_fact_mismatch}}
        end
      end)
      |> reverse_result()
    else
      {:error, :advisory_position_fact_mismatch}
    end
  end

  defp reverse_result({:ok, values}), do: {:ok, Enum.reverse(values)}
  defp reverse_result({:error, _} = error), do: error
end
