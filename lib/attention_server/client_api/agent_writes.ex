defmodule AttentionServer.ClientAPI.AgentWrites do
  @moduledoc "Agent message mutations on the device listener."

  @behaviour AttentionServer.ClientAPI.Routes

  import Plug.Conn, only: [get_req_header: 2, put_resp_header: 3, read_body: 1]

  alias AttentionServer.{AgentChangeLog, ApiVersions, ChoiceGroups, ConversationFiles, Engine, Groups, JSON, Message, Relay, SharedMessages}
  alias AttentionServer.ApiVersions.Connections

  alias AttentionServer.AgentAPI.{Advisories, RecipientReach}
  alias AttentionServer.Repository.AgentItems
  alias AttentionServer.Repository.Postgres.{AgentMessage, AgentSend, GroupDelivery, Operations, Settings, Transaction}

  alias AttentionServer.ClientAPI.{
    AgentResources,
    AgentShow,
    Auth,
    Context,
    Errors,
    GroupRoutes,
    Idempotency,
    Projection,
    ProgressPlan,
    Resources,
    SharedAttachments,
    SharedCapability,
    SharedChat,
    Uploads,
    Writes
  }

  @lifecycle ~w(answered cleared expired superseded)
  @members %{
    send: ~w(sender session message file_ids supersedes progress_plan),
    revise: ~w(message file_ids in_reply_to progress_plan),
    retract: ~w(in_reply_to),
    chat_close: [],
    lifecycle: ~w(action),
    reply: ~w(text file_ids in_reply_to),
    result: ~w(status),
    answer_receipt: ~w(outcome reason agent rerouted),
    shared_answer_receipt: ~w(outcome reason agent rerouted),
    chat_receipt: ~w(outcome reason agent rerouted),
    file_use: ~w(file_id transfer use reason),
    advisory_ack: ~w(advisory_id),
    session_end: []
  }

  @impl true
  def routes do
    [
      {"POST", ["agent", "messages"], :send_message},
      {"PUT", ["agent", "messages", :item_id], :revise},
      {"POST", ["agent", "messages", :item_id, "retract"], :retract},
      {"POST", ["agent", "messages", :item_id, "lifecycle"], :lifecycle},
      {"POST", ["agent", "messages", :item_id, "chat", "close"], :chat_close},
      {"POST", ["agent", "messages", :item_id, "replies"], :reply},
      {"POST", ["agent", "messages", :item_id, "result"], :result},
      {"POST", ["agent", "messages", :item_id, "receipt"], :answer_receipt},
      {"POST", ["agent", "messages", :item_id, "answers", :answer_id, "receipt"], :shared_answer_receipt},
      {"POST", ["agent", "messages", :item_id, "entries", :entry_id, "receipt"], :chat_receipt},
      {"POST", ["agent", "sessions", :session, "end"], :session_end},
      {"POST", ["agent", "messages", :item_id, "entries", :entry_id, "file-use"], :file_use},
      {"POST", ["agent", "messages", :item_id, "advisories", "ack"], :advisory_ack}
    ]
  end

  def send_message(conn, ctx), do: request(conn, ctx, :send)
  def revise(conn, ctx), do: request(conn, ctx, :revise)
  def retract(conn, ctx), do: request(conn, ctx, :retract)
  def lifecycle(conn, ctx), do: request(conn, ctx, :lifecycle)
  def chat_close(conn, ctx), do: request(conn, ctx, :chat_close)
  def reply(conn, ctx), do: request(conn, ctx, :reply)
  def result(conn, ctx), do: request(conn, ctx, :result)
  def answer_receipt(conn, ctx), do: request(conn, ctx, :answer_receipt)
  def shared_answer_receipt(conn, ctx), do: request(conn, ctx, :shared_answer_receipt)
  def chat_receipt(conn, ctx), do: request(conn, ctx, :chat_receipt)
  def session_end(conn, ctx), do: request(conn, ctx, :session_end)
  def file_use(conn, ctx), do: request(conn, ctx, :file_use)
  def advisory_ack(conn, ctx), do: request(conn, ctx, :advisory_ack)

  @doc false
  def postgres_send_replay(conn, _ctx, mode), do: postgres_replay(conn, :send, %{}, mode)

  @doc false
  def postgres_send(conn, %Context{} = ctx, :self_hosted = mode) do
    with {:ok, principal} <- postgres_replay_principal(conn, mode),
         :ok <- Settings.check_active(principal.person),
         {:ok, key} <- request_key(conn),
         {:ok, body, conn} <- json_body(conn, []) do
      digest = conn |> write_digest(get_req_header(conn, "if-match"), body) |> Base.decode16!(case: :lower)
      postgres_send_request(conn, ctx, principal, key, digest, body)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      error -> postgres_replay_error(conn, error)
    end
  end

  def postgres_send(conn, ctx, mode), do: postgres_send_replay(conn, ctx, mode)

  defp postgres_send_request(conn, ctx, %{person: person, key: origin} = principal, key, digest,
         %{"recipients" => %{"kind" => "group"} = selector} = body) do
    at = AttentionServer.Clock.now_ms()

    with {:ok, %{groups?: true} = capability} <- SharedCapability.parse(conn),
         :ok <- shared_send_fields(body),
         {:ok, message} <- content(body),
         {:ok, message} <- ProgressPlan.apply(message, %{}, body),
         :ok <- session(body),
         {:ok, policy} <- shared_answer_policy(message, body),
         true <- policy in [:first, nil] and Map.get(body, "file_ids", []) == [] and
           not ChoiceGroups.grouped?(message) and not Map.has_key?(message, "alarm") || {:error, :unsupported},
         id = shared_id({person, origin}, key),
         message = Map.merge(message, %{"sender_id" => body["sender"], "message_id" => id}),
         :ok <- shared_content_valid(message),
         :ok <- Message.answer_ui_refusal(message, []) do
      {message, _warnings} = Message.admit_answer_ui(message, [])
      attrs = %{:id => id, :sender_person => person, :sender_key => origin,
        :sender_id => body["sender"], :message => message, :files => [],
        :answer_policy => policy, "created_at_ms" => at}
      attrs = Map.merge(attrs, Map.take(body, ["session"]))

      case GroupDelivery.send(principal, capability, ctx.shared_features, key, digest, attrs, selector, at) do
        {:ok, _, _, _} = reply -> Writes.respond(conn, send_acknowledgment(reply, :send, body))
        error -> postgres_send_error(conn, error)
      end
    else
      {:ok, %{groups?: false}} -> Errors.send_error(conn, "not_found")
      error -> postgres_send_error(conn, error)
    end
  end

  defp postgres_send_request(conn, _ctx, %{person: person, key: origin} = principal, key, digest, body) do
    with :ok <- Writes.only_members(body, Map.fetch!(@members, :send)) do
      at = AttentionServer.Clock.now_ms()
      prepare = fn -> postgres_send_frame({person, origin}, body, key) end
      project = &postgres_replay_response(:send, {person, origin}, %{}, &1, :self_hosted)

      case AgentSend.execute(principal, :self_hosted, key, digest, prepare, project, at) do
        {:ok, {status, response, replayed?}} -> Writes.respond(conn, send_acknowledgment({:ok, status, response, replayed?}, :send, body))
        {:error, {:engine, reason, field, terminal}} ->
          {:error, token, field} = command_result({:error, reason, field, terminal}, :send)
          Writes.respond(conn, {:error, token, field, false})

        error -> postgres_send_error(conn, error)
      end
    else
      error -> postgres_send_error(conn, error)
    end
  end

  defp postgres_send_error(conn, {:error, {:answer_ui_invalid, detail}, field}),
    do: Writes.respond(conn, refusal(answer_ui_invalid(detail, field)))

  defp postgres_send_error(conn, {:error, reason, field}) when is_atom(reason) or is_binary(reason),
    do: Errors.send_error(conn, to_string(reason), field: field)

  defp postgres_send_error(conn, {:error, reason}) when reason in [:no_recipients, :recipient_refused, :decider_unreachable],
    do: Errors.send_error(conn, to_string(reason))

  defp postgres_send_error(conn, error), do: postgres_replay_error(conn, error)

  defp postgres_send_frame({person, origin}, body, op) do
    sender = body["sender"]

    with true <- Message.sender_id?(sender) || {:error, "invalid_field", "sender"},
         {:ok, message} <- content(body),
         {:ok, message} <- ProgressPlan.apply(message, %{}, body),
         :ok <- session(body),
         :ok <- files(body),
         true <-
           (Map.get(body, "file_ids", []) == [] and Map.get(body, "supersedes", []) == [] and
              not ChoiceGroups.grouped?(message)) || {:error, :unsupported} do
      {key, frame} = personal_send_frame(person, origin, op, sender, message, body["session"])
      {:ok, key, Map.merge(frame, %{"op_id" => op, :agent_api_v2 => true})}
    end
  end

  @doc false
  def postgres_handoff_replay(conn, ctx, mode), do: postgres_replay(conn, :chat_receipt, ctx.params, mode)

  defp postgres_replay(conn, operation, params, mode) do
    with {:ok, principal} <- postgres_replay_principal(conn, mode),
         :ok <- Settings.check_active(principal.person),
         {:ok, key} <- request_key(conn),
         {:ok, body, conn} <- json_body(conn, []),
         :ok <- Writes.only_members(body, Map.fetch!(@members, operation)) do
      digest = conn |> write_digest(get_req_header(conn, "if-match"), body) |> Base.decode16!(case: :lower)

      result = Transaction.snapshot(fn ->
        with {:ok, ^principal} <- postgres_replay_principal(conn, mode),
             :ok <- Settings.check_active(principal.person),
             scope = {principal.person, principal.key},
             {:ok, {status, receipt}} <-
               Operations.lookup_agent(Tuple.append(scope, key), digest, AttentionServer.Clock.now_ms()),
             {:ok, response} <- postgres_replay_response(operation, scope, params, receipt, mode) do
          {:ok, {status, response}}
        else
          {:ok, _changed} -> {:error, :unauthorized}
          error -> error
        end
      end)

      case result do
        {:ok, {status, response}} ->
          conn
          |> put_resp_header("idempotent-replayed", "true")
          |> Errors.send_streamed_json(status, if(operation == :send, do: ProgressPlan.send_acknowledgment(response, body), else: response))

        error ->
          postgres_replay_error(conn, error)
      end
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      error -> postgres_replay_error(conn, error)
    end
  end

  defp postgres_replay_principal(conn, mode) do
    case Auth.device(conn, {:postgres, mode}) do
      {:ok, %{kind: :device}} = principal -> principal
      {:ok, _other} -> {:error, :forbidden}
      {:error, :unavailable} -> {:error, :retry_later}
      error -> error
    end
  end

  defp postgres_replay_response(:send, scope, _params,
         %{"agent_write" => 1, "item_id" => "i" <> _ = item,
           "include_message" => true, "entry_position" => nil, "outcome" => %{} = outcome}, mode) do
    with {:ok, projection} <- AgentMessage.read(scope, item, mode) do
      {:ok, Map.merge(outcome, projection)}
    end
  end

  defp postgres_replay_response(:chat_receipt, scope, %{item_id: item, entry_id: entry_id},
         %{"agent_write" => 1, "item_id" => item, "include_message" => false,
           "entry_position" => position, "outcome" => %{} = outcome}, _mode)
       when is_integer(position) and position > 0 do
    with true <- Resources.entry_id(position) == entry_id,
         {:ok, projection} <- AgentMessage.handoff_entry(scope, item, position) do
      {:ok, Map.merge(outcome, projection)}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp postgres_replay_response(_operation, _scope, _params, %{"agent_write" => 1}, _mode),
    do: {:error, :receipt_unavailable}

  defp postgres_replay_response(_operation, _scope, _params, %{} = legacy_response, _mode),
    do: {:ok, legacy_response}

  defp postgres_replay_response(_operation, _scope, _params, _receipt, _mode),
    do: {:error, :receipt_unavailable}

  defp postgres_replay_error(conn, {:error, reason})
       when reason in [:unauthorized, :account_paused, :forbidden, :not_found, :idempotency_conflict, :retry_later, :unsupported],
       do: Errors.send_error(conn, Atom.to_string(reason))

  defp postgres_replay_error(conn, _), do: Errors.send_error(conn, "storage_unavailable")

  defp request(conn, ctx, operation) do
    with :ok <- write_principal(ctx.principal, operation),
         {:ok, key} <- request_key(conn),
         {:ok, body, conn} <- json_body(conn, []) do
      dispatch_write(conn, ctx, operation, key, body)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  defp dispatch_write(conn, _ctx, :send, _key, %{"recipients" => _, "message" => message})
       when is_map_key(message, "alarm"),
       do: Errors.send_error(conn, "unsupported")

  defp dispatch_write(conn, ctx, :send, key, %{"recipients" => selector} = body) do
    group? = match?(%{"kind" => "group"}, selector)

    case SharedCapability.parse(conn) do
      {:ok, %{groups?: false}} when group? ->
        Errors.send_error(conn, "not_found")

      {:ok, %{shared?: true} = capability} ->
        digest = write_digest(conn, get_req_header(conn, "if-match"), body)

        case send_with_files(ctx, key, digest, body, capability) do
          {:shared_error, token, details} -> Errors.send_error(conn, token, details: details)
          result -> Writes.respond(conn, send_acknowledgment(replay_success(ctx, :send, result), :send, body))
        end

      {:ok, _} ->
        Errors.send_error(conn, "unsupported")

      {:error, token, field} ->
        Errors.send_error(conn, token, field: field)
    end
  end

  defp dispatch_write(conn, %{params: %{item_id: "shared_" <> _}} = ctx, operation, key, body)
       when operation in [:reply, :chat_receipt, :shared_answer_receipt, :advisory_ack],
       do: SharedChat.respond(conn, ctx, :sender, operation, body, key)

  defp dispatch_write(conn, %{params: %{item_id: "shared_" <> _}}, :revise, _key,
         %{"message" => message}) when is_map_key(message, "alarm"),
    do: Errors.send_error(conn, "unsupported")

  defp dispatch_write(conn, %{params: %{item_id: "shared_" <> _ = id}} = ctx,
         operation, key, body) when operation in [:revise, :retract, :chat_close, :lifecycle] do
    case SharedCapability.parse(conn) do
      {:ok, %{shared?: true} = capability} ->
        match = get_req_header(conn, "if-match")
        digest = write_digest(conn, match, body)
        request = {:shared_mutation, ctx.principal, key, digest, id, operation, match, body, capability}
        Writes.respond(conn, replay_success(ctx, operation, mutate_with_files(ctx, request)))

      {:ok, _} ->
        Errors.send_error(conn, "not_found")

      {:error, token, field} ->
        Errors.send_error(conn, token, field: field)
    end
  end

  defp dispatch_write(conn, _ctx, operation, _key, _body)
       when operation in [:chat_close, :shared_answer_receipt],
    do: Errors.send_error(conn, "not_found")

  defp dispatch_write(conn, ctx, operation, key, body) do
    with :ok <- Writes.only_members(body, members(ctx, operation, body)) do
      precondition = get_req_header(conn, "if-match")
      digest = write_digest(conn, precondition, body)
      op_id = key || ConversationFiles.new_upload_id()
      input = {ctx.principal, operation, ctx.params, key, digest, precondition, body}

      result =
        case prepare_uploads(ctx, input, op_id) do
          {:ok, uploads} -> call(ctx, {:execute, input, op_id, uploads})
          error -> refusal(error)
        end

      Writes.respond(conn, send_acknowledgment(replay_success(ctx, operation, result), operation, body))
    else
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  # The Progress due time is a member only while the progress_seen flag is on;
  # otherwise it is refused as any unknown member is.
  defp members(ctx, operation, body)
       when operation in [:send, :revise] and is_map_key(body, "next_update_due_at_ms") do
    if call(ctx, :progress_seen?),
      do: ["next_update_due_at_ms" | Map.fetch!(@members, operation)],
      else: Map.fetch!(@members, operation)
  end

  defp members(_ctx, operation, _body), do: Map.fetch!(@members, operation)

  defp mutate_with_files(ctx, {:shared_mutation, _, _, _, _, :revise, _, %{"file_ids" => [_ | _]}, _capability} = request) do
    case call(ctx, {:prepare_shared_revision, request}) do
      {:ok, dir, files} ->
        result = SharedAttachments.stage_and_apply(dir, files, &call(ctx, Tuple.append(request, &1)))
        if match?({:error, _}, result), do: refusal(result), else: result

      reply -> reply
    end
  end

  defp mutate_with_files(ctx, request), do: call(ctx, Tuple.append(request, []))

  defp send_with_files(ctx, key, digest, %{"file_ids" => [_ | _]} = body, capability) do
    request = {:prepare_shared_files, ctx.principal, key, digest, body, capability}

    case call(ctx, request) do
      {:ok, dir, files} ->
        case SharedAttachments.stage_and_apply(dir, files,
               &call(ctx, {:shared_send, ctx.principal, key, digest, body, &1, capability})) do
          {:error, _} = error -> refusal(error)
          result -> result
        end

      other ->
        other
    end
  end

  defp send_with_files(ctx, key, digest, body, capability),
    do: call(ctx, {:shared_send, ctx.principal, key, digest, body, [], capability})

  defp write_digest(conn, precondition, body) do
    Idempotency.digest(conn.method, conn.path_info, %{"body" => body, "if_match" => precondition})
  end

  defp write_principal(principal, _operation), do: Writes.device_only(principal)

  defp call(ctx, request),
    do: GenServer.call(ctx.relay, {:client_api, __MODULE__, request}, :infinity)

  defp send_acknowledgment({:ok, status, response, replayed?}, :send, body),
    do: {:ok, status, ProgressPlan.send_acknowledgment(response, body), replayed?}

  defp send_acknowledgment(result, _operation, _body), do: result

  defp replay_success(ctx, operation, {:stored, status, encoded}) do
    case JSON.decode_line(encoded <> "\n") do
      {:ok, receipt} when is_map(receipt) ->
        case replay_body(ctx, operation, receipt) do
          {:ok, body} -> {:ok, status, body, true}
          error -> refusal(error)
        end

      _ ->
        refusal({:error, :storage_unavailable})
    end
  end

  defp replay_success(_ctx, _operation, result), do: result

  defp replay_body(_ctx, _operation, %{"agent_write" => 1, "item_id" => nil, "outcome" => outcome}),
    do: {:ok, outcome}

  defp replay_body(ctx, operation, %{"agent_write" => 1, "outcome" => outcome} = receipt) do
    with {:ok, resources} <- call(ctx, {:replay_resources, ctx.principal, operation, receipt}) do
      {:ok, Map.merge(outcome, resources)}
    end
  end

  # Earlier versions stored the full success. Decode it in the HTTP process.
  defp replay_body(_ctx, _operation, body), do: {:ok, body}

  defp prepare_uploads(ctx, {_, _, _, _, _, _, %{"file_ids" => [_ | _]}} = input, op_id) do
    case call(ctx, {:prepare_uploads, input, op_id}) do
      {:ok, frame, staged} ->
        with {:ok, prepared} <- Writes.attach_files(ctx.relay, ctx.principal.key, frame, staged),
             do: {:ok, Map.get(prepared, "files", [])}

      {:ok, :replay} ->
        {:ok, []}

      error ->
        error
    end
  end

  defp prepare_uploads(_ctx, _input, _op_id), do: {:ok, []}

  defp request_key(%{method: "POST"} = conn), do: Writes.required_key(conn)
  defp request_key(conn), do: Writes.optional_key(conn)

  def json_body(conn, chunks) do
    case read_body(conn) do
      {:ok, chunk, conn} ->
        raw = [chunk | chunks] |> Enum.reverse() |> IO.iodata_to_binary()
        raw = if raw == "", do: "{}", else: raw

        case JSON.decode_line_for_ui1_admission(raw <> "\n") do
          {:ok, body} when is_map(body) and not is_struct(body) ->
            {:ok, AttentionServer.ApiVersions.request(conn, body), conn}

          _ ->
            {:error, "invalid_field", nil, conn}
        end

      {:more, chunk, conn} ->
        json_body(conn, [chunk | chunks])

      {:error, _} ->
        {:error, "invalid_field", nil}
    end
  end

  @doc false
  def handle_call(:progress_seen?, _from, state),
    do: {:reply, Map.get(state, :progress_seen, false) == true, state}

  def handle_call({:prepare_shared_files, %{person: person, key: origin}, key, digest, body, capability}, _from, state) do
    scope = {person, origin}
    engine = state.store.engine

    result =
      with :ok <- authorize_shared_send(state, scope, body, capability),
           {:ok, nil} <- lookup(state, receipt_scope(scope), key),
           {:ok, people, org, _group} <- shared_recipients(state, person, body["recipients"]),
           {:ok, _} <- SharedMessages.select_organization(engine, person, people, org),
           {:ok, files} <- SharedAttachments.prepare(state.store, scope, body["file_ids"],
             shared_id(scope, key), body["sender"], key, state.clock.()) do
        {:ok, state.store.upload_dir, files}
      else
        {:ok, %{digest: ^digest, status: status, body: stored}} -> {:stored, status, stored}
        {:ok, %{}} -> refusal({:error, :idempotency_conflict})
        error -> shared_send_refusal(error)
      end

    {:reply, result, state}
  end

  def handle_call({:shared_send, %{person: person, key: origin}, key, digest, body, staged, capability}, _from, state) do
    scope = {person, origin}

    with :ok <- authorize_shared_send(state, scope, body, capability) do
      shared_send(state, scope, key, digest, body, staged)
    else
      error -> {:reply, refusal(error), state}
    end
  end

  def handle_call({:prepare_shared_revision,
         {:shared_mutation, %{person: person, key: origin}, key, digest, id, :revise, match, body, capability}}, _from, state) do
    scope = {person, origin}

    result =
      with {:ok, record} <- shared_mutation_record(state, scope, id, :revise, capability),
           {:ok, nil} <- lookup(state, receipt_scope(scope), key),
           :ok <- files(body),
           :ok <- if_match(match, AttentionServer.Mementos.agent_revision(record)),
           current = MapSet.new(Map.get(record, :files, []), & &1["file_id"]),
           new_ids = Enum.reject(body["file_ids"], &MapSet.member?(current, &1)),
           attrs = %{message_id: id, sender: record.sender_id, revision: record.revision + 1,
                     op_id: key || ConversationFiles.new_upload_id(), now: state.clock.(), kind: "agent"},
           {:ok, prepared} <- SharedAttachments.prepare(state.store, scope, new_ids, attrs) do
        {:ok, state.store.upload_dir, prepared}
      else
        {:ok, %{digest: ^digest, status: status, body: stored}} -> {:stored, status, stored}
        {:ok, %{}} -> refusal({:error, :idempotency_conflict})
        error -> refusal(error)
      end

    {:reply, result, state}
  end

  def handle_call({:shared_mutation, %{person: person, key: origin}, key, digest, id, operation, match, body, capability, staged},
        _from, state) do
    scope = {person, origin}

    with {:ok, record} <- shared_mutation_record(state, scope, id, operation, capability) do
      case lookup(state, receipt_scope(scope), key) do
        {:ok, %{digest: ^digest, status: status, body: stored}} ->
          {:reply, {:stored, status, stored}, state}

        {:ok, %{}} ->
          {:reply, refusal({:error, :idempotency_conflict}), state}

        {:ok, nil} ->
          apply_shared_mutation(state, scope, record, key, digest, operation, match, body, staged)

        error ->
          {:reply, refusal(error), state}
      end
    else
      result when is_nil(result) or is_map(result) ->
        {:reply, refusal({:error, :not_found}), state}

      error ->
        {:reply, refusal(error), state}
    end
  end

  def handle_call(
        {:execute, {%{person: person, key: agent}, :session_end, %{session: session}, key, digest, _, _}, _, _},
        _from,
        state
      ) do
    scope = {person, agent}

    # A legacy success receipt must not be replayed. Older Agents purge their
    # local reply routes when they see a successful settlement.
    result =
      with :ok <- authorize(state, scope, :session_end),
           :ok <- check_session_end_key(state, receipt_scope(scope), key, digest),
           true <- Message.uuid_v4?(session) || {:error, "invalid_field", "session"},
           true <- Map.has_key?(state.store.engine.origin_sessions, {person, agent, session}) ||
                     {:error, :not_found} do
        {:error, {"forbidden", %{
          "reason" => "session_end_disabled",
          "message" => "Harklight no longer ends conversations. Nothing was closed: replies to your messages will still reach you. To withdraw a message, retract or supersede it."
        }}, nil}
      end

    {:reply, refusal(result), state}
  end

  def handle_call(
        {:execute, {%{person: person, key: agent}, operation, item_id, key, digest, match, body},
         op_id, uploads},
        _from,
        state
      ) do
    receipt_scope = receipt_scope({person, agent})
    scope = delivery_scope(state, {person, agent}, operation, item_id)

    case authorize(state, scope, operation) do
      :ok ->
        case lookup(state, receipt_scope, key) do
          {:ok, %{digest: ^digest, status: status, body: stored}} when is_binary(stored) ->
            {:reply, {:stored, status, stored}, state}

          {:ok, %{}} ->
            {:reply, {:error, "idempotency_conflict", nil, false}, state}

          {:ok, nil} ->
            apply_operation(
              state,
              scope,
              receipt_scope,
              operation,
              item_id,
              key,
              digest,
              match,
              body,
              op_id,
              uploads
            )

          _ ->
            {:reply, {:error, "storage_unavailable", nil, false}, state}
        end

      {:error, reason} ->
        {:reply, {:error, to_string(reason), nil, false}, state}
    end
  end

  def handle_call(
        {:prepare_uploads,
         {%{person: person, key: agent}, operation, target, key, digest, match, body}, op_id},
        _from,
        state
      ) do
    scope = {person, agent}

    reply =
      with :ok <- authorize(state, scope),
           {:ok, nil} <- lookup(state, receipt_scope(scope), key),
           {:ok, {_, sender, id} = message_key, attributes, _} <-
             checked_frame(state, scope, operation, target, op_id, match, body),
           {:ok, selected} <- checked_files(state, scope, operation, message_key, body) do
        staged = for {:staged, file} <- selected, do: file
        revision =
          case operation do
            :send -> 1
            :revise -> state.store.engine.messages[message_key].revision + 1
            :reply -> attributes["request_revision"]
          end

        attrs = %{
          "sender_id" => sender,
          "message_id" => id,
          "request_revision" => revision,
          "op_id" => op_id
        }

        {:ok, attrs, staged}
      else
        {:ok, %{digest: ^digest}} -> {:ok, :replay}
        {:ok, %{}} -> {:error, :idempotency_conflict}
        error -> error
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:replay_resources, %{person: person, key: agent}, request_operation,
         %{"item_id" => item} = receipt},
        _from,
        state
      ) do
    scope = delivery_scope(state, {person, agent}, request_operation, item)

    operation = if receipt["account_retract"], do: :retract, else: :other

    result =
      with :ok <- authorize(state, scope, operation),
           {:ok, key} <- AgentItems.item_key(state.store.engine, scope, operation, item) do
        project_receipt(state, scope, key, request_operation, receipt)
      end

    {:reply, result, state}
  end

  defp project_receipt(_state, _scope, _key, _operation, %{"item_id" => nil}), do: {:ok, %{}}

  defp project_receipt(state, scope, key, operation, receipt) do
    projection_scope = receipt_projection_scope(state, scope, key, receipt)

    Projection.capture(fn ->
      with {:ok, rev} <- AgentChangeLog.head(state.store, projection_scope),
           {:ok, message} <-
             replay_message(state, projection_scope, key, operation, receipt["include_message"]),
           {:ok, entry} <- replay_entry(state, projection_scope, key, receipt["entry_position"]) do
        message =
          if projection_scope != scope do
            Map.delete(message, "advisories")
          else
            message
          end

        resources =
          %{"rev" => rev}
          |> put_resource("message", message)
          |> put_resource("entry", entry)
          |> refresh_advisory_ack(state.store.engine, scope, key, receipt["outcome"])

        {:ok, resources}
      end
    end)
  end

  defp refresh_advisory_ack(resources, engine, scope, key, %{"advisory_id" => id}) do
    case Enum.find(Advisories.for_message(engine, scope, key), &(&1["advisory_id"] == id)) do
      %{"moot" => true, "delivered" => delivered} ->
        Map.merge(resources, %{"moot" => true, "delivered" => delivered})

      _ ->
        resources
    end
  end

  defp refresh_advisory_ack(resources, _engine, _scope, _key, _outcome), do: resources

  defp receipt_projection_scope(state, {person, _}, key, %{"account_retract" => true}),
    do: {person, state.store.engine.messages[key].origin}

  defp receipt_projection_scope(_state, scope, _key, _receipt), do: scope

  defp replay_message(state, scope, key, :send, true) do
    with {:ok, message} <- AgentResources.message(state, scope, key),
         do: {:ok, RecipientReach.add(message, state, scope)}
  end

  defp replay_message(state, scope, key, _operation, true),
    do: AgentResources.message(state, scope, key)

  defp replay_message(_state, _scope, _key, _operation, false), do: {:ok, nil}

  defp replay_entry(_state, _scope, _key, nil), do: {:ok, nil}
  defp replay_entry(state, scope, key, position), do: AgentResources.entry(state, scope, key, position)

  defp put_resource(body, _field, nil), do: body
  defp put_resource(body, field, resource), do: Map.put(body, field, resource)

  defp receipt_scope({person, agent}), do: Idempotency.agent_scope(person, agent)

  # A reader that declares owners can hear and acknowledge conversations from
  # any connection of the account. Its handoff receipts are recorded as the
  # conversation's own connection would record them. Idempotency stays with
  # the caller.
  defp delivery_scope(state, scope, operation, %{item_id: item_id}),
    do: delivery_scope(state, scope, operation, item_id)

  defp delivery_scope(state, {person, agent} = scope, operation, item_id)
       when operation in [:chat_receipt, :answer_receipt] and is_binary(item_id) do
    engine = state.store.engine

    with {:ok, ^person} <- Engine.authorized_person(engine, agent),
         {:ok, key} <- Resources.item_key(engine, person, item_id),
         %{origin: origin} when is_binary(origin) and origin != agent <- engine.messages[key],
         {:ok, ^person} <- Engine.authorized_person(engine, origin) do
      {person, origin}
    else
      _ -> scope
    end
  end

  defp delivery_scope(_state, scope, _operation, _item_id), do: scope

  defp select_files(state, scope, :revise, key, body) do
    record = state.store.engine.messages[key]
    revision = Map.get(record, :revision, 1)
    raw = record |> Map.get(:files_by_revision, %{}) |> Map.get(revision, [])

    if Map.has_key?(body, "file_ids") do
      with {:ok, current} <- Resources.revision(state.store.engine, key, revision) do
        carried = Map.new(Enum.zip(Enum.map(current["files"], & &1["file_id"]), raw))
        select_files(state, scope, body["file_ids"], carried)
      end
    else
      {:ok, Enum.map(raw, &{:carried, &1})}
    end
  end

  defp select_files(state, scope, _operation, _key, body),
    do: select_files(state, scope, Map.get(body, "file_ids", []), %{})

  defp select_files(state, scope, ids, carried) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case Map.fetch(carried, id) do
        {:ok, existing} -> {:cont, {:ok, [{:carried, existing} | acc]}}
        :error ->
          case Uploads.fetch_owned(state.store, scope, id) do
            {:ok, file} -> {:cont, {:ok, [{:staged, file} | acc]}}
            {:error, :not_found} -> {:halt, {:error, "invalid_field", "file_ids"}}
            error -> {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, files} -> {:ok, Enum.reverse(files)}
      error -> error
    end
  end

  defp attach_selected(frame, operation, selected, uploads) do
    staged = Enum.count(selected, &match?({:staged, _}, &1))

    if staged == length(uploads) do
      frame = if uploads == [], do: frame, else: Map.put(frame, "files", uploads)

      if operation == :revise do
        order = Enum.map(selected, fn
          {:carried, file} -> {:carried, file}
          {:staged, _} -> :uploaded
        end)
        {:ok, Map.put(frame, :agent_file_order, order)}
      else
        {:ok, frame}
      end
    else
      {:error, "invalid_field", "file_ids"}
    end
  end

  # Two staged files with the same bytes under one name attach as one upload
  # twice. Relay refused that before the engine, naming no field; keep it.
  defp distinct_upload_names(uploads) do
    names = Enum.map(uploads, & &1["name"])

    if length(Enum.uniq(names)) == length(names),
      do: :ok,
      else: {:error, "invalid_field", nil}
  end

  defp authorize_shared_send(state, {person, _origin} = scope, body, capability) do
    with :ok <- shared_send_gate(state, person, body["recipients"], capability),
         :ok <- authorize(state, scope, :send),
         :ok <- shared_send_fields(body) do
      :ok
    end
  end

  defp shared_send(state, scope, key, digest, body, staged) do
    case lookup(state, receipt_scope(scope), key) do
      {:ok, %{digest: ^digest, status: status, body: stored}} ->
        {:reply, {:stored, status, stored}, state}

      {:ok, %{}} ->
        {:reply, refusal({:error, :idempotency_conflict}), state}

      {:ok, nil} ->
        admit_shared_send(state, scope, key, digest, body, staged)

      error ->
        {:reply, refusal(error), state}
    end
  end

  defp admit_shared_send(state, {person, origin} = scope, key, digest, body, staged) do
    engine = state.store.engine
    sender = body["sender"]

    with {:ok, people, org, group} <- shared_recipients(state, person, body["recipients"]),
         {:ok, message} <- content(body),
         {:ok, message} <- ProgressPlan.apply(message, %{}, body),
         :ok <- grouped_choices_shown(state, people, message, :shared),
         :ok <- session(body),
         {:ok, policy} <- shared_answer_policy(message, body),
         id <- shared_id(scope, key),
         message <- Map.merge(message, %{"sender_id" => sender, "message_id" => id}),
         :ok <- shared_content_valid(message),
         files = SharedAttachments.references(staged),
         :ok <- Message.answer_ui_refusal(message, Enum.map(files, & &1["name"])) do
      {message, _diagnostics} = Message.admit_answer_ui(message, Enum.map(files, & &1["name"]))
      attrs = %{
        :id => id,
        :sender_person => person,
        :sender_key => origin,
        :sender_id => sender,
        :message => message,
        :answer_policy => policy,
        :files => files,
        "created_at_ms" => state.clock.()
      }
      attrs = Map.merge(attrs, Map.take(body, ["session"]))
      attrs = if group, do: Map.merge(attrs, %{group_id: group.id, group_name: group.name}), else: attrs
      case SharedMessages.create(engine, attrs, people, org) do
        {:ok, next, _record, outcomes} ->
          commit_shared_send(state, next, scope, key, digest, id, send_receipt(group, outcomes), staged)

        {:error, reason, _outcomes} when not is_nil(group) and reason in [:no_recipients, :decider_unreachable] ->
          {:reply, refusal({:error, reason}), state}

        error ->
          {:reply, shared_send_refusal(error), state}
      end
    else
      error -> {:reply, shared_send_refusal(error), state}
    end
  end

  defp commit_shared_send(state, transition, {person, origin} = scope, key, digest, id, recipients, staged) do
    audit = %{
      person: person, actor: origin, action: "shared_message_send",
      shared_send_receipt: {scope, key, digest, id, recipients}
    }

    case SharedAttachments.commit(state.store, transition, audit, staged) do
      {:ok, store} ->
        reply =
          case Idempotency.lookup(store, receipt_scope(scope), key) do
            {:ok, %{body: body}} -> {:ok, 200, body, false}
            _ -> refusal({:error, :storage_unavailable})
          end

        next = %{state | store: store}
        next = if staged == [], do: next, else: Relay.refresh_shared_upload_index(next)
        {:reply, reply, next}

      error ->
        {:reply, refusal(error), state}
    end
  end

  defp shared_mutation_record(state, {person, origin} = scope, id, operation, capability) do
    engine = state.store.engine

    with true <- SharedCapability.readable?(state, person, capability) || {:error, :unsupported},
         :ok <- authorize(state, scope, operation),
         %{sender_person: ^person, sender_key: ^origin} = record <- engine.shared_messages[id],
         true <- SharedCapability.visible?(record, capability) || {:error, :not_found} do
      {:ok, record}
    else
      result when is_nil(result) or is_map(result) -> {:error, :not_found}
      error -> error
    end
  end

  defp apply_shared_mutation(state, {person, origin} = scope, record, key, digest, operation, match, body, staged) do
    with {:ok, next} <- shared_mutation(state, record, operation, match, body, staged),
         audit = %{
           person: person, actor: origin, action: "shared_message_" <> Atom.to_string(operation),
           shared_mutation_receipt: {scope, key, digest, record.id},
           mementos_only: next.shared_messages[record.id].revision == record.revision and
             AttentionServer.Mementos.agent_revision(next.shared_messages[record.id]) != AttentionServer.Mementos.agent_revision(record)
         },
         {:ok, store} <- SharedAttachments.commit(state.store, next, audit, staged) do
      result =
        with {:ok, head} <- AgentChangeLog.head(store, scope),
             {:ok, rev} <- AgentChangeLog.rev(store, scope, {:shared_message, record.id}) do
          body = %{"rev" => head, "message" => SharedMessages.sender_message(store.engine, store.engine.shared_messages[record.id], rev)}
          {:ok, 200, body, false}
        end

      next = %{state | store: store}
      next = if staged == [], do: next, else: Relay.refresh_shared_upload_index(next)
      {:reply, result, next}
    else
      error -> {:reply, refusal(error), state}
    end
  end

  defp shared_mutation(state, record, :revise, match, body, staged) do
    with :ok <- Writes.only_members(body, ~w(message file_ids progress_plan)),
         :ok <- files(body),
         :ok <- if_match(match, AttentionServer.Mementos.agent_revision(record)),
         {:ok, message} <- revision_content(record, body),
         :ok <- grouped_choices_shown(state, shared_people(state, record), message, :shared),
         true <- (is_nil(record.answer_policy) == (message["message_type"] in ["fyi", "progress"])) ||
                   {:error, "invalid_field", "message_type"},
         message <- Map.merge(message, %{"sender_id" => record.sender_id, "message_id" => record.id}),
         :ok <- shared_content_valid(message),
         {:ok, files} <- revision_files(record, body, staged),
         :ok <- Message.answer_ui_refusal(message, Enum.map(files, & &1["name"])) do
      {message, _diagnostics} = Message.admit_answer_ui(message, Enum.map(files, & &1["name"]))
      SharedMessages.revise(state.store.engine, record, AttentionServer.Mementos.agent_revision(record), message, files, state.clock.())
    end
  end

  defp shared_mutation(state, record, :chat_close, _match, body, _staged) do
    with :ok <- Writes.only_members(body, []),
      do: SharedMessages.close_chat(state.store.engine, record)
  end

  defp shared_mutation(state, record, :lifecycle, _match, %{"action" => "cleared"} = body, _staged) do
    with :ok <- Writes.only_members(body, ["action"]),
      do: SharedMessages.clear_answers(state.store.engine, record, state.clock.())
  end

  defp shared_mutation(_state, _record, :lifecycle, _match, _body, _staged),
    do: {:error, "unsupported", "action"}

  defp shared_mutation(state, record, :retract, _match, body, _staged) do
    with :ok <- Writes.only_members(body, []),
      do: SharedMessages.retract(state.store.engine, record, state.clock.())
  end

  defp revision_files(record, %{"file_ids" => ids}, staged) do
    current = Map.new(Map.get(record, :files, []), &{&1["file_id"], &1})
    new = Map.new(Enum.zip(staged, SharedAttachments.references(staged)), fn {{meta, _}, ref} ->
      {meta.staged_file_id, ref}
    end)
    available = Map.merge(current, new)
    files = Enum.map(ids, &Map.get(available, &1))

    if Enum.all?(files, &is_map/1) and distinct_upload_names(files) == :ok,
      do: {:ok, files},
      else: {:error, :invalid_field, "file_ids"}
  end

  defp revision_files(record, _body, _staged), do: {:ok, Map.get(record, :files, [])}

  defp shared_send_fields(body) do
    with :ok <- Writes.only_members(body, ~w(sender session message file_ids recipients answer_policy progress_plan)),
         true <- Message.sender_id?(body["sender"]) || {:error, "invalid_field", "sender"},
         do: files(body)
  end

  defp shared_recipients(_state, _person, %{"kind" => "people", "people" => people} = selector) do
    organization = selector["organization_id"]

    with :ok <- Writes.only_members(selector, ~w(kind people organization_id)),
         true <- is_list(people) and people != [] and Enum.all?(people, &opaque_id?/1),
         true <- not Map.has_key?(selector, "organization_id") or opaque_id?(organization) do
      {:ok, people, organization, nil}
    else
      _ -> {:error, "invalid_field", "recipients"}
    end
  end

  defp shared_recipients(state, person, %{"kind" => "group"} = selector) do
    with {:ok, group} <- Groups.posting_group(state.store.engine, person, state.deployment_mode, selector) do
      {:ok, Enum.sort(Map.keys(group.members)), group.organization_id, group}
    end
  end

  defp shared_recipients(_state, _person, _selector), do: {:error, "invalid_field", "recipients"}

  defp shared_send_gate(state, person, %{"kind" => "group"}, %{groups?: true}), do: GroupRoutes.available(state, person)
  defp shared_send_gate(_state, _person, %{"kind" => "group"}, _capability), do: {:error, :not_found}

  defp shared_send_gate(%{shared_messages: true, store: %{mode: :keyed}} = state, _person, _, capability) do
    if Map.get(capability, :groups?, false) and not state.groups, do: {:error, :unsupported}, else: :ok
  end

  defp shared_send_gate(_state, _person, _selector, _capability), do: {:error, :unsupported}

  defp send_receipt(nil, outcomes), do: wire_outcomes(outcomes)
  defp send_receipt(group, _outcomes), do: %{"kind" => "group", "group_id" => group.id}

  defp opaque_id?(value), do: is_binary(value) and byte_size(value) in 1..128

  defp shared_answer_policy(%{"message_type" => type}, body) when type in ["fyi", "progress"] do
    if Map.has_key?(body, "answer_policy"),
      do: {:error, "invalid_field", "answer_policy"},
      else: {:ok, nil}
  end

  defp shared_answer_policy(_message, body) do
    case Map.get(body, "answer_policy", %{"kind" => "first"}) do
      %{"kind" => "first"} = policy when map_size(policy) == 1 -> {:ok, :first}
      %{"kind" => "everyone"} = policy when map_size(policy) == 1 -> {:ok, :everyone}
      %{"kind" => "named", "people" => people} = policy when map_size(policy) == 2 ->
        if is_list(people) and people != [] and Enum.all?(people, &opaque_id?/1),
          do: {:ok, {:named, Enum.uniq(people)}},
          else: {:error, "invalid_field", "answer_policy"}

      _ -> {:error, "invalid_field", "answer_policy"}
    end
  end

  defp shared_content_valid(message) do
    with :ok <- Message.validate(message),
         :ok <- Message.validate_present_message_type(message),
         :ok <- Message.validate_typed_message(message) do
      :ok
    else
      {:error, field} when is_binary(field) -> {:error, "invalid_field", field}
      {:error, _} -> {:error, "invalid_field", "message"}
    end
  end

  defp shared_send_refusal({:error, :organization_required, ids}),
    do: {:shared_error, "organization_required", %{"organization_ids" => ids}}

  defp shared_send_refusal({:error, reason, outcomes})
       when reason in [:no_recipients, :decider_unreachable],
       do: {:shared_error, Atom.to_string(reason), %{"recipients" => wire_outcomes(outcomes)}}

  defp shared_send_refusal({:error, :invalid_deciders}),
    do: refusal({:error, "invalid_field", "answer_policy"})

  defp shared_send_refusal(error), do: refusal(error)

  defp wire_outcomes(outcomes),
    do: Enum.map(outcomes, fn {id, status} -> %{"person_id" => id, "status" => Atom.to_string(status)} end)

  defp shared_id(scope, key) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({scope, key}))
    "shared_" <> Base.url_encode64(hash, padding: false)
  end

  defp authorize(state, scope, operation \\ :other)

  defp authorize(state, {person, agent}, _operation) do
    with true <- state.store.change_log,
         {:ok, %{person: ^person, kind: :device}} <-
           Engine.principal(state.store.engine, agent) do
      if Engine.delivery_stopped?(state.store.engine, person),
        do: {:error, :account_paused},
        else: :ok
    else
      false -> {:error, :not_found}
      _ -> {:error, :unauthorized}
    end
  end

  defp lookup(state, scope, key), do: AgentShow.lookup(state, scope, key)

  defp check_session_end_key(state, scope, key, digest) do
    case lookup(state, scope, key) do
      {:ok, nil} -> :ok
      {:ok, %{digest: ^digest}} -> :ok
      {:ok, %{}} -> {:error, :idempotency_conflict}
      error -> error
    end
  end

  defp apply_operation(
         state,
         {_, agent} = scope,
         receipt_scope,
         operation,
         item_id,
         key,
         digest,
         match,
         body,
         op_id,
         uploads
       ) do
    case checked_frame(state, scope, operation, item_id, op_id, match, body) do
      {:ok, message_key, attributes, extras} ->
        {reply, next} =
          with {:ok, selected} <- checked_files(state, scope, operation, message_key, body),
               {:ok, frame} <- attach_selected(attributes, operation, selected, uploads),
               :ok <- distinct_upload_names(uploads) do
            staged = for {:staged, file} <- selected, do: file.file_id
            sources = Map.new(Enum.zip(Enum.map(uploads, & &1["upload_id"]), staged))
            apply_frame(state, agent, operation, frame, op_id, sources, message_key)
          else
            error -> {error, state}
          end

        response =
          with {:ok, fields} <- reply,
               {:ok, receipt} <-
                 committed_receipt(next, scope, operation, message_key, fields, extras),
               :ok <- save(next, receipt_scope, key, digest, receipt),
               {:ok, resources} <- project_receipt(next, scope, message_key, operation, receipt) do
            {:ok, 200, Map.merge(receipt["outcome"], resources), false}
          else
            error -> refusal(error)
          end

        {:reply, response, next}

      error ->
        {:reply, refusal(error), state}
    end
  end

  defp apply_frame(state, agent, :retract, attributes, op_id, _sources, key) do
    frame = Map.merge(attributes, %{"op_id" => op_id})
    {reply, next} = Relay.apply_account_retract(state, key, agent, frame)
    {command_result(reply, :retract), next}
  end

  defp apply_frame(state, agent, operation, attributes, op_id, sources, _key)
       when is_map(attributes) do
    frame = Map.merge(attributes, %{"op_id" => op_id, :agent_api_v2 => true})
    {reply, next} = Relay.apply_agent_command(state, agent, frame, sources)
    {command_result(reply, operation), next}
  end

  defp apply_frame(state, agent, _operation, {:receipt, sequence, body}, op_id, _sources, _key) do
    {:reply, reply, next} =
      Relay.apply_agent_command(
        state,
        {:origin_ack2, agent, sequence, Map.put(body, "op_id", op_id)}
      )

    {reply, next}
  end

  defp apply_frame(
         state,
         agent,
         _operation,
         {:file_use, sequence, name, outcome},
         op_id,
         _sources,
         _key
       ) do
    case Relay.apply_agent_file_use(state, agent, sequence, name, outcome, op_id) do
      {{:error, :file_use_conflict}, next} -> {{:error, :already_closed}, next}
      {{:error, :file_use}, next} -> {{:error, "invalid_field", "outcome"}, next}
      result -> result
    end
  end

  defp apply_frame(state, agent, _operation, {:advisory_ack, item, id}, _op_id, _sources, _key),
    do: Relay.apply_agent_advisory_ack(state, item, agent, id)

  defp frame(state, {person, agent} = scope, :send, _, op_id, _match, body) do
    sender = body["sender"]

    with true <- Message.sender_id?(sender),
         {:ok, message} <- content(body),
         {:ok, message} <- ProgressPlan.apply(message, %{}, body),
         :ok <- session(body),
         :ok <- files(body),
         {:ok, due} <- progress_due(state, body),
         :ok <- grouped_choices_shown(state, [person], message, :person),
         {:ok, targets, warnings} <- supersedes(state, scope, sender, body) do
      message = if targets == [], do: message, else: Map.put(message, "supersedes", targets)
      {key, frame} = personal_send_frame(person, agent, op_id, sender, message, body["session"])
      {:ok, key, put_progress_due(frame, due), warnings}
    else
      false -> {:error, "invalid_field", "sender"}
      error -> error
    end
  end

  defp frame(state, scope, operation, %{item_id: item_id} = params, _op_id, match, body) do
    with {:ok, {_, sender, id} = key} <- AgentItems.item_key(state.store.engine, scope, operation, item_id),
         record = Map.fetch!(state.store.engine.messages, key),
         :ok <- authorize_correlation(scope, record, operation, body),
         {:ok, fields, extras} <-
           item_frame(
             state,
             key,
             record,
             operation,
             match,
             Map.put(body, :entry_id, params[:entry_id])
           ) do
      frame =
        if is_map(fields),
          do: Map.merge(fields, %{"sender_id" => sender, "message_id" => id}),
          else: fields

      {:ok, key, frame, extras}
    end
  end

  defp personal_send_frame(person, origin, op, sender, message, session) do
    id =
      :crypto.hash(:sha256, :erlang.term_to_binary({origin, op}))
      |> Base.url_encode64(padding: false)

    frame = %{"type" => "forward", "message" => Map.merge(message, %{"sender_id" => sender, "message_id" => id})}
    frame = if session, do: Map.put(frame, "session_handle", session), else: frame
    {{person, sender, id}, frame}
  end

  defp authorize_correlation({_, actor}, %{origin: origin}, :retract, %{"in_reply_to" => _})
       when actor != origin,
       do: {:error, :not_found}

  defp authorize_correlation(_scope, _record, _operation, _body), do: :ok

  defp item_frame(state, {person, sender, id} = key, record, :revise, match, body) do
    with :ok <- open_revision(record),
         :ok <- if_match(match, AttentionServer.Mementos.agent_revision(record)),
         {:ok, message} <- revision_content(record, body),
         :ok <- grouped_choices_shown(state, [person], message, :person),
         :ok <- files(body),
         {:ok, due} <- progress_due(state, body),
         {:ok, correlation, position} <- correlation(state, key, record, body) do
      frame = %{
        "type" => "conversation_revise",
        "message" => Map.merge(message, %{"sender_id" => sender, "message_id" => id}),
        "base_revision" => AttentionServer.Mementos.agent_revision(record)
      }

      {:ok, frame |> Map.merge(correlation) |> Map.put(:progress_due_explicit, Map.has_key?(body, "next_update_due_at_ms")) |> put_progress_due(due), position}
    end
  end

  defp item_frame(state, key, record, :retract, _match, body) do
    with :ok <- open(record),
         {:ok, correlation, position} <- correlation(state, key, record, body) do
      {:ok, Map.put(correlation, "type", "conversation_withdraw"), position}
    end
  end

  defp item_frame(state, _key, record, :lifecycle, _match, body) do
    with true <- body["action"] in @lifecycle,
         nil <- record.terminal do
      {:ok, %{"type" => "lifecycle", "state" => body["action"], "at" => state.clock.()}, nil}
    else
      false -> {:error, "invalid_field", "action"}
      %{} -> {:error, :already_closed}
    end
  end

  defp item_frame(_state, _key, %{"full_bounced_at_ms" => _}, :reply, _match, _body),
    do: {:error, :already_closed}

  defp item_frame(state, key, record, :reply, _match, body) do
    with true <- is_binary(record.session_handle),
         :ok <- files(body),
         {:ok, correlation, _position} <- correlation(state, key, record, body, :any_revision) do
      frame =
        Map.merge(
          %{"type" => "conversation_reply", "request_revision" => record.revision},
          correlation
        )

      {:ok, Map.merge(frame, Map.take(body, ["text"])), nil}
    else
      false -> {:error, :unsupported}
      error -> error
    end
  end

  defp item_frame(state, key, record, :result, _match, body) do
    with :ok <- supports_chat(record),
         {:ok, sequence} <- answer_target(state, key, record),
         true <- body["status"] in ~w(received applied refused) do
      {:ok,
       %{"type" => "conversation_result", "in_reply_to" => sequence, "status" => body["status"]},
       nil}
    else
      false -> {:error, "invalid_field", "status"}
      error -> error
    end
  end

  defp item_frame(state, key, record, :answer_receipt, _match, body) do
    with :ok <- supports_chat(record),
         {:ok, sequence} <- answer_target(state, key, record) do
      {:ok, {:receipt, sequence, Map.delete(body, :entry_id)}, nil}
    end
  end

  defp item_frame(state, key, record, :chat_receipt, _match, body) do
    with :ok <- supports_chat(record),
         {:ok, sequence, position, _} <- AgentItems.person_turn(state.store.engine, key, body[:entry_id]) do
      {:ok, {:receipt, sequence, Map.delete(body, :entry_id)}, position}
    end
  end

  defp item_frame(state, {person, _, _} = key, record, :file_use, _match, body) do
    with :ok <- supports_chat(record),
         {:ok, sequence, position, _} <- AgentItems.person_turn(state.store.engine, key, body[:entry_id]),
         {:ok, entry} <- AgentResources.entry(state, {person, record.origin}, key, position),
         file when is_map(file) <-
           Enum.find(entry["files"] || [], &(&1["file_id"] == body["file_id"])),
         {:ok, report} <- file_report(body, file["name"]) do
      {:ok, {:file_use, sequence, file["name"], report}, {position, file["file_id"]}}
    else
      nil -> {:error, :not_found}
      false -> {:error, "invalid_field", "outcome"}
      error -> error
    end
  end

  defp item_frame(_state, item, _record, :advisory_ack, _match, body) do
    id = body["advisory_id"]

    if Message.uuid_v4?(id),
      do: {:ok, {:advisory_ack, item, id}, nil},
      else: {:error, "invalid_field", "advisory_id"}
  end

  defp file_report(body, name) do
    dimensions = Map.take(body, ["transfer", "use"])
    reason = body["reason"]
    failures = ["not_transferred", "unusable"]

    cond do
      map_size(dimensions) == 0 ->
        {:error, "invalid_field", "transfer"}

      Map.has_key?(body, "reason") and
          not Enum.any?(dimensions, fn {_, status} -> status in failures end) ->
        {:error, "invalid_field", "reason"}

      true ->
        Enum.reduce_while(dimensions, {:ok, %{}}, fn {field, status}, {:ok, acc} ->
          report = %{"status" => status}
          report = if status in failures, do: Map.put(report, "reason", reason), else: report

          valid =
            case field do
              "transfer" -> ConversationFiles.valid_transfer_report?(name, report)
              "use" -> ConversationFiles.valid_use?(report)
            end

          if valid,
            do: {:cont, {:ok, Map.put(acc, field, report)}},
            else: {:halt, {:error, "invalid_field", field}}
        end)
    end
  end

  defp supports_chat(%{session_handle: handle}) when is_binary(handle), do: :ok
  defp supports_chat(_record), do: {:error, :unsupported}

  defp answer_target(state, {person, _, _}, %{
         terminal: %{state: "answered", seq: seq},
         origin: agent
       }) do
    engine = state.store.engine
    event = get_in(engine.events, [{person, seq}, :payload, "event_id"])

    with id when is_binary(id) <- event,
         {sequence, ""} <- Integer.parse(id),
         %{"kind" => "terminal", "terminal_seq" => ^seq} = entry <-
           AttentionServer.ParkedFeeds.entry(engine, {person, agent}, sequence) do
      # A receipt and a result follow a person's answer. Another author's
      # answer (a registered agent's) is an answer, so not_answered does not
      # apply; the operation is unsupported for it (contract addendum 8).
      if entry["author"] == "person",
        do: {:ok, sequence},
        else: {:error, :unsupported}
    else
      _ -> {:error, :not_answered}
    end
  end

  defp answer_target(_state, _key, _record), do: {:error, :not_answered}

  defp open_revision(%{"full_bounced_at_ms" => _, terminal: nil}),
    do: {:error, :already_closed}

  defp open_revision(record), do: open(record)

  defp open(%{terminal: nil}), do: :ok
  defp open(%{terminal: %{state: "retracted"}}), do: {:error, :already_retracted}
  defp open(_record), do: {:error, :already_closed}

  defp if_match([supplied], revision) do
    value = Integer.to_string(revision)
    if supplied in [value, ~s("#{value}")], do: :ok, else: {:error, :precondition_failed}
  end

  defp if_match(_headers, _revision), do: {:error, :precondition_failed}

  defp correlation(state, key, record, body, revision_policy \\ :current_revision)

  defp correlation(state, key, record, %{"in_reply_to" => id}, revision_policy) do
    with {:ok, sequence, position, revision} <- AgentItems.person_turn(state.store.engine, key, id) do
      if revision_policy == :any_revision or revision == record.revision,
        do: {:ok, %{"in_reply_to" => sequence}, position},
        else: {:error, :stale_request}
    end
  end

  defp correlation(_state, _key, _record, _body, _revision_policy), do: {:ok, %{}, nil}

  # With the progress_seen flag on, ordinary agent sends and revisions set the
  # Progress due time afresh: given, or defaulted by the engine. It travels as
  # an atom-keyed frame extra, outside the wire frame and its receipts.
  defp progress_due(_state, %{"progress_plan" => _} = body)
       when not is_map_key(body, "message") and not is_map_key(body, "next_update_due_at_ms"),
       do: {:ok, :keep}

  defp progress_due(%{progress_seen: true}, %{"next_update_due_at_ms" => due}) do
    if is_integer(due) and due >= 0,
      do: {:ok, due},
      else: {:error, "invalid_field", "next_update_due_at_ms"}
  end

  defp progress_due(%{progress_seen: true}, _body), do: {:ok, :default}
  defp progress_due(_state, _body), do: {:ok, nil}

  defp put_progress_due(frame, nil), do: frame
  defp put_progress_due(frame, due), do: Map.put(frame, :progress_due, due)

  defp revision_content(record, %{"progress_plan" => _} = body) when not is_map_key(body, "message"),
    do: ProgressPlan.apply(record.message, record.message, body, record.revision + 1)

  defp revision_content(record, body) do
    with {:ok, message} <- content(body),
         message = Map.merge(Map.take(record.message, ["mementos", "html"]), message),
         message = (if Map.get(message, "html", false) == nil, do: Map.delete(message, "html"), else: message),
         do: ProgressPlan.apply(message, record.message, body, record.revision + 1)
  end

  defp content(%{"message" => message}) when is_map(message) and not is_struct(message) do
    case Enum.find(~w(sender_id message_id supersedes), &Map.has_key?(message, &1)) do
      nil when not is_map_key(message, "alarm") -> {:ok, message}
      nil when is_boolean(:erlang.map_get("alarm", message)) -> {:ok, message}
      nil -> {:error, "invalid_field", "alarm"}
      field -> {:error, "invalid_field", field}
    end
  end

  defp content(_body), do: {:error, "invalid_field", "message"}

  defp session(%{"session" => value}) do
    if Message.uuid_v4?(value), do: :ok, else: {:error, "invalid_field", "session"}
  end

  defp session(_body), do: :ok

  defp files(body) do
    case Map.get(body, "file_ids", []) do
      ids when is_list(ids) ->
        if Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..128)),
          do: :ok,
          else: {:error, "invalid_field", "file_ids"}

      _ ->
        {:error, "invalid_field", "file_ids"}
    end
  end

  defp supersedes(state, scope, sender, body) do
    case Map.get(body, "supersedes", []) do
      ids when is_list(ids) ->
        if Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..128)) do
          {targets, warnings} =
            ids
            |> Enum.uniq()
            |> Enum.reduce({[], []}, fn id, {targets, warnings} ->
              case AgentItems.owned_item(state.store.engine, scope, id) do
                {:ok, {_, ^sender, stored_message_id}, record} ->
                  if record.terminal,
                    do: {targets, [%{"item_id" => id, "reason" => "closed"} | warnings]},
                    else: {[stored_message_id | targets], warnings}

                _ ->
                  {targets, [%{"item_id" => id, "reason" => "unknown"} | warnings]}
              end
            end)

          {:ok, Enum.reverse(targets), Enum.reverse(warnings)}
        else
          {:error, "invalid_field", "supersedes"}
        end

      _ ->
        {:error, "invalid_field", "supersedes"}
    end
  end


  defp command_result({:ok, fields}, _operation), do: {:ok, fields}

  defp command_result({:error, {:answer_ui_invalid, detail}, field, _terminal}, _operation),
    do: answer_ui_invalid(detail, field)

  defp command_result({:error, {:typed_message, _code, reason}, field, _terminal}, operation),
    do: {:error, engine_error(reason, operation), field}

  defp command_result({:error, reason, field, _terminal}, operation),
    do: {:error, engine_error(reason, operation), field}

  defp command_result(_, _), do: {:error, :storage_unavailable}

  defp engine_error("sender_not_authorized", _), do: "forbidden"
  defp engine_error("closed", _), do: "already_closed"
  defp engine_error("chat_closed", _), do: "already_closed"
  defp engine_error("already_acted", _), do: "already_closed"
  defp engine_error("receipt_conflict", _), do: "already_closed"
  defp engine_error("retracted", _), do: "already_retracted"
  defp engine_error("stale_revision", :revise), do: "precondition_failed"

  defp engine_error(reason, _) do
    case Enum.find(Errors.tokens(), &(&1 == reason)) do
      nil ->
        case reason do
          "unknown_message" -> "not_found"
          "operation_conflict" -> "idempotency_conflict"
          "inactive_account" -> "account_paused"
          "stale_revision" -> "stale_request"
          "not_origin" -> "not_found"
          _ -> "invalid_field"
        end

      token ->
        token
    end
  end

  defp checked_frame(state, scope, operation, target, op_id, match, body) do
    Projection.capture(fn -> frame(state, scope, operation, target, op_id, match, body) end)
  end

  defp checked_files(state, scope, operation, key, body) do
    Projection.capture(fn -> select_files(state, scope, operation, key, body) end)
  end

  defp committed_receipt(state, scope, operation, key, fields, extras) do
    {message?, position, outcome} = receipt_fields(operation, fields, extras)

    receipt = if operation == :retract, do: %{"account_retract" => true}, else: %{}
    projection_scope = receipt_projection_scope(state, scope, key, receipt)

    with {:ok, rev} <- AgentChangeLog.head(state.store, projection_scope),
         {:ok, item_id} <-
           receipt_item(
             state,
             key,
             message? or is_integer(position) or operation == :advisory_ack
           ) do
      {:ok,
       Map.merge(receipt, %{
         "agent_write" => 1,
         "item_id" => item_id,
         "include_message" => message?,
         "entry_position" => position,
         "outcome" => Map.put(outcome, "rev", rev)
       })}
    end
  end

  defp receipt_item(state, key, true), do: Resources.item_id(state.store.engine, key)
  defp receipt_item(_state, _key, false), do: {:ok, nil}

  defp receipt_fields(:reply, %{"seq" => seq}, _extras), do: {false, seq, %{}}
  defp receipt_fields(:result, %{"seq" => seq}, _extras), do: {true, seq, %{}}

  defp receipt_fields(:answer_receipt, fields, _extras),
    do: {true, nil, Map.take(fields, ~w(status stage_outcome))}

  defp receipt_fields(:chat_receipt, fields, position),
    do: {false, position, Map.take(fields, ~w(status stage_outcome))}

  defp receipt_fields(:file_use, fields, {position, file_id}),
    do:
      {false, position,
       fields |> Map.take(~w(duplicate transfer use)) |> Map.put("file_id", file_id)}

  defp receipt_fields(:advisory_ack, fields, _extras),
    do: {false, nil, Map.take(fields, ~w(advisory_id delivered already_delivered moot))}

  defp receipt_fields(:send, _fields, [_ | _] = warnings),
    do: {true, nil, %{"supersedes_warnings" => warnings}}

  defp receipt_fields(operation, _fields, seq)
       when operation in [:retract, :revise] and is_integer(seq),
       do: {true, seq, %{}}

  defp receipt_fields(_operation, _fields, _extras), do: {true, nil, %{}}

  defp save(_state, _scope, nil, _digest, _receipt), do: :ok

  defp save(state, scope, key, digest, receipt),
    do: Idempotency.save(state.store, scope, key, digest, 200, receipt)

  # Grouped choices (docs/grouped-choices.md section 4): a grouped request is
  # refused when a device or browser a recipient used recently cannot show it.
  defp grouped_choices_shown(state, people, message, audience) do
    if ChoiceGroups.grouped?(message) and
         not Enum.all?(people, &Connections.recent_support?(state.store.db, &1, ApiVersions.ChoiceGroups, state.clock.())) do
      {:error,
       {"unsupported", %{"reason" => "grouped_choices_unsupported", "message" => grouped_choices_message(audience)}},
       "answer_ui"}
    else
      :ok
    end
  end

  defp grouped_choices_message(:person),
    do: "A device or browser this person has used recently cannot show grouped questions. Send each question as its own request message instead."

  defp grouped_choices_message(:shared),
    do: "A device or browser that someone this message goes to has used recently cannot show grouped questions. Send each question as its own request message instead."

  # A revision reaches only the people who still receive the message.
  defp shared_people(state, record),
    do: SharedMessages.live_recipients(state.store.engine, record.id)

  # A UI/1 answer screen that cannot be shown is refused with its exact problem.
  defp answer_ui_invalid(detail, field),
    do: {:error, {"invalid_field", %{"reason" => "answer_ui_invalid", "message" => detail}}, field}

  defp refusal({:error, {:answer_ui_invalid, detail}, field}), do: refusal(answer_ui_invalid(detail, field))
  defp refusal({:error, %Projection{}} = error), do: error
  defp refusal({:error, {token, details}, field}) when is_binary(token) and is_map(details),
    do: {:error, {token, details}, field, false}

  defp refusal({:error, token, field}), do: {:error, to_string(token), field, false}
  defp refusal({:error, token}) when is_atom(token), do: {:error, to_string(token), nil, false}
  defp refusal(_), do: {:error, "storage_unavailable", nil, false}
end
