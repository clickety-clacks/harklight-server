defmodule AttentionServer.ActivityLog do
  @moduledoc """
  The record of who did what on a Server a company runs itself: sign-ins,
  failed sign-ins and changes to people, devices and settings.

  It lives in its own table, `harklight_activity`, which person deletion does
  not touch and nothing prunes or edits. It never holds message content.

  There are two ways to add a line:

    * A change the Relay commits puts `activity: event` in its commit audit, so
      the line is written in the same transaction as the change. Inside the
      Relay, build it with the `activity/2` helper there.
    * Anything else, such as a sign-in seen by an HTTP handler, calls
      `AttentionServer.Relay.record_activity/2`.

  An event is a map with `:kind` and any of `:actor_person_id`,
  `:target_person_id`, `:method`, `:address` and `:detail`. Person names are
  filled in as they are at that moment; pass `:actor_name` or `:target_name` to
  set one yourself, such as for a person the same change removes. A device is
  named with `:device_id` (looked up) or `:target_device_name`. `:address` is
  `conn.remote_ip` or nil. `:method` is free text.

  A keyed commit that names no changed record writes nothing, its line
  included. Code already inside the Relay must not call `record_activity/2`,
  which would call itself and drop the line.

  Device and settings changes are recorded by the Relay. An HTTP handler that
  can cause one calls `put_address/1`, and the Relay function it calls sends the
  address along with `call/2`.
  """

  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  @columns ~w(at_ms kind actor_person_id actor_name target_person_id target_name
              target_device_name method address detail)a

  @schema """
  CREATE TABLE IF NOT EXISTS harklight_activity (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    at_ms INTEGER NOT NULL,
    kind TEXT NOT NULL,
    actor_person_id TEXT,
    actor_name TEXT,
    target_person_id TEXT,
    target_name TEXT,
    target_device_name TEXT,
    method TEXT,
    address TEXT,
    detail TEXT
  )
  """

  @address_key :harklight_remote_address

  @doc "An HTTP handler names the address of the request it is serving."
  def put_address(address), do: Process.put(@address_key, address)

  @doc "A Relay call that carries the current request's address, when there is one."
  def call(server, message) do
    case Process.get(@address_key) do
      nil -> GenServer.call(server, message, :infinity)
      address -> GenServer.call(server, {:from_address, address, message}, :infinity)
    end
  end

  @doc "The one place that says which deployments keep the record."
  def enabled?(deployment_mode), do: deployment_mode == :self_hosted

  @doc "Turns an event into a complete row, naming people and devices as they are now."
  def resolve(engine, %{kind: kind} = event, now_ms) when is_binary(kind) do
    device = event[:device_id] && engine.devices[event[:device_id]]
    target = event[:target_person_id] || (device && device.person)

    event
    |> Map.put(:at_ms, now_ms)
    |> Map.put(:target_person_id, target)
    |> Map.put(:actor_name, event[:actor_name] || name(engine, event[:actor_person_id]))
    |> Map.put(:target_name, event[:target_name] || name(engine, target))
    |> Map.put(:target_device_name, event[:target_device_name] || (device && device[:label]))
    |> Map.put(:address, address(event[:address]))
    |> then(fn row -> Map.new(@columns, &{&1, row[&1]}) end)
  end

  # Only a name the person has; never the placeholder shown for those without one.
  defp name(_engine, nil), do: nil
  defp name(engine, person), do: get_in(engine.people_profiles, [person, "display_name"])

  defp address(nil), do: nil
  defp address(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp address(text) when is_binary(text), do: text

  @doc "Writes the line a commit audit carries, if any, inside its transaction."
  def write_audit(db, %{activity: %{} = row}), do: insert(db, row)
  def write_audit(_db, _audit), do: :ok

  @doc "Adds one resolved row."
  def insert(_db, nil), do: :ok

  def insert(db, row) do
    with :ok <- ensure_table(db) do
      RecordTable.run(
        db,
        "INSERT INTO harklight_activity (#{Enum.join(@columns, ", ")}) " <>
          "VALUES (#{Enum.map_join(@columns, ", ", fn _ -> "?" end)})",
        Enum.map(@columns, &row[&1])
      )
    end
  end

  @doc "Newest first: up to `limit` lines older than line `before` (nil for the newest), with the total."
  def page(db, before, limit) do
    with :ok <- ensure_table(db),
         {:ok, [[total]]} <- RecordTable.select(db, "SELECT count(*) FROM harklight_activity", []),
         {:ok, [[newer]]} <-
           RecordTable.select(
             db,
             "SELECT count(*) FROM harklight_activity WHERE ?1 IS NOT NULL AND id >= ?1",
             [before]
           ),
         {:ok, rows} <- select(db, "WHERE ?1 IS NULL OR id < ?1", [before], "LIMIT #{limit}") do
      {:ok, %{rows: rows, total: total, newer: newer}}
    end
  end

  @doc "The same lines without the counts, for reading the whole record a piece at a time."
  def older(db, before, limit) do
    with :ok <- ensure_table(db),
         do: select(db, "WHERE ?1 IS NULL OR id < ?1", [before], "LIMIT #{limit}")
  end

  defp select(db, where, values, limit) do
    keys = [:id | @columns]

    with {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT #{Enum.join(keys, ", ")} FROM harklight_activity #{where} ORDER BY id DESC #{limit}",
             values
           ) do
      {:ok, Enum.map(rows, &Map.new(Enum.zip(keys, &1)))}
    end
  end

  defp ensure_table(db), do: Sqlite3.execute(db, @schema)
end
