defmodule AttentionServer.Store.PersonDeletion do
  @moduledoc false

  alias AttentionServer.{Diagnostics, LargeData, Store}
  alias AttentionServer.ClientAPI.{Idempotency, Uploads}
  import AttentionServer.Store.RecordTable, only: [run: 3, select: 3]

  @person_tables ~w(
    relay_audit relay_inbox_snapshots relay_inbox_item_pages relay_inbox_receipt_sequences
    relay_inbox_operation_receipts relay_inbox_batches relay_inbox_receipt_pages
    client_changes client_resource_revs client_change_log_meta client_resource_created
    client_rank_keys client_ranks client_rank_state client_rank_basis client_selected_ranks
    client_idempotency agent_change_log_meta agent_changes agent_item_advisory_changes
    agent_account_log_meta agent_account_changes
    harklight_app_receipts harklight_app_reply_intents harklight_api_connections
    harklight_browser_sessions harklight_browser_grants harklight_device_sessions
    harklight_native_transactions harklight_migration_roster harklight_passkeys harklight_owner_codes
    harklight_browser_push_bindings harklight_browser_push_intents client_staged_files
    harklight_importance_people harklight_importance_trace
    harklight_people harklight_person_locks harklight_company_bindings harklight_company_flows harklight_company_observations
  )

  @dependent_deletes [
    {"harklight_company_tests", "person = ?"},
    {"harklight_browser_signed_in_as",
     "hash IN (SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?1 " <>
       "UNION SELECT grant_hash FROM harklight_browser_grants WHERE person_id = ?1)"},
    {"harklight_browser_activity",
     "session_hash IN (SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?)"},
    {"harklight_browser_push_deliveries",
     "intent_id IN (SELECT id FROM harklight_browser_push_intents WHERE person_id = ?)"},
    {"harklight_browser_push_sessions",
     "session_hash IN (SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?)"},
    {"harklight_migration_grants",
     "device_id IN (SELECT device_id FROM harklight_migration_roster WHERE person_id = ?)"},
    {"harklight_passkey_challenges",
     "browser_hash IN (SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?)"},
    {"harklight_passkey_challenges",
     "native_reference IN (SELECT transaction_id FROM harklight_native_transactions WHERE person_id = ?)"},
    {"client_staged_file_owners",
     "file_id IN (SELECT file_id FROM client_staged_files WHERE person_id = ?)"},
    {"harklight_person_invitations", "invited_by = ?"}
  ]

  @cleanup_table "hosted_person_file_deletions"

  def files_before_commit(old, next) do
    uploads = Map.keys(old.uploads) -- Map.keys(next.uploads)

    blobs =
      Map.keys(LargeData.count_blob_owners(old)) -- Map.keys(LargeData.count_blob_owners(next))

    Enum.map(uploads, &{"upload", &1}) ++ Enum.map(blobs, &{"blob", &1})
  end

  def write(db, %{delete_person: %{person: person, agent_keys: keys, files: files}}) do
    deletion = deletion_key(person)

    with :ok <-
           run(
             db,
             """
             CREATE TABLE IF NOT EXISTS #{@cleanup_table} (
               deletion TEXT NOT NULL, kind TEXT NOT NULL, file_id TEXT NOT NULL,
               PRIMARY KEY (deletion, kind, file_id)
             ) WITHOUT ROWID
             """,
             []
           ),
         :ok <- queue_files(db, deletion, files),
         {:ok, tables} <- tables(db),
         :ok <- queue_staged_files(db, deletion, person, tables),
         :ok <- delete_rows(db, tables, @dependent_deletes, person),
         :ok <- delete_rows(db, tables, Enum.map(@person_tables, &{&1, "person_id = ?"}), person) do
      Enum.reduce_while(keys, :ok, fn key, :ok ->
        scope = Idempotency.agent_scope(person, key)

        case delete_rows(db, tables, [{"client_idempotency", "person_id = ?"}], scope) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  def write(_db, _audit), do: :ok

  # Only an already committed deletion contributes paths. A retry can finish
  # these unlinks even if the account row or the Relay process is already gone.
  def cleanup(%Store{db: db} = store, person) do
    with {:ok, tables} <- tables(db),
         :ok <- cleanup_files(store, deletion_key(person), tables) do
      :ok
    else
      {:error, reason} ->
        Diagnostics.failure(:server_storage, :upload_delete, reason, :unavailable)
        {:error, :storage_unavailable}
    end
  end

  defp cleanup_files(store, deletion, tables) do
    if MapSet.member?(tables, @cleanup_table) do
      with {:ok, files} <-
             select(store.db, "SELECT kind, file_id FROM #{@cleanup_table} WHERE deletion = ?", [
               deletion
             ]) do
        Enum.reduce_while(files, :ok, fn [kind, id], :ok ->
          with :ok <- unlink(store, kind, id),
               :ok <-
                 run(
                   store.db,
                   "DELETE FROM #{@cleanup_table} WHERE deletion = ? AND kind = ? AND file_id = ?",
                   [deletion, kind, id]
                 ) do
            {:cont, :ok}
          else
            error -> {:halt, error}
          end
        end)
      end
    else
      :ok
    end
  end

  defp deletion_key(person), do: :sha256 |> :crypto.hash(person) |> Base.encode16(case: :lower)

  defp unlink(store, "blob", id) do
    if Map.has_key?(LargeData.count_blob_owners(store.engine), id),
      do: :ok,
      else: LargeData.delete_released(store.upload_dir, [id], %{})
  end

  defp unlink(store, kind, id) do
    path =
      if kind == "staged",
        do: Uploads.staged_path(store, id),
        else: Path.join(store.upload_dir, id)

    case File.rm(path) do
      result when result in [:ok, {:error, :enoent}] -> :ok
      error -> error
    end
  end

  defp tables(db) do
    with {:ok, rows} <- select(db, "SELECT name FROM sqlite_schema WHERE type = 'table'", []) do
      {:ok, MapSet.new(rows, &hd/1)}
    end
  end

  defp queue_staged_files(db, deletion, person, tables) do
    if MapSet.member?(tables, "client_staged_files") do
      run(
        db,
        """
        INSERT OR IGNORE INTO #{@cleanup_table} (deletion, kind, file_id)
        SELECT ?, 'staged', file_id FROM client_staged_files WHERE person_id = ?
        """,
        [deletion, person]
      )
    else
      :ok
    end
  end

  defp queue_files(db, deletion, files) do
    Enum.reduce_while(files, :ok, fn {kind, id}, :ok ->
      case run(
             db,
             "INSERT OR IGNORE INTO #{@cleanup_table} (deletion, kind, file_id) VALUES (?, ?, ?)",
             [deletion, kind, id]
           ) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp delete_rows(db, tables, deletes, person) do
    Enum.reduce_while(deletes, :ok, fn {table, where}, :ok ->
      result =
        if MapSet.member?(tables, table),
          do: run(db, "DELETE FROM #{table} WHERE #{where}", [person]),
          else: :ok

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
