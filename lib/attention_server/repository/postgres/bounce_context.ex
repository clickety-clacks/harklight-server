defmodule AttentionServer.Repository.Postgres.BounceContext do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, Transaction}

  @page_size 256

  def retained(%{id: id, item: item, key: {person, _, _} = key}, route, state, sub) do
    with :ok <- EntryViews.ready(person, item),
         {:ok, opened} <- prior_opens(key, Map.keys(state.revisions)),
         false <- MapSet.member?(opened, Tuple.append(key, sub)),
         {:ok, discussed?} <- discussed(id, key),
         {:ok, origin} <- origin_facts(key, route) do
      {:ok,
       Map.merge(origin, %{
         opened_revisions: opened,
         bounce_discussed_messages: if(discussed?, do: MapSet.new([key]), else: MapSet.new())
       })}
    else
      true -> {:error, :storage_unavailable}
      {:error, _} = error -> error
    end
  end

  defp prior_opens(key, revisions) do
    revisions
    |> Enum.chunk_every(@page_size)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn page, {:ok, opened} ->
      addresses =
        Map.new(page, fn sub ->
          member = Tuple.append(key, sub)
          {Attributes.key({:member, :opened_revisions, member}), member}
        end)

      case Transaction.query(
             "SELECT address, body FROM harklight.compatibility_facts WHERE family='opened_revisions' AND address=ANY($1)",
             [Map.keys(addresses)]
           ) do
        {:ok, %{rows: rows}} ->
          if Enum.all?(rows, fn [_, body] -> Attributes.decode(body) == {:ok, true} end) do
            additions = Enum.map(rows, fn [address, _] -> Map.fetch!(addresses, address) end)
            {:cont, {:ok, Enum.into(additions, opened)}}
          else
            {:halt, {:error, :storage_unavailable}}
          end

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  def discussed(id, key), do: discussion_page(id, key, 0)

  def discussed({person, sender, external} = key) do
    with {:ok, %{rows: [[id]]}} <-
           Transaction.query(
             "SELECT id FROM harklight.messages WHERE person_id=$1 AND sender_id=$2 AND message_id=$3 AND kind='ordinary'",
             [person, sender, external]
           ) do
      discussed(id, key)
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp discussion_page(id, key, after_position) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT entry.position, entry.body
             FROM harklight.conversations AS conversation
             JOIN harklight.conversation_entries AS entry ON entry.conversation_id=conversation.id
             WHERE conversation.message_id=$1 AND entry.kind='discussion' AND entry.position>$2
             ORDER BY entry.position LIMIT $3
             """,
             [id, after_position, @page_size]
           ) do
      case discussion(rows, key) do
        {:ok, false} when length(rows) == @page_size ->
          [last, _] = List.last(rows)
          discussion_page(id, key, last)

        result ->
          result
      end
    end
  end

  defp discussion(rows, key) do
    Enum.reduce_while(rows, {:ok, false}, fn [_, body], _ ->
      case Attributes.decode(body) do
        {:ok, %{key: ^key, payload: %{"kind" => "discussion", "author" => "person"}}} ->
          {:halt, {:ok, true}}

        {:ok, %{key: ^key, payload: %{"kind" => "discussion", "author" => "origin"}}} ->
          {:cont, {:ok, false}}

        _ ->
          {:halt, {:error, :storage_unavailable}}
      end
    end)
  end

  defp origin_facts({person, sender, external}, {person, origin, handle} = route) do
    with {:ok, %{rows: [[attributes, origin_high, advisory_high, device_revoked]]}} <-
           Transaction.query(
             """
             SELECT (SELECT attributes FROM harklight.origin_sessions
                      WHERE person_id=$1 AND origin_key=$2 AND handle=$3),
                    (SELECT high FROM harklight.allocation_highs
                      WHERE person_id=$1 AND origin_key=$2 AND session_handle='' AND kind='origin_feed'),
                    (SELECT high FROM harklight.allocation_highs
                      WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'),
                    (SELECT revoked FROM harklight.principals
                      WHERE person_id=$1 AND key=$2 AND kind='device')
             """,
             [person, origin, handle]
           ),
         {:ok, sessions} <- session(route, attributes),
         member = {person, origin, handle, sender, external},
         {:ok, entries} <- origin_revision(member, origin_high || 0, device_revoked, sessions) do
      advisory_feeds =
        if is_integer(advisory_high),
          do: %{route => %{high: advisory_high, entries: %{}, receipts: MapSet.new()}},
          else: %{}

      {:ok,
       %{
         devices:
           if(device_revoked == false,
             do: %{origin => %{person: person, revoked: false}},
             else: %{}
           ),
         origin_sessions: sessions,
         origin_feeds: %{{person, origin} => %{high: origin_high || 0}},
         bounce_origin_entries: entries,
         advisory_feeds: advisory_feeds
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp session(_route, nil), do: {:ok, %{}}

  defp session(route, attributes) do
    case Attributes.decode(attributes) do
      {:ok, %{gone: gone} = value} when is_boolean(gone) -> {:ok, %{route => value}}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp origin_revision({person, origin, handle, _, _} = member, high, false, sessions)
       when is_binary(handle) and high > 0 do
    case sessions do
      %{{^person, ^origin, ^handle} => %{gone: false}} -> origin_revision_page(member, high, 0)
      _ -> {:ok, MapSet.new()}
    end
  end

  defp origin_revision(_member, _high, _revoked, _sessions), do: {:ok, MapSet.new()}

  defp origin_revision_page({person, origin, handle, sender, external} = member, high, after_pos) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT position, body FROM harklight.origin_feed_entries
             WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3
               AND position>$4 AND position<=$5
             ORDER BY position LIMIT $6
             """,
             [person, origin, handle, after_pos, high, @page_size]
           ) do
      Enum.reduce_while(rows, {:ok, MapSet.new()}, fn [_, body], missing ->
        case Attributes.decode(body) do
          {:ok,
           %{
             "kind" => "revision",
             "author" => "origin",
             "session_handle" => ^handle,
             "sender_id" => ^sender,
             "message_id" => ^external
           }} ->
            {:halt, {:ok, MapSet.new([member])}}

          {:ok, %{"session_handle" => ^handle}} ->
            {:cont, missing}

          _ ->
            {:halt, {:error, :storage_unavailable}}
        end
      end)
      |> case do
        {:ok, entries} = result ->
          if MapSet.size(entries) == 0 and length(rows) == @page_size do
            [last, _] = List.last(rows)
            origin_revision_page(member, high, last)
          else
            result
          end

        error ->
          error
      end
    end
  end
end
