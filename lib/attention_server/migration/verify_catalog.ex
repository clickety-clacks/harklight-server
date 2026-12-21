defmodule AttentionServer.Migration.VerifyCatalog do
  @moduledoc false
  alias AttentionServer.Migration.{AdvisoryPositions, Bundle, ImportEntryViews, ImportInboxCounts, ImportInboxRanks, ImportSession, ImportStatus, SourceSchema, SourceTables}
  alias AttentionServer.Repository.Postgres.{EntryViews, InboxCounts, Schema, SharedCounts}

  # Coverage boundary for the final report, not a replacement for field/byte
  # comparisons. Unknown relations/families require an explicit disposition.
  @tables ~w(advisory_feed_entries advisory_feed_receipts allocation_highs answers auth_sessions
    baseline_snapshot_items baseline_snapshots compatibility_facts conversation_entries conversation_entry_uploads
    conversations group_invitations group_members groups handoff_receipts
    hosted_accounts import_checkpoints import_state jobs large_text_chunks
    large_texts message_recipients message_revisions message_uploads messages
    operation_receipts organization_members organizations origin_delivery_acks origin_feed_entries
    origin_sessions people principals read_positions schema_migrations
    sender_grants server_identity stream_changes stream_heads stream_resource_revisions
    upload_chunks uploads)
  @derived ~w(device_subscription_heads device_subscription_senders ordinary_revision_files
    ordinary_item_files ordinary_item_availability shared_read_access shared_revision_scope shared_revision_files)
  @empty ~w(handoff_receipts jobs baseline_snapshots baseline_snapshot_items)

  def run(db, identity, bundle) do
    with {:ok, manifest, summary} <- Bundle.verify(bundle),
         true <- identity.source == Base.decode16!(summary.sha256, case: :lower),
         {:ok, %{"phase" => phase}} when phase in ["loading", "validated"] <- ImportStatus.read(db, identity),
         :ok <- relations(db),
         :ok <- versions(db),
         :ok <- families(db),
         :ok <- SharedCounts.verify_staged(&ImportSession.query(db, &1, &2)),
         :ok <- empty_serve_publication(db),
         {:ok, counts} <- table_counts(db),
         true <- Enum.all?(@empty, &(Map.fetch!(counts, &1) == 0)),
         {:ok, ^manifest, ^summary} <- Bundle.verify(bundle) do
      {:ok, %{tables: counts, source_sha256: summary.sha256}}
    else
      false -> {:error, :catalog_identity_or_empty_table_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :catalog_import_not_staged}
    end
  end

  defp relations(db) do
    expected = Enum.map(Enum.sort(["serve_publication" | @tables]), &[&1, "r"])
    case ImportSession.query(db, """
      SELECT c.relname::text,c.relkind::text FROM pg_class c
      JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='harklight' AND c.relkind IN ('r','p','v','m','f')
      ORDER BY c.relname
      """, []) do
      {:ok, %{rows: ^expected}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :catalog_relation_coverage_mismatch}
    end
  end

  # This lifecycle receipt belongs to activation, outside the sealed v1 counts.
  defp empty_serve_publication(db) do
    case ImportSession.query(db, "SELECT 1 FROM harklight.serve_publication LIMIT 1", []) do
      {:ok, %{rows: []}} -> :ok
      {:ok, _} -> {:error, :catalog_serve_publication_present}
      {:error, _} = error -> error
    end
  end

  defp versions(db) do
    expected = Enum.map(1..Schema.version(), &[&1])
    case ImportSession.query(db, "SELECT version FROM harklight.schema_migrations ORDER BY version", []) do
      {:ok, %{rows: ^expected}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :catalog_schema_version_mismatch}
    end
  end

  defp families(db) do
    fields = SourceSchema.record_families() |> Map.values() |> List.flatten() |> Enum.map(&Atom.to_string/1)
    tables = for {table, _} <- SourceSchema.tables(), match?({:durable, _}, SourceTables.disposition(table)), do: table
    derived = ["origin_feeds", "advisory_feeds" | @derived]
    allowed = Enum.uniq(fields ++ tables ++ derived ++ extension_fact_families())
    # Dynamic path families are closed field-by-field and by total reference
    # count in VerifyLargeText. This check only admits their exact naming form.
    case ImportSession.query(db, """
      SELECT 1 FROM harklight.compatibility_facts
      WHERE NOT (family=ANY($1::text[])) AND family !~ '^large-text-paths/[0-9a-f]{64}$'
      LIMIT 1
      """, [allowed]) do
      {:ok, %{rows: []}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :catalog_fact_family_uncovered}
    end
  end

  defp table_counts(db) do
    Enum.reduce_while(@tables, {:ok, %{}}, fn table, {:ok, counts} ->
      case table_count(db, table) do
        {:ok, %{rows: [[count]]}} -> {:cont, {:ok, Map.put(counts, table, count)}}
        error -> {:halt, error}
      end
    end)
  end

  # The exact extension families have their own source comparison. Keep them
  # out of the immutable v1 totals so the same source retains the same digest.
  defp table_count(db, "compatibility_facts"),
    do: ImportSession.query(db,
      "SELECT count(*) FROM harklight.compatibility_facts WHERE NOT (family=ANY($1::text[]))",
      [extension_fact_families()])

  defp table_count(db, "import_checkpoints"),
    do: ImportSession.query(db,
      "SELECT count(*) FROM harklight.import_checkpoints WHERE NOT (family=ANY($1::text[]))",
      [[ImportEntryViews.checkpoint_family(), ImportEntryViews.feed_checkpoint_family(), ImportInboxCounts.checkpoint_family() |
        ImportInboxRanks.checkpoint_families() ++ AdvisoryPositions.checkpoint_families()]])

  defp table_count(db, table), do: ImportSession.query(db, "SELECT count(*) FROM harklight." <> table, [])

  defp extension_fact_families,
    do: AdvisoryPositions.fact_families() ++ EntryViews.families() ++
      [EntryViews.feed_family(), InboxCounts.family(), SharedCounts.family() | ImportInboxRanks.fact_families()]
end
