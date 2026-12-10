defmodule AttentionServer.Repository.Postgres.OrdinarySeen do
  @moduledoc false

  alias AttentionServer.{Engine, Message}
  alias AttentionServer.ClientAPI.BulkSeen

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    BaselineRanks,
    Items,
    Repo,
    SeenAnswer,
    SeenMarker,
    Transaction
  }

  def apply(%{kind: :device, person: person, key: key} = actor, item, revision, op, at) do
    eligible_item(person, item, revision, fn row ->
      cond do
        not Message.uuid?(op) ->
          {:error, :invalid_operation}

        Engine.due_default?(row.record, at) ->
          SeenAnswer.settle_default(row, actor, op, at)

        true ->
          case BulkSeen.operation(row.record) do
            :answer ->
              SeenAnswer.persist(
                row,
                Map.put_new(actor, :id, key),
                op,
                at,
                &BaselineRanks.refresh_current/4
              )

            :seen ->
              SeenMarker.persist(row, actor, op, at)
          end
      end
    end)
  end

  # Order stream locks by the full {account_id, origin_key} tuple. For this
  # single account the empty person key sorts before its origin key.
  def lock_streams(%{key: {person, _, _}, epoch: epoch, record: record}) do
    with {:ok, person_head} <- Transaction.lock_stream({person, ""}, epoch),
         {:ok, agent_head} <- Transaction.lock_stream({person, record.origin}, 0) do
      {:ok, %{person: person_head, agent: agent_head}}
    end
  end

  # The batch caller authenticates the device and owns this row's transaction.
  def mark(person, item, revision, %{kind: :device, person: person} = actor, op, at) do
    eligible_item(person, item, revision, fn row ->
      with :ok <- marker_operation(row.record),
           true <- Message.uuid?(op) do
        SeenMarker.persist(row, actor, op, at)
      else
        false -> {:error, :invalid_operation}
        {:error, _} = error -> error
      end
    end)
  end

  def mark(_person, _item, _revision, _actor, _op, _at), do: {:ok, :ineligible}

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

  def lock_target(person, "i" <> _ = item) do
    if Repo.in_transaction?(), do: target(person, item), else: {:error, :transaction_required}
  end

  def lock_target(_, _), do: {:error, :not_found}

  # The item lookup and the engine request ID bind different things. The
  # request ID must identify exactly one visible ordinary item for this person.
  def lock_no_comment_target(person, item, request_id) do
    with {:ok, %{key: {^person, _, ^request_id}} = row} <- lock_target(person, item),
         {:ok, %{rows: candidates}} <- Transaction.query(
           """
           SELECT recipient.item_id, recipient.attributes
           FROM harklight.messages AS message
           JOIN harklight.message_recipients AS recipient
             ON recipient.person_id = message.person_id AND recipient.message_id = message.id
           WHERE message.person_id = $1 AND message.kind = 'ordinary' AND message.message_id = $2
           """,
           [person, request_id]
         ),
         {:ok, [^item]} <- visible_candidates(candidates) do
      {:ok, row}
    else
      {:ok, _} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  # The default sweep resolves the raw request ID before the command
  # resolves visible items. A hidden match still makes the sweep ambiguous.
  def lock_sole_no_comment_target(person, item, request_id) do
    with {:ok, %{key: {^person, _, ^request_id}, id: id} = row} <- lock_target(person, item),
         {:ok, %{rows: [[^id]]}} <-
           Transaction.query(
                          """
             SELECT id FROM harklight.messages
             WHERE person_id = $1 AND kind = 'ordinary' AND message_id = $2
             LIMIT 2
             """,
             [person, request_id]
           ) do
      {:ok, row}
    else
      {:ok, %{rows: _}} -> {:error, :unsupported}
      {:ok, _} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp visible_candidates(candidates) do
    Enum.reduce_while(candidates, {:ok, []}, fn [item, attributes], {:ok, visible} ->
      case Items.recipient_attributes(attributes) do
        {:ok, _} when visible == [] -> {:cont, {:ok, [item]}}
        {:ok, _} -> {:halt, {:error, :not_found}}
        {:error, :not_found} -> {:cont, {:ok, visible}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp eligible_item(person, "i" <> _ = item, revision, transition) do
    with {:ok, row} <- lock_target(person, item),
         :eligible <- BulkSeen.eligible(row.record, revision),
         :ok <- unseen(row) do
      transition.(row)
    else
      {:error, :not_found} -> {:ok, :ineligible}
      {:error, _} = error -> error
      outcome when outcome in [:already_acknowledged, :stale, :ineligible] -> {:ok, outcome}
    end
  end

  defp eligible_item(_person, _item, _revision, _transition), do: {:ok, :ineligible}

  defp target(person, item) do
    case Transaction.query(
           """
           SELECT message.id, message.sender_id, message.message_id, message.revision, message.terminal,
                  message.attributes, revision.body, recipient.attributes, recipient.seen_revision,
                  identity.cursor_epoch, message.origin_key, message.session_handle,
                  message.accepted_at_ms, message.accepted_position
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
      {:ok,
       %{
         rows: [
           [
             id,
             sender,
             external,
             raw,
             terminal,
             attributes,
             body,
             recipient,
             seen,
             epoch,
             origin,
             handle,
             accepted_at,
             accepted_seq
           ]
         ]
       }} ->
        with {:ok, attrs} <- Items.recipient_attributes(recipient),
             {:ok, message_attrs} when is_map(message_attrs) <- Attributes.decode(attributes),
             {:ok, message} when is_map(message) <- Attributes.decode(body),
             {:ok, terminal} <- terminal(terminal),
             %{substantive_revision: sub} when is_integer(sub) and sub in 1..raw <- attrs,
             true <- is_nil(seen) or (is_integer(seen) and seen in 1..sub) do
          record =
            Map.merge(message_attrs, %{
              message: message,
              terminal: terminal,
              revision: raw,
              origin: origin,
              session_handle: handle,
              accepted_at: accepted_at,
              accepted_seq: accepted_seq
            })

          {:ok,
           %{
             id: id,
             item: item,
             key: {person, sender, external},
             record: record,
             attrs: message_attrs,
             recipient: attrs,
             sub: sub,
             seen: seen,
             epoch: epoch
           }}
        else
          {:error, :not_found} = error -> error
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, _} = error ->
        error
    end
  end

  defp terminal(nil), do: {:ok, nil}
  defp terminal(body), do: Attributes.decode(body)

  defp unseen(%{seen: sub, sub: sub}), do: :already_acknowledged
  defp unseen(_row), do: :ok

  defp marker_operation(record) do
    if BulkSeen.operation(record) == :seen, do: :ok, else: {:error, :seen_answer_unavailable}
  end
end
