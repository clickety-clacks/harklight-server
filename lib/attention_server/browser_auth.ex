defmodule AttentionServer.BrowserAuth do
  @moduledoc false

  alias AttentionServer.{Clock, Store.RecordTable}
  alias Exqlite.Sqlite3

  @cookie "__Host-harklight"
  @account_cookie "__Host-harklight-a-"
  @account_header "harklight-account"
  @browser_max_age 10 * 365 * 24 * 60 * 60
  @idle_ms 90 * 24 * 60 * 60 * 1_000
  @grant_lifetime_ms 10 * 60 * 1_000
  @hosted_methods ~w(google apple email_code passkey company)

  @schema """
  CREATE TABLE harklight_browser_sessions (
    session_hash BLOB PRIMARY KEY NOT NULL,
    person_id TEXT NOT NULL,
    owner_key TEXT NOT NULL,
    owner_revision INTEGER NOT NULL,
    issuer TEXT NOT NULL
  );
  CREATE TABLE harklight_browser_grants (
    grant_hash BLOB PRIMARY KEY NOT NULL,
    transaction_id TEXT NOT NULL,
    person_id TEXT NOT NULL,
    owner_key TEXT NOT NULL,
    owner_revision INTEGER NOT NULL,
    method TEXT NOT NULL,
    expires_ms INTEGER NOT NULL
  );
  """

  # Older stores have no creation time. Keep their sessions and never backfill
  # creation from the API use record or the audit log.
  @activity_schema """
  CREATE TABLE IF NOT EXISTS harklight_browser_activity (
    session_hash BLOB PRIMARY KEY NOT NULL,
    created_at_ms INTEGER,
    authenticated_at_ms INTEGER
  );
  """

  # What Hosted calls the person, as sent with the sign-in: usually the email.
  # `hash` is the grant's until it is redeemed, then the session's.
  @signed_in_as_schema """
  CREATE TABLE IF NOT EXISTS harklight_browser_signed_in_as (
    hash BLOB PRIMARY KEY NOT NULL,
    signed_in_as TEXT NOT NULL
  );
  """

  @activity_join """
  FROM harklight_browser_sessions AS session
  LEFT JOIN harklight_browser_activity AS activity USING (session_hash)
  LEFT JOIN harklight_api_connections AS usage
    ON usage.person_id = session.person_id AND usage.kind = 'browser'
    AND usage.connection_id = lower(hex(session.session_hash))
  """
  @activity_time """
  max(coalesce(activity.created_at_ms, -1),
      coalesce(activity.authenticated_at_ms, -1),
      coalesce(usage.used_at_ms, -1))
  """

  def create_tables(db) do
    with :ok <- Sqlite3.execute(db, @schema), do: ensure_activity(db)
  end

  def ensure_activity(db) do
    with :ok <- AttentionServer.ApiVersions.Connections.ensure_table(db),
         :ok <- Sqlite3.execute(db, @signed_in_as_schema),
         do: Sqlite3.execute(db, @activity_schema)
  end

  def idle?(at, now) when is_integer(at), do: at <= now - @idle_ms
  def idle?(_, _), do: false

  def put_cookie(conn, value, persistent?, name \\ @cookie) do
    options = [secure: true, http_only: true, same_site: "Lax", path: "/"]
    options = if persistent?, do: Keyword.put(options, :max_age, @browser_max_age), else: options
    Plug.Conn.put_resp_cookie(conn, name, value, options)
  end

  def delete_cookie(conn, name \\ @cookie),
    do:
      Plug.Conn.delete_resp_cookie(conn, name,
        secure: true,
        http_only: true,
        same_site: "Lax",
        path: "/"
      )

  @doc "The cookie holding one person's session in a browser with several accounts."
  def account_cookie(person), do: @account_cookie <> person

  @doc """
  The account a request names, by the `Harklight-Account` header or, where a
  header is impossible, `?account=`. `nil` when it names none. An unreadable or
  empty value still names an account, one nobody is signed in to.
  """
  def account(conn) do
    case Plug.Conn.get_req_header(conn, @account_header) do
      [account | _] -> account
      [] -> conn.query_string |> String.split("&") |> Enum.find_value(&query_account/1)
    end
  end

  defp query_account("account"), do: ""

  defp query_account("account=" <> value) do
    URI.decode_www_form(value)
  rescue
    ArgumentError -> ""
  end

  defp query_account(_), do: nil

  @doc """
  The cookies that may hold this request's session, in the order to try them.
  For a named account the caller must check that the session is that person's:
  `__Host-harklight` holds whoever signed in last.
  """
  def cookies(conn) do
    cookies = Plug.Conn.fetch_cookies(conn).req_cookies

    case account(conn) do
      nil -> [cookies[@cookie]]
      account -> [cookies[account_cookie(account)], cookies[@cookie]]
    end
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @doc "The newest sign-in's cookie, and each person's own cookie."
  def all_cookies(conn) do
    cookies = Plug.Conn.fetch_cookies(conn).req_cookies
    {cookies[@cookie], for({@account_cookie <> person, value} <- cookies, do: {person, value})}
  end

  def new_secret, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  def hash(value) when is_binary(value), do: :crypto.hash(:sha256, value)

  def issue_hosted(db, transaction, person, key, revision, method, signed_in_as, now)
      when is_binary(transaction) and byte_size(transaction) in 1..256 and
             method in @hosted_methods do
    grant = new_secret()
    grant_hash = {:blob, hash(grant)}

    RecordTable.transaction(db, fn ->
      with :ok <-
             RecordTable.run(
               db,
               """
               INSERT INTO harklight_browser_grants
                 (grant_hash, transaction_id, person_id, owner_key, owner_revision, method, expires_ms)
               SELECT ?, ?, ?, ?, ?, ?, ?
               WHERE NOT EXISTS (
                 SELECT 1 FROM harklight_browser_grants WHERE transaction_id = ? AND expires_ms = 0
               )
               """,
               [
                 grant_hash,
                 transaction,
                 person,
                 key,
                 revision,
                 method,
                 now + @grant_lifetime_ms,
                 transaction
               ]
             ),
           {:ok, 1} <- Sqlite3.changes(db),
           :ok <- keep_signed_in_as(db, grant_hash, signed_in_as) do
        {:ok, grant}
      else
        {:ok, 0} -> {:error, :invalid_sign_in}
        error -> error
      end
    end)
  end

  def issue_hosted(_, _, _, _, _, _, _, _), do: {:error, :invalid_request}

  defp keep_signed_in_as(db, hash, signed_in_as) when is_binary(signed_in_as),
    do:
      RecordTable.run(db, "INSERT INTO harklight_browser_signed_in_as VALUES (?, ?)", [
        hash,
        signed_in_as
      ])

  defp keep_signed_in_as(_db, _hash, _signed_in_as), do: :ok

  def redeem_hosted(db, engine, grant, transaction, now)
      when is_binary(grant) and byte_size(grant) == 43 and is_binary(transaction) do
    grant_hash = {:blob, hash(grant)}

    RecordTable.transaction(db, fn ->
      with {:ok, [[person, key, revision, method]]} <-
             RecordTable.select(
               db,
               """
               SELECT person_id, owner_key, owner_revision, method
               FROM harklight_browser_grants
               WHERE grant_hash = ? AND transaction_id = ? AND expires_ms > ?
                 AND NOT EXISTS (
                   SELECT 1 FROM harklight_browser_grants WHERE transaction_id = ? AND expires_ms = 0
                 )
               """,
               [grant_hash, transaction, now, transaction]
             ),
           {:ok, ^revision} <- AttentionServer.Engine.owner_revision(engine, person, key),
           :ok <- consume_transaction(db, transaction, grant_hash) do
        cookie = new_secret()

        with :ok <- add_session(db, hash(cookie), person, key, revision, "hosted", now),
             :ok <-
               RecordTable.run(
                 db,
                 "UPDATE harklight_browser_signed_in_as SET hash = ? WHERE hash = ?",
                 [{:blob, hash(cookie)}, grant_hash]
               ),
             do: {:ok, %{cookie: cookie, method: method}}
      else
        {:ok, _} -> {:error, :invalid_sign_in}
        {:error, :forbidden} -> {:error, :invalid_sign_in}
        error -> error
      end
    end)
  end

  def redeem_hosted(_, _, _, _, _), do: {:error, :invalid_sign_in}

  # Keep one durable spent reference and retire any grants issued before it was used.
  defp consume_transaction(db, transaction, grant_hash) do
    with :ok <-
           RecordTable.run(
             db,
             "UPDATE harklight_browser_grants SET expires_ms = 0 WHERE grant_hash = ?",
             [grant_hash]
           ),
         :ok <-
           RecordTable.run(
             db,
             """
             DELETE FROM harklight_browser_signed_in_as WHERE hash IN (
               SELECT grant_hash FROM harklight_browser_grants
               WHERE transaction_id = ? AND grant_hash != ?
             )
             """,
             [transaction, grant_hash]
           ) do
      RecordTable.run(
        db,
        "DELETE FROM harklight_browser_grants WHERE transaction_id = ? AND grant_hash != ?",
        [transaction, grant_hash]
      )
    end
  end

  # The caller may compose session issuance with relay changes in the same transaction.
  def add_session(db, hash, person, key, revision, issuer, now \\ Clock.now_ms()) do
    with :ok <-
           RecordTable.run(
             db,
             """
             INSERT INTO harklight_browser_sessions
               (session_hash, person_id, owner_key, owner_revision, issuer)
             VALUES (?, ?, ?, ?, ?)
             """,
             [{:blob, hash}, person, key, revision, issuer]
           ),
         :ok <-
           RecordTable.run(
             db,
             "INSERT INTO harklight_browser_activity (session_hash, created_at_ms) VALUES (?, ?)",
             [{:blob, hash}, now]
           ),
         :ok <-
           RecordTable.run(
             db,
             "INSERT INTO relay_audit (person_id, actor_id, action, at_ms) VALUES (?, ?, ?, ?)",
             [person, key, "browser_sign_in", now]
           ) do
      :ok
    end
  end

  def session(db, hash, now \\ Clock.now_ms()) do
    with {:ok, rows} <-
           RecordTable.select(
             db,
             """
             SELECT session.person_id, session.owner_key, session.owner_revision
             #{@activity_join}
             WHERE session.session_hash = ?
               AND (#{@activity_time} = -1 OR #{@activity_time} > ?)
             """,
             [{:blob, hash}, now - @idle_ms]
           ) do
      case rows do
        [[person, key, revision]] -> {:ok, %{person: person, key: key, revision: revision}}
        [] -> {:error, :invalid_session}
      end
    end
  end

  @doc "When a session was created (`nil` on older ones) and what its sign-in called the person."
  def session_details(db, hash) do
    with {:ok, [[created, signed_in_as]]} <-
           RecordTable.select(
             db,
             """
             SELECT activity.created_at_ms, label.signed_in_as
             FROM harklight_browser_sessions AS session
             LEFT JOIN harklight_browser_activity AS activity USING (session_hash)
             LEFT JOIN harklight_browser_signed_in_as AS label ON label.hash = session.session_hash
             WHERE session.session_hash = ?
             """,
             [{:blob, hash}]
           ),
         do: {:ok, %{created_at: created, signed_in_as: signed_in_as}}
  end

  @doc """
  Ends the session that a newer sign-in to the same account replaced in this
  browser, and moves its notification registration to the new session.
  """
  def replace_session(db, old, new) do
    with {:ok, :replaced} <-
           RecordTable.transaction(db, fn ->
             with :ok <- AttentionServer.BrowserPush.move_binding(db, old, new),
                  :ok <- delete_session(db, old),
                  do: {:ok, :replaced}
           end),
         do: :ok
  end

  # Only authenticated requests advance this time. Background delivery and
  # listing calls read session state without extending the browser's lifetime.
  def note_authenticated(db, hash, now) do
    RecordTable.run(
      db,
      """
      INSERT INTO harklight_browser_activity (session_hash, authenticated_at_ms) VALUES (?, ?)
      ON CONFLICT (session_hash) DO UPDATE SET authenticated_at_ms = excluded.authenticated_at_ms
      WHERE authenticated_at_ms IS NULL OR authenticated_at_ms < excluded.authenticated_at_ms
      """,
      [{:blob, hash}, now]
    )
  end

  def list_sessions(db, person, now) do
    RecordTable.select(
      db,
      """
      SELECT session.session_hash, activity.created_at_ms, session.owner_key, session.owner_revision
      #{@activity_join}
      WHERE session.person_id = ?
        AND (#{@activity_time} = -1 OR #{@activity_time} > ?)
      """,
      [person, now - @idle_ms]
    )
  end

  def expired_sessions(db, now) do
    RecordTable.select(
      db,
      """
      SELECT session.session_hash
      #{@activity_join}
      WHERE #{@activity_time} != -1 AND #{@activity_time} <= ?
      """,
      [now - @idle_ms]
    )
  end

  def remove_session(db, hash) do
    case RecordTable.transaction(db, fn ->
           with :ok <- delete_session(db, hash), do: {:ok, :removed}
         end) do
      {:ok, :removed} -> :ok
      error -> error
    end
  end

  @doc "Removes a session inside the caller's transaction."
  def delete_session(db, hash) do
    with :ok <- AttentionServer.BrowserPush.retire_session(db, hash),
         :ok <-
           RecordTable.run(
             db,
             "DELETE FROM harklight_browser_signed_in_as WHERE hash = ?",
             [{:blob, hash}]
           ),
         :ok <-
           RecordTable.run(
             db,
             "DELETE FROM harklight_browser_activity WHERE session_hash = ?",
             [{:blob, hash}]
           ),
         do:
           RecordTable.run(
             db,
             "DELETE FROM harklight_browser_sessions WHERE session_hash = ?",
             [{:blob, hash}]
           )
  end

  @doc "Withdraws a person's browser sign-ins that were approved and not yet redeemed."
  # Spent transaction markers (`expires_ms = 0`) stay: they stop a transaction
  # from being issued again.
  def withdraw_grants(db, person) do
    pending = "SELECT grant_hash FROM harklight_browser_grants WHERE person_id = ? AND expires_ms > 0"

    with :ok <-
           RecordTable.run(
             db,
             "DELETE FROM harklight_browser_signed_in_as WHERE hash IN (#{pending})",
             [person]
           ) do
      RecordTable.run(
        db,
        "DELETE FROM harklight_browser_grants WHERE person_id = ? AND expires_ms > 0",
        [person]
      )
    end
  end

  @doc "The hashes of a person's browser sessions."
  def person_sessions(db, person) do
    with {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?",
             [person]
           ),
         do: {:ok, List.flatten(rows)}
  end
end
