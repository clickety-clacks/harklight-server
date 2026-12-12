defmodule AttentionServer.HostedConnections do
  @moduledoc """
  A person's devices, agent connections, signed-in browsers and waiting
  requests, as the Hosted component's Connections page shows them
  (docs/hosted-connections.md).

  Connector grants are left out, and so is a grant's agent connection: Hosted
  lists its own grants. Removed connections are left out.

  A device's kind and platform are the ones Connections shows. Last active
  comes from the per-connection use record (`AttentionServer.ApiVersions.Connections`).
  """

  alias AttentionServer.{DashboardConnections, Engine}
  alias AttentionServer.ApiVersions.Connections
  alias AttentionServer.Store.RecordTable

  @agent_marker "agent_connection"
  @web_name "Web browser"

  @doc "The person's connections and waiting requests."
  def list(%Engine{} = engine, db, person) do
    used = Connections.use_times(db, person)

    devices =
      for {key, %{person: ^person, revoked: false} = device} <- engine.devices,
          not DashboardConnections.connector_connection?(device) do
        # A device recorded as reading the person feed is the app, whatever
        # its enrolment said (app builds before enrolment kinds were sent
        # enrolled as agent connections).
        agent? =
          Map.get(device, @agent_marker) == true and not Map.has_key?(used, {"device", key})

        enrolled_at = Map.get(device, :enrolled_at)

        %{
          "id" => key,
          "name" => label(device, key),
          "kind" => if(agent?, do: "agent", else: "device"),
          # As Connections shows it: only the Harklight iPhone app enrolls a
          # device that is not an agent connection.
          "platform" => if(not agent? and is_integer(enrolled_at), do: "ios"),
          "added_at" => if(is_integer(enrolled_at), do: enrolled_at),
          "last_active_at" => Map.get(used, {"device", key}) || Map.get(used, {"agent", key})
        }
      end

    browsers =
      for id <- browser_sessions(db, person) do
        %{
          "id" => id,
          "name" => @web_name,
          "kind" => "web",
          "platform" => nil,
          "added_at" => nil,
          "last_active_at" => Map.get(used, {"browser", id})
        }
      end

    waiting =
      for {code, %{person: ^person, state: :pending} = item} <- engine.pending_enrollments do
        %{
          "code" => code,
          "name" => label(item, item.key),
          "kind" => if(Map.get(item, :enrollment_kind) == "device", do: "device", else: "agent")
        }
      end

    %{
      "connections" => Enum.sort_by(devices ++ browsers, & &1["id"]),
      "waiting" => Enum.sort_by(waiting, & &1["code"])
    }
  end

  @doc """
  What `id` names among the person's connections: `{:device, key}` for a device
  or agent connection, `{:browser, session_hash}` for a signed-in browser, or
  `:not_found` (including removed connections and connector connections).
  """
  def lookup(%Engine{} = engine, db, person, id) when is_binary(id) do
    case Map.get(engine.devices, id) do
      %{person: ^person, revoked: false} = device ->
        if DashboardConnections.connector_connection?(device), do: :not_found, else: {:device, id}

      nil ->
        if id in browser_sessions(db, person),
          do: {:browser, Base.decode16!(id, case: :lower)},
          else: :not_found

      _ ->
        :not_found
    end
  end

  def lookup(_engine, _db, _person, _id), do: :not_found

  # The person's browser sessions, by the lowercase hex of the session hash.
  defp browser_sessions(nil, _person), do: []

  defp browser_sessions(db, person) do
    case RecordTable.select(
           db,
           "SELECT session_hash FROM harklight_browser_sessions WHERE person_id = ?",
           [person]
         ) do
      {:ok, rows} -> Enum.map(rows, fn [hash] -> Base.encode16(hash, case: :lower) end)
      _ -> []
    end
  end

  defp label(%{label: label}, _key) when is_binary(label) and label != "", do: label
  defp label(_row, key), do: "Device " <> String.slice(key, 0, 8)
end
