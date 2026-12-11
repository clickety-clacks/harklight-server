Code.require_file("../support/migration_fixtures.ex", __DIR__)

defmodule AttentionServer.Migration.Format32Test do
  use ExUnit.Case, async: true
  alias AttentionServer.{ConnectorGrants, JSON, Relay, Store}
  alias AttentionServer.Migration.{Bundle, Format32, Frames}
  alias Exqlite.Sqlite3

  setup do
    root =
      Path.join(System.tmp_dir!(), "migration-inventory-#{System.unique_integer([:positive])}")

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    path = Path.join(root, "source.sqlite3")
    {:ok, store} = Store.open_relay(path)
    Store.close(store)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, path: path}
  end

  test "inventories a disposable copy and leaves the source and scratch unchanged", %{
    root: root,
    path: path
  } do
    before = File.read!(path)
    entries = File.ls!(root) |> Enum.sort()

    assert {:ok, manifest} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )

    assert manifest.anchor.format == 32
    assert manifest.records.count > 0
    assert manifest.tables["relay_records"].count == manifest.records.count
    assert manifest.source_sha256 == Base.encode16(:crypto.hash(:sha256, before), case: :lower)
    assert File.read!(path) == before
    assert Enum.sort(File.ls!(root)) == entries

    assert {:ok, ^manifest} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )
  end

  test "requires stopped-source provenance and checkpoint", %{root: root, path: path} do
    assert {:error, :stopped_provenance_required} = Format32.preflight(path, scratch_root: root)
    File.write!(path <> "-wal", "unfinished")

    assert {:error, :store_not_checkpointed} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )
  end

  test "seals active and revoked connector grants with their origin history", %{root: root, path: path} do
    {:ok, relay} = Relay.start_link(store_path: path, deployment_mode: :saas)
    assert {:ok, person} = Relay.hosted_account_create(relay, "export-fixture")
    active = "00000000-0000-4000-8000-000000000001"
    revoked = "00000000-0000-4000-8000-000000000002"

    histories =
      for {id, label} <- [{active, "Active"}, {revoked, "Revoked"}] do
        assert {:ok, %{"grant_id" => ^id}} =
                 Relay.connector_grant(relay, :provision, nil, %{
                   "account_ref" => "export-fixture",
                   "grant_id" => id,
                   "label" => label
                 })

        assert {:ok, %{"conversation" => conversation, "item_id" => item}} =
                 Relay.connector_grant(relay, :send, id, %{
                   "op_id" => "00000000-0000-4000-8000-000000000010",
                   "message" => %{"title" => "Export fixture", "created_at" => 1}
                 })

        [{key, message}] =
          Enum.filter(:sys.get_state(relay).store.engine.messages, fn
            {{^person, _, ^conversation}, _} -> true
            _ -> false
          end)

        {^person, sender, ^conversation} = key
        {id, key, message.origin, sender, conversation, item}
      end

    assert :ok = Relay.setup_device(relay, person, "fixture-recipient")
    [{^active, _, _, _, _, _}, {^revoked, _, revoked_origin, sender, conversation, item}] = histories

    frame = %{
      "v" => 1,
      "type" => "discussion",
      "op_id" => "00000000-0000-4000-8000-000000000011",
      "sender_id" => sender,
      "message_id" => conversation,
      "request_revision" => 1,
      "text" => "Follow-up"
    }

    assert {:ok, line} = Relay.request_line(relay, "fixture-recipient", JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)

    assert {:ok, %{"events" => [%{"entry_id" => cursor}], "next_cursor" => cursor}} =
             relay
             |> Relay.connector_grant(:updates, revoked, %{"conversation" => conversation})
             |> ConnectorGrants.response()

    assert {:ok, %{"entry_id" => reply_id}} =
             Relay.connector_grant(relay, :reply, revoked, %{
               "conversation" => conversation,
               "item_id" => item,
               "in_reply_to" => cursor,
               "text" => "Connector reply",
               "op_id" => "00000000-0000-4000-8000-000000000012"
             })

    [^conversation, cursor_position] = String.split(cursor, ".")
    [^conversation, reply_position] = String.split(reply_id, ".")
    cursor_position = String.to_integer(cursor_position)
    reply_position = String.to_integer(reply_position)
    assert cursor_position < reply_position
    assert :ok = Relay.connector_grant(relay, :revoke, revoked, nil)
    engine = :sys.get_state(relay).store.engine
    assert :ok = GenServer.stop(relay)
    before = File.read!(path)

    bundle = Path.join(root, "bundle")
    assert {:ok, summary} =
             Bundle.export(path, bundle, supervisor: {:operator, "synthetic fixture", "Relay stopped"})
    assert {:ok, manifest, ^summary} = Bundle.verify(bundle)

    assert {:ok, records} =
             Frames.fold(Path.join(bundle, "records.frames"), manifest.data.records, %{}, fn
               {address, value}, acc -> {:ok, Map.put(acc, address, value)}
             end)

    assert %{revoked: false, label: "Active"} = records[{:row, :connector_grants, active}]
    assert %{revoked: true, label: "Revoked"} = records[{:row, :connector_grants, revoked}]
    revoked_scope = {person, revoked_origin}

    assert %{"text" => "Follow-up"} =
             records[{:origin_feed, revoked_scope, {:entry, cursor_position}}]

    assert %{"text" => "Connector reply"} =
             records[{:origin_feed, revoked_scope, {:entry, reply_position}}]

    for {id, key, origin, _, _, _} <- histories do
      assert records[{:row, :connector_grants, id}] === Map.fetch!(engine.connector_grants, id)
      assert records[{:row, :messages, key}] === Map.fetch!(engine.messages, key)
      scope = {person, origin}
      feed = Map.fetch!(engine.origin_feeds, scope)
      assert records[{:origin_feed, scope, :high}] == feed.high

      for {position, entry} <- feed.entries do
        assert records[{:origin_feed, scope, {:entry, position}}] === entry
      end
    end

    assert File.read!(path) == before
  end

  test "refuses unknown durable tables and columns", %{root: root, path: path} do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "CREATE TABLE future_state (id TEXT)")
    Sqlite3.close(db)

    assert {:error, :unknown_source_table} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )

    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(
        db,
        "DROP TABLE future_state; ALTER TABLE relay_state ADD COLUMN future TEXT"
      )

    Sqlite3.close(db)

    assert {:error, {:unsupported_source_columns, "relay_state"}} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )
  end

  test "refuses damaged row checksums and never bootstraps a missing source", %{
    root: root,
    path: path
  } do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "UPDATE relay_records SET checksum = x'00'")
    Sqlite3.close(db)

    assert {:error, :invalid_source_record} =
             Format32.preflight(path,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )

    absent = Path.join(root, "absent.sqlite3")

    assert {:error, :invalid_source_file} =
             Format32.preflight(absent,
               provenance: AttentionServer.MigrationFixtures.provenance(path),
               scratch_root: root
             )

    refute File.exists?(absent)
  end

  test "refuses missing, unstable, active, live-marker, or mismatched provenance", %{
    root: root,
    path: path
  } do
    record = AttentionServer.MigrationFixtures.provenance(path)

    assert {:error, :stopped_provenance_required} =
             Format32.preflight(path, stopped: true, scratch_root: root)

    for invalid <- [
          %{},
          put_in(record.supervisor_before.active_state, "active"),
          put_in(record.supervisor_after.main_pid, 123),
          %{record | process_marker_before: %{state: :live}},
          %{record | process_marker_after: %{state: :stale, pid: 123, alive: true}},
          put_in(record.files_after.main.mtime, record.files_after.main.mtime + 1),
          put_in(record.files_after.shm, %{size: 1, mtime: 0, sha256: String.duplicate("a", 64)}),
          %{record | files_before: Map.delete(record.files_before, :wal)},
          %{
            record
            | files_before:
                Map.put(
                  record.files_before,
                  :main,
                  Map.put(record.files_before.main, :sha256, String.duplicate("a", 64))
                ),
              files_after:
                Map.put(
                  record.files_after,
                  :main,
                  Map.put(record.files_after.main, :sha256, String.duplicate("a", 64))
                )
          }
        ] do
      assert {:error, :invalid_stopped_provenance} =
               Format32.preflight(path, provenance: invalid, scratch_root: root)
    end
  end

  test "rejects correct-checksum unknown, derived and wrong-kind record addresses", %{
    root: root,
    path: path
  } do
    alias AttentionServer.Store.{RecordCodec, RecordTable}

    for address <- [
          {:field, :touched_keys},
          {:row, :future_family, "x"},
          {:field, :persons},
          {:member, :bounce_discussed_messages, "x"},
          {:origin_feed, {"p", "a"}, {:receipt, "x"}},
          {:advisory, {"p", "a", "s"}, {:delivery_ack, 1}}
        ] do
      {:ok, db} = Sqlite3.open(path)
      {key, payload, checksum} = RecordCodec.encode_row(address, true)

      :ok =
        RecordTable.run(
          db,
          "INSERT INTO relay_records (key,payload,checksum,account) VALUES (?,?,?,0)",
          [{:blob, key}, {:blob, payload}, {:blob, checksum}]
        )

      Sqlite3.close(db)

      assert {:error, :unsupported_source_record_address} =
               Format32.preflight(path,
                 provenance: AttentionServer.MigrationFixtures.provenance(path),
                 scratch_root: root
               )

      {:ok, db} = Sqlite3.open(path)
      :ok = RecordTable.run(db, "DELETE FROM relay_records WHERE key = ?", [{:blob, key}])
      Sqlite3.close(db)
    end
  end
end
