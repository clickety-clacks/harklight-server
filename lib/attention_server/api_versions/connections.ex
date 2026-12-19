defmodule AttentionServer.ApiVersions.Connections do
  @moduledoc """
  For each app device and browser session of a person: the API version it
  last declared and when it last used the API.

  A request that declares no version, an unreadable one or one before the
  baseline leaves the recorded version as it is and refreshes only the
  last-used time; a connection that has never declared one is recorded at the
  baseline. Some requests from a declaring client carry no version (a browser
  following an attachment link), so they must not undo its declaration.

  An agent connection's use is recorded under kind `agent`, for its last-used
  time only: version checks ignore it. Connector connections are not
  recorded. A device is classified by
  the API it uses: one that reads the person feed (`GET /v2/changes`) is an
  app device whatever its enrolment says, because app builds before enrolment
  kinds were sent were enrolled as agent connections, and the Agent CLI never
  reads that feed. A device with a row stays recorded.

  A changed version is recorded at once; otherwise the last-used time is
  written at most once a day. A connection that has not used the API since
  this record existed has no row.

  The rows live in the store's SQLite database, in `harklight_api_connections`,
  and are written by the Relay. They are usage evidence, rebuilt by use: a
  migration to PostgreSQL does not carry them.

  `use_times/2` gives a person's last-used times, for Hosted's Connections
  list. `recent_support?/4` answers, inside the Relay, whether every recently used
  app device and browser of a person can read a version.
  """

  alias AttentionServer.{ApiVersions, DashboardConnections, Engine}
  alias AttentionServer.Store.RecordTable

  @table "harklight_api_connections"
  @day_ms 24 * 60 * 60 * 1000
  @recent_ms 30 * @day_ms

  @schema """
  CREATE TABLE IF NOT EXISTS harklight_api_connections (
    person_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    connection_id TEXT NOT NULL,
    api_version TEXT NOT NULL,
    used_at_ms INTEGER NOT NULL,
    PRIMARY KEY (person_id, kind, connection_id)
  )
  """

  def ensure_table(db), do: RecordTable.run(db, @schema, [])

  @doc "The table name, for the store's migration source schema."
  def table, do: @table

  @doc "Create the request process cache. Called once, at application start."
  def init_cache do
    :ets.new(__MODULE__, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Note that `principal` used the API, declaring `version` (nil when it declared
  none); `person_feed?` when the request reads the person feed. Called by the
  router after authentication. It asks the Relay only when this process cache
  has not seen the same use from the connection within a day, and never fails
  the request.
  """
  def note(relay, %{person: person, kind: kind} = principal, version, person_feed?)
      when kind in [:device, :browser] and not is_nil(relay) do
    with {:ok, id} <- connection_id(principal) do
      key = {relay, person, kind, id}
      now = AttentionServer.Clock.now_ms()

      unless fresh?(key, version, person_feed?, now) do
        recorded? =
          GenServer.call(
            relay,
            {:client_api, __MODULE__, {:used, person, kind, id, version, person_feed?, now}}
          )

        cache(key, version, recorded?, now)
      end
    end

    :ok
  catch
    _, _ -> :ok
  end

  def note(_relay, _principal, _version, _person_feed?), do: :ok

  @doc false
  # Runs in the Relay's serialized step. Replies whether the connection is
  # recorded as an app device or browser.
  def handle_call({:used, person, kind, id, version, person_feed?, now}, _from, state) do
    db = state.store.db
    engine = state.store.engine

    recorded? =
      cond do
        recorded?(engine, db, person, kind, id, person_feed?) ->
          write(db, person, kind, id, version, now)
          true

        # Its last-used time only. It is not a recorded app device, so a later
        # read of the person feed is still asked about.
        agent?(engine, person, kind, id) ->
          write(db, person, :agent, id, nil, now)
          false

        true ->
          false
      end

    {:reply, recorded?, state}
  end

  @doc """
  Whether every app device and browser session of `person` that used the API
  in the last 30 days last declared a version at or after `change`'s version.
  A person with none answers true. Call it inside the Relay with the store's
  database.
  """
  def recent_support?(db, person, change, now_ms) do
    case recent_versions(db, person, now_ms) do
      {:ok, versions} -> Enum.all?(versions, &ApiVersions.supports?(&1, change))
      :error -> true
    end
  end

  @doc "Whether the addressed focus recipient last declared support for the change."
  def recipient_support?(db, person, {:browser, session_id}, change),
    do: supports?(db, person, "browser", Base.encode16(session_id, case: :lower), change)

  def recipient_support?(db, person, device_id, change),
    do: supports?(db, person, "device", device_id, change)

  defp supports?(db, person, kind, id, change) do
    version =
      case db &&
             RecordTable.select(
               db,
               "SELECT api_version FROM #{@table} WHERE person_id = ? AND kind = ? AND connection_id = ?",
               [person, kind, id]
             ) do
        {:ok, [[declared]]} -> declared
        _ -> ApiVersions.baseline()
      end

    ApiVersions.supports?(version, change)
  end

  @doc """
  When each of `person`'s recorded connections last used the API, as a map of
  `{kind, connection_id}` to milliseconds (at the record's day precision),
  `kind` being `"device"`, `"browser"` or `"agent"`. Read inside the Relay
  with the store's database; a connection without a row is absent.
  """
  def use_times(nil, _person), do: %{}

  def use_times(db, person) do
    case RecordTable.select(
           db,
           "SELECT kind, connection_id, used_at_ms FROM #{@table} WHERE person_id = ?",
           [person]
         ) do
      {:ok, rows} -> Map.new(rows, fn [kind, id, used_at] -> {{kind, id}, used_at} end)
      _ -> %{}
    end
  end

  @doc """
  Whether a principal is a person's app device or browser, rather than an agent
  or connector connection. Read inside the Relay with the store's database.
  """
  def person_client?(engine, db, %{person: person, kind: kind, key: key}),
    do: recorded?(engine, db, person, kind, key, false)

  defp recent_versions(nil, _person, _now_ms), do: {:ok, []}

  defp recent_versions(db, person, now_ms) do
    case RecordTable.select(
           db,
           "SELECT api_version FROM #{@table} WHERE person_id = ? AND kind != 'agent' AND used_at_ms >= ?",
           [person, now_ms - @recent_ms]
         ) do
      {:ok, rows} -> {:ok, List.flatten(rows)}
      _ -> :error
    end
  end

  defp write(nil, _person, _kind, _id, _version, _now), do: :ok

  # No declared version: keep the recorded one, refresh only the time.
  defp write(db, person, kind, id, nil, now) do
    with :ok <- ensure_table(db) do
      RecordTable.run(
        db,
        """
        INSERT INTO #{@table} (person_id, kind, connection_id, api_version, used_at_ms)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (person_id, kind, connection_id) DO UPDATE
          SET used_at_ms = excluded.used_at_ms
          WHERE used_at_ms <= excluded.used_at_ms - ?
        """,
        [person, Atom.to_string(kind), id, ApiVersions.baseline(), now, @day_ms]
      )
    end
  end

  defp write(db, person, kind, id, version, now) do
    with :ok <- ensure_table(db) do
      RecordTable.run(
        db,
        """
        INSERT INTO #{@table} (person_id, kind, connection_id, api_version, used_at_ms)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (person_id, kind, connection_id) DO UPDATE
          SET api_version = excluded.api_version, used_at_ms = excluded.used_at_ms
          WHERE api_version != excluded.api_version OR used_at_ms <= excluded.used_at_ms - ?
        """,
        [person, Atom.to_string(kind), id, version, now, @day_ms]
      )
    end
  end

  # Agent and connector connections are certificate devices too; they are not
  # recorded. A device that reads the person feed, or already has a row, is an
  # app device whatever its enrolment marker says.
  defp recorded?(_engine, _db, _person, :browser, _id, _person_feed?), do: true

  defp recorded?(%Engine{} = engine, db, person, :device, id, person_feed?) do
    device = Map.get(engine.devices, id)

    cond do
      is_map(device) and DashboardConnections.connector_connection?(device) ->
        false

      person_feed? ->
        true

      not Engine.agent_connection?(engine, person, id) and not Map.has_key?(engine.agents, id) ->
        true

      true ->
        has_row?(db, person, id)
    end
  end

  defp recorded?(_engine, _db, _person, _kind, _id, _person_feed?), do: false

  # An agent connection that is not recorded as an app device: its use is kept
  # under kind "agent", for last active only. Connector connections are not.
  defp agent?(%Engine{} = engine, person, :device, id) do
    case Map.get(engine.devices, id) do
      %{person: ^person} = device -> not DashboardConnections.connector_connection?(device)
      _ -> false
    end
  end

  defp agent?(_engine, _person, _kind, _id), do: false

  defp has_row?(nil, _person, _id), do: false

  defp has_row?(db, person, id) do
    case RecordTable.select(
           db,
           "SELECT 1 FROM #{@table} WHERE person_id = ? AND kind = 'device' AND connection_id = ?",
           [person, id]
         ) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end

  defp connection_id(%{kind: :device, key: key}) when is_binary(key), do: {:ok, key}

  defp connection_id(%{kind: :browser, session_id: session}) when is_binary(session),
    do: {:ok, Base.encode16(session, case: :lower)}

  defp connection_id(_principal), do: :error

  # Cached as {key, version, recorded?, at}. A request without a version is
  # fresh against any cached version. A connection that was not recorded is
  # asked again when it reads the person feed.
  defp fresh?(key, version, person_feed?, now) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, cached, recorded?, at}]
      when (is_nil(version) or cached == version) and (recorded? or not person_feed?) ->
        now - at < @day_ms

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  # A request without a version keeps the cached version, but only one that
  # was written: a connection recorded just now holds the baseline or its
  # earlier row, not a version it declared while unrecorded.
  defp cache(key, nil, recorded?, now) do
    cached =
      case :ets.lookup(__MODULE__, key) do
        [{^key, cached, true, _at}] -> cached
        _ -> nil
      end

    :ets.insert(__MODULE__, {key, cached, recorded?, now})
  rescue
    ArgumentError -> true
  end

  defp cache(key, version, recorded?, now) do
    :ets.insert(__MODULE__, {key, version, recorded?, now})
  rescue
    ArgumentError -> true
  end
end
