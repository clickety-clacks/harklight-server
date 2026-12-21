defmodule AttentionServer.CompanyMembers do
  @moduledoc """
  SQLite member identity associations and company sign-in continuations.
  Relay owns account authority, invitation commits and effective lock decisions.
  Provider tokens are never stored here.
  """
  alias AttentionServer.{BrowserAuth, CompanySetup, JSON}
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  def ensure_tables(db) do
    Sqlite3.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_company_bindings (
      issuer TEXT NOT NULL, subject TEXT NOT NULL, person_id TEXT NOT NULL,
      PRIMARY KEY (issuer, subject)
    );
    CREATE TABLE IF NOT EXISTS harklight_company_flows (
      state TEXT PRIMARY KEY, browser_hash BLOB NOT NULL, person_id TEXT, payload TEXT NOT NULL
    );
    """)
  end

  def configured?(settings), do: settings["issuer"] != "" and settings["client_id"] != ""

  def begin(db, context, browser) do
    with {:ok, settings} <- CompanySetup.read(db),
         true <-
           configured?(settings) || {:error, :not_configured},
         flow =
           Map.merge(context, %{
             "state" => BrowserAuth.new_secret(),
             "nonce" => BrowserAuth.new_secret(),
             "verifier" => BrowserAuth.new_secret(),
             "settings" => settings
           }),
         :ok <-
           RecordTable.run(db, "INSERT INTO harklight_company_flows VALUES (?, ?, ?, ?)", [
             flow["state"],
             {:blob, BrowserAuth.hash(browser)},
             flow["person_id"],
             JSON.encode!(flow)
           ]) do
      {:ok, flow}
    end
  end

  def pending?(db, state) do
    with {:ok, [[1]]} <-
           RecordTable.select(
             db,
             "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'harklight_company_flows'"
           ),
         {:ok, [[1]]} <-
           RecordTable.select(db, "SELECT 1 FROM harklight_company_flows WHERE state = ?", [state]) do
      true
    else
      _ -> false
    end
  end

  def flow(db, state, browser) when is_binary(state) and is_binary(browser) do
    with {:ok, [[payload]]} <-
           RecordTable.select(
             db,
             "SELECT payload FROM harklight_company_flows WHERE state = ? AND browser_hash = ?",
             [state, {:blob, BrowserAuth.hash(browser)}]
           ),
         {:ok, flow} <- JSON.decode_line(payload <> "\n") do
      {:ok, flow}
    else
      _ -> {:error, :invalid_sign_in}
    end
  end

  def flow(_, _, _), do: {:error, :invalid_sign_in}

  def spend(db, state),
    do: RecordTable.run(db, "DELETE FROM harklight_company_flows WHERE state = ?", [state])

  def person(db, %{issuer: issuer, subject: subject}) do
    case RecordTable.select(
           db,
           "SELECT person_id FROM harklight_company_bindings WHERE issuer = ? AND subject = ?",
           [issuer, subject]
         ) do
      {:ok, [[person]]} -> {:ok, person}
      {:ok, []} -> {:error, :not_linked}
      error -> error
    end
  end

  def bind(db, identity, person, now \\ AttentionServer.Clock.now_ms()) do
    result =
      case person(db, identity) do
        {:ok, ^person} ->
          :ok

        {:ok, _} ->
          {:error, :identity_already_linked}

        {:error, :not_linked} ->
          RecordTable.run(db, "INSERT INTO harklight_company_bindings VALUES (?, ?, ?)", [
            identity.issuer,
            identity.subject,
            person
          ])

        error ->
          error
      end

    with :ok <- result, do: AttentionServer.CompanyObservations.proved(db, identity, person, now)
  end
end
