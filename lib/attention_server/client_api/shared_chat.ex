defmodule AttentionServer.ClientAPI.SharedChat do
  @moduledoc false

  alias AttentionServer.{AgentChangeLog, ChangeLog, Engine, ImportanceFeedback, Relay, SharedAnswers, SharedMessages, SharedReminders}
  alias AttentionServer.ClientAPI.{Errors, Idempotency, PeopleProfiles, Reads, SharedAttachments, SharedCapability, Writes}

  def respond(conn, ctx, direction, operation, body, key) do
    case SharedCapability.parse(conn) do
      {:ok, %{shared?: true} = capability} ->
        digest = Idempotency.digest(conn.method, conn.path_info, body)
        observed? = Plug.Conn.get_req_header(conn, "harklight-ack2") == ["observe"]
        params = Map.put(ctx.params, :observed?, observed?)
        request = {ctx.principal, params, direction, operation, body, key, digest, capability}
        result = execute(ctx.relay, request)
        case result do
          {:answer_conflict, terminal} ->
            Errors.send_error(conn, "already_answered", details: %{"terminal" => terminal})
          _ ->
            Writes.respond(conn, result)
        end

      {:ok, _} -> Errors.send_error(conn, "not_found")
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  defp execute(relay, {_, _, _, :reply, %{"file_ids" => [_ | _]}, _, _, _} = request) do
    case call(relay, {:prepare, request}) do
      {:ok, dir, files} ->
        case SharedAttachments.stage_and_apply(dir, files, &call(relay, {:apply, request, &1}),
               &SharedAttachments.uncommitted/2) do
          {:error, _} = error -> reply_error(error)
          result -> result
        end

      result -> result
    end
  end

  defp execute(relay, request), do: call(relay, {:apply, request, []})

  defp call(relay, request), do: GenServer.call(relay, {:client_api, __MODULE__, request}, :infinity)

  @doc false
  def bulk_acknowledge(state, %{person: person, engine_key: actor}, item, revision, capability) do
    engine = state.store.engine

    with true <- capability.shared? and SharedCapability.readable?(state, person, capability),
         {:ok, record, recipient} <- SharedMessages.recipient_message(engine, person, item),
         true <- SharedCapability.visible?(record, capability),
         :ok <- room_authority(engine, %{person: person, direction: :person}, record, recipient),
         false <- SharedReminders.bounced?(recipient),
         :eligible <- AttentionServer.ClientAPI.BulkSeen.eligible(record, revision) do
      if recipient.seen_revision == revision do
        {:reply, :already_acknowledged, state}
      else
        mark_bulk_seen(state, record, recipient, person, actor, revision)
      end
    else
      :stale -> {:reply, :stale, state}
      _ -> {:reply, :ineligible, state}
    end
  end

  defp mark_bulk_seen(state, record, recipient, person, actor, revision) do
    engine = state.store.engine

    with {:ok, next, event} <-
           SharedMessages.seen(engine, record, person, recipient, revision, state.clock.()),
         chat = %{operation: :seen, message_id: record.id, event_id: event},
         audit = %{person: person, actor: actor, action: "shared_chat_seen", shared_chat: chat},
         audit = ImportanceFeedback.trace_shared_answer(audit, state, next, record, recipient, :seen),
         {:ok, store} <- SharedAttachments.commit(state.store, next, audit, []) do
      {:reply, :marked, %{state | store: store}}
    else
      _ -> {:reply, :retryable, state}
    end
  end

  @doc false
  def handle_call({:prepare, request}, from, state), do: handle_call({:apply, request, :prepare}, from, state)

  def handle_call({:apply, {who, params, direction, operation, body, key, digest, capability}, staged}, _from, state) do
    engine = state.store.engine

    with {:ok, principal} <- Reads.client_principal(engine, who),
         true <- SharedCapability.readable?(state, principal.person, capability) || {:error, :unsupported},
         {:ok, record, recipient} <- locate(engine, principal, direction, operation, params.item_id),
         true <- SharedCapability.visible?(record, capability) || {:error, :not_found},
         {:ok, actor} <- write_actor(principal, who),
         scope = wire_scope(principal, direction),
         {:ok, stored} <- lookup(state.store, scope, key) do
      case stored do
        %{digest: ^digest, body: body} ->
          {:reply, SharedAttachments.not_committed({:ok, 200, body, true}, staged), state}

        %{} ->
          {:reply, SharedAttachments.not_committed(reply_error({:error, :idempotency_conflict}), staged), state}

        nil ->
          chat = %{
            person: principal.person, direction: direction, operation: operation,
            actor: actor, receipt_scope: scope, key: key, digest: digest,
            message_id: record.id, now: state.clock.()
          }

          apply_chat(state, record, recipient, params, body, chat, staged)
      end
    else
      error -> {:reply, SharedAttachments.not_committed(reply_error(error), staged), state}
    end
  end

  defp locate(engine, %{kind: kind, person: person}, :person, _operation, item)
       when kind in [:device, :browser],
       do: SharedMessages.recipient_message(engine, person, item)

  # A handoff receipt is accepted from any connection of the account, as for
  # an ordinary conversation, while the sending connection is still current.
  # Other sender writes go through the sending connection.
  defp locate(engine, %{kind: :device, person: person, key: actor}, :sender, operation, item) do
    with %{sender_person: ^person, sender_key: origin} = record <- engine.shared_messages[item],
         true <-
           origin == actor or
             (operation in [:chat_receipt, :shared_answer_receipt] and
                Engine.authorized_person(engine, origin) == {:ok, person}) do
      {:ok, record, nil}
    else
      _ -> {:error, :not_found}
    end
  end

  defp locate(_engine, _principal, _direction, _operation, _item), do: {:error, :not_found}

  defp write_actor(%{kind: :browser, person: person}, %{session_id: session})
       when is_binary(session) and byte_size(session) > 0,
       do: {:ok, Writes.browser_actor_key(person, session)}

  defp write_actor(%{kind: :device, key: key}, _who), do: {:ok, key}
  defp write_actor(_principal, _who), do: {:error, :unauthorized}

  defp wire_scope(principal, :person), do: principal.person
  defp wire_scope(principal, :sender), do: Idempotency.agent_scope(principal.person, principal.key)
  defp lookup(_store, _scope, nil), do: {:ok, nil}
  defp lookup(store, scope, key), do: Idempotency.lookup(store, scope, key)

  defp apply_chat(state, record, recipient, params, body, chat, :prepare) do
    kind = if chat.direction == :sender, do: "agent", else: "client"
    attrs = %{message_id: record.id, sender: record.sender_id, revision: record.revision,
              op_id: chat.key, now: chat.now, kind: kind}

    result =
      with :ok <- room_authority(state.store.engine, chat, record, recipient),
           :ok <- SharedMessages.replyable(state.store.engine, record, chat.now),
           :ok <- SharedAttachments.validate_ids(body["file_ids"]),
           {:ok, prepared} <- SharedAttachments.prepare(state.store, {chat.person, chat.actor}, body["file_ids"], attrs),
           {:ok, _, _} <- transition(state.store.engine, record, recipient, params, body,
             Map.put(chat, :files, SharedAttachments.references(prepared))) do
        {:ok, state.store.upload_dir, prepared}
      else
        error -> reply_error(error)
      end

    {:reply, result, state}
  end

  defp apply_chat(state, record, recipient, params, body, chat, staged) do
    engine = state.store.engine
    staged = Enum.map(staged, fn {metadata, path} ->
      {Map.merge(metadata, %{revision: record.revision, shared_entry_id: entry_id(chat)}), path}
    end)
    chat = if staged == [], do: chat, else: Map.put(chat, :files, SharedAttachments.references(staged))

    with :ok <- room_authority(engine, chat, record, recipient),
         {:ok, next, chat} <- transition(engine, record, recipient, params, body, chat),
         audit = %{person: chat.person, actor: chat.actor, action: "shared_chat_" <> Atom.to_string(chat.operation),
                   shared_chat: chat},
         audit = trace_answer(audit, state, next, record, recipient, chat) do
      commit_prepared_chat(state, engine, next, audit, staged, chat)
    else
      {:answer_conflict, _} = conflict -> {:reply, SharedAttachments.not_committed(conflict, staged), state}
      error -> {:reply, SharedAttachments.not_committed(reply_error(error), staged), state}
    end
  end

  defp commit_prepared_chat(state, engine, next_engine, audit, staged, chat) do
    with {:ok, store} <- commit_chat(state.store, engine, next_engine, audit, staged),
         {:ok, response} <- result(store, store.engine, chat) do
      next = %{state | store: store}
      next = if staged == [], do: next, else: Relay.refresh_shared_upload_index(next)
      {:reply, {:ok, 200, response, false}, next}
    else
      {:answer_conflict, _} = conflict -> {:reply, conflict, state}
      error -> {:reply, SharedAttachments.commit_refusal(error, staged, &reply_error/1), state}
    end
  end

  defp trace_answer(audit, state, next, record, recipient, %{direction: :person} = chat) do
    operation = if chat.operation == :answer, do: {:answer, chat.answer_id}, else: chat.operation
    ImportanceFeedback.trace_shared_answer(audit, state, next, record, recipient, operation)
  end

  defp trace_answer(audit, _state, _next, _record, _recipient, _chat), do: audit

  defp room_authority(engine, %{person: person, direction: :person}, record, recipient) do
    if not Map.has_key?(recipient, :frozen) and MapSet.member?(SharedMessages.organizations(engine, person), record.organization_id),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp room_authority(engine, %{person: person, direction: :sender}, record, _recipient) do
    if not Map.has_key?(record, :sender_frozen_revision) and MapSet.member?(SharedMessages.organizations(engine, person), record.organization_id),
      do: :ok,
      else: {:error, :not_found}
  end

  defp transition(engine, record, _recipient, _params, body, %{operation: :reply, direction: direction} = chat) do
    allowed = if direction == :sender, do: ~w(text file_ids notify_person_id), else: ~w(text file_ids)

    with :ok <- Writes.only_members(body, allowed),
         text = body["text"],
         true <- (is_binary(text) and byte_size(text) > 0) || {:error, :invalid_field, "text"},
         :ok <- SharedAttachments.validate_ids(Map.get(body, "file_ids", [])),
         notify = body["notify_person_id"],
         true <- is_nil(notify) or is_binary(notify) || {:error, "invalid_field", "notify_person_id"},
         {author, speaker} = speaker(engine, record, chat),
         id = entry_id(chat),
         attrs = %{id: id, at_ms: chat.now, text: text, notify_person_id: notify, speaker: speaker,
                   files: Map.get(chat, :files, [])},
         {:ok, next, _entry} <- SharedMessages.reply(engine, record, author, attrs) do
      {:ok, next, Map.put(chat, :entry_id, id)}
    end
  end

  defp transition(engine, record, recipient, _params, %{"request_revision" => revision} = body,
         %{operation: :answer} = chat) do
    with {:ok, value} <- Writes.answer_value(body),
         {:ok, next, answer_id} <-
           SharedAnswers.answer(engine, record, recipient, chat.person, revision, value, chat.now) do
      {:ok, next, Map.put(chat, :answer_id, answer_id)}
    end
  end

  defp transition(engine, record, _recipient, _params, %{"advisory_id" => id} = body,
         %{operation: :advisory_ack} = chat) do
    with :ok <- Writes.only_members(body, ["advisory_id"]),
         {:ok, next, result} <- SharedReminders.acknowledge(engine, record, id) do
      {:ok, next, Map.merge(chat, %{advisory_id: id, outcome: result})}
    end
  end

  defp transition(engine, record, _recipient, %{answer_id: id} = params, body, %{operation: :shared_answer_receipt} = chat) do
    with {:ok, handoff} <- handoff(body),
         %{shared_id: shared_id} = answer when shared_id == record.id <- engine.shared_answers[id],
         {:ok, next, outcome} <- SharedAnswers.receipt(engine, received(answer, handoff, params), handoff) do
      {:ok, next, Map.merge(chat, %{answer_id: id, outcome: outcome})}
    else
      result when is_nil(result) or is_map(result) -> {:error, :not_found}
      error -> error
    end
  end

  defp transition(engine, record, recipient, _params, %{"request_revision" => revision}, %{operation: :seen} = chat)
       when is_integer(revision) and revision > 0 do
    with {:ok, next, event_id} <-
           SharedMessages.seen(engine, record, chat.person, recipient, revision, chat.now),
      do: {:ok, next, Map.put(chat, :event_id, event_id)}
  end

  defp transition(engine, record, recipient, _params, %{"entry_id" => entry}, %{operation: :read_position} = chat) do
    with {:ok, next} <- SharedMessages.read_position(engine, record, chat.person, recipient, entry),
      do: {:ok, next, chat}
  end

  defp transition(engine, record, _recipient, %{entry_id: id} = params, body, %{operation: :chat_receipt} = chat) do
    with {:ok, handoff} <- handoff(body),
         %{shared_id: shared_id} = entry when shared_id == record.id <- engine.shared_entries[id],
         {:ok, next, outcome} <- SharedMessages.receipt(engine, received(entry, handoff, params), handoff) do
      {:ok, next, Map.merge(chat, %{entry_id: id, outcome: outcome})}
    else
      result when is_nil(result) or is_map(result) -> {:error, :not_found}
      error -> error
    end
  end

  defp transition(_engine, _record, _recipient, _params, _body, _chat),
    do: {:error, :invalid_field, "body"}

  # An observer never marks a page as served. A positive receipt can record
  # both stages for this exact turn in the same commit.
  defp received(turn, %{"outcome" => "handed"}, %{observed?: true}),
    do: Map.put(turn, :served, true)

  defp received(turn, _handoff, _params), do: turn

  defp handoff(%{"outcome" => outcome} = body) when outcome in ["handed", "not_handed"] do
    reason = body["reason"]
    actor = body["agent"]

    with :ok <- Writes.only_members(body, ~w(outcome reason agent rerouted)),
         true <- is_nil(actor) or (is_binary(actor) and String.trim(actor) != ""),
         true <- if(outcome == "handed", do: not Map.has_key?(body, "reason"),
                    else: is_binary(reason) and String.trim(reason) != ""),
         true <- if(outcome == "handed",
                    do: not Map.has_key?(body, "rerouted") or is_boolean(body["rerouted"]),
                    else: not Map.has_key?(body, "rerouted")) do
      {:ok, body}
    else
      _ -> {:error, :invalid_field, "outcome"}
    end
  end
  defp handoff(_body), do: {:error, :invalid_field, "outcome"}

  defp speaker(engine, _record, %{direction: :person, person: person}),
    do: {{:person, person}, PeopleProfiles.speaker(engine, person)}

  defp speaker(_engine, record, %{direction: :sender}) do
    id = digest_id({record.sender_person, record.sender_key, record.sender_id})
    display = if is_binary(record.message["display_name"]), do: record.message["display_name"], else: record.sender_id
    {:sender, %{"kind" => "sender", "id" => id, "display_name" => display}}
  end

  defp entry_id(chat), do: "se_" <> digest_id({chat.receipt_scope, chat.key})
  defp digest_id(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.url_encode64(padding: false)

  defp commit_chat(store, engine, engine, %{shared_chat: chat}, []) do
    if is_binary(chat.key) do
      with {:ok, body} <- result(store, engine, chat),
           :ok <- Idempotency.save(store, chat.receipt_scope, chat.key, chat.digest, 200, body),
        do: {:ok, store}
    else
      {:ok, store}
    end
  end

  defp commit_chat(store, _old, updated, audit, staged),
    do: SharedAttachments.commit(store, updated, audit, staged)

  @doc false
  def result(store, engine, %{direction: :person, operation: operation} = chat)
      when operation in [:read_position, :seen, :answer] do
    record = engine.shared_messages[chat.message_id]
    recipient = engine.shared_recipients[{record.id, chat.person}]
    alias AttentionServer.ChangeLog, as: Log

    with {:ok, head} <- Log.head(store, chat.person),
         {:ok, rev} <- Log.rev(store, chat.person, Log.shared_item_resource(record.id)) do
      {:ok, %{"rev" => head, "item" => SharedMessages.person_item(engine, chat.person, record, recipient, rev)}}
    end
  end

  def result(store, engine, %{direction: :person, entry_id: id} = chat) do
    entry = engine.shared_entries[id]
    recipient = engine.shared_recipients[{entry.shared_id, chat.person}]

    with {:ok, head} <- ChangeLog.head(store, chat.person),
         {:ok, rev} <- ChangeLog.rev(store, chat.person, ChangeLog.shared_entry_resource(id)) do
      via = SharedMessages.via(engine, engine.shared_messages[entry.shared_id])
      {:ok, %{"rev" => head, "entry" => SharedMessages.person_entry(recipient, chat.person, entry, rev, via)}}
    end
  end

  def result(store, _engine, %{direction: :sender, operation: :advisory_ack} = chat) do
    with {:ok, head} <- AgentChangeLog.head(store, {chat.person, chat.actor}) do
      {:ok, Map.put(chat.outcome, "rev", head)}
    end
  end

  def result(store, engine, %{direction: :sender, answer_id: id} = chat) do
    answer = engine.shared_answers[id]
    record = engine.shared_messages[answer.shared_id]
    scope = {record.sender_person, record.sender_key}

    with {:ok, head} <- AgentChangeLog.head(store, scope) do
      body = %{"rev" => head, "terminal" => SharedAnswers.sender_terminal(answer)}
      {:ok, Map.merge(body, chat.outcome)}
    end
  end

  def result(store, engine, %{direction: :sender, entry_id: id} = chat) do
    entry = engine.shared_entries[id]
    record = engine.shared_messages[entry.shared_id]
    scope = {record.sender_person, record.sender_key}

    with {:ok, head} <- AgentChangeLog.head(store, scope),
         {:ok, rev} <- AgentChangeLog.rev(store, scope, {:shared_entry, id}) do
      body = %{"rev" => head, "entry" => SharedMessages.sender_entry(engine, record, entry, rev)}
      {:ok, Map.merge(body, Map.get(chat, :outcome, %{}))}
    end
  end

  defp reply_error({:error, {:storage_quota_exceeded, details}, _store}),
    do: {:error, {"storage_quota_exceeded", details}, nil, false}

  defp reply_error({:error, token, field}), do: {:error, to_string(token), field, false}
  defp reply_error({:error, token}) when is_atom(token), do: {:error, to_string(token), nil, false}
  defp reply_error(_error), do: {:error, "storage_unavailable", nil, false}
end
