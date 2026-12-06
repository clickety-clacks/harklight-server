defmodule AttentionServer.Repository.Postgres.Via do
  @moduledoc false

  alias AttentionServer.Via
  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  @hosted_notice_origin AttentionServer.Message.hosted_notice_sender()

  # The `via` for a recorded origin key, read from the principal row. The
  # owner's own device is a device here too, as in the FORMAT32 engine.
  def origin(@hosted_notice_origin), do: {:ok, Via.harklight()}

  def origin(key) when is_binary(key) do
    case Transaction.query(
           "SELECT kind, attributes FROM harklight.principals WHERE key = $1",
           [key]
         ) do
      {:ok, %{rows: [[kind, attributes]]}} when kind in ["owner", "device", "agent"] ->
        label =
          case Attributes.decode(attributes) do
            {:ok, %{label: label}} -> label
            _ -> nil
          end

        {:ok, Via.device(key, label)}

      {:ok, _} ->
        {:ok, nil}

      {:error, _} ->
        {:error, :storage_unavailable}
    end
  end

  def origin(_key), do: {:ok, nil}
end
