defmodule AttentionServer.BrowserPush do
  @moduledoc false

  alias AttentionServer.{BrowserAuth, Engine, JSON}
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  # Tables exist only once browser push is configured (see SELF_HOST.md).
  def initialize(_store, nil), do: :ok

  def initialize(%{db: db}, %{public_key: key}) when is_binary(key) do
    with :ok <-
           Sqlite3.execute(db, """
           CREATE TABLE IF NOT EXISTS harklight_browser_push_sessions (
             session_hash BLOB PRIMARY KEY NOT NULL,
             session_guard TEXT UNIQUE NOT NULL
           );
           CREATE TABLE IF NOT EXISTS harklight_browser_push_bindings (
             session_hash BLOB PRIMARY KEY NOT NULL,
             person_id TEXT NOT NULL,
             subscription_id TEXT UNIQUE NOT NULL,
             endpoint TEXT NOT NULL,
             subscription TEXT NOT NULL,
             UNIQUE (person_id, endpoint)
           );
           """),
         :ok <- allow_several_accounts(db),
         do: AttentionServer.BrowserPush.Intents.initialize(db)
  end

  # Earlier stores allowed each push address one registration. Several accounts
  # in one browser share its address, so each person gets one.
  defp allow_several_accounts(db) do
    with {:ok, [[sql]]} <-
           RecordTable.select(
             db,
             "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'harklight_browser_push_bindings'"
           ) do
      if sql =~ "UNIQUE (person_id, endpoint)" do
        :ok
      else
        with {:ok, :rebuilt} <-
               RecordTable.transaction(db, fn ->
                 with :ok <-
                        Sqlite3.execute(db, """
                        CREATE TABLE harklight_browser_push_bindings_new (
                          session_hash BLOB PRIMARY KEY NOT NULL,
                          person_id TEXT NOT NULL,
                          subscription_id TEXT UNIQUE NOT NULL,
                          endpoint TEXT NOT NULL,
                          subscription TEXT NOT NULL,
                          UNIQUE (person_id, endpoint)
                        );
                        INSERT INTO harklight_browser_push_bindings_new
                          SELECT session_hash, person_id, subscription_id, endpoint, subscription
                          FROM harklight_browser_push_bindings;
                        DROP TABLE harklight_browser_push_bindings;
                        ALTER TABLE harklight_browser_push_bindings_new
                          RENAME TO harklight_browser_push_bindings;
                        """),
                      do: {:ok, :rebuilt}
               end),
             do: :ok
      end
    end
  end

  def request(store, config, principal, operation) do
    with :ok <- browser(principal) do
      if is_nil(config) do
        perform(store, nil, principal, operation)
      else
        with :ok <- live_session(store, principal),
             do: perform(store, config, principal, operation)
      end
    end
  end

  defp browser(%{kind: :browser}), do: :ok
  defp browser(_), do: {:error, :forbidden}

  def live_session(%{auth_schema: %{}, db: db, engine: engine}, principal) do
    %{person: person, key: key, session_id: hash, owner_revision: revision} = principal

    with {:ok, %{person: ^person, key: ^key, revision: ^revision}} <-
           BrowserAuth.session(db, hash),
         {:ok, ^revision} <- Engine.owner_revision(engine, person, key) do
      :ok
    else
      {:error, reason} when reason in [:invalid_session, :forbidden] -> {:error, :unauthorized}
      {:ok, _} -> {:error, :unauthorized}
      _ -> {:error, :storage_unavailable}
    end
  end

  def live_session(_, _), do: {:error, :unauthorized}

  defp perform(_store, nil, _principal, :get),
    do:
      {:ok,
       %{
         "supported" => false,
         "public_key" => nil,
         "subscription_id" => nil,
         "session_guard" => nil
       }}

  defp perform(_store, nil, _principal, _operation), do: {:error, :not_found}

  defp perform(%{db: db}, config, principal, :get) do
    with {:ok, guard} <- session_guard(db, principal.session_id),
         {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT subscription_id FROM harklight_browser_push_bindings WHERE session_hash = ? AND person_id = ?",
             [{:blob, principal.session_id}, principal.person]
           ) do
      {:ok,
       response(
         config,
         case rows do
           [[id]] -> id
           [] -> nil
         end,
         guard
       )}
    end
  end

  defp perform(%{db: db}, _config, principal, {:check_guard, headers}),
    do: check_guard(db, principal.session_id, headers)

  defp perform(%{db: db}, _config, principal, {:delete, headers}) do
    with {:ok, _guard} <- check_guard(db, principal.session_id, headers),
         do: retire_binding(db, principal.session_id)
  end

  # `presented` holds the session of every Harklight cookie in the request.
  defp perform(%{db: db}, config, principal, {:put, input, headers, presented}) do
    with {:ok, guard} <- check_guard(db, principal.session_id, headers),
         {:ok, subscription} <- subscription(input) do
      RecordTable.transaction(db, fn ->
        encoded = JSON.encode!(subscription)

        with :ok <- retire_others(db, subscription["endpoint"], [principal.session_id | presented]),
             {:ok, rows} <-
               RecordTable.select(
                 db,
                 "SELECT subscription_id, subscription FROM harklight_browser_push_bindings WHERE session_hash = ?",
                 [{:blob, principal.session_id}]
               ) do
          case rows do
            [[id, ^encoded]] -> {:ok, response(config, id, guard)}
            _ -> replace(db, config, principal, subscription, encoded, guard)
          end
        end
      end)
    end
  end

  # An account this browser is no longer signed in to stops notifying it.
  defp retire_others(db, endpoint, presented) do
    RecordTable.run(
      db,
      "DELETE FROM harklight_browser_push_bindings WHERE endpoint = ? AND session_hash NOT IN (" <>
        Enum.map_join(presented, ", ", fn _ -> "?" end) <> ")",
      [endpoint | Enum.map(presented, &{:blob, &1})]
    )
  end

  defp replace(db, config, principal, subscription, encoded, guard) do
    id = BrowserAuth.new_secret()

    with :ok <-
           RecordTable.run(
             db,
             "DELETE FROM harklight_browser_push_bindings WHERE session_hash = ? OR (person_id = ? AND endpoint = ?)",
             [{:blob, principal.session_id}, principal.person, subscription["endpoint"]]
           ),
         :ok <-
           RecordTable.run(
             db,
             "INSERT INTO harklight_browser_push_bindings VALUES (?, ?, ?, ?, ?)",
             [
               {:blob, principal.session_id},
               principal.person,
               id,
               subscription["endpoint"],
               encoded
             ]
           ) do
      {:ok, response(config, id, guard)}
    end
  end

  def retire_session(db, hash) do
    with :ok <- retire_binding(db, hash),
         {:ok, tables} <-
           RecordTable.select(
             db,
             "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'harklight_browser_push_sessions'"
           ) do
      case tables do
        [] ->
          :ok

        _ ->
          RecordTable.run(
            db,
            "DELETE FROM harklight_browser_push_sessions WHERE session_hash = ?",
            [{:blob, hash}]
          )
      end
    end
  end

  defp retire_binding(db, hash),
    do:
      change_bindings(db, "DELETE FROM harklight_browser_push_bindings WHERE session_hash = ?", [
        {:blob, hash}
      ])

  @doc "Moves a registration to another session of the same person that has none."
  def move_binding(db, from, to),
    do:
      change_bindings(
        db,
        "UPDATE OR IGNORE harklight_browser_push_bindings SET session_hash = ? WHERE session_hash = ?",
        [{:blob, to}, {:blob, from}]
      )

  defp change_bindings(db, sql, params) do
    with {:ok, tables} <-
           RecordTable.select(
             db,
             "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'harklight_browser_push_bindings'"
           ) do
      if tables == [], do: :ok, else: RecordTable.run(db, sql, params)
    end
  end

  def drain(relay, config) do
    case GenServer.call(relay, :browser_push_next, :infinity) do
      {:ok, nil} ->
        :ok

      {:ok, claim} ->
        case GenServer.call(relay, {:browser_push_claim, claim}, :infinity) do
          {:ok, subscription, payload} ->
            case AttentionServer.BrowserPush.Transport.send(config, subscription, payload) do
              {:error, :gone} ->
                GenServer.call(relay, {:browser_push_gone, claim.binding}, :infinity)

              :ok ->
                :ok

              _ ->
                AttentionServer.Diagnostics.failure(
                  :browser_push,
                  :dispatch,
                  :transport_unavailable,
                  :unavailable
                )
            end

            drain(relay, config)

          :skip ->
            drain(relay, config)

          _ ->
            {:error, :storage_unavailable}
        end

      _ ->
        {:error, :storage_unavailable}
    end
  rescue
    _ -> {:error, :browser_push_unavailable}
  catch
    _, _ -> {:error, :browser_push_unavailable}
  end

  defp response(config, id, guard),
    do: %{
      "supported" => true,
      "public_key" => config.public_key,
      "subscription_id" => id,
      "session_guard" => guard
    }

  defp session_guard(db, hash) do
    with :ok <-
           RecordTable.run(
             db,
             "INSERT OR IGNORE INTO harklight_browser_push_sessions VALUES (?, ?)",
             [{:blob, hash}, BrowserAuth.new_secret()]
           ),
         {:ok, [[guard]]} <-
           RecordTable.select(
             db,
             "SELECT session_guard FROM harklight_browser_push_sessions WHERE session_hash = ?",
             [{:blob, hash}]
           ) do
      {:ok, guard}
    end
  end

  defp check_guard(db, hash, [guard]) when is_binary(guard) and guard != "" do
    case RecordTable.select(
           db,
           "SELECT session_guard FROM harklight_browser_push_sessions WHERE session_hash = ?",
           [{:blob, hash}]
         ) do
      {:ok, [[^guard]]} -> {:ok, guard}
      {:ok, _} -> {:error, :stale_request}
      error -> error
    end
  end

  defp check_guard(_db, _hash, _headers), do: {:error, :invalid_session_guard}

  defp subscription(
         %{"endpoint" => endpoint, "keys" => %{"p256dh" => dh, "auth" => auth}} = input
       )
       when is_binary(endpoint) and is_binary(dh) and is_binary(auth) do
    expiration = Map.get(input, "expirationTime")

    with %URI{scheme: "https", host: host} when is_binary(host) and host != "" <-
           URI.parse(endpoint),
         {:ok, <<4, _::binary-size(64)>>} <- Base.url_decode64(dh, padding: false),
         {:ok, <<_::binary-size(16)>>} <- Base.url_decode64(auth, padding: false),
         true <- is_nil(expiration) or is_number(expiration) do
      {:ok,
       %{
         "endpoint" => endpoint,
         "expirationTime" => expiration,
         "keys" => %{"p256dh" => dh, "auth" => auth}
       }}
    else
      _ -> {:error, :invalid_field}
    end
  end

  defp subscription(_), do: {:error, :invalid_field}
end
