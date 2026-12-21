defmodule AttentionServer.Repository.Postgres.SharedFeed do
  @moduledoc false

  alias AttentionServer.{Clock, SharedAnswers, SharedReminders}
  alias AttentionServer.ClientAPI.{SharedCapability, SharedContinuation}

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    DeviceInbox,
    InboxCounts,
    InboxRanks,
    SharedAccess,
    SharedSummary,
    Transaction
  }

  def validate(
        principal,
        %{shared?: true, continuation: continuation} = capability,
        flags,
        route,
        filters,
        cursor
      ) do
    with :ok <- SharedAccess.check(principal.person, capability, flags),
         {:ok, key} <- signing_key() do
      SharedContinuation.validate(
        continuation,
        key,
        principal,
        route,
        SharedCapability.scope(capability, filters),
        cursor,
        Clock.now_ms()
      )
    end
  end

  def validate(_principal, %{continuation: token}, _flags, _route, _filters, _cursor)
      when is_binary(token),
      do: {:error, :cursor_expired}

  def validate(_principal, _capability, _flags, _route, _filters, _cursor), do: :ok

  def issue(principal, capability, route, filters, cursor) do
    with {:ok, key} <- signing_key() do
      {:ok,
       SharedContinuation.issue(
         key,
         principal,
         route,
         SharedCapability.scope(capability, filters),
         cursor,
         Clock.now_ms()
       )}
    end
  end

  defp signing_key do
    case Transaction.query("SELECT cursor_signing_key FROM harklight.server_identity", []) do
      {:ok, %{rows: [[key]]}} -> {:ok, key}
      _ -> {:error, :storage_unavailable}
    end
  end

  def inbox(%{person: person} = principal, capability, limit, page) do
    with {:ok, head} <- DeviceInbox.head(person),
         {:ok, offset} <- offset(principal, capability, limit, page, head),
         {:ok, count} <- InboxRanks.count(person),
         ordinary = min(limit, max(count - offset, 0)),
         {:ok, individual} <- ordinary_items(principal, head, offset, ordinary),
         shared_limit = limit - length(individual),
         {:ok, rows} <-
           shared_items(person, capability.groups?, max(offset - count, 0), shared_limit + 1),
         {page, extra} = Enum.split(rows, shared_limit),
         {:ok, items} <- summaries(person, page),
         {:ok, counts} <- counts(person, capability.groups?),
         {:ok, token} <- issue(principal, capability, :person_changes, %{}, head) do
      body = %{
        "rev" => head,
        "items" => individual ++ items,
        "counts" => counts,
        "continuation" => token
      }

      if extra == [] do
        {:ok, body}
      else
        next = offset + ordinary + length(items)

        with {:ok, token} <-
               issue(
                 principal,
                 capability,
                 :person_snapshot,
                 %{offset: next, limit: limit, head: head},
                 head
               ) do
          {:ok, Map.put(body, "next_page", "s.#{next}.#{token}")}
        end
      end
    end
  end

  defp offset(_principal, _capability, _limit, nil, _head), do: {:ok, 0}

  defp offset(principal, capability, limit, "s." <> token, head) do
    with [offset, continuation] <- String.split(token, ".", parts: 2),
         {offset, ""} when offset >= 0 and offset <= 9_223_372_036_854_775_807 <-
           Integer.parse(offset),
         {:ok, key} <- signing_key(),
         scope = SharedCapability.scope(capability, %{offset: offset, limit: limit, head: head}),
         :ok <-
           SharedContinuation.validate(
             continuation,
             key,
             principal,
             :person_snapshot,
             scope,
             head,
             Clock.now_ms()
           ) do
      {:ok, offset}
    else
      _ -> {:error, :cursor_expired}
    end
  end

  defp offset(_principal, _capability, _limit, _page, _head), do: {:error, :cursor_expired}

  defp ordinary_items(_principal, _head, _offset, 0), do: {:ok, []}

  defp ordinary_items(principal, head, offset, count) do
    with {:ok, {rows, _}} <- InboxRanks.offset_page(principal.person, offset, count),
         do: DeviceInbox.items(principal, head, rows)
  end

  defp shared_items(person, groups?, offset, limit) do
    case Transaction.query(
           """
           SELECT recipient.item_id
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id=recipient.message_id AND message.kind='shared'
           WHERE recipient.person_id=$1 AND ($2 OR message.group_id IS NULL)
           ORDER BY recipient.item_id COLLATE "C"
           LIMIT $3 OFFSET $4
           """,
           [person, groups?, limit, offset]
         ) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      error -> error
    end
  end

  defp summaries(person, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn [item], {:ok, acc} ->
      case SharedSummary.read(person, item) do
        {:ok, %{"item" => body}} -> {:cont, {:ok, [body | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  def item(person, id, groups?) do
    case Transaction.query(
           """
           SELECT recipient.item_id, message.group_id
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id=recipient.message_id AND message.kind='shared'
           WHERE recipient.person_id=$1 AND message.id=$2
           """,
           [person, id]
         ) do
      {:ok, %{rows: [[item, group]]}} when groups? or is_nil(group) ->
        SharedSummary.read(person, item)

      {:ok, _} ->
        :skip

      error ->
        error
    end
  end

  def counts(person, groups?) do
    with {:ok, ordinary} <- InboxCounts.read(person),
         {:ok, %{rows: memberships}} <-
           Transaction.query(
             "SELECT organization_id FROM harklight.organization_members WHERE person_id=$1",
             [person]
           ),
         {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT message.attributes, recipient.attributes
             FROM harklight.message_recipients AS recipient
             JOIN harklight.messages AS message ON message.id=recipient.message_id AND message.kind='shared'
             WHERE recipient.person_id=$1 AND ($2 OR message.group_id IS NULL)
             """,
             [person, groups?]
           ),
         {:ok, count} <- unresolved(person, rows, MapSet.new(memberships, &hd/1)) do
      {:ok, Map.new(ordinary, fn {name, value} -> {name, value + count} end)}
    end
  end

  defp unresolved(_person, [], _organizations), do: {:ok, 0}

  defp unresolved(person, rows, organizations) do
    decode = Attributes.batch_decoder()

    Enum.reduce_while(rows, {:ok, 0}, fn [body, attrs], {:ok, count} ->
      with {:ok, record} <- decode.(body),
           {:ok, recipient} <- decode.(attrs) do
        ids = [record[:answer_id], recipient[:answer_id]] |> Enum.reject(&is_nil/1)
        scope = %{shared_answers: Map.new(ids, &{&1, true})}

        visible =
          MapSet.member?(organizations, record.organization_id) and
            not Map.has_key?(recipient, :frozen) and not SharedReminders.bounced?(recipient)

        open = visible and SharedAnswers.available?(scope, record, recipient, person)
        {:cont, {:ok, count + if(open, do: 1, else: 0)}}
      else
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end
end
