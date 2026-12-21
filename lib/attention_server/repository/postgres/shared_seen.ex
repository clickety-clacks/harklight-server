defmodule AttentionServer.Repository.Postgres.SharedSeen do
  @moduledoc false

  alias AttentionServer.{ChangeLog, SharedMessages, SharedReminders}
  alias AttentionServer.ClientAPI.{BulkSeen, PeopleProfiles, SharedCapability}
  alias AttentionServer.Repository.Postgres.{Attributes, Profiles, Repo, SharedAccess, SharedCounts, Transaction}

  # The batch caller owns device and account authorization and gives each row
  # its own transaction. Refusals carry a row outcome; storage errors roll back.
  def mark(person, "shared_" <> _ = item, revision, %{shared?: true} = capability, flags, at) do
    if Repo.in_transaction?() do
      with :ok <- SharedAccess.check(person, capability, flags),
           {:ok, record, recipient} <- target(person, item),
           true <- SharedCapability.visible?(record, capability),
           false <- Map.has_key?(recipient, :frozen) or SharedReminders.bounced?(recipient),
           :ok <- member(record.organization_id, person),
           :eligible <- BulkSeen.eligible(record, revision),
           :ok <- unseen(recipient, revision) do
        persist(person, record, recipient, revision, at)
      else
        :stale -> {:ok, :stale}
        :already_acknowledged -> {:ok, :already_acknowledged}
        {:error, token} when token in [:unsupported, :not_found] -> {:ok, :ineligible}
        {:error, _} = error -> error
        _ -> {:ok, :ineligible}
      end
    else
      {:error, :transaction_required}
    end
  end

  def mark(_person, _item, _revision, _capability, _flags, _at), do: {:ok, :ineligible}

  defp unseen(%{seen_revision: revision}, revision), do: :already_acknowledged
  defp unseen(_recipient, _revision), do: :ok

  defp target(person, item) do
    case Transaction.query(
           """
           SELECT message.id, message.revision, message.attributes, recipient.attributes, recipient.seen_revision
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id = recipient.message_id AND message.kind = 'shared'
           WHERE recipient.person_id = $1 AND recipient.item_id = $2
           FOR UPDATE OF message, recipient
           """,
           [person, item]
         ) do
      {:ok, %{rows: [[id, revision, message, recipient, seen]]}} ->
        with {:ok, %{id: ^id, revision: ^revision} = record} <- Attributes.decode(message),
             {:ok, %{item_id: ^item, seen_revision: ^seen} = recipient} <- Attributes.decode(recipient) do
          {:ok, record, recipient}
        else
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp member(organization, person) do
    case Transaction.query(
           """
           SELECT 1 FROM harklight.organization_members
           WHERE organization_id = $1 AND person_id = $2 FOR SHARE
           """,
           [organization, person]
         ) do
      {:ok, %{rows: [[1]]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp persist(person, record, recipient, revision, at) do
    with {:ok, %{rows: [[profile, hosted, epoch]]}} <-
           Transaction.query(
             """
             SELECT person.profile, hosted.attributes, identity.cursor_epoch
             FROM harklight.people AS person
             CROSS JOIN harklight.server_identity AS identity
             LEFT JOIN harklight.hosted_accounts AS hosted ON hosted.person_id = person.id
             WHERE person.id = $1
             """,
             [person]
           ),
         {:ok, profile} <- Profiles.decode(profile, hosted),
         speaker = PeopleProfiles.speaker_view(profile, person),
         {recipient, event} = SharedMessages.seen_facts(record, person, recipient, revision, at, speaker),
         {:ok, scopes} <- change_scopes(record, event, epoch, at),
         :ok <- update(person, record.id, recipient, event),
         :ok <- append(scopes) do
      {:ok, :marked}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp update(person, id, recipient, event) do
    with {:ok, %{num_rows: 1}} <-
           Transaction.query(
             """
             UPDATE harklight.message_recipients SET seen_revision = $3, attributes = $4
             WHERE person_id = $1 AND message_id = $2
             """,
             [person, id, event.request_revision, Attributes.encode(recipient)]
           ),
         {:ok, %{num_rows: 1}} <-
           Transaction.query(
             "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ('shared_seen', $1, $2)",
             [Attributes.key({:row, :shared_seen, event.id}), Attributes.encode(event)]
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp change_scopes(record, event, epoch, at) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             "SELECT person_id, attributes FROM harklight.message_recipients WHERE message_id = $1",
             [record.id]
           ) do
      item = change("item", ChangeLog.shared_item_resource(record.id), at)
      counts = if Map.has_key?(record, :group_id), do: "group-counts", else: "shared-counts"
      changes = [item, change("counts", counts, at)]

      initial =
        if Map.has_key?(record, :sender_frozen_revision) do
          []
        else
          scope = {record.sender_person, record.sender_key}
          seen = %{change("shared_seen", "shared-seen:" <> event.id, at) | session_handle: record["session"]}
          [{scope, 1, [seen]}]
        end

      Enum.reduce_while(rows, {:ok, initial}, fn [person, encoded], {:ok, scopes} ->
        case Attributes.decode(encoded) do
          {:ok, %{frozen: _}} -> {:cont, {:ok, scopes}}
          {:ok, %{} = _recipient} -> {:cont, {:ok, [{{person, ""}, epoch, changes} | scopes]}}
          _ -> {:halt, {:error, :storage_unavailable}}
        end
      end)
    end
  end

  defp change(kind, id, at) do
    %{kind: kind, resource_id: id, session_handle: nil, created_at_ms: at, first_seen_at_ms: nil}
  end

  defp append(scopes) do
    scopes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {scope, seed, rows}, :ok ->
      with {:ok, head} <- Transaction.lock_stream(scope, seed),
           {:ok, _} <- append_changes(%{scope => head}, scope, rows) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Seen leaves eligibility alone but refreshes the retained count resource.
  defp append_changes(heads, {_, ""} = scope, [_, %{resource_id: resource}] = rows),
    do: SharedCounts.append(heads, scope, rows, resource, nil)

  defp append_changes(heads, scope, rows), do: Transaction.append(heads, scope, rows)
end
