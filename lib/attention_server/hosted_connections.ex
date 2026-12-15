defmodule AttentionServer.HostedConnections do
  @moduledoc """
  A person's devices, agent connections and signed-in browsers, as the Hosted
  component's Connections page shows them (docs/hosted-connections.md).

  Connector grants are left out, and so is a grant's agent connection: Hosted
  lists its own grants. Removed connections are left out.

  A device's kind and platform are the ones Connections shows. Last active
  comes from the per-connection use record (`AttentionServer.ApiVersions.Connections`).
  """

  alias AttentionServer.{BrowserAuth, DashboardConnections, Engine}
  alias AttentionServer.ApiVersions.Connections

  @agent_marker "agent_connection"
  @web_name "Web browser"

  @doc "The person's connections."
  def list(%Engine{} = engine, db, person, now) do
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
      for {id, created} <- browser_sessions(db, person, now) do
        %{
          "id" => id,
          "name" => @web_name,
          "kind" => "web",
          "platform" => nil,
          "added_at" => created,
          "created_at" => created,
          "last_active_at" => Map.get(used, {"browser", id})
        }
      end

    %{"connections" => Enum.sort_by(devices ++ browsers, & &1["id"])}
  end

  @doc """
  What `id` names among the person's connections: `{:device, key}` for a device
  or agent connection, `{:browser, session_hash}` for a signed-in browser, or
  `:not_found` (including removed connections and connector connections).
  """
  def lookup(%Engine{} = engine, db, person, id, now) when is_binary(id) do
    case Map.get(engine.devices, id) do
      %{person: ^person, revoked: false} = device ->
        if DashboardConnections.connector_connection?(device), do: :not_found, else: {:device, id}

      nil ->
        case List.keyfind(browser_sessions(db, person, now), id, 0) do
          {^id, _created} -> {:browser, Base.decode16!(id, case: :lower)}
          nil -> :not_found
        end

      _ ->
        :not_found
    end
  end

  def lookup(_engine, _db, _person, _id, _now), do: :not_found

  # The person's browser sessions, by the lowercase hex of the session hash.
  defp browser_sessions(nil, _person, _now), do: []

  defp browser_sessions(db, person, now) do
    case BrowserAuth.list_sessions(db, person, now) do
      {:ok, rows} ->
        Enum.map(rows, fn [hash, created, _key, _revision] -> {Base.encode16(hash, case: :lower), created} end)

      _ ->
        []
    end
  end

  defp label(%{label: label}, _key) when is_binary(label) and label != "", do: label
  defp label(_row, key), do: "Device " <> String.slice(key, 0, 8)
end
