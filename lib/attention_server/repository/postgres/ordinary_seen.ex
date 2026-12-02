defmodule AttentionServer.Repository.Postgres.OrdinarySeen do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.BulkSeen
  alias AttentionServer.Repository.Postgres.{Attributes, Items, Repo, Transaction}

  # The batch caller authenticates the device and owns this row's transaction.
  # Only the open-marker branch is ready. An expired bounce or a Seen answer
  # must go through its complete domain transition before this is routed.
  def mark(person, "i" <> _ = item, revision, at) do
    if Repo.in_transaction?() do
      with {:ok, row} <- target(person, item),
           :eligible <- BulkSeen.eligible(row.record, revision),
           :ok <- unseen(row),
           :ok <- marker_operation(row.record),
           :ok <- before_deadline(row, at),
           :ok <- persist(row, at) do
        {:ok, :marked}
      else
        {:error, :not_found} -> {:ok, :ineligible}
        {:error, _} = error -> error
        outcome when outcome in [:already_seen, :stale, :ineligible] -> {:ok, outcome}
      end
    else
      {:error, :transaction_required}
    end
  end

  def mark(_person, _item, _revision, _at), do: {:ok, :ineligible}

  defp target(person, item) do
    case Transaction.query(
           """
           SELECT message.id, message.sender_id, message.message_id, message.revision, message.terminal,
                  message.attributes, revision.body, recipient.attributes, recipient.seen_revision,
                  identity.cursor_epoch
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id = recipient.message_id
             AND message.person_id = recipient.person_id AND message.kind = 'ordinary'
           JOIN harklight.message_revisions AS revision ON revision.message_id = message.id
             AND revision.revision = message.revision
           CROSS JOIN harklight.server_identity AS identity
           WHERE recipient.person_id = $1 AND recipient.item_id = $2
           FOR UPDATE OF message, recipient
           """,
           [person, item]
         ) do
      {:ok, %{rows: [[id, sender, external, raw, terminal, attributes, body, recipient, seen, epoch]]}} ->
        with {:ok, attrs} <- Items.recipient_attributes(recipient),
             {:ok, message_attrs} when is_map(message_attrs) <- Attributes.decode(attributes),
             {:ok, message} when is_map(message) <- Attributes.decode(body),
             {:ok, terminal} <- terminal(terminal),
             %{substantive_revision: sub} when is_integer(sub) and sub in 1..raw <- attrs,
             true <- is_nil(seen) or (is_integer(seen) and seen in 1..sub) do
          record = Map.merge(message_attrs, %{message: message, terminal: terminal, revision: raw})
          {:ok, %{id: id, key: {person, sender, external}, record: record,
                  attrs: message_attrs, sub: sub, seen: seen, epoch: epoch}}
        else
          {:error, :not_found} = error -> error
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp terminal(nil), do: {:ok, nil}
  defp terminal(body), do: Attributes.decode(body)

  defp unseen(%{seen: sub, sub: sub}), do: :already_seen
  defp unseen(_row), do: :ok

  defp marker_operation(record) do
    if BulkSeen.operation(record) == :seen, do: :ok, else: {:error, :seen_answer_unavailable}
  end

  defp before_deadline(%{key: key, sub: sub}, at) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family = 'bounce_revisions' AND address = $1",
           [Attributes.key({:row, :bounce_revisions, key})]
         ) do
      {:ok, %{rows: []}} -> :ok

      {:ok, %{rows: [[body]]}} ->
        case Attributes.decode(body) do
          {:ok, %{current_substantive_revision: ^sub, revisions: revisions}} when is_map(revisions) ->
            case Map.fetch(revisions, sub) do
              {:ok, %{selection: %{"decision" => "pending", "due_at_ms" => due}}}
              when is_integer(due) and due <= at -> {:error, :bounce_evaluation_unavailable}
              {:ok, %{selection: _}} -> :ok
              _ -> {:error, :storage_unavailable}
            end

          _ -> {:error, :storage_unavailable}
        end

      {:error, _} = error -> error
    end
  end

  defp persist(%{key: {person, _, _} = key, attrs: attrs, id: id, sub: sub, epoch: epoch}, at) do
    scope = {person, ""}
    opened_at = attrs |> Map.get("bounce_opened_at", %{}) |> Map.put_new(sub, at)
    attributes = Map.put(attrs, "bounce_opened_at", opened_at)
    change = %{kind: "item", resource_id: ChangeLog.item_resource(key), session_handle: nil,
               created_at_ms: at, first_seen_at_ms: nil}

    with {:ok, head} <- Transaction.lock_stream(scope, epoch),
         {:ok, %{num_rows: 1}} <- Transaction.query(
           "UPDATE harklight.message_recipients SET seen_revision = $3 WHERE person_id = $1 AND message_id = $2",
           [person, id, sub]),
         {:ok, %{num_rows: 1}} <- Transaction.query(
           "UPDATE harklight.messages SET attributes = $2 WHERE id = $1",
           [id, Attributes.encode(attributes)]),
         {:ok, %{num_rows: 1}} <- Transaction.query(
           "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ('opened_revisions', $1, $2)",
           [Attributes.key({:member, :opened_revisions, Tuple.append(key, sub)}), Attributes.encode(true)]),
         {:ok, _} <- Transaction.append(%{scope => head}, scope, [change]) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end
end
