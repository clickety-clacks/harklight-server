defmodule AttentionServer.People do
  @moduledoc """
  The people on a self-hosted Server: their names, who is an administrator and
  who has been invited. SQLite side tables hold this; the engine does not.

  An administrator is the configured dashboard owner person or a person marked
  here. Callers check `administrator?/3` before a change: the functions below
  that write do not. How a person proves who they are belongs to the sign-in
  methods: `join/4` takes that step as a function.
  """

  alias AttentionServer.{BrowserAuth, DashboardConnections, DashboardInventory}
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  @people "harklight_people"
  @invitations "harklight_person_invitations"

  @schema """
  CREATE TABLE IF NOT EXISTS #{@people} (
    person_id TEXT PRIMARY KEY NOT NULL,
    name TEXT,
    administrator INTEGER NOT NULL CHECK (administrator IN (0, 1)),
    joined_at_ms INTEGER
  );
  CREATE TABLE IF NOT EXISTS #{@invitations} (
    id TEXT PRIMARY KEY NOT NULL,
    token TEXT NOT NULL UNIQUE,
    person_id TEXT NOT NULL,
    name TEXT NOT NULL,
    invited_by TEXT NOT NULL,
    invited_at_ms INTEGER NOT NULL
  );
  """

  @doc """
  Creates the tables. The first time, people the operator added earlier get the
  time the audit recorded for them.
  """
  def ensure_tables(db) do
    with {:ok, existing} <-
           RecordTable.select(
             db,
             "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?",
             [@people]
           ) do
      if existing == [], do: create_tables(db), else: :ok
    end
  end

  defp create_tables(db) do
    result =
      RecordTable.transaction(db, fn ->
        with :ok <- Sqlite3.execute(db, @schema),
             :ok <-
               RecordTable.run(
                 db,
                 """
                 INSERT INTO #{@people}
                 SELECT person_id, NULL, 0, MIN(at_ms) FROM relay_audit
                 WHERE action = 'owner_bootstrap' GROUP BY person_id
                 """,
                 []
               ),
             do: {:ok, :created}
      end)

    with {:ok, :created} <- result, do: :ok
  end

  @doc "Whether this person is an administrator of this Server."
  def administrator?(_db, person, person) when is_binary(person), do: true

  def administrator?(db, _configured_owner_person, person) do
    match?(
      {:ok, [[1]]},
      RecordTable.select(db, "SELECT administrator FROM #{@people} WHERE person_id = ?", [person])
    )
  end

  @doc "The name an administrator gave this person, or nil."
  def name(db, person) do
    case RecordTable.select(db, "SELECT name FROM #{@people} WHERE person_id = ?", [person]) do
      {:ok, [[name]]} -> name
      _ -> nil
    end
  end

  @doc "Everyone with an account, and everyone invited who has not joined yet."
  def list(db, engine, configured_owner_person) do
    with {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT person_id, name, administrator, joined_at_ms FROM #{@people}"
           ),
         {:ok, invited} <-
           RecordTable.select(
             db,
             """
             SELECT invitation.id, invitation.name, invitation.invited_at_ms, inviter.name
             FROM #{@invitations} AS invitation
             LEFT JOIN #{@people} AS inviter ON inviter.person_id = invitation.invited_by
             ORDER BY invitation.invited_at_ms, invitation.id
             """
           ) do
      known = Map.new(rows, fn [person | facts] -> {person, facts} end)
      devices = DashboardInventory.device_names(engine)

      people =
        engine.persons
        |> Map.keys()
        |> Enum.map(fn person ->
          [name, marked, joined_at] = Map.get(known, person, [nil, 0, nil])

          %{
            person_id: person,
            name: name,
            administrator: marked == 1 or person == configured_owner_person,
            configured_owner: person == configured_owner_person,
            joined_at: joined_at,
            devices: Map.get(devices, person, [])
          }
        end)
        |> Enum.sort_by(&{is_nil(&1.joined_at), &1.joined_at, &1.person_id})

      invitations =
        Enum.map(invited, fn [id, name, at, inviter] ->
          %{id: id, name: name, invited_at: at, invited_by: inviter}
        end)

      {:ok, %{people: people, invitations: invitations}}
    end
  end

  @doc "Names a person who already has an account."
  def set_name(db, engine, person, name) do
    with true <- Map.has_key?(engine.persons, person) || {:error, :not_found},
         {:ok, name} <- normalize(name) do
      RecordTable.run(
        db,
        """
        INSERT INTO #{@people} VALUES (?, ?, 0, NULL)
        ON CONFLICT (person_id) DO UPDATE SET name = excluded.name
        """,
        [person, name]
      )
    end
  end

  @doc "Marks a person as an administrator, or removes the mark."
  def set_administrator(db, engine, person, administrator?) when is_boolean(administrator?) do
    if Map.has_key?(engine.persons, person) do
      RecordTable.run(
        db,
        """
        INSERT INTO #{@people} VALUES (?, NULL, ?, NULL)
        ON CONFLICT (person_id) DO UPDATE SET administrator = excluded.administrator
        """,
        [person, if(administrator?, do: 1, else: 0)]
      )
    else
      {:error, :not_found}
    end
  end

  @doc "Invites someone under the person ID they will have once they join."
  def invite(db, id, person, name, invited_by, now) do
    with {:ok, name} <- normalize(name),
         invitation = %{
           id: id,
           token: BrowserAuth.new_secret(),
           person_id: person,
           name: name,
           invited_at: now
         },
         :ok <-
           RecordTable.run(db, "INSERT INTO #{@invitations} VALUES (?, ?, ?, ?, ?, ?)", [
             id,
             invitation.token,
             person,
             name,
             invited_by,
             now
           ]),
         do: {:ok, invitation}
  end

  @doc "An invitation nobody has used yet, by its ID or by the token in its link."
  def invitation(db, field, value) when field in [:id, :token] and is_binary(value) do
    case RecordTable.select(
           db,
           "SELECT id, token, person_id, name, invited_at_ms FROM #{@invitations} WHERE #{field} = ?",
           [value]
         ) do
      {:ok, [[id, token, person, name, at]]} ->
        {:ok, %{id: id, token: token, person_id: person, name: name, invited_at: at}}

      {:ok, []} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  def invitation(_db, _field, _value), do: {:error, :not_found}

  @doc "Withdraws an invitation, so its link stops working."
  def cancel(db, id) do
    with :ok <- RecordTable.run(db, "DELETE FROM #{@invitations} WHERE id = ?", [id]),
         {:ok, count} <- Sqlite3.changes(db),
         do: if(count == 1, do: :ok, else: {:error, :not_found})
  end

  @doc """
  Writes the joining person's row, uses up the invitation and runs `sign_in`,
  which stores how this person signs in. Runs inside the commit that creates
  the person.
  """
  def join(db, invitation, now, sign_in) when is_function(sign_in, 1) do
    with :ok <- cancel(db, invitation.id),
         :ok <- record_joined(db, invitation.person_id, invitation.name, now),
         do: sign_in.(db)
  end

  @doc false
  def record_joined(db, person, name, now),
    do: RecordTable.run(db, "INSERT INTO #{@people} VALUES (?, ?, 0, ?)", [person, name, now])

  defp normalize(name) do
    with :error <- DashboardConnections.normalize_name(name), do: {:error, :invalid_name}
  end
end
