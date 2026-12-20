defmodule AttentionServer.StorageAccounts do
  @moduledoc """
  Hosted's versioned storage projection and the SQLite byte ledger.

  The ledger contains identifiers, attribution and sizes only. Reference changes
  join the record transaction; staging reservations join the staging transaction.
  Neither accounting nor reopening a snapshot authorizes deleting object bytes.
  """
  alias AttentionServer.{Clock, JSON}
  alias AttentionServer.Store.{RecordCodec, RecordTable}
  import RecordTable, only: [run: 3, select: 3]
  alias Exqlite.Sqlite3

  @schema """
  CREATE TABLE IF NOT EXISTS storage_accounts (
    account_ref TEXT PRIMARY KEY, version INTEGER NOT NULL, allowance_bytes INTEGER,
    body TEXT NOT NULL, billing_url TEXT
  );
  CREATE TABLE IF NOT EXISTS storage_account_people (
    person_id TEXT PRIMARY KEY, account_ref TEXT NOT NULL, billing INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS storage_objects (
    id TEXT PRIMARY KEY, person_id TEXT NOT NULL, payer TEXT, size INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS storage_objects_payer ON storage_objects(payer);
  CREATE TABLE IF NOT EXISTS storage_object_refs (
    source BLOB NOT NULL, id TEXT NOT NULL, PRIMARY KEY(source, id)
  ) WITHOUT ROWID;
  CREATE INDEX IF NOT EXISTS storage_object_refs_id ON storage_object_refs(id);
  CREATE TABLE IF NOT EXISTS storage_reservations (id TEXT PRIMARY KEY, expires_ms INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS storage_upload_objects (upload_id TEXT PRIMARY KEY, object_id TEXT NOT NULL);
  CREATE TABLE IF NOT EXISTS storage_person_claims (person_id TEXT PRIMARY KEY, version INTEGER NOT NULL);
  INSERT OR IGNORE INTO storage_person_claims(person_id,version)
    SELECT p.person_id,a.version FROM storage_account_people p
      JOIN storage_accounts a ON a.account_ref=p.account_ref;
  """

  def enabled?, do: Application.get_env(:attention_server, :task_files, false) == true

  def handle_call({operation, ref, body}, _from, %{store: store} = state) do
    result =
      if enabled?() and store.mode == :keyed do
        case operation do
          :put -> put(store, ref, body)
          :get -> get(store.db, ref)
        end
      else
        {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp ensure(db) do
    with :ok <- Sqlite3.execute(db, "SAVEPOINT storage_accounts_schema"),
         :ok <- Sqlite3.execute(db, @schema),
         :ok <- Sqlite3.execute(db, "RELEASE storage_accounts_schema") do
      :ok
    else
      error ->
        _ = Sqlite3.execute(db, "ROLLBACK TO storage_accounts_schema")
        _ = Sqlite3.execute(db, "RELEASE storage_accounts_schema")
        error
    end
  end

  defp active?(db) do
    match?(
      {:ok, [[1]]},
      select(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='storage_accounts'", [])
    )
  end

  def put(store, ref, body) do
    with {:ok, attrs} <- validate(ref, body),
         :ok <- ensure(store.db) do
      RecordTable.transaction(store.db, fn ->
        with :ok <- version(store.db, ref, attrs),
             :ok <- known_people(store.engine, attrs.people),
             :ok <- replace_people(store.db, ref, attrs),
             :ok <-
               run(
                 store.db,
                 "INSERT INTO storage_accounts VALUES (?, ?, ?, ?, ?) ON CONFLICT(account_ref) DO UPDATE SET version=excluded.version, allowance_bytes=excluded.allowance_bytes, body=excluded.body, billing_url=excluded.billing_url",
                 [ref, attrs.version, attrs.allowance, attrs.canonical, attrs.url]
               ),
             :ok <- seed(store),
             :ok <-
               run(
                 store.db,
                 "UPDATE storage_objects SET payer=(SELECT account_ref FROM storage_account_people WHERE person_id=storage_objects.person_id) WHERE payer IS NULL",
                 []
               ),
             {:ok, result} <- get(store.db, ref) do
          {:ok, result}
        end
      end)
      |> case do
        {:error, :projection_replay} -> get(store.db, ref)
        result -> result
      end
    end
  end

  def get(db, ref) do
    with :ok <- ensure(db),
         {:ok, rows} <-
           select(
             db,
             "SELECT version, allowance_bytes FROM storage_accounts WHERE account_ref=?",
             [ref]
           ) do
      case rows do
        [[version, allowance]] ->
          with {:ok, used, reserved} <- usage(db, ref) do
            {:ok,
             %{
               "account_ref" => ref,
               "version" => version,
               "allowance_bytes" => allowance,
               "used_bytes" => used,
               "reserved_bytes" => reserved
             }}
          end

        [] ->
          {:error, :unknown_storage_account}
      end
    end
  end

  defp validate(
         ref,
         %{"version" => version, "allowance_bytes" => allowance, "person_ids" => people} = body
       )
       when is_binary(ref) and ref != "" and is_integer(version) and version >= 1 and
              is_list(people) do
    billing = Map.get(body, "billing_person_ids", [])
    url = Map.get(body, "billing_url")

    if (is_nil(allowance) or (is_integer(allowance) and allowance >= 0)) and
         Enum.all?(people, &is_binary/1) and is_list(billing) and
         Enum.all?(billing, &(&1 in people)) and (is_nil(url) or is_binary(url)) and
         Enum.all?(
           Map.keys(body),
           &(&1 in ~w(version allowance_bytes person_ids billing_person_ids billing_url))
         ) do
      people = Enum.sort(Enum.uniq(people))
      billing = Enum.sort(Enum.uniq(billing))

      canonical =
        JSON.encode!(%{
          "version" => version,
          "allowance_bytes" => allowance,
          "person_ids" => people,
          "billing_person_ids" => billing,
          "billing_url" => url
        })

      {:ok,
       %{
         version: version,
         allowance: allowance,
         people: people,
         billing: billing,
         url: url,
         canonical: canonical
       }}
    else
      {:error, :invalid_request}
    end
  end

  defp validate(_, _), do: {:error, :invalid_request}

  defp known_people(engine, people) do
    case Enum.find(people, &(not Map.has_key?(engine.persons, &1))) do
      nil -> :ok
      person -> {:error, {:unknown_person, person}}
    end
  end

  defp version(db, ref, attrs) do
    with {:ok, rows} <-
           select(db, "SELECT version, body FROM storage_accounts WHERE account_ref=?", [ref]) do
      case rows do
        [] ->
          :ok

        [[v, _]] when v > attrs.version ->
          {:error, :stale_version}

        [[v, body]] when v == attrs.version and body != attrs.canonical ->
          {:error, :version_conflict}

        [[v, _]] when v == attrs.version ->
          {:error, :projection_replay}

        _ ->
          :ok
      end
    end
  end

  defp replace_people(db, ref, attrs) do
    people = MapSet.new(attrs.people)

    with {:ok, current} <-
           select(db, "SELECT person_id FROM storage_account_people WHERE account_ref=?", [ref]),
         :ok <-
           each(current, fn [person] ->
             if MapSet.member?(people, person),
               do: :ok,
               else:
                 run(
                   db,
                   "DELETE FROM storage_account_people WHERE person_id=? AND account_ref=?",
                   [person, ref]
                 )
           end) do
      each(attrs.people, fn person ->
        with :ok <-
               run(
                 db,
                 """
                 INSERT INTO storage_person_claims(person_id,version) VALUES (?, ?)
                 ON CONFLICT(person_id) DO UPDATE SET version=excluded.version
                   WHERE excluded.version > storage_person_claims.version
                 """,
                 [person, attrs.version]
               ),
             {:ok, claimed} <- Sqlite3.changes(db) do
          if claimed == 1 do
            run(
              db,
              "INSERT INTO storage_account_people VALUES (?, ?, ?) ON CONFLICT(person_id) DO UPDATE SET account_ref=excluded.account_ref, billing=excluded.billing",
              [person, ref, if(person in attrs.billing, do: 1, else: 0)]
            )
          else
            :ok
          end
        end
      end)
    end
  end

  # Rare projection/backfill, never a whole-Engine scan in a routine write.
  defp seed(store) do
    sources =
      for field <- [:uploads, :messages, :conversation_events, :shared_messages, :shared_entries],
          {key, value} <- Map.fetch!(store.engine, field),
          do: {{:row, field, key}, value}

    changes = Enum.map(sources, fn {address, value} -> {address, files(address, value)} end)

    with {:ok, changes} <- normalize_changes(store.db, changes),
         :ok <- each(changes, fn {address, files} -> write_source(store.db, address, files) end),
         {:ok, staged} <- staged_rows(store.db) do
      each(staged, fn [id, person, size, at] ->
        reserve(store.db, id, person, size, at + 30 * 24 * 60 * 60 * 1000, false)
      end)
    end
  end

  defp staged_rows(db) do
    case select(
           db,
           "SELECT 1 FROM sqlite_master WHERE type='table' AND name='client_staged_files'",
           []
         ) do
      {:ok, []} ->
        {:ok, []}

      {:ok, _} ->
        select(db, "SELECT file_id, person_id, size, at_ms FROM client_staged_files", [])

      error ->
        error
    end
  end

  def changes(engine, addresses) do
    for address <- addresses, relevant?(address) do
      selected =
        case RecordCodec.lookup(engine, address) do
          {:ok, value} -> files(address, value)
          :error -> []
        end

      {address, selected}
    end
  end

  # Called inside the record transaction, before receipts or publication.
  def write(db, changes, person) do
    if active?(db) do
      with :ok <- ensure(db),
           {:ok, changes} <- normalize_changes(db, changes),
           {:ok, before} <- totals(db, changes),
           :ok <- each(changes, fn {source, files} -> write_source(db, source, files) end),
           :ok <- enforce_increases(db, before, changes, person) do
        :ok
      end
    else
      :ok
    end
  end

  def reserve(db, id, person, size, expires, enforce? \\ true) do
    if active?(db) do
      changes = [{nil, [{id, person, size}]}]

      with {:ok, before} <- if(enforce?, do: totals(db, changes), else: {:ok, %{}}),
           :ok <- object(db, id, person, size),
           :ok <-
             run(
               db,
               "INSERT INTO storage_reservations VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET expires_ms=excluded.expires_ms",
               [id, expires]
             ),
           :ok <-
             if(enforce?,
               do: enforce_increases(db, before, [{nil, [{id, person, size}]}], person),
               else: :ok
             ) do
        :ok
      end
    else
      :ok
    end
  end

  def release_reservation(db, id) do
    if active?(db), do: run(db, "DELETE FROM storage_reservations WHERE id=?", [id]), else: :ok
  end

  # Sender deletion deliberately removes staged_file_id from upload metadata.
  # Preserve the logical byte identity in the ledger, independently of that
  # field, so anonymization cannot move or erase the retained payer charge.
  defp normalize_changes(db, changes) do
    Enum.reduce_while(changes, {:ok, []}, fn
      {{:row, :uploads, upload} = source, [{candidate, person, size}]}, {:ok, acc} ->
        with {:ok, [[logical]]} <-
               select(
                 db,
                 """
                 SELECT COALESCE((SELECT object_id FROM storage_upload_objects WHERE upload_id=?1),
                   (SELECT id FROM storage_object_refs WHERE source=?2 LIMIT 1), ?3)
                 """,
                 [upload, {:blob, RecordCodec.encode_key(source)}, candidate]
               ),
             :ok <-
               run(db, "INSERT OR IGNORE INTO storage_upload_objects VALUES (?, ?)", [
                 upload,
                 logical
               ]) do
          {:cont, {:ok, [{source, [{logical, person, size}]} | acc]}}
        else
          error -> {:halt, error}
        end

      change, {:ok, acc} ->
        {:cont, {:ok, [change | acc]}}
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end

  defp write_source(db, source, files) do
    encoded = {:blob, RecordCodec.encode_key(source)}

    with :ok <- run(db, "DELETE FROM storage_object_refs WHERE source=?", [encoded]) do
      each(files, fn {id, person, size} ->
        with :ok <- object(db, id, person, size) do
          run(db, "INSERT OR IGNORE INTO storage_object_refs VALUES (?, ?)", [encoded, id])
        end
      end)
    end
  end

  defp object(db, id, person, size) do
    run(
      db,
      "INSERT OR IGNORE INTO storage_objects(id,person_id,payer,size) VALUES (?, ?, (SELECT account_ref FROM storage_account_people WHERE person_id=?), ?)",
      [id, person, person, size]
    )
  end

  # Restrict admission work to payers affected by these record deltas. Existing
  # objects retain their payer even when the person's projection has moved.
  defp totals(db, changes) do
    Enum.reduce_while(changes, {:ok, MapSet.new(), %{}}, fn {source, files}, {:ok, refs, fresh} ->
      old =
        if source do
          select(
            db,
            "SELECT DISTINCT o.payer FROM storage_object_refs r JOIN storage_objects o ON o.id=r.id WHERE r.source=? AND o.payer IS NOT NULL",
            [{:blob, RecordCodec.encode_key(source)}]
          )
        else
          {:ok, []}
        end

      with {:ok, rows} <- old,
           {:ok, refs, fresh} <-
             Enum.reduce_while(files, {:ok, refs, fresh}, fn {id, person, size},
                                                             {:ok, acc, fresh} ->
               case select(
                      db,
                      "SELECT COALESCE((SELECT payer FROM storage_objects WHERE id=?1),(SELECT account_ref FROM storage_account_people WHERE person_id=?2)), EXISTS(SELECT 1 FROM storage_object_refs WHERE id=?1) OR EXISTS(SELECT 1 FROM storage_reservations WHERE id=?1 AND expires_ms>=?3)",
                      [id, person, Clock.now_ms()]
                    ) do
                 {:ok, [[nil, _]]} ->
                   {:cont, {:ok, acc, fresh}}

                 {:ok, [[ref, counted]]} ->
                   fresh =
                     if counted == 0 and size > 0,
                       do: Map.update(fresh, ref, MapSet.new([id]), &MapSet.put(&1, id)),
                       else: fresh

                   {:cont, {:ok, MapSet.put(acc, ref), fresh}}

                 error ->
                   {:halt, error}
               end
             end) do
        {:cont, {:ok, Enum.reduce(rows, refs, fn [ref], acc -> MapSet.put(acc, ref) end), fresh}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, refs, fresh} ->
        Enum.reduce_while(refs, {:ok, %{}}, fn ref, {:ok, acc} ->
          case usage(db, ref) do
            {:ok, used, reserved} ->
              {:cont,
               {:ok, Map.put(acc, ref, {used, reserved, Map.get(fresh, ref, MapSet.new())})}}

            error ->
              {:halt, error}
          end
        end)

      error ->
        error
    end
  end

  defp usage(db, ref) do
    with {:ok, [[used, reserved]]} <-
           select(
             db,
             """
             SELECT COALESCE(SUM(CASE WHEN EXISTS(SELECT 1 FROM storage_object_refs r WHERE r.id=o.id) THEN size ELSE 0 END),0),
               COALESCE(SUM(CASE WHEN NOT EXISTS(SELECT 1 FROM storage_object_refs r WHERE r.id=o.id)
                 AND EXISTS(SELECT 1 FROM storage_reservations s WHERE s.id=o.id AND s.expires_ms>=?) THEN size ELSE 0 END),0)
             FROM storage_objects o WHERE payer=?
             """,
             [Clock.now_ms(), ref]
           ) do
      {:ok, used, reserved}
    end
  end

  defp enforce_increases(db, before, changes, person) do
    if enabled?(), do: check_increases(db, before, changes, person), else: :ok
  end

  defp check_increases(db, before, _changes, person) do
    each(before, fn {ref, {prior_used, prior_reserved, fresh}} ->
      with {:ok, used, reserved} <- usage(db, ref),
           {:ok, [[allowance, url]]} <-
             select(
               db,
               "SELECT allowance_bytes,billing_url FROM storage_accounts WHERE account_ref=?",
               [ref]
             ) do
        if is_integer(allowance) and used + reserved > allowance and
             MapSet.size(fresh) > 0 do
          with {:ok, rows} <-
                 select(
                   db,
                   "SELECT person_id FROM storage_account_people WHERE account_ref=? AND billing=1",
                   [ref]
                 ) do
            payer = if [person] in rows, do: person

            body = %{
              "allowance_bytes" => allowance,
              "used_bytes" => prior_used,
              "reserved_bytes" => prior_reserved,
              "message" =>
                if(payer,
                  do: "Storage is full. Manage storage to add space.",
                  else: "Storage is full. Contact an account admin to add space."
                )
            }

            body =
              if payer && is_binary(url),
                do: Map.put(body, "billing_url", billing_url(url, payer)),
                else: body

            {:error, {:storage_quota_exceeded, body}}
          end
        else
          :ok
        end
      end
    end)
  end

  defp billing_url(url, person) do
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "") |> Map.put("account", person) |> URI.encode_query()
    URI.to_string(%{uri | query: query})
  end

  defp relevant?({:row, field, _}),
    do: field in [:uploads, :messages, :conversation_events, :shared_messages, :shared_entries]

  defp relevant?(_), do: false

  defp files({:row, :uploads, id}, %{person: person, size: size} = upload),
    do: [{Map.get(upload, :staged_file_id, "upload:" <> id), person, size}]

  defp files({:row, :messages, {person, _, _} = key}, record) do
    Enum.flat_map(Map.get(record, :files_by_revision, %{}), fn {revision, files} ->
      inline(files, {:revision, key, revision}, person, [])
    end)
  end

  defp files({:row, :conversation_events, {person, _}} = source, %{payload: payload} = record) do
    identity =
      if payload["kind"] == "revision",
        do: {:revision, record.key, payload["request_revision"]},
        else: source

    inline(payload["files"] || [], identity, person, [])
  end

  defp files({:row, :shared_messages, id}, %{sender_person: person} = record) do
    current =
      inline(Map.get(record, :files, []), {:shared_revision, id, record.revision}, person, [])

    historical =
      Enum.flat_map(Map.get(record, :history, %{}), fn {revision, prior} ->
        inline(Map.get(prior, :files, []), {:shared_revision, id, revision}, person, [])
      end)

    current ++ historical
  end

  defp files({:row, :shared_entries, _} = source, %{person: person} = record),
    do: inline(Map.get(record, :files, []), source, person, [])

  defp files(_, _), do: []

  defp inline(%{"tier" => "inline", "size" => size}, source, person, path),
    do: [
      {"inline:" <> Base.url_encode64(:erlang.term_to_binary({source, path}), padding: false),
       person, size}
    ]

  defp inline(map, source, person, path) when is_map(map) and not is_struct(map),
    do: Enum.flat_map(map, fn {key, value} -> inline(value, source, person, [key | path]) end)

  defp inline(list, source, person, path) when is_list(list),
    do:
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn {value, index} -> inline(value, source, person, [index | path]) end)

  defp inline(_, _, _, _), do: []

  defp each(items, write) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case write.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
