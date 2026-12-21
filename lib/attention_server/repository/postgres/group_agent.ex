defmodule AttentionServer.Repository.Postgres.GroupAgent do
  @moduledoc false

  alias AttentionServer.{Engine, SharedAnswers, SharedMessages}

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    SharedFeed,
    SharedSummary,
    Transaction,
    Via
  }

  def message({_, origin} = scope, id, groups?) do
    with {:ok, record, head, rev} <- message_record(scope, id, groups?),
         {:ok, recipients} <- SharedSummary.recipients(id, record.revision),
         {:ok, answers} <- SharedSummary.answers(id),
         {:ok, via} <- Via.origin(origin) do
      engine = %Engine{shared_recipients: recipients, shared_answers: answers}
      message = SharedMessages.sender_message(engine, record, rev) |> AttentionServer.Via.put(via)
      {:ok, %{"rev" => head, "message" => message}}
    end
  end

  defp message_record({person, origin}, id, groups?) do
    with {:ok, %{rows: [[attrs, head, rev]]}} <-
           Transaction.query(
             """
             SELECT message.attributes, stream.head, resource.revision
             FROM harklight.messages AS message
             JOIN harklight.stream_heads AS stream ON stream.person_id=message.person_id
               AND stream.origin_key=message.origin_key
             JOIN harklight.stream_resource_revisions AS resource ON resource.person_id=stream.person_id
               AND resource.origin_key=stream.origin_key AND resource.resource_kind='shared_message'
               AND resource.resource_id='shared-message:' || message.id
             WHERE message.id=$3 AND message.person_id=$1 AND message.origin_key=$2 AND message.kind='shared'
             """,
             [person, origin, id]
           ),
         {:ok, record} <- Attributes.decode(attrs),
         true <- groups? or not Map.has_key?(record, :group_id) do
      {:ok, record, head, rev}
    else
      false -> :skip
      {:ok, %{rows: []}} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  def seen(scope, id, groups?) do
    with {:ok, %{rows: [[body]]}} <-
           Transaction.query(
             "SELECT body FROM harklight.compatibility_facts WHERE family='shared_seen' AND address=$1",
             [Attributes.key({:row, :shared_seen, id})]
           ),
         {:ok, %{shared_id: item} = event} <- Attributes.decode(body),
         {:ok, record, _, _} <- message_record(scope, item, groups?) do
      {:ok, SharedMessages.seen_event(event, record)}
    else
      :skip -> :skip
      _ -> {:error, :storage_unavailable}
    end
  end

  def answer(scope, id, groups?) do
    with {:ok, record, answer} <- answer_facts(scope, id, groups?),
         do: {:ok, SharedAnswers.event(answer, record)}
  end

  defp answer_facts({person, origin}, id, groups?) do
    with {:ok, %{rows: [[body, attrs]]}} <-
           Transaction.query(
             """
             SELECT answer.body, message.attributes
             FROM harklight.answers AS answer
             JOIN harklight.messages AS message ON message.id=answer.message_id AND message.kind='shared'
             WHERE message.person_id=$1 AND message.origin_key=$2 AND answer.id=$3
             """,
             [person, origin, id]
           ),
         {:ok, record} <- Attributes.decode(attrs),
         true <- groups? or not Map.has_key?(record, :group_id),
         {:ok, answer} <- Attributes.decode(body) do
      {:ok, record, answer}
    else
      false -> :skip
      {:ok, %{rows: []}} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  def baseline(principal, capability, session, ack2, nil, _limit, _flags) do
    with :ok <- baseline_ready(principal),
         {:ok, %{rows: [[head]]}} <-
           Transaction.query(
             """
             SELECT coalesce((SELECT head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=$2),0)
             """,
             [principal.person, principal.key]
           ),
         {:ok, continuation} <-
           SharedFeed.issue(principal, capability, :agent_changes, %{session: session}, head),
         {:ok, page} <- token(principal, capability, session, ack2, head, 0) do
      {:ok,
       %{
         "rev" => head,
         "next_page" => page,
         "answers" => "all",
         "shared_events" => true,
         "continuation" => continuation
       }}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  def baseline(principal, capability, session, ack2, page, limit, flags) do
    with :ok <- baseline_ready(principal),
         [head, after_rev, continuation] <- String.split(page, ".", parts: 3),
         {head, ""} when head in 0..9_223_372_036_854_775_807 <- Integer.parse(head),
         {after_rev, ""} when after_rev in 0..head <- Integer.parse(after_rev),
         :ok <-
           SharedFeed.validate(
             principal,
             %{capability | continuation: continuation},
             flags,
             :agent_snapshot,
             %{head: head, after: after_rev, session: session, ack2: ack2},
             head
           ),
         {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT answer.id, resource.revision
             FROM harklight.stream_resource_revisions AS resource
             JOIN harklight.answers AS answer ON resource.resource_id='shared-answer:' || answer.id
             JOIN harklight.messages AS message ON message.id=answer.message_id AND message.kind='shared'
             WHERE resource.person_id=$1 AND resource.origin_key=$2 AND resource.resource_kind='shared_answer'
               AND resource.revision>$3 AND resource.revision<=$4
               AND ($5 OR message.group_id IS NULL)
             ORDER BY resource.revision LIMIT $6
             """,
             [principal.person, principal.key, after_rev, head, capability.groups?, limit + 1]
           ),
         {selected, extra} = Enum.split(rows, limit),
         {:ok, changes} <- answer_changes(principal, capability.groups?, session, selected) do
      body = %{"rev" => head, "changes" => changes}

      case extra do
        [] ->
          {:ok, body}

        _ ->
          [_, last] = List.last(selected)

          with {:ok, next} <- token(principal, capability, session, ack2, head, last) do
            {:ok, Map.put(body, "next_page", next)}
          end
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :cursor_expired}
    end
  end

  # This baseline only replays shared answers. Refuse a mixed baseline
  # instead of returning a position that silently leaves older turns behind.
  defp baseline_ready(principal) do
    case Transaction.query(
           """
           SELECT EXISTS (
             SELECT 1 FROM harklight.stream_resource_revisions
             WHERE person_id=$1 AND origin_key=$2 AND resource_kind IN ('entry','shared_entry')
             UNION ALL
             SELECT 1 FROM harklight.messages
             WHERE person_id=$1 AND origin_key=$2 AND kind='ordinary' AND terminal IS NOT NULL
           )
           """,
           [principal.person, principal.key]
         ) do
      {:ok, %{rows: [[false]]}} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  defp token(principal, capability, session, ack2, head, after_rev) do
    with {:ok, token} <-
           SharedFeed.issue(
             principal,
             capability,
             :agent_snapshot,
             %{head: head, after: after_rev, session: session, ack2: ack2},
             head
           ) do
      {:ok, "#{head}.#{after_rev}.#{token}"}
    end
  end

  defp answer_changes(principal, groups?, session, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn [id, rev], {:ok, changes} ->
      case answer_facts({principal.person, principal.key}, id, groups?) do
        {:ok, record, answer} ->
          if (is_nil(session) or session == record["session"]) and
               not Map.has_key?(answer, :handoff) do
            data = SharedAnswers.event(answer, record)
            {:cont, {:ok, [%{"rev" => rev, "kind" => "answer", "data" => data} | changes]}}
          else
            {:cont, {:ok, changes}}
          end

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      error -> error
    end
  end
end
