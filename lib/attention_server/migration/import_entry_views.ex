defmodule AttentionServer.Migration.ImportEntryViews do
  @moduledoc false

  alias AttentionServer.{Engine, JSON}
  alias AttentionServer.ClientAPI.{Projection, Resources}
  alias AttentionServer.Migration.{Bundle, Frames, ImportMessages, ImportRows, ImportSession}
  alias AttentionServer.Repository.Postgres.{Attributes, EntryViews}

  @checkpoint "ordinary/entry-views/v1"
  @feed_checkpoint "ordinary/entry-feed-views/v1"
  @max_position 9_223_372_036_854_775_807

  def checkpoint_family, do: @checkpoint
  def feed_checkpoint_family, do: @feed_checkpoint

  def run(db, identity, bundle) do
    with {:ok, manifest, seal} <- Bundle.verify(bundle),
         true <- identity.source == Base.decode16!(seal.sha256, case: :lower),
         :ok <- stage(db, identity, bundle, manifest, @checkpoint, :page),
         :ok <- stage(db, identity, bundle, manifest, @feed_checkpoint, :feed) do
      :ok
    else
      false -> {:error, :import_source_mismatch}
      {:error, _} = error -> error
    end
  end

  defp stage(db, identity, bundle, manifest, checkpoint, projection) do
    case ImportRows.run(db, identity, checkpoint, Path.join(bundle, "records.frames"),
           manifest.data.records, &message?/1, &write(&1, &2, projection)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp message?({{:row, :messages, _}, _}), do: true
  defp message?(_), do: false

  defp write(db, rows, projection) do
    each(rows, fn row ->
      with {:ok, facts} <- facts(db, row, projection), do: each(facts, &insert(db, &1))
    end)
  end

  defp insert(db, {family, address, body}) do
    case ImportSession.query(db, """
           INSERT INTO harklight.compatibility_facts(family,address,body)
           VALUES ($1,$2,$3::text::jsonb)
           """, [family, address, JSON.encode!(body)]) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :entry_view_write_mismatch}
    end
  end

  # Render one complete conversation at a time during import. A later receipt
  # may annotate an earlier public entry. Runtime reads only the finished page.
  defp facts(db, {{:row, :messages, {person, _, _} = key}, record}, projection) do
    item = Resources.item_id(record)

    with {:ok, events, stamps} <- events(db, ImportMessages.id(key, record), person),
         {:ok, origin} <- origin_events(db, person, record.origin, events),
         {:ok, uploads} <- upload_metadata(db, person, record, events),
         {:ok, receipts} <- origin_receipts(db, person, record.origin, events),
         {:ok, groups} <- reply_scores(db, key),
         engine = %Engine{messages: %{key => record}, uploads: uploads,
           origin_feeds: %{{person, record.origin} => %{entries: origin}},
           origin_receipts: receipts, reply_group_history: groups},
         {:ok, public} <- render(engine, key, events, stamps) do
      case projection do
        :page -> {:ok, EntryViews.facts(person, item, Enum.map(public, &elem(&1, 0)))}
        :feed -> {:ok, EntryViews.feed_facts(person, item, events, public)}
      end
    end
  end

  defp events(db, id, person) do
    with {:ok, %{rows: rows}} <- ImportSession.query(db, """
           SELECT entry.position,entry.body,
                  coalesce(stamp.revision,greatest(stream.seed_revision,1)),stamp.first_seen_at_ms
           FROM harklight.conversation_entries entry
           LEFT JOIN harklight.stream_heads stream ON stream.person_id=$2 AND stream.origin_key=''
           LEFT JOIN harklight.stream_resource_revisions stamp
             ON stamp.person_id=$2 AND stamp.origin_key='' AND stamp.resource_kind='entry'
             AND stamp.resource_id=('entry:' || entry.position::text)
           WHERE entry.conversation_id=$1 ORDER BY entry.position
           """, [id, person]) do
      Enum.reduce_while(rows, {:ok, [], %{}}, fn [position, body, rev, at], {:ok, events, stamps} ->
        case Attributes.decode(body) do
          {:ok, %{payload: %{} = payload}} ->
            {:cont, {:ok, [{position, payload} | events], Map.put(stamps, position, {rev, at})}}

          _ ->
            {:halt, {:error, :entry_view_source_mismatch}}
        end
      end)
      |> case do
        {:ok, events, stamps} -> {:ok, Enum.reverse(events), stamps}
        error -> error
      end
    end
  end

  defp origin_events(db, person, origin, events) do
    positions =
      for {_, %{"kind" => "acted", "acting_event_id" => value}} <- events,
          is_binary(value),
          {position, ""} <- [Integer.parse(value)],
          position in 1..@max_position,
          do: position

    source_map(db, positions, """
      SELECT position,body FROM harklight.origin_feed_entries
      WHERE person_id=$1 AND origin_key=$2 AND position=ANY($3::bigint[])
      """, [person, origin, Enum.uniq(positions)])
  end

  defp upload_metadata(db, person, record, events) do
    files = Map.values(Map.get(record, :files_by_revision, %{}))
    files = Enum.map(events, fn {_, payload} -> Map.get(payload, "files", []) end) ++ files
    uploads = for %{"tier" => "upload", "upload_id" => id} <- List.flatten(files), uniq: true, do: id

    source_map(db, uploads, """
      SELECT id,attributes FROM harklight.uploads WHERE person_id=$1 AND id=ANY($2::text[])
      """, [person, uploads])
  end

  defp origin_receipts(db, person, origin, events) do
    addresses =
      for {_, %{"kind" => kind, "event_id" => id, "files" => [_ | _]} = payload} <- events,
          kind == "discussion" or (kind == "reply" and payload["author"] == "person"),
          is_binary(id),
          {position, ""} <- [Integer.parse(id)],
          scope = {person, origin, position},
          into: %{} do
        {Attributes.key({:row, :origin_receipts, scope}), scope}
      end

    keys = Map.keys(addresses)

    with {:ok, receipts} <- source_map(db, keys, """
           SELECT address,body FROM harklight.compatibility_facts
           WHERE family='origin_receipts' AND address=ANY($1::bytea[])
           """, [keys]) do
      {:ok, Map.new(receipts, fn {address, receipt} -> {Map.fetch!(addresses, address), receipt} end)}
    end
  end

  defp source_map(_db, [], _sql, _params), do: {:ok, %{}}

  defp source_map(db, _keys, sql, params) do
    with {:ok, %{rows: rows}} <- ImportSession.query(db, sql, params) do
      Enum.reduce_while(rows, {:ok, %{}}, fn [key, body], {:ok, acc} ->
        case Attributes.decode(body) do
          {:ok, %{} = value} -> {:cont, {:ok, Map.put(acc, key, value)}}
          _ -> {:halt, {:error, :entry_view_source_mismatch}}
        end
      end)
    end
  end

  defp reply_scores(db, key) do
    case ImportSession.query(db, """
           SELECT body FROM harklight.compatibility_facts
           WHERE family='reply_group_history' AND address=$1
           """, [Attributes.key({:row, :reply_group_history, key})]) do
      {:ok, %{rows: []}} ->
        {:ok, %{}}

      {:ok, %{rows: [[body]]}} ->
        case Attributes.decode(body) do
          {:ok, %{} = scores} -> {:ok, %{key => scores}}
          _ -> {:error, :entry_view_source_mismatch}
        end

      {:error, _} = error ->
        error
    end
  end

  defp render(engine, key, events, stamps) do
    Projection.capture(fn ->
      public =
        for %{"position" => position} = entry <- Resources.entries_from_facts(engine, key, events) do
          sources = Resources.entry_sources(entry)
          revision = sources |> Enum.map(&elem(Map.fetch!(stamps, &1), 0)) |> Enum.max()
          {_, at} = Map.fetch!(stamps, position)

          public = entry |> Resources.stamp(revision) |> Resources.put_at(at)
            |> then(&Resources.render(:entry, &1, nil))
          {public, sources}
        end

      {:ok, public}
    end)
    |> case do
      {:error, %Projection{}} -> {:error, :entry_view_source_mismatch}
      result -> result
    end
  end

  def verify(db, identity, bundle, manifest) do
    with :ok <- verify_projection(db, identity, bundle, manifest, @checkpoint, EntryViews.families(), :page) do
      verify_projection(db, identity, bundle, manifest, @feed_checkpoint, [EntryViews.feed_family()], :feed)
    end
  end

  defp verify_projection(db, identity, bundle, manifest, family, facts, projection) do
    case ImportSession.query(db, """
           SELECT (SELECT count(*) FROM harklight.compatibility_facts WHERE family=ANY($1::text[])),
                  checkpoint.last_ordinal,checkpoint.cumulative_sha256,
                  EXISTS (SELECT 1 FROM harklight.import_checkpoints AS page
                          WHERE page.import_id=$2 AND page.family=$4)
           FROM (SELECT 1) AS seed
           LEFT JOIN harklight.import_checkpoints AS checkpoint
             ON checkpoint.import_id=$2 AND checkpoint.family=$3
           """, [facts, identity.id, family, @checkpoint]) do
      {:ok, %{rows: [[0, nil, nil, _]]}} -> :ok
      {:ok, %{rows: [[count, ordinal, digest, true]]}} when is_integer(ordinal) and ordinal > 0 ->
        verify_facts(db, bundle, manifest.data.records, count, ordinal, digest, projection)
      {:error, _} = error -> error
      _ -> {:error, :entry_view_coverage_mismatch}
    end
  end

  defp verify_facts(db, bundle, summary, count, ordinal, digest, projection) do
    initial = {%{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}, 0}

    with {:ok, {%{ordinal: ^ordinal, digest: ^digest}, ^count}} <-
           Frames.fold(Path.join(bundle, "records.frames"), summary, initial, fn
             {{:row, :messages, _}, _} = row, {checkpoint, total} ->
               with {:ok, facts} <- facts(db, row, projection),
                    :ok <- each(facts, &compare(db, &1)) do
                 {:ok, {ImportSession.advance(checkpoint, [row]), total + length(facts)}}
               end

             _, acc ->
               {:ok, acc}
           end) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :entry_view_coverage_mismatch}
    end
  end

  defp compare(db, {family, address, expected}) do
    case ImportSession.query(db,
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [family, address]) do
      {:ok, %{rows: [[^expected]]}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :entry_view_fact_mismatch}
    end
  end

  defp each(rows, operation) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case operation.(row) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
