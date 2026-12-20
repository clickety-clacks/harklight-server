defmodule AttentionServer.FileStorage do
  @moduledoc """
  Byte storage boundary for retained files. Metadata, authorization, admission
  and retention belong to the caller. All functions perform I/O in the calling
  process; call them outside the serialized Relay.

  This preparatory adapter is not selected by Server startup yet. Existing
  Store paths keep using local disk until the integration slice lands.
  """

  @callback put_file(term(), String.t(), Path.t()) :: :ok | {:error, :storage_unavailable}
  @callback fetch_file(term(), String.t(), Path.t()) :: :ok | {:error, :storage_unavailable}
  @callback delete(term(), String.t()) :: :ok | {:error, :storage_unavailable}

  @doc "Copy verified bytes to the selected backend, keeping the source for retry."
  def put_file({adapter, config}, key, source), do: adapter.put_file(config, key, source)

  @doc "Fetch bytes to a caller-owned temporary path; existing download checks still apply."
  def fetch_file({adapter, config}, key, destination),
    do: adapter.fetch_file(config, key, destination)

  @doc "Delete bytes after durable metadata releases their last reference."
  def delete({adapter, config}, key), do: adapter.delete(config, key)
end
