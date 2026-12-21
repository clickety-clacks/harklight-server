defmodule AttentionServer.Repository.Postgres.DeviceChanges do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.{Context, Resources}
  alias AttentionServer.Repository.RecipientItems
  alias AttentionServer.Repository.Postgres.{Certificates, EntryViews, InboxCounts, InboxRanks, Settings, SharedFeed, Streams, Transaction}

  @max_cursor 9_223_372_036_854_775_807

  def scope(%Context{principal: %{person: person}}), do: person
  def opened(_ctx), do: :ok
  def closed(_ctx), do: :ok
  def focus(_ctx), do: :skip

  # The stream releases its database connection before it encodes, sends or
  # waits. Recheck the device and account in the same snapshot as each page.
  def read(%Context{principal: %{key: key, person: person} = viewer, params: params,
                    shared_features: flags}, cursor, limit) do
    Transaction.snapshot(fn ->
      with {:ok, ^person, :device} <- Certificates.resolve(key, params.deployment_mode),
           :ok <- Settings.check_active(person),
           :ok <- SharedFeed.validate(viewer, viewer.shared_capability, flags, :person_changes, %{}, cursor) do
        read(viewer, cursor, limit)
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

  def read(%{person: person} = viewer, cursor, limit) do
    with :ok <- InboxRanks.source_ready(person),
         true <- cursor <= @max_cursor,
         {:ok, rows, more, position} <- Streams.person_page(person, cursor, limit),
         {:ok, changes} <- render(viewer, rows) do
      {:ok, {changes, more, position}}
    else
      false -> {:error, :cursor_expired}
      {:error, :cursor_expired} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  def read_heartbeat(%Context{principal: %{key: key, person: person,
                         shared_capability: %{shared?: false, continuation: nil}},
                         params: %{deployment_mode: mode}} = ctx, cursor, limit)
      when cursor <= @max_cursor do
    case Certificates.idle_feed_status(key, person, mode, cursor) do
      :at_head -> {:ok, [], false, cursor}
      :read -> read(ctx, cursor, limit)
      error -> error
    end
  end

  def read_heartbeat(ctx, cursor, limit), do: read(ctx, cursor, limit)

  defp render(viewer, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, changes} ->
      case project(viewer, row, ChangeLog.decode_resource(row.resource_id)) do
        {:ok, data} ->
          change = %{"rev" => row.rev, "kind" => row.kind, "data" => data}
          {:cont, {:ok, [change | changes]}}

        :skip ->
          {:cont, {:ok, changes}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end

  defp project(viewer, %{kind: "item", rev: rev}, {:item, key}) do
    with {:ok, item_id} <- ordinary_item_id(viewer.person, key),
         {:ok, %{"item" => item}} <- RecipientItems.item(:postgres, viewer, item_id) do
      {:ok, Resources.stamp(item, rev)}
    else
      {:error, :not_found} -> :skip
      {:error, _} = error -> error
    end
  end

  defp project(viewer, %{kind: "item_removed"}, {:item, key}) do
    with {:ok, item_id} <- ordinary_item_id(viewer.person, key) do
      {:ok, %{"item_id" => item_id}}
    end
  end

  defp project(viewer, %{kind: "entry", rev: rev}, {:entry, position}),
    do: EntryViews.feed_change(viewer.person, position, rev)

  defp project(%{shared_capability: %{shared?: true, groups?: groups?}} = viewer,
         %{kind: "item", rev: rev}, {:shared_item, id}) do
    case SharedFeed.item(viewer.person, id, groups?) do
      {:ok, %{"item" => item}} -> {:ok, Resources.stamp(item, rev)}
      error -> error
    end
  end

  defp project(%{shared_capability: %{shared?: true, groups?: groups?}} = viewer,
         %{kind: "counts"}, kind)
       when kind in [:counts, :shared_counts] or (groups? and kind == :group_counts),
       do: SharedFeed.counts(viewer.person, groups?)

  defp project(viewer, %{kind: "counts"}, :counts), do: InboxCounts.read(viewer.person)

  defp project(viewer, %{kind: "settings", rev: rev}, :settings) do
    with {:ok, view} <- Settings.for_person(viewer.person),
         {:ok, %{"settings" => settings}} <- Settings.project(view, viewer) do
      {:ok, Resources.stamp(settings, rev)}
    end
  end

  # An ordinary feed still consumes the underlying shared rows.
  defp project(_viewer, %{kind: "item"}, {:shared_item, _}), do: :skip
  defp project(%{shared_capability: %{shared?: true}}, %{kind: "entry"}, {:shared_entry, _}),
    do: {:error, :storage_unavailable}

  defp project(_viewer, %{kind: "entry"}, {:shared_entry, _}), do: :skip
  defp project(_viewer, %{kind: "counts"}, kind) when kind in [:shared_counts, :group_counts], do: :skip
  defp project(_viewer, _row, _resource), do: {:error, :storage_unavailable}

  defp ordinary_item_id(person, {sender, external}) do
    case Transaction.query(
           """
           SELECT recipient.item_id
           FROM harklight.messages AS message
           JOIN harklight.message_recipients AS recipient ON recipient.message_id=message.id
             AND recipient.person_id=message.person_id
           WHERE message.person_id=$1 AND message.sender_id=$2 AND message.message_id=$3
             AND message.kind='ordinary'
           """,
           [person, sender, external]
         ) do
      {:ok, %{rows: [[item]]}} -> {:ok, item}
      {:ok, %{rows: []}} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end
end
