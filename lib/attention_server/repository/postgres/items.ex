defmodule AttentionServer.Repository.Postgres.Items do
  @moduledoc false

  alias AttentionServer.BounceDecision
  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

  @max_revision 9_223_372_036_854_775_807

  def recipient_item(person, item_id) do
    with {:ok, key, record} <- fetch(person, item_id, nil),
         true <- BounceDecision.person_visible?(record) do
      {:ok, key, record}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  def agent_item({person, origin}, item_id) when is_binary(origin) and origin != "" do
    fetch(person, item_id, origin)
  end

  def agent_item(_scope, _item_id), do: {:error, :not_found}

  # The caller rechecks authority and keeps both indexed reads in the same
  # committed snapshot. A revision never needs the current message's history.
  def recipient_revision(person, item, revision, agent? \\ false)

  def recipient_revision(person, "i" <> _ = item, revision, agent?) when revision in 1..@max_revision do
    case Transaction.query(
           """
           SELECT recipient.attributes, revision.body, coalesce(stream.head, identity.cursor_epoch)
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message
             ON message.id = recipient.message_id AND message.person_id = recipient.person_id
             AND message.kind = 'ordinary'
           JOIN harklight.message_revisions AS revision
             ON revision.message_id = message.id AND revision.revision = $3
             AND revision.revision <= message.revision
           CROSS JOIN harklight.server_identity AS identity
           LEFT JOIN harklight.stream_heads AS stream
             ON stream.person_id = recipient.person_id AND stream.origin_key = ''
           WHERE recipient.person_id = $1 AND recipient.item_id = $2
           """,
           [person, item, revision]
         ) do
      {:ok, %{rows: [[attributes, body, head]]}} ->
        with {:ok, _visibility} <- recipient_attributes(attributes),
             {:ok, message} when is_map(message) and not is_struct(message) <- Attributes.decode(body),
             {:ok, files} <- file_metadata("ordinary_revision_files", person, item, revision) do
          {:ok, %{"rev" => head, "revision" => %{
            "request_revision" => revision, "message" => if(agent?, do: message, else: AttentionServer.Message.for_person(message)), "files" => files
          }}}
        else
          {:error, :not_found} = error -> error
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  def recipient_revision(_person, _item, _revision, _agent?), do: {:error, :not_found}

  # Read the current body and its exact display metadata only. The caller has
  # already fixed the request revision in the authorized item snapshot.
  def current_recipient(person, item, revision) do
    case Transaction.query(
           """
           SELECT message.sender_id, message.message_id, message.origin_key,
                  message.accepted_at_ms, message.accepted_position, message.free_order,
                  message.terminal, revision.accepted_at_ms, revision.body, recipient.attributes,
                  message.attributes
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message
             ON message.id = recipient.message_id AND message.person_id = recipient.person_id
           JOIN harklight.message_revisions AS revision
             ON revision.message_id = message.id AND revision.revision = message.revision
           WHERE recipient.person_id = $1 AND recipient.item_id = $2 AND message.revision = $3
             AND message.kind = 'ordinary'
           """,
           [person, item, revision]
         ) do
      {:ok, %{rows: [[sender, external_id, origin, accepted, position, order, terminal, edited, body, attrs, facts]]}} ->
        with {:ok, attributes} <- recipient_attributes(attrs),
             {:ok, facts} when is_map(facts) <- decode_attributes(facts),
             {:ok, result} when is_map(result) or is_nil(result) <- Map.fetch(attributes, :origin_result),
             {:ok, terminal} when is_map(terminal) or is_nil(terminal) <- decode_terminal(terminal),
             {:ok, message} when is_map(message) and not is_struct(message) <- Attributes.decode(body),
             true <- is_integer(edited),
             {:ok, files} <- file_metadata("ordinary_item_files", person, item, revision) do
          record = %{
            origin: origin, message: message, terminal: terminal, origin_result: result,
            accepted_at: accepted, revision_accepted_at: edited, accepted_seq: position,
            free_order: order, revision: revision
          }
          |> Map.merge(Map.take(attributes, [:progress_dismissed_revision]))
          # The thread the Server assigned, which agents' reads show.
          |> Map.merge(Map.take(facts, [:group_thread, :thread_joined]))

          {:ok, {person, sender, external_id}, record, files}
        else
          {:error, :not_found} = error -> error
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} -> {:error, :storage_unavailable}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  def recipient_attributes(attributes) do
    case Attributes.decode(attributes) do
      {:ok, %{visible: true} = attributes} -> {:ok, attributes}
      {:ok, %{visible: false}} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  def file_metadata(family, person, item, revision) do
    address = Attributes.key({person, item, revision})

    with {:ok, %{rows: [[stored]]}} <-
           Transaction.query(
             "SELECT body FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
             [family, address]
           ),
         {:ok, files} when is_list(files) <- Attributes.decode(stored) do
      {:ok, files}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp fetch(person, "i" <> _ = item_id, origin) do
    case Transaction.query(
           """
           SELECT message.sender_id, message.message_id, message.origin_key,
                  message.session_handle, message.revision, message.accepted_position,
                  message.free_order, message.accepted_at_ms, message.terminal,
                  message.attributes, revision.body
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id = recipient.message_id AND message.kind = 'ordinary'
           JOIN harklight.message_revisions AS revision
             ON revision.message_id = message.id AND revision.revision = message.revision
           WHERE recipient.person_id = $1 AND recipient.item_id = $2
             AND message.person_id = $1 AND ($3::text IS NULL OR message.origin_key = $3)
           """,
           [person, item_id, origin]
         ) do
      {:ok, %{rows: [row]}} -> decode_row(person, row)
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp fetch(_person, _item_id, _origin), do: {:error, :not_found}

  defp decode_row(person, [
         sender,
         message_id,
         origin,
         session,
         revision,
         position,
         order,
         accepted_at,
         terminal,
         attributes,
         body
       ]) do
    with {:ok, attributes} when is_map(attributes) <- decode_attributes(attributes),
         {:ok, message} when is_map(message) <- Attributes.decode(body),
         {:ok, terminal} <- decode_terminal(terminal) do
      record =
        Map.merge(attributes, %{
          message: message,
          origin: origin,
          session_handle: session,
          revision: revision,
          accepted_seq: position,
          free_order: order,
          accepted_at: accepted_at,
          terminal: terminal
        })

      {:ok, {person, sender, message_id}, record}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp decode_attributes(value) when is_map(value) and map_size(value) == 0, do: {:ok, value}
  defp decode_attributes(value), do: Attributes.decode(value)

  defp decode_terminal(nil), do: {:ok, nil}
  defp decode_terminal(value), do: Attributes.decode(value)
end
