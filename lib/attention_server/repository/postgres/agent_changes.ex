defmodule AttentionServer.Repository.Postgres.AgentChanges do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.Context

  alias AttentionServer.Repository.Postgres.{
    AgentMessage,
    Certificates,
    GroupAgent,
    LegacyAdvisoryIndex,
    Settings,
    SharedFeed,
    Streams,
    Transaction
  }

  @max_cursor 9_223_372_036_854_775_807

  def scope(%Context{principal: %{person: person, key: origin}}), do: {:agent, person, origin}
  def opened(_ctx), do: :ok
  def closed(_ctx), do: :ok
  def focus(_ctx), do: :skip

  def read(_ctx, cursor, _limit) when cursor > @max_cursor, do: {:error, :cursor_expired}

  def read(%Context{principal: %{person: person, key: origin} = principal,
                    params: params, shared_features: flags}, cursor, limit) do
    scope = {person, origin}
    mode = params.deployment_mode

    Transaction.snapshot(fn ->
      with {:ok, ^person, :device} <- Certificates.resolve(origin, mode),
           :ok <- Settings.check_active(person),
           :ok <- SharedFeed.validate(principal, params.capability, flags, :agent_changes,
             %{session: params.session}, cursor),
           {:ok, rows, more, position} <-
             Streams.agent_page(scope, cursor, limit, params.session, params.capability.shared?),
           {:ok, changes} <- render(scope, rows, mode, params.capability.groups?) do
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

  defp render(scope, rows, mode, groups?) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, changes} ->
      case render_row(scope, row, mode, groups?) do
        {:ok, kind, data} ->
          change = %{"rev" => row.rev, "kind" => kind, "data" => data}
          {:cont, {:ok, [change | changes]}}

        :skip ->
          {:cont, {:ok, changes}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end

  defp render_row(scope, %{kind: "shared_message", resource_id: "shared-message:" <> id, rev: rev}, _mode, groups?) do
    case GroupAgent.message(scope, id, groups?) do
      {:ok, %{"message" => %{"rev" => ^rev} = message}} -> {:ok, "message", message}
      :skip -> :skip
      _ -> {:error, :storage_unavailable}
    end
  end

  defp render_row(scope, %{kind: "shared_answer", resource_id: "shared-answer:" <> id}, _mode, groups?) do
    case GroupAgent.answer(scope, id, groups?) do
      {:ok, answer} -> {:ok, "answer", answer}
      :skip -> :skip
      _ -> {:error, :storage_unavailable}
    end
  end

  defp render_row(scope, %{kind: "shared_seen", resource_id: "shared-seen:" <> id}, _mode, groups?) do
    case GroupAgent.seen(scope, id, groups?) do
      {:ok, seen} -> {:ok, "acknowledged", seen}
      :skip -> :skip
      error -> error
    end
  end

  defp render_row(scope, row, mode, _groups?) do
    with {:ok, data} <- project(scope, row, mode), do: {:ok, row.kind, data}
  end

  defp project(
         scope,
         %{kind: "message", resource_id: resource, rev: rev},
         mode
       ) do
    with {:item, {sender, external}} <- ChangeLog.decode_resource(resource),
         {:ok, item} <- item_id(scope, sender, external),
         {:ok, %{"message" => %{"rev" => ^rev} = message}} <- AgentMessage.read(scope, item, mode) do
      {:ok, message}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp project(
         scope,
         %{kind: "advisory", resource_id: "item-advisory:" <> resource, rev: rev},
         mode
       ) do
    with [id, item] <- String.split(resource, ":", parts: 2),
         {:item, {sender, external}} <- ChangeLog.decode_resource(item) do
      advisory(scope, sender, external, id, rev, mode)
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp project(
         {person, origin} = scope,
         %{kind: "advisory", resource_id: "advisory:" <> id, session: session, rev: rev},
         mode
       ) do
    with {:ok, {sender, external}} <-
           LegacyAdvisoryIndex.message_for_id({person, origin, session}, id) do
      advisory(scope, sender, external, id, rev, mode)
    end
  end

  # Keep the caller's saved position when a retained row cannot be projected.
  defp project(_scope, _row, _mode), do: {:error, :storage_unavailable}

  defp advisory(scope, sender, external, id, rev, mode) do
    with {:ok, item} <- item_id(scope, sender, external),
         {:ok, %{"message" => %{"advisories" => advisories}}} <-
           AgentMessage.read(scope, item, mode),
         %{"decided_at_rev" => decided} = notice <-
           Enum.find(advisories, &(&1["advisory_id"] == id)),
         true <- is_integer(decided) and decided <= rev do
      {:ok, %{"item_id" => item, "advisory" => notice}}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp item_id({person, origin}, sender, external) do
    case Transaction.query(
           """
           SELECT recipient.item_id
           FROM harklight.messages AS message
           JOIN harklight.message_recipients AS recipient ON recipient.message_id=message.id
             AND recipient.person_id=message.person_id
           WHERE message.person_id=$1 AND message.origin_key=$2 AND message.sender_id=$3
             AND message.message_id=$4 AND message.kind='ordinary'
           """,
           [person, origin, sender, external]
         ) do
      {:ok, %{rows: [[item]]}} -> {:ok, item}
      _ -> {:error, :storage_unavailable}
    end
  end
end
