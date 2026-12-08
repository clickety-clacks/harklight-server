defmodule AttentionServer.DashboardConnections do
  @moduledoc """
  The person's connections as the dashboard's Connections page names them: devices
  and agent connections (engine device rows) and Hosted connector grants (MCP
  clients). A connector's id is its grant id. When a grant has its agent
  connection device row (marked `"connector_grant"`), that row is the same
  connection and is not a separate entry.

  Rename changes only stored labels the approval name and a connector
  re-provision already write; nothing here is a new stored format.
  """

  alias AttentionServer.{Engine, Message}

  @connector_marker "connector_grant"
  @max_name 200

  @doc "Whether `id` has the shape of a connection id: a device key or a grant id."
  def valid_id?(id) when is_binary(id),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, id) or Message.uuid_v4?(id)

  def valid_id?(_id), do: false

  @doc "Whether a device row is a connector grant's agent connection."
  def connector_connection?(device), do: is_binary(Map.get(device, @connector_marker))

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
  the label of its agent connection when it has one.
  """
  def rename(engine, person, id, name) do
    case lookup(engine, person, id) do
      {_, %{revoked: true}} ->
        {:error, :not_found}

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
  defp put_changed(engine, field, key, _old, row), do: Engine.put_row(engine, field, key, row)
end
