defmodule AttentionServer.HostedConnections do
  @moduledoc """
  A person's devices, agent connections and waiting requests, as the Hosted
  component's Connections list shows them (docs/hosted-connections.md).

  Everything here is read from data the Server already keeps. Connector grants
  are left out, and so is a grant's agent connection: Hosted lists its own
  grants. Removed connections are left out.

  A row's kind follows the enrolment's agent marker, except that a device the
  API-use record has recorded as an app device (it read the person feed) is an
  app whatever its enrolment said. Last active comes from the same record, so
  only app devices have it.
  """

  alias AttentionServer.{DashboardConnections, Engine}
  alias AttentionServer.ApiVersions.Connections

  @agent_marker "agent_connection"

  @doc "The person's rows, in the order of their ids."
  def list(%Engine{} = engine, db, person) do
    used = Connections.device_use(db, person)

    connected =
      for {key, %{person: ^person, revoked: false} = device} <- engine.devices,
          not DashboardConnections.connector_connection?(device) do
        app? = Map.get(device, @agent_marker) != true or Map.has_key?(used, key)

        %{
          "id" => key,
          "name" => label(device, key),
          "kind" => if(app?, do: "app", else: "agent"),
          "state" => "connected",
          "added_at_ms" => integer_or_nil(Map.get(device, :enrolled_at)),
          "last_active_ms" => if(app?, do: Map.get(used, key))
        }
      end

    pending =
      for {code, %{person: ^person, state: :pending} = item} <- engine.pending_enrollments do
        %{
          "id" => item.key,
          "name" => label(item, item.key),
          "kind" => if(Map.get(item, :enrollment_kind) == "device", do: "app", else: "agent"),
          "state" => "pending",
          "added_at_ms" => nil,
          "last_active_ms" => nil,
          "review_path" => "/devices/waiting/" <> code
        }
      end

    Enum.sort_by(connected ++ pending, & &1["id"])
  end

  @doc """
  Whether `id` is one of the person's devices or agent connections that
  Connections' "Remove device permanently" applies to: `:remove`, `:removed`
  when it already was, or `:not_found`.
  """
  def removable(%Engine{} = engine, person, id) do
    case Map.get(engine.devices, id) do
      %{person: ^person} = device ->
        cond do
          DashboardConnections.connector_connection?(device) -> :not_found
          device.revoked -> :removed
          true -> :remove
        end

      _ ->
        :not_found
    end
  end

  defp label(%{label: label}, _key) when is_binary(label) and label != "", do: label
  defp label(_row, key), do: "Device " <> String.slice(key, 0, 8)

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_value), do: nil
end
