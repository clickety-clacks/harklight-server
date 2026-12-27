defmodule AttentionServer.Store.KeyedTransaction do
  @moduledoc false

  alias AttentionServer.{
    AgentChangeLog,
    BrowserAuth,
    ChangeLog,
    DeviceMigration,
    NativeSignIn,
    SharedMessages,
    Store
  }

  alias AttentionServer.ClientAPI.{GroupRoutes, Idempotency, SharedChat}
  alias AttentionServer.Store.{AuthSchema, DerivedIndex, Persistence, RecordTable}
  import RecordTable, only: [run: 3]

  # The ordinary FORMAT32 commit hands its worker just the encoded record
  # changes and the SQL side effects. Receipt projection and auth activation
  # may still need an Engine. Keep those inputs out of other transactions.
  def prepare(store, next, prepared, derived, log, audit, browser_push \\ []) do
    receipt? = projects_receipt?(audit)

    %{
      db: store.db,
      version: store.version,
      records: prepared.records,
      deleted_paths: prepared.delete_paths,
      references: prepared.reference_rows,
      derived: derived,
      log: log,
      audit: audit,
      browser_push: browser_push,
      change_log?: store.change_log,
      shared_receipt: prepare_shared_receipt(next, audit),
      receipt_store: if(receipt?, do: store),
      receipt_engine: if(receipt?, do: next),
      auth_engine: if(is_map_key(audit, :auth_activation), do: prepared.engine),
      app_store:
        if(is_map_key(audit, :app_receipt_capture), do: %{store | engine: prepared.engine})
    }
  end

  defp projects_receipt?(audit), do: shared_chat_receipt?(audit) or is_map_key(audit, :group_receipt)

  defp shared_chat_receipt?(audit), do: match?(%{key: key} when is_binary(key), audit[:shared_chat])

  # The worker is a separate process, so everything it is handed is copied into
  # it. A store, an Engine or the app receipt's capture of the caller's state
  # is the whole Relay heap, copied once per commit. Those inputs stay here:
  # the worker asks for each step that reads them when its transaction reaches
  # it, and this process runs the step on the same connection.
  @engine_inputs [:receipt_store, :receipt_engine, :auth_engine, :app_store]

  def commit(%{db: db, version: version, records: records, audit: audit} = transaction) do
    worker =
      transaction
      |> Map.drop(@engine_inputs)
      |> Map.put(:audit, Map.delete(audit, :app_receipt_capture))
      |> Map.put(:engine_steps, engine_steps(audit))

    Persistence.run(
      fn ask ->
        result =
          RecordTable.commit(db, version, records, fn db, generation ->
            write(db, generation, worker, ask)
          end)

        if match?({:ok, _}, result) do
          :telemetry.execute(
            [:harklight, :store, :commit, :committed],
            %{generation: version + 1},
            %{}
          )
        end

        result
      end,
      &engine_step(&1, transaction)
    )
  end

  defp engine_steps(audit) do
    [
      auth_activation: is_map_key(audit, :auth_activation),
      shared_chat_receipt: shared_chat_receipt?(audit),
      group_receipt: is_map_key(audit, :group_receipt),
      app_receipt: is_map_key(audit, :app_receipt_capture)
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Keyword.keys()
  end

  defp engine_step({:auth_activation, _generation}, %{db: db, auth_engine: engine, audit: audit}),
    do: write_auth_activation(db, engine, audit)

  defp engine_step({:shared_chat_receipt, _generation}, transaction),
    do: write_shared_chat_receipt(transaction.receipt_store, transaction.receipt_engine, transaction.audit)

  defp engine_step({:group_receipt, _generation}, transaction),
    do: write_group_receipt(transaction.receipt_store, transaction.receipt_engine, transaction.audit)

  defp engine_step({:app_receipt, generation}, transaction),
    do: write_app_receipt(transaction.audit, transaction.app_store, generation)

  defp write(db, generation, transaction, ask) do
    %{audit: audit, engine_steps: steps} = transaction
    held = fn step -> if step in steps, do: ask.({step, generation}), else: :ok end

    with :ok <- AttentionServer.BrowserPush.Intents.write(db, transaction.browser_push),
         :ok <- DerivedIndex.write(db, transaction.derived),
         :ok <- write_reference_delta(db, transaction.deleted_paths, transaction.references),
         :ok <- write_audit(db, audit),
         :ok <- held.(:auth_activation),
         :ok <- write_auth_changes(db, audit),
         :ok <- AttentionServer.ActivityLog.write_audit(db, audit),
         {:ok, heads, agent_heads} <- append_change_logs(db, transaction.log, generation),
         :ok <- write_shared_receipt(db, transaction.change_log?, transaction.shared_receipt),
         :ok <- held.(:shared_chat_receipt),
         :ok <- write_progress_dismissal_receipt(db, audit),
         :ok <- held.(:group_receipt),
         :ok <- DerivedIndex.advance(db, generation),
         :ok <- AttentionServer.Store.PersonDeletion.write(db, audit),
         :ok <- AttentionServer.ImportanceFeedback.write(db, audit),
         :ok <- held.(:app_receipt) do
      {:ok, {heads, agent_heads}}
    end
  end

  defp write_reference_delta(db, deleted_paths, reference_rows) do
    with :ok <-
           each_ok(deleted_paths, fn path ->
             run(db, "DELETE FROM relay_large_data_refs WHERE path = ?", [{:blob, path}])
           end) do
      each_ok(reference_rows, fn
        [path, marker, id, size, sha256] ->
          run(
            db,
            "INSERT INTO relay_large_data_refs (path, marker, id, size, sha256) VALUES (?, ?, ?, ?, ?)",
            [{:blob, path}, marker, id, size, sha256]
          )

        _row ->
          {:error, :invalid_large_data_reference}
      end)
    end
  end

  defp each_ok(rows, write) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case write.(row) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp write_group_receipt(store, engine, %{group_receipt: receipt}),
    do: GroupRoutes.save_receipt(store, engine, receipt)

  defp write_group_receipt(_store, _engine, _audit), do: :ok

  defp write_shared_chat_receipt(store, engine, %{shared_chat: %{key: key} = chat})
       when is_binary(key) do
    with {:ok, wire} <- SharedChat.result(store, engine, chat) do
      Idempotency.save(store, chat.receipt_scope, key, chat.digest, 200, wire)
    end
  end

  defp write_shared_chat_receipt(_store, _engine, _audit), do: :ok

  @doc false
  # Bulk dismissal rows carry no Idempotency-Key.
  def write_progress_dismissal_receipt(_db, %{progress_dismissal: {_, nil, _, _, _}}), do: :ok

  def write_progress_dismissal_receipt(db, %{progress_dismissal: {person, key, digest, body, _}}) do
    Idempotency.save_in_transaction(db, person, key, digest, 200, body)
  end

  def write_progress_dismissal_receipt(_db, _audit), do: :ok

  defp prepare_shared_receipt(engine, %{
         shared_send_receipt: {{_, _} = scope, key, digest, id, outcomes}
       }) do
    shared_receipt(engine, scope, key, digest, id, %{"recipients" => outcomes})
  end

  defp prepare_shared_receipt(engine, %{
         shared_mutation_receipt: {{_, _} = scope, key, digest, id}
       })
       when not is_nil(key) do
    shared_receipt(engine, scope, key, digest, id, %{})
  end

  defp prepare_shared_receipt(_engine, _audit), do: nil

  defp shared_receipt(engine, {_, _} = scope, key, digest, id, fields) do
    record = Map.fetch!(engine.shared_messages, id)
    message = SharedMessages.sender_message(engine, record, nil)
    %{scope: scope, key: key, digest: digest, id: id, message: message, fields: fields}
  end

  defp write_shared_receipt(_db, _change_log?, nil), do: :ok

  # The transaction supplies the two positions after appending the log. The
  # rest of the receipt was projected from the proposed facts on the caller.
  defp write_shared_receipt(db, change_log?, %{scope: {person, origin} = scope} = receipt) do
    store = %Store{db: db, change_log: change_log?}

    with {:ok, head} <- AgentChangeLog.head(store, scope),
         {:ok, rev} <- AgentChangeLog.rev(store, scope, {:shared_message, receipt.id}) do
      body =
        Map.merge(receipt.fields, %{
          "rev" => head,
          "message" => %{receipt.message | "rev" => rev}
        })

      Idempotency.save(
        store,
        Idempotency.agent_scope(person, origin),
        receipt.key,
        receipt.digest,
        200,
        body
      )
    end
  end

  defp write_auth_activation(db, engine, %{auth_activation: devices}) do
    with {:ok, %{} = _schema} <- AuthSchema.initialize_in_transaction(db, engine, devices),
         do: :ok
  end

  defp write_auth_activation(_db, _engine, _audit), do: :ok

  defp write_app_receipt(%{app_receipt_capture: capture}, store, generation),
    do: capture.(%{store | version: generation})

  defp write_app_receipt(_audit, _store, _generation), do: :ok

  def write_auth_changes(db, %{
        person: person,
        actor: owner,
        browser_session: {hash, revision, issuer, now}
      }),
      do: BrowserAuth.add_session(db, hash, person, owner, revision, issuer, now)

  def write_auth_changes(db, %{native_redemption: redemption}),
    do: NativeSignIn.commit_redemption(db, redemption)

  def write_auth_changes(db, %{person: person, auth_device_removal: device}) do
    with :ok <- NativeSignIn.remove_device_sessions(db, person, device),
         do: DeviceMigration.set_phase(db, device, "removed")
  end

  # Side-table rows about a person, in the commit that creates or locks them.
  def write_auth_changes(db, %{person_rows: write}) when is_function(write, 1),
    do: write.(db)

  def write_auth_changes(_db, _audit), do: :ok

  def write_audit(db, audit) do
    run(db, "INSERT INTO relay_audit (person_id, actor_id, action, at_ms) VALUES (?, ?, ?, ?)", [
      audit.person,
      audit.actor,
      audit.action,
      AttentionServer.Clock.now_ms()
    ])
  end

  def append_change_logs(_db, nil, _version), do: {:ok, %{}, %{}}

  def append_change_logs(db, log, version) do
    with {:ok, heads} <-
           ChangeLog.append(db, log.pending, log.seeded, version, log.created),
         {:ok, agent_heads} <-
           AgentChangeLog.append(db, log.agent_pending, version) do
      {:ok, heads, agent_heads}
    end
  end
end
