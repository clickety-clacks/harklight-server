defmodule AttentionServer.HostedDevices do
  @moduledoc """
  Devices for one Hosted person, as the Hosted loopback listener serves them
  (`docs/hosted-devices-api.md`). These are projections and label changes over
  the engine rows the dashboard's Devices already uses; nothing here is a new
  stored format.

  A connection is a device or agent connection (an engine device row) or a
  Hosted connector grant. A connector's id is its grant id. When a grant also
  has an agent connection device row (marked `"connector_grant"`), that row is
  the same connection and is not listed separately.
  """

  alias AttentionServer.Via

  @agent_marker "agent_connection"
  @connector_marker "connector_grant"
  @max_name 200

  @doc "This person's connections, sorted by id. Removed ones only when asked."
  def connections(engine, person, native_sessions, include_removed?) do
    devices =
      for {key, %{person: ^person} = device} <- engine.devices,
          not connector_connection?(device),
          do: device_row(key, device, native_sessions)

    connectors =
      for {id, %{person: ^person} = grant} <- engine.connector_grants,
          do: connector_row(id, grant)

    (devices ++ connectors)
    |> Enum.filter(&(include_removed? or &1["state"] == "active"))
    |> Enum.sort_by(& &1["id"])
  end

  @doc "One of this person's connections by id, or nil."
  def connection(engine, person, id, native_sessions) do
    case lookup(engine, person, id) do
      {:device, device} -> device_row(id, device, native_sessions)
      {:connector, grant} -> connector_row(id, grant)
      nil -> nil
    end
  end

  @doc "Which kind of connection `id` names for this person, with its row."
  def lookup(engine, person, id) when is_binary(id) do
    case {Map.get(engine.devices, id), Map.get(engine.connector_grants, id)} do
      {%{person: ^person} = device, _} ->
        if connector_connection?(device), do: nil, else: {:device, device}

      {_, %{person: ^person} = grant} ->
        {:connector, grant}

      _ ->
        nil
    end
  end

  def lookup(_engine, _person, _id), do: nil

  @doc "A pending request as the list shows it."
  def pending_row(code, item) do
    %{
      "code" => code,
      "name" => item.label,
      "kind" => if(Map.get(item, :enrollment_kind) == "device", do: "device", else: "agent"),
      "key" => item.key,
      "expires_at_ms" => item.expires_at
    }
  end

  @doc """
  A connection name: trimmed with whitespace runs collapsed, 1 to 200
  characters.
  """
  def normalize_name(name) when is_binary(name) do
    name = name |> String.split() |> Enum.join(" ")
    if name == "" or String.length(name) > @max_name, do: :error, else: {:ok, name}
  end

  def normalize_name(_name), do: :error

  @doc """
  Renames a connection: the device label, or the connector grant's label and
  the label of its agent connection when it has one. Both are the stored
  fields a re-provision with a label or an approval name already writes.
  """
  def rename(engine, person, id, name) do
    case lookup(engine, person, id) do
      {:device, device} ->
        {:ok, put_changed(engine, :devices, id, device, %{device | label: name})}

      {:connector, grant} ->
        engine = put_changed(engine, :connector_grants, id, grant, Map.put(grant, :label, name))

        engine =
          Enum.reduce(engine.devices, engine, fn
            {key, %{@connector_marker => ^id, person: ^person} = device}, acc ->
              put_changed(acc, :devices, key, device, %{device | label: name})

            _, acc ->
              acc
          end)

        {:ok, engine}

      nil ->
        {:error, :not_found}
    end
  end

  defp put_changed(engine, _field, _key, row, row), do: engine

  defp put_changed(engine, field, key, _old, row),
    do: AttentionServer.Engine.put_row(engine, field, key, row)

  defp device_row(key, device, native_sessions) do
    kind = if Map.get(device, @agent_marker) == true, do: "agent", else: "device"
    enrolled_at = Map.get(device, :enrolled_at)

    %{
      "id" => key,
      "kind" => kind,
      "name" => Via.device(key, Map.get(device, :label))["label"],
      "state" => if(device.revoked, do: "removed", else: "active")
    }
    |> put_known("created_at_ms", enrolled_at || Map.get(native_sessions, key))
    |> put_known("platform", if(kind == "device" and ios?(key, enrolled_at, native_sessions), do: "ios"))
  end

  # The Harklight iPhone app is the only client that signs in natively or
  # enrolls a phone ("device" kind, approved without the agent marker).
  defp ios?(key, enrolled_at, native_sessions),
    do: Map.has_key?(native_sessions, key) or is_integer(enrolled_at)

  defp connector_row(id, grant) do
    %{
      "id" => id,
      "kind" => "connector",
      "name" => Via.connector(id, Map.get(grant, :label))["label"],
      "state" => if(grant.revoked, do: "removed", else: "active")
    }
  end

  defp connector_connection?(device), do: is_binary(Map.get(device, @connector_marker))

  defp put_known(row, _field, nil), do: row
  defp put_known(row, field, value), do: Map.put(row, field, value)
end
