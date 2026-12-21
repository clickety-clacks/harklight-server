defmodule AttentionServer.Repository.Postgres.AgentChanges do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.Context

  alias AttentionServer.Repository.Postgres.{
    AgentMessage,
    Certificates,
    Settings,
    Streams,
    Transaction
  }

  @max_cursor 9_223_372_036_854_775_807

  def scope(%Context{principal: %{person: person, key: origin}}), do: {:agent, person, origin}
  def opened(_ctx), do: :ok
  def closed(_ctx), do: :ok
  def focus(_ctx), do: :skip

  def read(_ctx, cursor, _limit) when cursor > @max_cursor, do: {:error, :cursor_expired}

  def read(%Context{principal: %{person: person, key: origin}, params: params}, cursor, limit) do
    scope = {person, origin}
    mode = params.deployment_mode

    Transaction.snapshot(fn ->
      with {:ok, ^person, :device} <- Certificates.resolve(origin, mode),
           :ok <- Settings.check_active(person),
           {:ok, rows, more, position} <-
             Streams.agent_page(scope, cursor, limit, params.session, false),
           {:ok, changes} <- render(scope, rows, mode) do
        {:ok, {changes, more, position}}
      else
        {:ok, _, _} -> {:error, :unauthorized}
        error -> error
      end
    end)
    |> case do
      {:ok, {changes, more, position}} -> {:ok, changes, more, position}
      error -> error
    end
  end

  defp render(scope, rows, mode) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, changes} ->
      case project(scope, row, mode) do
        {:ok, data} ->
          change = %{"rev" => row.rev, "kind" => row.kind, "data" => data}
          {:cont, {:ok, [change | changes]}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end

  defp project(
         {person, origin} = scope,
         %{kind: "message", resource_id: resource, rev: rev},
         mode
       ) do
    with {:item, {sender, external}} <- ChangeLog.decode_resource(resource),
         {:ok, %{rows: [[item]]}} <-
           Transaction.query(
             """
             SELECT recipient.item_id
             FROM harklight.messages AS message
             JOIN harklight.message_recipients AS recipient ON recipient.message_id=message.id
               AND recipient.person_id=message.person_id
             WHERE message.person_id=$1 AND message.origin_key=$2 AND message.sender_id=$3
               AND message.message_id=$4 AND message.kind='ordinary'
             """,
             [person, origin, sender, external]
           ),
         {:ok, %{"message" => %{"rev" => ^rev} = message}} <- AgentMessage.read(scope, item, mode) do
      {:ok, message}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  # Keep the caller's saved position when a retained row cannot be projected.
  defp project(_scope, _row, _mode), do: {:error, :storage_unavailable}
end
