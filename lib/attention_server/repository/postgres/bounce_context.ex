defmodule AttentionServer.Repository.Postgres.BounceContext do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, Transaction}

  @page_size 256

  def retained(%{id: id, item: item, key: {person, _, _} = key}, route, state, sub) do
    with :ok <- EntryViews.ready(person, item),
         {:ok, opened} <- prior_opens(key, Map.keys(state.revisions)),
         false <- MapSet.member?(opened, Tuple.append(key, sub)),
         {:ok, discussed?} <- discussed(id, key),
         {:ok, sessions, feeds} <- origin_facts(route) do
      {:ok,
       %{
         opened_revisions: opened,
         bounce_discussed_messages: if(discussed?, do: MapSet.new([key]), else: MapSet.new()),
         origin_sessions: sessions,
         origin_feeds: feeds
       }}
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

  defp origin_facts({person, origin, handle} = route) do
    with {:ok, %{rows: [[attributes, high]]}} <-
           Transaction.query(
             """
             SELECT (SELECT attributes FROM harklight.origin_sessions
                      WHERE person_id=$1 AND origin_key=$2 AND handle=$3),
                    (SELECT high FROM harklight.allocation_highs
                      WHERE person_id=$1 AND origin_key=$2 AND session_handle='' AND kind='origin_feed')
             """,
             [person, origin, handle]
           ),
         {:ok, sessions} <- session(route, attributes) do
      {:ok, sessions, %{{person, origin} => %{high: high || 0}}}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp session(_route, nil), do: {:ok, %{}}

  defp session(route, attributes) do
    case Attributes.decode(attributes) do
      {:ok, value} when is_map(value) -> {:ok, %{route => value}}
      _ -> {:error, :storage_unavailable}
    end
  end
end
