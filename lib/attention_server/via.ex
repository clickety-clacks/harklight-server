defmodule AttentionServer.Via do
  @moduledoc """
  The proven connection an item or entry came through, derived from its
  recorded origin. The sender name is only a friendly label the agent picks;
  `via` is what the Server actually knows.

  - `device`: an approved device or agent connection, labeled with its
    current Devices label. A removed connection keeps its last label.
  - `connector`: a Hosted connector grant, labeled with the label given at
    provision, or `Connector`. This covers the grant's agent connection too;
    its authority is that of any agent connection.
  - `harklight`: the Server's own notices and entries. Only the Server
    produces this kind.
  """

  alias AttentionServer.Message

  @hosted_notice_origin Message.hosted_notice_sender()
  @connector_prefix "hosted-connector:"
  @unnamed_device "Unnamed device"
  @default_connector "Connector"

  @doc "The Server's own `via`."
  def harklight, do: %{"kind" => "harklight", "label" => "Harklight", "id" => "harklight"}

  @doc "The `via` for an origin key in the engine, or nil when it names nothing known."
  def origin(_engine, @hosted_notice_origin), do: harklight()

  def origin(engine, @connector_prefix <> id) do
    case Map.get(engine.connector_grants, id) do
      %{} = grant -> connector(id, Map.get(grant, :label))
      nil -> nil
    end
  end

  def origin(engine, key) when is_binary(key) do
    case Map.get(engine.devices, key) do
      %{"connector_grant" => id} = device when is_binary(id) ->
        connector(id, Map.get(device, :label))

      %{} = device ->
        device(key, Map.get(device, :label))

      nil ->
        if Map.has_key?(engine.agents, key), do: device(key, nil), else: nil
    end
  end

  def origin(_engine, _key), do: nil

  @doc "A device `via` from a stored device label."
  def device(key, label) do
    label = if is_binary(label) and label != "", do: label, else: @unnamed_device
    %{"kind" => "device", "label" => label, "id" => key}
  end

  def connector(id, label) do
    label = if is_binary(label) and label != "", do: label, else: @default_connector
    %{"kind" => "connector", "label" => label, "id" => id}
  end

  @doc "Adds `via` to a wire map when it is known."
  def put(wire, nil), do: wire
  def put(wire, via), do: Map.put(wire, "via", via)

  @doc """
  Adds `via` to a projected entry by its author: entries the item's origin
  wrote carry the item's `via`, Server entries carry Harklight's, and person
  entries carry none.
  """
  def put_entry(%{"author" => author} = entry, item_via) when author in ["origin", "agent", "sender"],
    do: put(entry, item_via)

  def put_entry(%{"author" => "server"} = entry, _item_via), do: put(entry, harklight())
  def put_entry(entry, _item_via), do: entry

  @doc """
  The connector label given at provision: trimmed with whitespace runs
  collapsed, at most 200 characters. Empty is the same as absent.
  """
  def normalize_label(value) when is_binary(value) do
    label = value |> String.split() |> Enum.join(" ") |> String.slice(0, 200)
    if label == "", do: nil, else: label
  end

  def normalize_label(_), do: nil
end
