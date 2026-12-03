defmodule AttentionServer.Repository.Postgres.ProgressDismissal do
  @moduledoc false

  alias AttentionServer.{ChangeLog, Message}
  alias AttentionServer.Repository.Postgres.{Attributes, Operations, Settings, SharedAccess, Transaction}

  # Authorization and response projection run on this transaction's checked-out
  # connection. The HTTP caller supplies the original certificate/cookie lookup.
  # The projection callback must read the scoped current item, including on replay.
  def execute(authorize, item, revision, key, digest, capability, flags, at, project)
      when is_function(authorize, 0) and is_function(project, 2) do
    Transaction.run([], fn _ ->
      with {:ok, %{kind: kind, person: person} = principal} when kind in [:device, :browser] <- authorize.(),
           :ok <- lock_person(person),
           {:ok, ^principal} <- authorize.(),
           :ok <- Settings.check_active(person),
           {:ok, target} <- target(person, item, capability, flags) do
        Operations.execute_client({person, "", key}, digest, at,
          fn ->
            with :ok <- eligible(target, revision),
                 :ok <- dismiss(person, target, revision, at) do
              {:ok, 200, receipt(target.kind, item)}
            end
          end,
          fn receipt -> project.(principal, receipt) end)
      else
        {:ok, _} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end)
  end

  defp lock_person(person) do
    case Transaction.query("SELECT id FROM harklight.people WHERE id=$1 FOR NO KEY UPDATE", [person]) do
      {:ok, %{rows: [[^person]]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :unauthorized}
      {:error, _} = error -> error
    end
  end

  defp target(person, item, capability, flags) do
    case Transaction.query("""
           SELECT message.id, message.kind, message.revision, message.sender_id,
                  message.message_id, message.attributes, body.body, recipient.attributes,
                  identity.cursor_epoch
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id=recipient.message_id
           JOIN harklight.message_revisions AS body
             ON body.message_id=message.id AND body.revision=message.revision
           CROSS JOIN harklight.server_identity AS identity
           WHERE recipient.person_id=$1 AND recipient.item_id=$2
           FOR UPDATE OF recipient, message
           """, [person, item]) do
      {:ok, %{rows: [[id, kind, revision, sender, external, attrs, body, recipient, epoch]]}} ->
        with {:ok, record} <- Attributes.decode(attrs),
             {:ok, message} <- Attributes.decode(body),
             {:ok, recipient} <- Attributes.decode(recipient),
             :ok <- scope(kind, person, record, recipient, capability, flags) do
          resource = if kind == "shared", do: "shared-item:" <> id,
            else: ChangeLog.item_resource({person, sender, external})
          {:ok, %{id: id, kind: kind, revision: revision, message: message,
            recipient: recipient, resource: resource, epoch: epoch}}
        end
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp scope("ordinary", _person, _record, %{visible: true}, _capability, _flags), do: :ok
  defp scope("ordinary", _person, _record, _recipient, _capability, _flags), do: {:error, :not_found}
  defp scope("shared", person, record, recipient, capability, flags) do
    with true <- capability.shared? || {:error, :not_found},
         :ok <- SharedAccess.check(person, capability, flags),
         true <- (not Map.has_key?(record, :group_id) or capability.groups?) || {:error, :not_found},
         false <- Map.has_key?(recipient, :frozen),
         {:ok, %{rows: [[1]]}} <- Transaction.query(
           "SELECT 1 FROM harklight.organization_members WHERE organization_id=$1 AND person_id=$2",
           [record.organization_id, person]) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end
  defp scope(_, _, _, _, _, _), do: {:error, :not_found}

  defp eligible(%{revision: current}, revision) when current != revision,
    do: {:error, {:stale_request, "request_revision"}}
  defp eligible(%{message: message}, _revision) do
    if Message.progress_message?(message), do: :ok, else: {:error, :unsupported}
  end

  # Source commit_dismissal treats an existing dismissal as a receipt-only write.
  # A later progress mutation clears the attribute; cosmetic edits retain it.
  defp dismiss(_person, %{recipient: %{progress_dismissed_revision: _}}, _revision, _at), do: :ok
  defp dismiss(person, target, revision, at) do
    scope = {person, ""}
    attrs = Map.put(target.recipient, :progress_dismissed_revision, revision)
    change = %{kind: "item", resource_id: target.resource, session_handle: nil,
      created_at_ms: at, first_seen_at_ms: nil}
    with {:ok, head} <- Transaction.lock_stream(scope, target.epoch),
         {:ok, %{num_rows: 1}} <- Transaction.query(
           "UPDATE harklight.message_recipients SET attributes=$3 WHERE message_id=$1 AND person_id=$2",
           [target.id, person, Attributes.encode(attrs)]),
         {:ok, _head} <- Transaction.append(%{scope => head}, scope, [change]) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp receipt("ordinary", item), do: %{"item_id" => item}
  defp receipt("shared", item), do: %{"dismissed_shared_item_id" => item}
end
