defmodule AttentionServer.ActivityLogTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{ActivityLog, Engine, Relay, Store}
  alias AttentionServer.Migration.SourceTables
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir

  test "a self-hosted Server keeps a line with the person's name and the address", %{tmp_dir: dir} do
    path = Path.join(dir, "relay.sqlite3")
    relay = start_supervised!({Relay, store_path: path, deployment_mode: :self_hosted})

    assert :ok =
             Relay.record_activity(relay, %{
               kind: "sign_in_failed",
               method: "passkey",
               address: {203, 0, 113, 9},
               detail: "refused"
             })

    assert :ok =
             Relay.record_activity(relay, %{
               kind: "sign_in",
               actor_person_id: "person-a",
               method: "one-time code",
               address: {0, 0, 0, 0, 0, 0, 0, 1}
             })

    assert rows(path) == [
             ["sign_in_failed", nil, nil, "passkey", "203.0.113.9", "refused"],
             ["sign_in", "person-a", "Harklight person", "one-time code", "::1", nil]
           ]
  end

  test "a hosted Server keeps no record", %{tmp_dir: dir} do
    path = Path.join(dir, "relay.sqlite3")
    relay = start_supervised!({Relay, store_path: path, deployment_mode: :saas})

    assert :ok = Relay.record_activity(relay, %{kind: "sign_in", method: "passkey"})
    assert {:ok, []} = tables(path)
  end

  test "a commit writes the line its audit carries, and removing the person keeps it", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "relay.sqlite3")
    {:ok, store} = Store.open(path)

    row =
      ActivityLog.resolve(
        store.engine,
        %{kind: "person_removed", actor_person_id: "admin", target_person_id: "gone"},
        1_000
      )

    audit = %{person: "gone", actor: "admin", action: "activity_test", activity: row}
    {:ok, store} = Store.commit(store, Engine.new(), audit)

    deletion = %{
      person: "gone",
      actor: "admin",
      action: "hosted_person_delete",
      delete_person: %{person: "gone", agent_keys: [], files: []}
    }

    assert {:ok, store} = Store.commit(store, store.engine, deletion)
    Store.close(store)

    assert rows(path) == [["person_removed", "admin", "Harklight person", nil, nil, nil]]
  end

  test "the PostgreSQL migration carries the record" do
    assert SourceTables.disposition("harklight_activity") == {:durable, ["id"]}
  end

  defp rows(path) do
    query(path, """
    SELECT kind, actor_person_id, actor_name, method, address, detail
    FROM harklight_activity ORDER BY id
    """)
    |> elem(1)
  end

  defp tables(path),
    do: query(path, "SELECT name FROM sqlite_schema WHERE name = 'harklight_activity'")

  defp query(path, sql) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      RecordTable.select(db, sql, [])
    after
      Sqlite3.close(db)
    end
  end
end
