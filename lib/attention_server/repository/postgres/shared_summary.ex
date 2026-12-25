defmodule AttentionServer.Repository.Postgres.SharedSummary do
  @moduledoc false
  alias AttentionServer.{SharedAnswers, SharedMessages, SharedReminders}
  alias AttentionServer.ClientAPI.{PeopleProfiles, Resources, SharedAttachments}
  alias AttentionServer.Repository.Postgres.{Attributes, Profiles, Transaction}

  # An agent connection sees the thread the Server assigned
  # (SharedMessages.put_thread/3).
  @doc false
  def viewer(%{kind: :device, person: person, key: key}),
    do: if(AttentionServer.Repository.Postgres.Certificates.agent_reader?(person, key), do: :sender, else: :person)

  def viewer(_principal), do: :person

  # Current, writable recipient response for a committed shared mutation.
  # Authority/frozen checks belong to the transaction that calls this projection.
  def read(person, item, viewer \\ :person) do
    with {:ok, %{rows: [[id, revision, attrs, body, recipient, seen, head, rev, group_name]]}} <- Transaction.query("""
           SELECT m.id,m.revision,m.attributes,b.body,r.attributes,r.seen_revision,
                  s.head,coalesce(v.revision,nullif(s.seed_revision,0)),g.name
           FROM harklight.message_recipients r JOIN harklight.messages m ON m.id=r.message_id AND m.kind='shared'
           JOIN harklight.message_revisions b ON b.message_id=m.id AND b.revision=m.revision
           JOIN harklight.stream_heads s ON s.person_id=r.person_id AND s.origin_key=''
           LEFT JOIN harklight.stream_resource_revisions v ON v.person_id=r.person_id AND v.origin_key=''
             AND v.resource_kind='item' AND v.resource_id='shared-item:' || m.id
           LEFT JOIN harklight.groups g ON g.id=m.group_id
           WHERE r.person_id=$1 AND r.item_id=$2
           """, [person, item]),
         {:ok, record} <- Attributes.decode(attrs),
         {:ok, message} <- Attributes.decode(body),
         {:ok, recipient} <- Attributes.decode(recipient),
         false <- Map.has_key?(recipient, :frozen),
         {:ok, members, recipients} <- members(id, revision),
         {:ok, answers} <- answers(id),
         {:ok, chat} <- chat(id, person, recipient, 0, %{started: false, unread: 0, read: nil, origin: nil}),
         {:ok, via} <- AttentionServer.Repository.Postgres.Via.origin(Map.get(record, :sender_key)),
         true <- is_integer(rev) do
      record = Map.merge(record, %{revision: revision, message: message})
      recipient = Map.put(recipient, :seen_revision, seen)
      # Only this message's recipients and answers are passed to the shared
      # answer renderer. No store reconstruction or fallback reader is involved.
      scoped = %{shared_answers: answers, shared_recipients: recipients}
      projected = SharedAnswers.person_projection(scoped, record, recipient, person)
      item_body = %{
        "item_id" => item, "rev" => rev, "sender" => record.sender_id,
        "request_revision" => revision, "message" => AttentionServer.Message.for_person(message),
        "files" => SharedAttachments.wire(Map.get(record, :files, [])),
        "acknowledged" => seen == revision, "chat" => chat |> chat_body(person, item)
          |> AttentionServer.ChatWindow.put_chat(SharedMessages.chat_closes_at(scoped, record), not record.chat_open,
            AttentionServer.ChatWindow.now()),
        "rank" => %{"key" => item, "section" => if(not is_nil(projected.terminal) or SharedReminders.bounced?(recipient), do: "resolved", else: "current")},
        "terminal" => projected.terminal,
        "shared" => %{"shared_id" => id, "answer_policy" => policy(record.answer_policy),
          "chat_writable" => SharedMessages.chat_writable?(scoped, record), "can_answer" => SharedAnswers.available?(scoped, record, recipient, person),
          "members" => members, "answers" => projected.answers}
      }
      |> Resources.put_progress_dismissal(message, recipient)
      |> Map.merge(Map.take(record, ["created_at_ms"]))
      |> SharedMessages.put_thread(record, viewer)
      |> Map.merge(Map.take(record.message, ["ask"]))
      |> AttentionServer.Via.put(via)
      item_body = if Map.has_key?(record, :group_id),
        do: put_in(item_body, ["shared", "group"], %{"id" => record.group_id, "name" => group_name || Map.get(record, :group_name)}),
        else: item_body
      {:ok, %{"rev" => head, "item" => item_body}}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp members(id, revision) do
    with {:ok, %{rows: rows}} <- Transaction.query("""
           SELECT r.person_id,r.seen_revision,r.attributes,p.profile,h.attributes
           FROM harklight.message_recipients r JOIN harklight.people p ON p.id=r.person_id
           LEFT JOIN harklight.hosted_accounts h ON h.person_id=p.id
           WHERE r.message_id=$1 ORDER BY r.person_id COLLATE "C"
           """, [id]) do
      Enum.reduce_while(rows, {:ok, [], %{}}, fn [person, seen, attrs, profile, hosted], {:ok, members, recipients} ->
        with {:ok, recipient} <- Attributes.decode(attrs),
             {:ok, profile} <- Profiles.decode(profile, hosted) do
          member = %{"person" => PeopleProfiles.speaker_view(profile, person),
            "seen_revision" => if(seen == revision, do: revision),
            "seen_at_ms" => if(seen == revision, do: Map.get(recipient, :seen_at_ms))}
          {:cont, {:ok, [member | members], Map.put(recipients, {id, person}, recipient)}}
        else
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, members, recipients} -> {:ok, Enum.reverse(members), recipients}
        error -> error
      end
    end
  end

  def recipients(id, revision) do
    with {:ok, _members, recipients} <- members(id, revision), do: {:ok, recipients}
  end

  def answers(id) do
    with {:ok, %{rows: rows}} <- Transaction.query("SELECT id,body FROM harklight.answers WHERE message_id=$1", [id]) do
      Enum.reduce_while(rows, {:ok, %{}}, fn [key, encoded], {:ok, acc} ->
        case Attributes.decode(encoded) do
          {:ok, answer} -> {:cont, {:ok, Map.put(acc, key, answer)}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp chat(id, person, recipient, after_position, acc) do
    with {:ok, %{rows: rows}} <- Transaction.query("""
           SELECT position,body FROM harklight.conversation_entries
           WHERE conversation_id=$1 AND position>$2 ORDER BY position LIMIT 256
           """, [id, after_position]) do
      Enum.reduce_while(rows, {:ok, acc, after_position}, fn [position, body], {:ok, acc, _} ->
        case Attributes.decode(body) do
          {:ok, entry} ->
            read = Map.get(recipient, :read_position, 0)
            next = %{started: true,
              unread: acc.unread + if(position > read and entry.author != {:person, person}, do: 1, else: 0),
              read: if(position == read, do: entry.id, else: acc.read),
              origin: if(entry.author == :sender, do: entry.id, else: acc.origin)}
            {:cont, {:ok, next, position}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, next, position} when length(rows) == 256 -> chat(id, person, recipient, position, next)
        {:ok, next, _} -> {:ok, next}
        error -> error
      end
    end
  end

  defp chat_body(chat, person, item) do
    body = %{"available" => true, "started" => chat.started, "unread_replies" => chat.unread,
      "read_position" => if(chat.read, do: SharedMessages.recipient_entry_id(chat.read, person)),
      "last_origin_reply" => if(chat.origin, do: SharedMessages.recipient_entry_id(chat.origin, person))}
    if chat.origin, do: Map.merge(body, %{"reply_group" => nil, "reply_rank_key" => item,
      "reply_priority" => %{"level" => "normal"}}), else: body
  end
  defp policy(nil), do: nil
  defp policy({:named, people}), do: %{"kind" => "named", "people" => people}
  defp policy(policy), do: %{"kind" => Atom.to_string(policy)}
end
