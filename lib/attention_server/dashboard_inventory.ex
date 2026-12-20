defmodule AttentionServer.DashboardInventory do
  @moduledoc """
  Read-only device facts for an authenticated person or explicit self-host owner.

  A current owner key or enrolled device key selects its own person. This does
  not grant account-wide visibility. The self-hosted server can designate one
  owner person in trusted operator configuration; only that person's current
  owner key can select the account-wide metadata view. Hosted adapters should
  use the person-scoped functions. Neither view infers presence from enrollment.
  """

  alias AttentionServer.{ConnectorGrants, DashboardConnections, Engine, Via}

  @agent_marker "agent_connection"

  def for_owner(%Engine{} = engine, person, owner_key) do
    case Engine.owner_revision(engine, person, owner_key) do
      {:ok, _revision} -> {:ok, snapshot(engine, {:person, person}, person)}
      _ -> {:error, :forbidden}
    end
  end

  def for_device(%Engine{} = engine, device_key) do
    case Map.get(engine.devices, device_key) do
      %{person: person, revoked: false} ->
        {:ok, snapshot(engine, {:person, person}, person)}

      _ ->
        {:error, :forbidden}
    end
  end

  def for_account_owner(
        %Engine{} = engine,
        configured_owner_person,
        owner_key
      ) do
    case Engine.owner_revision(engine, configured_owner_person, owner_key) do
      {:ok, _revision} when is_binary(configured_owner_person) ->
        {:ok, snapshot(engine, :all, "Server owner")}

      _ ->
        {:error, :forbidden}
    end
  end

  @doc "The names of each person's current connections, by person."
  def device_names(%Engine{} = engine) do
    engine
    |> snapshot(:all, nil)
    |> Map.fetch!(:devices)
    |> Enum.reject(& &1.revoked)
    |> Enum.group_by(& &1.person_name, & &1.label)
  end

  defp snapshot(engine, scope, display_name) do
    device_rows =
      engine.devices
      |> Enum.filter(fn {_key, device} ->
        visible_person?(scope, device.person) and
          not DashboardConnections.connector_connection?(device)
      end)
      |> Enum.map(fn {key, device} ->
        %{
          device_id: key,
          label: device_label(device, key),
          person_name: device.person,
          revoked: device.revoked,
          connection: :unknown,
          kind: if(Map.get(device, @agent_marker) == true, do: "agent", else: "device"),
          added_at: Map.get(device, :enrolled_at),
          # Only the Harklight iPhone app enrolls a device that is not an agent
          # connection; a row without that enrolment is shown as a Device.
          platform:
            if(Map.get(device, @agent_marker) != true and is_integer(Map.get(device, :enrolled_at)),
              do: "ios"
            )
        }
      end)

    # A connector grant (an MCP client) is listed once, by its grant id, with
    # the state of its agent connection when it has one.
    connector_rows =
      engine.connector_grants
      |> Enum.filter(fn {_id, grant} -> visible_person?(scope, grant.person) end)
      |> Enum.map(fn {id, grant} ->
        connection = Map.get(engine.devices, ConnectorGrants.connection_key(id), %{})

        %{
          device_id: id,
          label: Via.connector(id, Map.get(grant, :label))["label"],
          person_name: grant.person,
          revoked: grant.revoked or Map.get(connection, :revoked) == true,
          connection: :unknown,
          kind: "connector",
          added_at: Map.get(connection, :enrolled_at)
        }
      end)

    devices = Enum.sort_by(device_rows ++ connector_rows, & &1.device_id)

    waiting =
      engine.pending_enrollments
      |> Enum.filter(fn {_code, item} ->
        visible_person?(scope, item.person) and item.state == :pending
      end)
      |> Enum.map(fn {code, item} ->
        %{
          code: code,
          label: item.label,
          person_name: item.person,
          device_id: item.key,
          kind: if(Map.get(item, :enrollment_kind) == "device", do: "device", else: "agent")
        }
      end)
      |> Enum.sort_by(& &1.code)

    %{person_name: display_name, devices: devices, waiting: waiting}
  end

  defp visible_person?({:person, person}, candidate), do: candidate == person
  defp visible_person?(:all, candidate) when is_binary(candidate), do: true
  defp visible_person?(:all, nil), do: true

  defp device_label(%{label: label}, _key) when is_binary(label) and label != "", do: label
  defp device_label(_device, key), do: "Device " <> String.slice(key, 0, 8)
end
