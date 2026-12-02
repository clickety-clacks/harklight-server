defmodule AttentionServer.Repository.Postgres.ProgressDismissal do
  @moduledoc false

  alias AttentionServer.ChangeLog
  alias AttentionServer.ClientAPI.Writes
  alias AttentionServer.Repository.RecipientItems
  alias AttentionServer.Repository.Postgres.{Attributes, Certificates, Items, Operations, Settings, Transaction}

  def execute(principal, mode, item, revision, key, digest, at) do
    person = principal.person

    Transaction.run([], fn _ ->
      with :ok <- authorize(principal, mode, at),
           {:ok, target} <- target(person, item) do
        Operations.execute_client(
          {person, "", key},
          digest,
          at,
          fn ->
            with :ok <- eligible(target, revision),
                 :ok <- dismiss(person, target, revision, at) do
              {:ok, 200, %{"item_id" => item}}
            end
          end,
          &project(&1, principal, item)
        )
      end
    end)
  end

  defp eligible(target, revision) do
    case Writes.dismiss_eligible(target, revision) do
      {:error, token, field} -> {:error, {token, field}}
      result -> result
    end
  end

  defp authorize(%{kind: :device, key: key, person: person}, {:certificate, mode}, _at) do
    with {:ok, %{rows: [[^key]]}} <-
           Transaction.query(
             """
             SELECT key FROM harklight.principals
             WHERE key = $1 AND person_id = $2 AND kind = 'device' AND NOT revoked
             FOR SHARE
             """,
             [key, person]
           ),
         {:ok, ^person, :device} <- Certificates.resolve(key, mode) do
      lock_active_person(person)
    else
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp authorize(%{kind: :browser} = principal, :web, at) do
    with {:ok, _} <- Settings.lock_browser(principal, at), do: :ok
  end

  defp authorize(%{kind: :device} = principal, :web, at) do
    with {:ok, _} <- Settings.lock_native(principal, at), do: :ok
  end

  defp lock_active_person(person) do
    case Transaction.query(
           "SELECT delivery_state FROM harklight.people WHERE id = $1 FOR NO KEY UPDATE",
           [person]
         ) do
      {:ok, %{rows: [["STOPPED"]]}} -> {:error, :account_paused}
      {:ok, %{rows: [[_state]]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :unauthorized}
      {:error, _} = error -> error
    end
  end

  defp target(person, "i" <> _ = item) do
    case Transaction.query(
           """
           SELECT message.id, message.sender_id, message.message_id, message.revision,
                  revision.body, recipient.attributes, identity.cursor_epoch
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message
             ON message.id = recipient.message_id AND message.person_id = recipient.person_id
             AND message.kind = 'ordinary'
           JOIN harklight.message_revisions AS revision
             ON revision.message_id = message.id AND revision.revision = message.revision
           CROSS JOIN harklight.server_identity AS identity
           WHERE recipient.person_id = $1 AND recipient.item_id = $2
           FOR SHARE OF message FOR UPDATE OF recipient
           """,
           [person, item]
         ) do
      {:ok, %{rows: [[id, sender, external, revision, body, attrs, epoch]]}} ->
        with {:ok, attributes} <- Items.recipient_attributes(attrs),
             {:ok, message} when is_map(message) and not is_struct(message) <- Attributes.decode(body) do
          {:ok, %{id: id, revision: revision, message: message, attributes: attributes,
                  resource: ChangeLog.item_resource({person, sender, external}), epoch: epoch}}
        else
          {:error, :not_found} = error -> error
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp target(_person, _item), do: {:error, :not_found}

  defp dismiss(_person, %{attributes: %{progress_dismissed_revision: _}}, _revision, _at), do: :ok

  defp dismiss(person, target, revision, at) do
    scope = {person, ""}
    attributes = Map.put(target.attributes, :progress_dismissed_revision, revision)
    change = %{kind: "item", resource_id: target.resource, session_handle: nil,
               created_at_ms: at, first_seen_at_ms: nil}

    with {:ok, head} <- Transaction.lock_stream(scope, target.epoch),
         {:ok, %{num_rows: 1}} <-
           Transaction.query(
             "UPDATE harklight.message_recipients SET attributes = $3 WHERE person_id = $1 AND message_id = $2",
             [person, target.id, Attributes.encode(attributes)]
           ),
         {:ok, _} <- Transaction.append(%{scope => head}, scope, [change]) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp project(%{"item_id" => item}, principal, item), do: RecipientItems.item(:postgres, principal, item)
  defp project(_receipt, _principal, _item), do: {:error, :receipt_unavailable}
end
