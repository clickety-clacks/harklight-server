defmodule AttentionServer.Repository.Postgres.Transaction do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Repo, Schema}

  @max_attempts 3
  @rollback_codes [:deadlock_detected, :serialization_failure]
  @timeout 5_000
  @sql_opts [timeout: @timeout, log: false]

  # Schema inspection is read-only. The installer and explicit migrations
  # own DDL independently of application startup.
  def verify_schema(query \\ &query/2) do
    version = Schema.version()

    case query.("SELECT max(version) FROM harklight.schema_migrations", []) do
      {:ok, %{rows: [[^version]]}} -> :ok
      {:ok, _} -> {:error, :unsupported_schema}
      {:error, _} -> {:error, :schema_unavailable}
    end
  end

  def verify_ready do
    with :ok <- verify_schema(),
         :ok <- require_active() do
      :ok
    else
      {:error, reason} when reason in [:schema_unavailable, :unsupported_schema] ->
        {:error, reason}

      _ ->
        {:error, :postgres_not_active}
    end
  end

  def require_active do
    case query(
           """
           SELECT EXISTS (SELECT 1 FROM harklight.import_state WHERE phase = 'active')
              AND EXISTS (SELECT 1 FROM harklight.server_identity)
           """,
           []
         ) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, :postgres_not_active}
      _ -> {:error, :storage_unavailable}
    end
  end

  @doc """
  Runs replayable database work on the primary with the supplied stream locks.

  Allocate operation identity and other request inputs before building the
  callback. It may run more than once. It may read and change the checked-out
  database, including writing durable job intents. Dispatch notifications,
  providers, and other external effects only after this function returns a
  committed success.
  """
  def run(streams, write) when is_function(write, 1) do
    if Repo.in_transaction?() do
      {:error, :nested_transaction}
    else
      run_attempts(Map.new(streams, &{&1, 0}), write, 1)
    end
  end

  @doc "Reads related facts in one primary snapshot when they need separate indexed queries."
  def snapshot(read) when is_function(read, 0) do
    run([], fn _ ->
      with {:ok, _} <- query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", []) do
        read.()
      end
    end)
  end

  # Retry only errors where PostgreSQL guarantees rollback. A dropped
  # connection during COMMIT is ambiguous and must reach the caller so it
  # can replay the original operation identity through the receipt lookup.
  defp run_attempts(streams, write, attempt) do
    case run_once(streams, write) do
      {:error, %Postgrex.Error{postgres: %{code: code}}}
      when code in @rollback_codes and attempt < @max_attempts ->
        Process.sleep(10 * attempt)
        run_attempts(streams, write, attempt + 1)

      {:error, %Postgrex.Error{postgres: %{code: code}}} when code in @rollback_codes ->
        {:error, :storage_unavailable}

      result ->
        result
    end
  end

  defp run_once(streams, write) do
    Repo.transaction(
      fn ->
        with {:ok, _} <- query("SET LOCAL lock_timeout = '2s'", []),
             {:ok, _} <- query("SET LOCAL statement_timeout = '4s'", []),
             {:ok, heads} <- lock_streams(streams),
             {:ok, result} <- write.(heads) do
          result
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      @sql_opts
    )
  rescue
    _error in DBConnection.ConnectionError ->
      {:error, :storage_unavailable}

    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in @rollback_codes -> {:error, error}
        _ -> reraise error, __STACKTRACE__
      end
  end

  def lock_stream({person, origin}, seed) when is_integer(seed) and seed >= 0 do
    if Repo.in_transaction?(),
      do: lock_head(person, origin, seed),
      else: {:error, :transaction_required}
  end

  # Call before acquiring any stream lock when the scope is discovered inside
  # an existing transaction. Each scope appears once, with its initial seed.
  def lock_streams(seeds) when is_map(seeds) do
    seeds
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {scope, seed}, {:ok, heads} ->
      case lock_stream(scope, seed) do
        {:ok, head} -> {:cont, {:ok, Map.put(heads, scope, head)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp lock_head(person, origin, seed) do
    with {:ok, _} <-
           query(
             """
             INSERT INTO harklight.stream_heads (person_id, origin_key, head, floor, seed_revision)
             VALUES ($1, $2, $3, $3, $3) ON CONFLICT DO NOTHING
             """,
             [person, origin, seed]
           ),
         {:ok, %{rows: [[head]]}} <-
           query(
             """
             SELECT head FROM harklight.stream_heads
             WHERE person_id = $1 AND origin_key = $2 FOR UPDATE
             """,
             [person, origin]
           ) do
      {:ok, head}
    end
  end

  # Append at most one batch per named stream per transaction. A caller
  # reusing a stale head gets an error and rolls back rather than rewinding it.
  def append(heads, {person, origin} = scope, changes)
      when is_list(changes) do
    with true <- Repo.in_transaction?(),
         {:ok, previous_head} <- Map.fetch(heads, scope),
         {:ok, head} <- append_rows(person, origin, previous_head, changes),
         {:ok, %{num_rows: 1}} <-
           query(
             """
             UPDATE harklight.stream_heads SET head = $4
             WHERE person_id = $1 AND origin_key = $2 AND head = $3
             """,
             [person, origin, previous_head, head]
           ) do
      {:ok, head}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_stream_head}
    end
  end

  defp append_rows(person, origin, head, changes) do
    Enum.reduce_while(changes, {:ok, head}, fn change, {:ok, previous} ->
      revision = previous + 1

      case append_row(person, origin, revision, change) do
        :ok -> {:cont, {:ok, revision}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp append_row(person, origin, revision, change) do
    revision_kind = if origin == "" and change.kind == "item_removed", do: "item", else: change.kind

    # The stream lock makes the old and new revisions distinct. The delete
    # reads the previous resource revision from this statement's snapshot.
    with {:ok, _} <-
           query(
             """
             WITH removed AS (
               DELETE FROM harklight.stream_changes AS changes
               USING harklight.stream_resource_revisions AS resources
               WHERE resources.person_id = $1 AND resources.origin_key = $2
                 AND resources.resource_kind = $8 AND resources.resource_id = $4
                 AND changes.person_id = resources.person_id
                 AND changes.origin_key = resources.origin_key
                 AND changes.revision = resources.revision
             ), appended AS (
               INSERT INTO harklight.stream_changes
                 (person_id, origin_key, resource_kind, resource_id, revision,
                  session_handle, created_at_ms)
               VALUES ($1, $2, $3, $4, $5, $6, $7)
             )
             INSERT INTO harklight.stream_resource_revisions
               (person_id, origin_key, resource_kind, resource_id, revision, first_seen_at_ms)
             VALUES ($1, $2, $8, $4, $5, $9)
             ON CONFLICT (person_id, origin_key, resource_kind, resource_id)
             DO UPDATE SET revision = excluded.revision
             """,
             [
               person,
               origin,
               change.kind,
               change.resource_id,
               revision,
               change.session_handle,
               change.created_at_ms,
               revision_kind,
               change.first_seen_at_ms
             ]
           ) do
      :ok
    end
  end

  # Ecto resolves the same process-local repo for query and transaction.
  def query(sql, params), do: Repo.query(sql, params, @sql_opts)
end
