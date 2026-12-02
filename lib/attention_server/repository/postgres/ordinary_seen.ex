defmodule AttentionServer.Repository.Postgres.OrdinarySeen do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.BulkSeen
  alias AttentionServer.Repository.Postgres.{Attributes, BaselineRanks, Items, Repo, SeenAnswer, Transaction}

  # The batch caller authenticates the device and owns this row's transaction.
  def mark(person, item, revision, at) do
    eligible_item(person, item, revision, fn row ->
      with :ok <- marker_operation(row.record),
           :ok <- before_deadline(row, at),
           :ok <- persist(row, at) do
        {:ok, :marked}
      end
    end)
  end

  # The account's baseline rank projection is part of the terminal transaction.
  # The batch route still needs due-bounce and mixed-batch parity.
  def answer(person, item, revision, actor, op, at, project \\ &BaselineRanks.refresh/4)

  def answer(person, item, revision, %{kind: :device, person: person} = actor, op, at, project)
      when is_function(project, 4) do
    eligible_item(person, item, revision, fn row ->
      case BulkSeen.operation(row.record) do
        :answer -> SeenAnswer.persist(row, actor, op, at, project)
        :seen -> {:error, :seen_marker_required}
      end
    end)
  end

  def answer(_person, _item, _revision, _actor, _op, _at, _project), do: {:ok, :ineligible}

  defp eligible_item(person, "i" <> _ = item, revision, transition) do
    if Repo.in_transaction?() do
      with {:ok, row} <- target(person, item),
           :eligible <- BulkSeen.eligible(row.record, revision),
           :ok <- unseen(row) do
        transition.(row)
      else
        {:error, :not_found} -> {:ok, :ineligible}
        {:error, _} = error -> error
        outcome when outcome in [:already_seen, :stale, :ineligible] -> {:ok, outcome}
      end
    else
      {:error, :transaction_required}
    end
  end

  defp eligible_item(_person, _item, _revision, _transition), do: {:ok, :ineligible}

  defp target(person, item) do
    case Transaction.query(
           """
           SELECT message.id, message.sender_id, message.message_id, message.revision, message.terminal,
                  message.attributes, revision.body, recipient.attributes, recipient.seen_revision,
                  identity.cursor_epoch, message.origin_key, message.session_handle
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
      {:ok, %{rows: [[id, sender, external, raw, terminal, attributes, body, recipient, seen, epoch,
                      origin, handle]]}} ->
        with {:ok, attrs} <- Items.recipient_attributes(recipient),
             {:ok, message_attrs} when is_map(message_attrs) <- Attributes.decode(attributes),
             {:ok, message} when is_map(message) <- Attributes.decode(body),
             {:ok, terminal} <- terminal(terminal),
             %{substantive_revision: sub} when is_integer(sub) and sub in 1..raw <- attrs,
             true <- is_nil(seen) or (is_integer(seen) and seen in 1..sub) do
          record = Map.merge(message_attrs, %{message: message, terminal: terminal, revision: raw,
                                              origin: origin, session_handle: handle})
          {:ok, %{id: id, item: item, key: {person, sender, external}, record: record,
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
