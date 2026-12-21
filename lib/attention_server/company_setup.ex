defmodule AttentionServer.CompanySetup do
  @moduledoc """
  Saved self-hosted company connection and administrator-only test continuations.
  These side tables never create people, member bindings, sessions or locks.
  Callers serialize operations through Relay and check People authority there.
  """
  alias AttentionServer.{BrowserAuth, JSON}
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  def ensure_tables(db) do
    Sqlite3.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_company_settings (
      id INTEGER PRIMARY KEY, settings TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS harklight_company_tests (
      state TEXT PRIMARY KEY, person TEXT NOT NULL, browser BLOB NOT NULL, payload TEXT NOT NULL
    );
    """)
  end

  def read(db) do
    with {:ok, rows} <-
           RecordTable.select(db, "SELECT settings FROM harklight_company_settings WHERE id = 1") do
      case rows do
        [] ->
          {:ok, Map.new(~w(issuer client_id client_secret contact_name contact_email), &{&1, ""})}

        [[settings]] ->
          JSON.decode_line(settings <> "\n")
      end
    end
  end

  # Reading sign-in capabilities does not create optional setup tables.
  def enabled?(db) do
    with {:ok, [[1]]} <-
           RecordTable.select(
             db,
             "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'harklight_company_settings'"
           ),
         {:ok, settings} <- read(db) do
      settings["enabled"] == true
    else
      _ -> false
    end
  end

  def set_enabled(db, enabled) when is_boolean(enabled) do
    with {:ok, settings} <- read(db),
         settings = revise(settings, Map.put(settings, "enabled", enabled)),
         :ok <- write(db, settings),
         do: {:ok, public(settings)}
  end

  def public(settings),
    do:
      settings
      |> Map.delete("client_secret")
      |> Map.delete("_observation_revision")
      |> Map.put("enabled", settings["enabled"] == true)
      |> Map.put("secret_saved", settings["client_secret"] != "")

  def save(db, fields) do
    with {:ok, old} <- read(db) do
      fields =
        Map.new(fields, fn {key, value} ->
          {key, if(key == "client_secret", do: value, else: String.trim(value))}
        end)

      fields =
        if fields["client_secret"] == "",
          do: Map.put(fields, "client_secret", old["client_secret"]),
          else: fields

      fields = revise(old, Map.put(fields, "enabled", old["enabled"] == true))
      with :ok <- write(db, fields), do: {:ok, public(fields)}
    end
  end

  def observation_revision(settings), do: Map.get(settings, "_observation_revision", 0)

  defp revise(old, next) do
    relevant = fn settings ->
      settings
      |> Map.take(~w(issuer client_id client_secret))
      |> Map.put("enabled", settings["enabled"] == true)
    end

    revision = observation_revision(old) + if(relevant.(old) == relevant.(next), do: 0, else: 1)
    Map.put(next, "_observation_revision", revision)
  end

  defp write(db, settings),
    do:
      RecordTable.run(
        db,
        "INSERT INTO harklight_company_settings VALUES (1, ?) ON CONFLICT(id) DO UPDATE SET settings = excluded.settings",
        [JSON.encode!(settings)]
      )

  def begin_test(db, person, browser) do
    with {:ok, settings} <- read(db),
         true <-
           (settings["issuer"] != "" and settings["client_id"] != "") || {:error, :not_configured},
         test = %{
           "state" => BrowserAuth.new_secret(),
           "nonce" => BrowserAuth.new_secret(),
           "verifier" => BrowserAuth.new_secret(),
           "settings" => settings
         },
         :ok <-
           RecordTable.run(db, "INSERT INTO harklight_company_tests VALUES (?, ?, ?, ?)", [
             test["state"],
             person,
             BrowserAuth.hash(browser),
             JSON.encode!(test)
           ]) do
      {:ok, test}
    end
  end

  def take_test(db, person, browser, state) when is_binary(state) do
    RecordTable.transaction(db, fn ->
      with {:ok, [[payload]]} <-
             RecordTable.select(
               db,
               "SELECT payload FROM harklight_company_tests WHERE state = ? AND person = ? AND browser = ?",
               [state, person, BrowserAuth.hash(browser)]
             ),
           :ok <-
             RecordTable.run(db, "DELETE FROM harklight_company_tests WHERE state = ?", [state]),
           {:ok, test} <- JSON.decode_line(payload <> "\n") do
        {:ok, test}
      else
        _ -> {:error, :invalid_test}
      end
    end)
  end

  def take_test(_db, _person, _browser, _state), do: {:error, :invalid_test}
end
