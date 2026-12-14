defmodule AttentionServer.ClientAPI.Writes do
  @moduledoc """
  The client API v2 writes (docs/client-api-v2.md §5).

  A write runs in three steps:

  1. **Begin**, in one relay call: authorize the principal, check the
     `Idempotency-Key` store (a stored outcome is replayed; a different
     request under the same key is `409 idempotency_conflict`), resolve the
     item and build today's engine operation.
  2. **Apply** through the relay's ordinary request path, exactly as today's
     clients' frames are applied. The commit, its change-log rows and every
     follow-on (origin feeds, push, levels) happen there, on the one write
     path. The key is the operation's `op_id`, so the engine's own receipts
     also deduplicate a retry from the same client.
  3. **Finish**, in one relay call: render the changed resources and the
     position from one state, and store the outcome under the key.

  Results are `{:ok, status, body, replayed?}`, or
  `{:error, token, field | nil, replayed?}` with a token (a string) from the
  contract's closed list. `replayed?` is true when the outcome is the stored
  one of an earlier request with the same key.

  The `who` argument is the request's principal, as for
  `AttentionServer.ClientAPI.Reads`: a `ClientAPI.Principal`-shaped map, or a
  bare device key.
  """

  @behaviour AttentionServer.ClientAPI.Routes

  import Plug.Conn

  alias AttentionServer.ApiVersions
  alias AttentionServer.Repository.{Command, RecipientItems}
  alias AttentionServer.{
    BrowserRecipient,
    ChangeLog,
    ChoiceGroups,
    ConversationFiles,
    Engine,
    JSON,
    Message,
    Relay,
    SharedMessages,
    Store
  }

  alias AttentionServer.ClientAPI.{
    Auth,
    BulkSeen,
    Context,
    Errors,
    FeedRenderer,
    Focus,
    Idempotency,
    Projection,
    Reads,
    Resources,
    SharedCapability,
    SharedChat,
    SharedReads,
    Uploads
  }

  alias AttentionServer.Repository.Postgres.{Identities, Repo, SeenAnswer, Settings, Transaction}
  alias AttentionServer.Repository.Postgres.BulkSeen, as: PostgresBulkSeen

  # Today's request frame limit (TlsRelay packet_size), so a UI/1 result or a
  # long reply that today's path accepts is accepted here too. No new limit.
  @max_body_bytes 2 * 1024 * 1024

  ## Routes (mounted by ClientAPI.Router)

  @impl true
  def routes do
    [
      {"POST", ["items", :item_id, "acknowledge"], :post_acknowledge},
      {"POST", ["items", "acknowledge"], :post_bulk_acknowledge},
      {"POST", ["items", :item_id, "dismiss"], :post_dismiss_progress},
      {"POST", ["items", "seen"], :post_bulk_seen},
      {"POST", ["items", :item_id, "seen"], :post_seen},
      {"POST", ["items", :item_id, "unseen"], :post_unseen},
      {"POST", ["items", "dismiss"], :post_bulk_dismiss_progress},
      {"PUT", ["items", :item_id, "read-position"], :put_read_position},
      {"POST", ["items", :item_id, "replies"], :post_replies},
      {"POST", ["items", :item_id, "answer"], :post_answer},
      {"PUT", ["settings", "priority-levels"], :put_priority_levels},
      {"PUT", ["settings", "alerts"], :put_alerts},
      {"PUT", ["devices", "me", "push"], :put_push},
      {"DELETE", ["devices", "me", "push"], :delete_push},
      {"POST", ["files"], :post_files},
      {"DELETE", ["files", :file_id], :delete_file},
      {"PUT", ["devices", "me", "focus"], :put_focus}
    ]
  end

  @doc false
  def post_bulk_acknowledge(conn, %Context{} = ctx) do
    bulk_acknowledge_response(conn, ctx.principal, fn item, revision, capability ->
      call(ctx.relay, {:bulk_acknowledge, ctx.principal, item, revision, capability})
    end)
  end

  @doc false
  def post_postgres_bulk_acknowledge(conn, %Context{} = ctx, auth) do
    admitted = Transaction.snapshot(fn ->
      with {:ok, principal} <- bulk_seen_authority(conn, auth),
           :ok <- Settings.check_active(principal.person),
           :ok <- device_only(principal),
           false <- principal.pending,
           :ok <- postgres_bulk_seen_ready(principal.person) do
        {:ok, principal}
      else
        true -> {:error, :forbidden}
        {:error, token, _field} -> {:error, token}
        {:error, :unavailable} -> {:error, :retry_later}
        {:error, _} = error -> error
      end
    end)

    case admitted do
      {:ok, principal} ->
        bulk_acknowledge_response(conn, principal, fn item, revision, capability ->
          PostgresBulkSeen.run_row(principal, auth, item, revision, capability,
            ctx.shared_features, op_id(nil), AttentionServer.Clock.now_ms())
        end)

      {:error, token} when token in [:unauthorized, :forbidden, :account_paused, "forbidden"] ->
        Errors.send_error(conn, to_string(token))

      {:error, _} ->
        Errors.send_error(conn, "retry_later")
    end
  end

  defp postgres_bulk_seen_ready(person) do
    if AttentionServer.Migration.PrepareBulkSeen.available?(person), do: :ok, else: {:error, :retry_later}
  end

  defp bulk_seen_authority(conn, {:certificate, mode}), do: Auth.device(conn, {:postgres, mode})
  defp bulk_seen_authority(conn, :web), do: Auth.web(conn, Identities, :postgres)

  defp bulk_acknowledge_response(conn, principal, mark) do
    with :ok <- device_only(principal),
         {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, body, conn} <- json_body(conn),
         {:ok, items} <- BulkSeen.snapshot(body) do
      results = BulkSeen.results(items, &mark.(&1, &2, capability))
      Errors.send_json(conn, 200, %{"results" => results})
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  defp handle_bulk_acknowledge({:bulk_acknowledge, who, item, revision, capability}, state) do
    engine = state.store.engine

    with {:ok, %{kind: :device, person: person} = actor} <- principal(engine, who),
         false <- Engine.delivery_stopped?(engine, person) do
      case BulkSeen.target(item) do
        :shared -> SharedChat.bulk_acknowledge(state, actor, item, revision, capability)
        :ordinary -> bulk_acknowledge_item(state, actor, item, revision)
      end
    else
      _ -> {:reply, :ineligible, state}
    end
  end

  defp bulk_acknowledge_item(state, actor, item, revision) do
    engine = state.store.engine

    with {:ok, key, record} <- RecipientItems.fetch(engine, actor.person, item),
         :eligible <- BulkSeen.eligible(record, revision),
         false <- Resources.acknowledged?(engine, key, record),
         {:ok, command} <- frame(engine, actor, nil, bulk_acknowledge_operation(record, item, revision)) do
      {reply, next} = Relay.apply_bulk_acknowledge_command(state, actor.engine_key, command)
      {:reply, BulkSeen.outcome(reply), next}
    else
      true -> {:reply, :already_acknowledged, state}
      {:error, _} -> {:reply, :ineligible, state}
      outcome when is_atom(outcome) -> {:reply, outcome, state}
    end
  end

  defp bulk_acknowledge_operation(record, item, revision) do
    if BulkSeen.operation(record) == :answer,
      do: {:answer, item, revision, {:choice, "seen"}},
      else: {:acknowledge, item}
  end

  @doc false
  # Seen: the person viewed the item (docs/progress-seen.md). Without the
  # flag these answer as unknown routes do.
  def post_seen(conn, %Context{} = ctx) do
    with :ok <- viewed_route(ctx),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, revision} <- request_revision(body) do
      respond(conn, result(call(ctx.relay, {:viewed, ctx.principal, ctx.params.item_id, revision}), false))
    else
      {:error, :not_found} -> Errors.send_error(conn, "not_found")
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_unseen(conn, %Context{} = ctx) do
    with true <- AttentionServer.ApiVersions.version(conn) >= "2026-12-12",
         :ok <- viewed_route(ctx),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, revision} <- request_revision(body) do
      respond(conn, result(call(ctx.relay, {:unviewed, ctx.principal, ctx.params.item_id, revision}), false))
    else
      false -> Errors.send_error(conn, "not_found")
      {:error, :not_found} -> Errors.send_error(conn, "not_found")
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_bulk_seen(conn, %Context{} = ctx) do
    with :ok <- viewed_route(ctx),
         {:ok, body, conn} <- json_body(conn),
         {:ok, items} <- BulkSeen.snapshot(body) do
      results =
        BulkSeen.results(items, fn item, revision ->
          call(ctx.relay, {:bulk_viewed, ctx.principal, item, revision})
        end)

      Errors.send_json(conn, 200, %{"results" => results})
    else
      {:error, :not_found} -> Errors.send_error(conn, "not_found")
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  defp viewed_route(ctx) do
    if viewed_available?(ctx.relay), do: :ok, else: {:error, :not_found}
  end

  defp viewed_available?(relay), do: call(relay, :viewed_available) == true

  @doc false
  def post_acknowledge(conn, %Context{params: %{item_id: "shared_" <> _}} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, _revision} <- request_revision(body) do
      SharedChat.respond(conn, ctx, :person, :seen, body, key)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  def post_acknowledge(conn, %Context{} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, []) do
      respond(conn, acknowledge(ctx.relay, ctx.principal, ctx.params.item_id, key))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_dismiss_progress(conn, %Context{} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, revision} <- request_revision(body) do
      item = ctx.params.item_id
      digest = Idempotency.digest(conn.method, conn.path_info, body)

      response = call(ctx.relay, {:dismiss_progress, ctx.principal, item, revision, key, digest, capability})
      respond(conn, result(response, false))
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  # Clear completed (docs/progress-seen.md, "Cleared"): the single dismissal
  # per row, pinned to its revision, with no Idempotency-Key. Without the
  # progress_seen flag the route is answered as an unknown route.
  @doc false
  def post_bulk_dismiss_progress(conn, %Context{} = ctx) do
    if call(ctx.relay, :bulk_progress_dismissal?) do
      with {:ok, capability} <- SharedCapability.parse(conn),
           {:ok, body, conn} <- json_body(conn),
           {:ok, items} <- BulkSeen.snapshot(body) do
        results =
          BulkSeen.results(items, fn item, revision ->
            call(ctx.relay, {:bulk_dismiss_progress, ctx.principal, item, revision, capability})
          end)

        Errors.send_json(conn, 200, %{"results" => results})
      else
        {:error, token, field, response} -> Errors.send_error(response, token, field: field)
        {:error, token, field} -> Errors.send_error(conn, token, field: field)
      end
    else
      Errors.send_error(conn, "not_found")
    end
  end

  @doc false
  def post_postgres_dismiss_progress(conn, %Context{} = ctx, auth) do
    alias AttentionServer.ClientAPI.Auth
    alias AttentionServer.Repository.Postgres.{Identities, ProgressDismissal, SharedSummary}

    authorize = fn ->
      case auth do
        {:certificate, mode} -> Auth.device(conn, {:postgres, mode})
        :web -> Auth.web(conn, Identities, :postgres)
      end
    end
    with {:ok, principal} <- authorize.(),
         :ok <- AttentionServer.Repository.Postgres.Settings.check_active(principal.person),
         :ok <- if(principal.kind in [:device, :browser], do: :ok, else: {:error, :forbidden}),
         {:ok, key} <- required_key(conn),
         {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, revision} <- request_revision(body) do
      project = fn principal, receipt ->
        case receipt do
          %{"item_id" => item} -> RecipientItems.item(:postgres, principal, item)
          %{"dismissed_shared_item_id" => item} -> SharedSummary.read(principal.person, item, SharedSummary.viewer(principal))
          _ -> {:error, :receipt_unavailable}
        end
      end
      digest = Idempotency.digest(conn.method, conn.path_info, body) |> Base.decode16!(case: :lower)
      response = ProgressDismissal.execute(authorize, ctx.params.item_id, revision, key, digest,
        capability, ctx.shared_features, AttentionServer.Clock.now_ms(), project)
      case response do
        {:ok, {status, {:encoded_json, _} = body, true}} ->
          respond(conn, {:ok, status, body, true})
        {:ok, {status, body, replayed?}} ->
          conn |> replayed(replayed?) |> Errors.send_streamed_json(status, body)
        {:error, {token, field}} -> respond(conn, result({:error, token, field}, false))
        {:error, :unavailable} -> respond(conn, result({:error, :retry_later}, false))
        {:error, reason} when is_atom(reason) -> respond(conn, result({:error, reason}, false))
        _ -> respond(conn, result({:error, :storage_unavailable}, false))
      end
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      {:error, :unavailable} -> Errors.send_error(conn, "retry_later")
      {:error, token} -> Errors.send_error(conn, to_string(token))
    end
  end

  def put_read_position(conn, %Context{params: %{item_id: "shared_" <> _}} = ctx) do
    with {:ok, key} <- optional_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["entry_id"]),
         {:ok, _} <- string_member(body, "entry_id") do
      SharedChat.respond(conn, ctx, :person, :read_position, body, key)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def put_read_position(conn, %Context{} = ctx) do
    with {:ok, key} <- optional_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["entry_id"]),
         {:ok, entry_id} <- string_member(body, "entry_id") do
      respond(conn, read_position(ctx.relay, ctx.principal, ctx.params.item_id, entry_id, key))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  def post_replies(conn, %Context{params: %{item_id: "shared_" <> _}} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn) do
      SharedChat.respond(conn, ctx, :person, :reply, body, key)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_replies(conn, %Context{} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["text", "file_ids"]),
         {:ok, text} <- string_member(body, "text"),
         {:ok, file_ids} <- file_ids(body) do
      marked? = get_req_header(conn, "harklight-queued-retry") == ["true"]
      respond(conn, reply_request(ctx.relay, ctx.principal, ctx.params.item_id, text, file_ids, key, marked?))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_answer(conn, %Context{params: %{item_id: "shared_" <> _}} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision", "choice", "comment", "result", "selections", "groups", "file_ids"]),
         {:ok, _revision} <- request_revision(body),
         {:ok, _value} <- answer_value(body),
         {:ok, _files} <- file_ids(body) do
      SharedChat.respond(conn, ctx, :person, :answer, body, key)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  def post_answer(conn, %Context{} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision", "choice", "comment", "result", "selections", "groups", "file_ids"]),
         {:ok, revision} <- request_revision(body),
         {:ok, value} <- answer_value(body),
         {:ok, files} <- file_ids(body) do
      respond(conn, answer(ctx.relay, ctx.principal, ctx.params.item_id, revision, value, files, key))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_postgres_group_answer(conn, %Context{params: %{item_id: item}} = ctx) do
    alias AttentionServer.Repository.Postgres.GroupDelivery

    with {:ok, principal} <- Auth.device(conn, {:postgres, :self_hosted}),
         :ok <- device_only(principal),
         {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision", "choice", "comment", "result", "selections", "groups"]),
         {:ok, revision} <- request_revision(body),
         {:ok, value} <- answer_value(body),
         {:ok, %{groups?: true} = capability} <- SharedCapability.parse(conn) do
      digest = Idempotency.digest(conn.method, conn.path_info, body) |> Base.decode16!(case: :lower)
      at = AttentionServer.Clock.now_ms()

      case GroupDelivery.answer(principal, capability, ctx.shared_features, key, digest, item, revision, value, at) do
        {:ok, _, _, _} = result -> respond(conn, result)
        {:error, {:already_answered, terminal}} ->
          Errors.send_error(conn, "already_answered", details: %{"terminal" => terminal})
        {:error, token, field} -> Errors.send_error(conn, to_string(token), field: field)
        {:error, reason} -> postgres_comment_error(conn, reason)
      end
    else
      {:ok, _other} -> Errors.send_error(conn, "not_found")
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      {:error, reason} -> postgres_comment_error(conn, reason)
    end
  end

  @doc false
  def post_postgres_comment_answer(conn, %Context{params: %{item_id: item}}, mode) do
    with :ok <- Transaction.require_active(),
         {:ok, principal} <- Auth.device(conn, {:postgres, mode}),
         :ok <- device_only(principal),
         {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision", "comment"]),
         {:ok, revision} <- request_revision(body),
         {:ok, {:comment, comment}} <- answer_value(body) do
      case SeenAnswer.serve_certificate_comment(
             principal, mode, item, revision, comment, key, AttentionServer.Clock.now_ms()
           ) do
        {:ok, {status, reply, replayed?}} -> respond(conn, {:ok, status, reply, replayed?})
        {:ok, {:closed, terminal}} ->
          Errors.send_error(conn, "already_answered", details: %{"terminal" => terminal})

        {:error, reason} -> postgres_comment_error(conn, reason)
      end
    else
      {:error, :postgres_not_active} -> Errors.send_error(conn, "not_found")
      {:ok, _other} -> Errors.send_error(conn, "unsupported")
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      {:error, reason} -> postgres_comment_error(conn, reason)
    end
  end

  defp postgres_comment_error(conn, reason) when reason in [:unavailable, :retry_later],
    do: Errors.send_error(conn, "retry_later")

  defp postgres_comment_error(conn, reason) do
    case Errors.token_for_reason(reason) do
      {:ok, token} -> Errors.send_error(conn, token)
      :error -> Errors.send_error(conn, "storage_unavailable")
    end
  end

  @doc false
  # Staged certificate replay owns its transaction. A nested call or a miss
  # leaves the response unsent.
  def replay_postgres_certificate_no_comment(
        %Plug.Conn{method: "POST", path_info: ["v2", "items", "i" <> _ = item, "answer"]} = conn,
        mode,
        at
      )
      when mode in [:self_hosted, :saas] do
    with false <- Repo.in_transaction?(),
         {:ok, principal} <- Auth.device(conn, {:postgres, mode}),
         :ok <- Settings.check_active(principal.person),
         :ok <- device_only(principal),
         {:ok, key} <- required_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["request_revision"]),
         {:ok, revision} <- request_revision(body),
         {:ok, replay} <- Transaction.run([], fn _ ->
           SeenAnswer.lookup_retained_certificate_no_comment(principal, mode, item, revision, key, at)
         end) do
      respond_postgres_answer_replay(conn, replay)
    else
      true -> {:error, :nested_transaction, conn}
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      {:error, reason} when reason in [:unauthorized, :account_paused, :idempotency_conflict, :unsupported] ->
        Errors.send_error(conn, Atom.to_string(reason))

      {:error, reason} when reason in [:unavailable, :retry_later] ->
        Errors.send_error(conn, "retry_later")

      {:error, _reason} ->
        Errors.send_error(conn, "storage_unavailable")
    end
  end

  defp respond_postgres_answer_replay(conn, nil), do: {:miss, conn}

  defp respond_postgres_answer_replay(conn, {status, %{} = body, true}) do
    case Projection.capture(fn ->
           conn |> replayed(true) |> Errors.send_streamed_json(status, body)
         end) do
      {:error, %Projection{} = fault} -> Errors.projection_error(conn, fault)
      response -> response
    end
  end

  defp respond_postgres_answer_replay(conn, {status, body, true}),
    do: respond(conn, {:ok, status, body, true})

  @doc false
  def put_priority_levels(conn, %Context{} = ctx) do
    parse_priority_levels(conn, &priority_levels(ctx.relay, ctx.principal, &1, &2, &3))
  end

  @doc false
  def put_postgres_priority_levels(conn, %Context{} = ctx) do
    parse_priority_levels(conn, &postgres_settings(ctx, {:priority_levels, &1, &2}, &3))
  end

  defp parse_priority_levels(conn, apply_levels) do
    with {:ok, key} <- optional_key(conn),
         {:ok, if_match} <- if_match(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["levels"]),
         {:ok, levels} <- list_member(body, "levels") do
      respond(conn, apply_levels.(levels, if_match, key))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def put_alerts(conn, %Context{} = ctx) do
    parse_alerts(conn, &alerts(ctx.relay, ctx.principal, &1, &2, &3))
  end

  @doc false
  def put_postgres_alerts(conn, %Context{} = ctx) do
    parse_alerts(conn, &postgres_settings(ctx, {:alerts, &1, &2}, &3))
  end

  defp postgres_settings(ctx, request, key) do
    case Command.execute(:postgres, ctx.principal, request, key, AttentionServer.Clock.now_ms()) do
      {:ok, _, _, _} = success -> success
      error -> result(error, false)
    end
  end

  defp parse_alerts(conn, apply_alerts) do
    with {:ok, key} <- optional_key(conn),
         {:ok, if_match} <- if_match(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["alerts"]),
         {:ok, alerts} <- string_member(body, "alerts") do
      respond(conn, apply_alerts.(alerts, if_match, key))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def put_push(conn, %Context{} = ctx) do
    with :ok <- device_only(ctx.principal),
         {:ok, key} <- optional_key(conn),
         {:ok, body, conn} <- json_body(conn),
         :ok <- only_members(body, ["token", "environment", "revision", "features"]),
         {:ok, token} <- string_member(body, "token"),
         {:ok, environment} <- environment(body),
         {:ok, revision} <- push_revision(body),
         {:ok, features} <- push_features(body) do
      api_version = AttentionServer.ApiVersions.declared(conn)

      respond(
        conn,
        push(ctx.relay, ctx.principal, token, environment, revision, key, features, api_version)
      )
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  defp push_features(%{"features" => features}) when is_list(features) do
    case Enum.sort(features) do
      ["groups", "shared_messages"] = normalized -> {:ok, normalized}
      ["shared_messages"] = normalized -> {:ok, normalized}
      [] -> {:ok, []}
      _ -> {:error, "invalid_field", "features"}
    end
  end

  defp push_features(%{"features" => _}), do: {:error, "invalid_field", "features"}
  defp push_features(_body), do: {:ok, nil}

  @doc false
  def delete_push(conn, %Context{} = ctx) do
    with :ok <- device_only(ctx.principal),
         {:ok, key} <- optional_key(conn) do
      respond(conn, remove_push(ctx.relay, ctx.principal, key))
    else
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def post_files(conn, %Context{} = ctx) do
    with {:ok, key} <- required_key(conn),
         {:ok, name} <- file_name(conn),
         {:ok, length} <- content_length(conn),
         {:ok, dir, cap} <- call(ctx.relay, {:upload_target, ctx.principal}),
         :ok <- within_cap(length, cap) do
      tmp = Path.join(dir, ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

      try do
        case receive_file(conn, tmp, length, cap) do
          {:ok, size, sha256, conn} ->
            meta = %{name: name, content_type: content_type(conn), size: size, sha256: sha256}
            respond(conn, file(ctx.relay, ctx.principal, meta, tmp, key))

          {:error, token, field, conn} ->
            Errors.send_error(conn, token, field: field)
        end
      after
        File.rm(tmp)
      end
    else
      {:error, token} -> Errors.send_error(conn, to_string(token))
      {:error, token, field} -> Errors.send_error(conn, to_string(token), field: field)
    end
  end

  @doc false
  def delete_file(conn, %Context{} = ctx) do
    respond_to_discard(conn, ctx, fn file_id, key, digest ->
      call(ctx.relay, {:discard_file, ctx.principal, file_id, key, digest})
    end)
  end

  @doc "Serve a discard using a caller that authorizes the principal and runs the write in Relay."
  def respond_to_discard(conn, %Context{params: %{file_id: file_id}} = ctx, discard) do
    with {:ok, key} <- optional_key(conn) do
      digest = Idempotency.digest("DELETE", ["files", file_id], %{})

      case discard.(file_id, key, digest) do
        {status, 204, %{}} when status in [:ok, :replay] ->
          Uploads.clean_discarded(ctx.relay, file_id)
          conn |> replayed(status == :replay) |> send_resp(204, "")

        error ->
          respond(conn, result(error, false))
      end
    else
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  @doc false
  def put_focus(conn, %Context{} = ctx) do
    with {:ok, _key} <- optional_key(conn),
         {:ok, body, conn} <- json_body(conn) do
      accepts_url? = ApiVersions.supports?(ApiVersions.version(conn), ApiVersions.UrlShow)
      respond(conn, focus(ctx.relay, ctx.principal, body, accepts_url?))
    else
      {:error, token, field, conn} -> Errors.send_error(conn, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  ## Writes, called outside the relay process

  @doc """
  `PUT /v2/devices/me/focus`: today's focus report for this device. `report`
  has `"screen"`, `"ttl_s"` and, as today's screens need them, `"item_id"` and
  `"visible_entry_id"`. Answers `{rev, show?}` with the device's held show.
  """
  def focus(relay, who, report, accepts_url? \\ true) do
    browser? = match?(%{kind: :browser}, who)

    case focus_report(report, browser?) do
      {:ok, report} -> result(call(relay, {:focus, who, report, accepts_url?}), false)
      {:error, token, field} -> {:error, token, field, false}
    end
  end

  @doc "`POST /v2/items/{item_id}/acknowledge`: acknowledge the item's current revision."
  def acknowledge(relay, who, item_id, idempotency_key) do
    # The idempotency digest keeps the path this write had before it was
    # renamed, so a repeated write that spans the rename still finds its
    # stored reply.
    write(relay, who, idempotency_key, {:acknowledge, item_id}, %{
      method: "POST",
      path: ["items", item_id, "seen"],
      body: %{}
    })
  end

  @doc """
  `PUT /v2/items/{item_id}/read-position`: the chat read position, compared by
  entry `position`, max-wins. It reads through the newest agent reply at or
  before `entry_id`; an entry at or below the current position leaves the item
  unchanged and answers it.
  """
  def read_position(relay, who, item_id, entry_id, idempotency_key \\ nil) do
    write(relay, who, idempotency_key, {:read_position, item_id, entry_id}, %{
      method: "PUT",
      path: ["items", item_id, "read-position"],
      body: %{"entry_id" => entry_id}
    })
  end

  @doc """
  `POST /v2/items/{item_id}/replies`: the person's reply in the item's chat
  (today's `discussion`), accepted in every item state and whether or not the
  agent is listening.
  """
  def reply(relay, who, item_id, text, file_ids \\ [], idempotency_key),
    do: reply_request(relay, who, item_id, text, file_ids, idempotency_key, false)

  defp reply_request(relay, who, item_id, text, file_ids, idempotency_key, marked?) do
    body = %{"text" => text}
    body = if file_ids == [], do: body, else: Map.put(body, "file_ids", file_ids)

    result = write(relay, who, idempotency_key, {:reply, item_id, text, file_ids}, %{
      method: "POST",
      path: ["items", item_id, "replies"],
      body: body,
      marked_retry: marked?
    })

    AttentionServer.ClientAPI.ClientOperation.response(relay, who, result)
  end

  @doc """
  `POST /v2/items/{item_id}/answer`: answer the item's open request at
  `request_revision`. `value` is `{:choice, action_id}`, `{:choice, action_id,
  note}`, `{:comment, text}`, `{:result, map}` or `:no_comment`. The first answer settles the request.
  """
  def answer(relay, who, item_id, request_revision, value, file_ids \\ [], idempotency_key) do
    body =
      case value do
        {:choice, id} -> %{"choice" => id}
        {:choice, id, note} -> %{"choice" => id, "comment" => note}
        {:comment, text} -> %{"comment" => text}
        {:result, result} -> %{"result" => result}
        {:result, result, selections} -> %{"result" => result, "selections" => selections}
        {:groups, groups} -> %{"groups" => Enum.map(groups, &group_answer_body/1)}
        :no_comment -> %{}
      end

    body = if file_ids == [], do: body, else: Map.put(body, "file_ids", file_ids)
    operation = if file_ids == [], do: {:answer, item_id, request_revision, value},
      else: {:answer_files, item_id, request_revision, value, file_ids}
    write(relay, who, idempotency_key, operation, %{
      method: "POST",
      path: ["items", item_id, "answer"],
      body: Map.put(body, "request_revision", request_revision)
    })
  end

  defp group_answer_body({id, {:choice, choice}}), do: %{"id" => id, "choice" => choice}
  defp group_answer_body({id, {:choice, choice, note}}), do: %{"id" => id, "choice" => choice, "comment" => note}
  defp group_answer_body({id, {:comment, text}}), do: %{"id" => id, "comment" => text}

  @doc """
  `PUT /v2/settings/priority-levels`: replace the person's priority levels.
  `if_match` is the `ETag` of the Settings the client holds; a stale one is
  `412 precondition_failed`.
  """
  def priority_levels(relay, who, levels, if_match, idempotency_key \\ nil) do
    write(relay, who, idempotency_key, {:priority_levels, levels, if_match}, %{
      method: "PUT",
      path: ["settings", "priority-levels"],
      body: %{"levels" => levels, "if_match" => if_match}
    })
  end

  @doc "Replace the person's alert choice with the same precondition as priority levels."
  def alerts(relay, who, alerts, if_match, idempotency_key \\ nil) do
    write(relay, who, idempotency_key, {:alerts, alerts, if_match}, %{
      method: "PUT",
      path: ["settings", "alerts"],
      body: %{"alerts" => alerts, "if_match" => if_match}
    })
  end

  # The old digest identifies a receipt with no recorded push response. A
  # retry with that key must conflict instead of replaying current settings.
  @push_receipt_version 2

  @doc """
  `PUT /v2/devices/me/push`: register or replace this device's push binding.
  `environment` is `"production"` or `"sandbox"`. A `revision` at or below the
  current binding's is `412 precondition_failed`.
  """
  def push(relay, who, token, environment, revision, idempotency_key \\ nil) do
    push(relay, who, token, environment, revision, idempotency_key, nil)
  end

  # `api_version` is the version the registering build declared (nil when it
  # declared none); the binding keeps it so pushes match that build.
  def push(relay, who, token, environment, revision, idempotency_key, features, api_version \\ nil) do
    body = %{
      "token" => token, "environment" => environment, "revision" => revision,
      "receipt_version" => @push_receipt_version
    }
    body = if is_nil(features), do: body, else: Map.put(body, "features", features)
    body = if is_nil(api_version), do: body, else: Map.put(body, "api_version", api_version)
    operation = {:push, token, environment, revision, features, api_version}

    write(relay, who, idempotency_key, operation, %{
      method: "PUT",
      path: ["devices", "me", "push"],
      body: body
    })
  end

  @doc "`DELETE /v2/devices/me/push`: remove this device's push binding."
  def remove_push(relay, who, idempotency_key \\ nil) do
    write(relay, who, idempotency_key, :remove_push, %{
      method: "DELETE",
      path: ["devices", "me", "push"],
      body: %{"receipt_version" => @push_receipt_version}
    })
  end

  @doc """
  `POST /v2/files`: stage a file the person's replies can name by `file_id`.
  `meta` has `:name`, `:content_type`, `:size` and `:sha256` of the bytes
  written to `tmp_path`, which is moved into place.
  """
  def file(relay, who, meta, tmp_path, idempotency_key) do
    write(relay, who, idempotency_key, {:file, meta, tmp_path}, %{
      method: "POST",
      path: ["files"],
      body: %{
        "name" => meta.name,
        "content_type" => meta.content_type,
        "size" => meta.size,
        "sha256" => meta.sha256
      }
    })
  end

  defp write(relay, who, key, operation, request) do
    digest = Idempotency.digest(request.method, request.path, request.body)

    case call(relay, {:begin, who, key, digest, operation, Map.get(request, :marked_retry, false)}) do
      {:replay, status, body} ->
        result({:ok, status, body}, true)

      {:apply, engine_key, frame, staged, durable} ->
        outcome =
          with {:ok, frame} <- attach_files(relay, engine_key, frame, staged),
               do: apply_frame(relay, engine_key, frame, staged, durable)

        case outcome do
          {:retained, status, body, replayed?} ->
            result({:ok, status, body}, replayed?)

          _ ->
            result(call(relay, {:finish, who, key, digest, operation, outcome}), false)
        end

      :unchanged ->
        result(call(relay, {:finish, who, key, digest, operation, {:ok, :unchanged}}), false)

      error ->
        result(error, false)
    end
  end

  defp result({:ok, status, body}, replayed?), do: {:ok, status, body, replayed?}
  defp result({:retained_replay, status, body}, _replayed?), do: {:ok, status, body, true}
  defp result({:error, %Projection{} = fault}, _replayed?), do: {:error, fault}
  defp result({:error, token}, replayed?), do: {:error, to_string(token), nil, replayed?}

  defp result({:error, token, field}, replayed?),
    do: {:error, to_string(token), field, replayed?}

  defp apply_frame(relay, engine_key, command, staged, durable) do
    sources =
      Map.new(Enum.zip(Map.get(command, "files", []), staged), fn {file, source} ->
        {file["upload_id"], source.file_id}
      end)

    case Relay.apply_client_command(relay, engine_key, command, sources, durable) do
      {:retained, _, _, _} = response -> response
      reply -> apply_reply(reply)
    end
  end

  defp apply_reply({:ok, fields}), do: {:ok, fields}
  defp apply_reply({:error, {:typed_message, _code, reason}, field, _terminal}),
    do: refusal(reason, %{"field" => field})

  defp apply_reply({:error, reason, field, _terminal}), do: refusal(reason, %{"field" => field})

  defp apply_reply({:error, :forbidden}), do: {:error, "unauthorized"}
  defp apply_reply({:error, :not_found}), do: {:error, "invalid_field", "file_ids"}
  defp apply_reply({:error, :storage_unavailable}), do: {:error, "storage_unavailable"}
  defp apply_reply(_), do: {:error, "retry_later"}

  # Today's refusal reasons, as tokens (ClientAPI.Errors). A reason with no
  # token is a request the client cannot fix by resending.
  @reasons Map.new(
             ~w(invalid_field bad_frame forbidden not_person not_origin unknown_message
                not_found stale_revision closed chat_closed retracted operation_conflict
                stale_push_binding inactive_account too_large upload_cap_exceeded
                storage_unavailable)a,
             &{Atom.to_string(&1), &1}
           )

  # Today's field names that the client API renamed.
  @fields %{
    "address" => "token",
    "address_kind" => "token",
    "profile_id" => "environment",
    "files" => "file_ids"
  }

  defp refusal(reason, reply) do
    token =
      with {:ok, atom} <- Map.fetch(@reasons, reason),
           {:ok, token} <- Errors.token_for_reason(atom) do
        token
      else
        _ -> "invalid_field"
      end

    case reply do
      %{"field" => field} when is_binary(field) and token == "invalid_field" ->
        {:error, token, Map.get(@fields, field, field)}

      _ ->
        {:error, token}
    end
  end

  # Each staged file is uploaded to the reply's message through today's
  # upload path, under the reply's operation, then named in its frame.
  def attach_files(_relay, _engine_key, frame, []), do: {:ok, frame}

  def attach_files(relay, engine_key, frame, staged) do
    Enum.reduce_while(staged, {:ok, []}, fn file, {:ok, acc} ->
      attrs = %{
        "op_id" => frame["op_id"],
        "sender_id" => frame["sender_id"],
        "message_id" => frame["message_id"],
        "revision" => frame["request_revision"],
        "name" => file.name,
        client_api_v2_content_type: file.content_type
      }

      case upload(relay, engine_key, attrs, file) do
        {:ok, upload_id} ->
          ref = %{"name" => file.name, "upload_id" => upload_id, "size" => file.size}
          {:cont, {:ok, [Map.put(ref, "sha256", file.sha256) | acc]}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, Map.put(frame, "files", Enum.reverse(files))}
      error -> error
    end
  end

  defp upload(relay, engine_key, attrs, file) do
    with {:ok, lease} <- Relay.upload_begin(relay, engine_key, attrs, file.size) do
      try do
        Relay.upload_file(relay, engine_key, attrs, file.path, file.size, file.sha256, lease)
      after
        Relay.upload_end(relay, lease)
      end
    end
    |> case do
      {:ok, %{"upload_id" => upload_id}} -> {:ok, upload_id}
      {:error, :upload_cap_exceeded} -> {:error, "payload_too_large"}
      {:error, :upload_conflict} -> {:error, "invalid_field", "file_ids"}
      {:error, :forbidden} -> {:error, "forbidden"}
      {:error, :storage_unavailable} -> {:error, "storage_unavailable"}
      _ -> {:error, "retry_later"}
    end
  end

  defp call(relay, request),
    do: GenServer.call(relay, {:client_api, __MODULE__, request}, :infinity)

  ## Inside the relay

  def handle_call({:bulk_acknowledge, _, _, _, _} = request, _from, state),
    do: handle_bulk_acknowledge(request, state)

  def handle_call(:viewed_available, _from, state),
    do: {:reply, Reads.viewed_available?(state), state}

  def handle_call({:viewed, who, "shared_" <> _, _revision}, _from, state) do
    case principal(state.store.engine, who) do
      {:ok, _} -> {:reply, {:error, :unsupported}, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:viewed, who, item, revision}, from, state) do
    case view_item(state, who, item, revision) do
      {:viewed, _person, next} ->
        {:reply, Projection.capture(fn -> render_item(item, who, from, next) end), next}

      :already_viewed ->
        {:reply, Projection.capture(fn -> render_item(item, who, from, state) end), state}

      {:error, _} = error ->
        {:reply, error, state}

      {:error, _, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:unviewed, who, item, revision}, from, state) do
    case unview_item(state, who, item, revision) do
      {:unviewed, next} ->
        {:reply, Projection.capture(fn -> render_item(item, who, from, next) end), next}
      :already_unviewed ->
        {:reply, Projection.capture(fn -> render_item(item, who, from, state) end), state}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:bulk_viewed, who, item, revision}, _from, state) do
    case view_item(state, who, item, revision) do
      {:viewed, _person, next} -> {:reply, :seen, next}
      :already_viewed -> {:reply, :already_seen, state}
      {:error, :stale_request, _} -> {:reply, :stale, state}
      {:error, :storage_unavailable} -> {:reply, :retryable, state}
      _ -> {:reply, :ineligible, state}
    end
  end

  def handle_call({:dismiss_progress, who, item, revision, key, digest, capability}, from, state) do
    engine = state.store.engine

    with true <- state.store.change_log || {:error, :not_found},
         {:ok, %{person: person, engine_key: actor}} <- principal(engine, who),
         true <- not Engine.delivery_stopped?(engine, person) || {:error, :account_paused},
         {:ok, resource, record, recipient} <- dismiss_target(state, person, item, capability),
         {:ok, nil} <- stored(state, person, key, digest, who, from),
         :ok <- dismiss_eligible(record, revision) do
      receipt =
        case resource do
          {:shared, _} -> %{"dismissed_shared_item_id" => item}
          {:ordinary, _} -> %{"item_id" => item}
        end

      audit = %{
        person: person,
        actor: actor,
        action: "dismiss_progress",
        progress_dismissal: {person, key, digest, receipt, resource}
      }

      case commit_dismissal(state.store, recipient, revision, audit) do
        {:ok, store} ->
          next = %{state | store: store}
          result =
            Projection.capture(fn ->
              with {:ok, body} <- replay(receipt, who, person, from, next), do: {:ok, 200, body}
            end)

          {:reply, result, next}

        {:error, _} = error ->
          {:reply, error, state}
      end
    else
      {:replay, status, body} -> {:reply, {:retained_replay, status, body}, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:bulk_progress_dismissal?, _from, state),
    do: {:reply, Map.get(state, :progress_seen) == true and state.store.change_log == true, state}

  def handle_call({:bulk_dismiss_progress, who, item, revision, capability}, _from, state) do
    engine = state.store.engine

    with {:ok, %{person: person, engine_key: actor}} <- principal(engine, who),
         true <- not Engine.delivery_stopped?(engine, person) || :ineligible,
         {:ok, resource, record, recipient} <- dismiss_target(state, person, item, capability),
         true <- Message.progress_message?(record.message) || :ineligible,
         :ok <- dismiss_eligible(record, revision),
         false <- Map.has_key?(recipient, :progress_dismissed_revision) do
      audit = %{
        person: person,
        actor: actor,
        action: "dismiss_progress",
        progress_dismissal: {person, nil, nil, nil, resource}
      }

      case commit_dismissal(state.store, recipient, revision, audit) do
        {:ok, store} -> {:reply, :dismissed, %{state | store: store}}
        {:error, _} -> {:reply, :retryable, state}
      end
    else
      true -> {:reply, :already_dismissed, state}
      {:error, :stale_request, _field} -> {:reply, :stale, state}
      {:error, reason} when reason in [:storage_unavailable, :retry_later] -> {:reply, :retryable, state}
      _ -> {:reply, :ineligible, state}
    end
  end

  @doc false
  def handle_call({:upload_target, who}, _from, state) do
    reply =
      with {:ok, _principal} <- principal(state.store.engine, who),
           {:ok, dir} <- staging_dir(state) do
        {:ok, dir, Map.get(state, :upload_cap, :none)}
      end

    {:reply, reply, state}
  end

  def handle_call({:discard_file, who, file_id, key, digest}, _from, state) do
    reply =
      with {:ok, principal} <- principal(state.store.engine, who) do
        retained? = not is_nil(app_receipt(state, who, principal, key, digest, :discard_file))
        discard_staged_upload(
          state, principal.person, file_id, key, digest, discard_owner(principal), retained?
        )
      end

    {:reply, reply, state}
  end

  def handle_call({:focus, who, report, accepts_url?}, _from, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, who),
         {:ok, position} <- position(state, principal.person),
         {:ok, reported} <- reported_focus(engine, principal.person, report) do
      {key, browser} = focus_reporter(who, principal, report)

      {held, next} =
        if report["screen"] == "signed_out" do
          AttentionServer.Relay.client_api_focus(state, {:signed_out, key})
        else
          # One lapse timer per device: a renewal cancels the previous one.
          Focus.cancel_lapse(get_in(state.focus_clients, [key, :client_api_token]))
          token = Focus.schedule_lapse(self(), key, report["ttl_s"] * 1000)
          AttentionServer.Relay.client_api_focus(
            state,
            {:report, key, principal.person, browser, reported, token, accepts_url?}
          )
        end

      result =
        Projection.capture(fn ->
          show = held && Focus.show(key, held, state.clock.())
          body = if show, do: %{"rev" => position, "show" => show}, else: %{"rev" => position}
          {:ok, 200, body}
        end)

      # A failed projection did not deliver the pending Show.
      next =
        case result do
          {:error, %Projection{}} when is_map(held) -> put_in(next.held_shows[key], held)
          _ -> next
        end

      {:reply, result, next}
    else
      error -> {:reply, error, state}
    end
  end

  # Only the timer of the device's newest report ends its focus.
  def handle_call({:focus_lapse, key, id}, _from, state) do
    case get_in(state.focus_clients, [key, :client_api_token]) do
      {:lapse, ^id, _timer} = token ->
        {nil, next} = AttentionServer.Relay.client_api_focus(state, {:lapse, key, token})
        {:reply, :ok, next}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:begin, who, key, digest, operation, marked?}, from, state) do
    reply =
      with {:ok, principal} <- principal(state.store.engine, who),
           {:ok, nil} <- stored(state, principal.person, key, digest, who, from),
           durable = app_receipt(state, who, principal, key, digest, operation),
           :ok <- remember_reply_intent(state.store, durable, marked?),
           :ok <- precondition(state, who, principal, operation),
           {:ok, frame} <- frame(state.store.engine, principal, key, operation),
           {:ok, staged} <- staged_files(state, principal, operation) do
        if frame == :unchanged,
          do: :unchanged,
          else: {:apply, principal.engine_key, frame, staged, durable}
      end

    {:reply, reply, state}
  end

  def handle_call({:finish, who, key, digest, operation, outcome}, from, state) do
    reply =
      with {:ok, principal} <- principal(state.store.engine, who),
           {:ok, reply} <- outcome do
        case app_receipt(state, who, principal, key, digest, operation) do
          nil ->
            result =
              Projection.capture(fn ->
                render(operation, who, principal.person, reply, from, state)
              end)

            receipt = receipt(operation, reply, result, principal)
            remember(state, principal.person, key, digest, result, receipt)

          durable ->
            finish_app_receipt(state, durable, reply)
        end
      end

    {:reply, reply, state}
  end

  defp finish_app_receipt(state, durable, reply) do
    case lookup_app_receipt(state, durable) do
      {:ok, nil} -> stage_app_result(state, durable, reply)
      {:replay, status, body} -> {:retained_replay, status, body}
      error -> error
    end
  end

  defp stage_app_result(state, %{operation: {:file, meta, tmp}, person: person, who: who} = durable, _reply) do
    capture = fn id -> save_app_receipt(state.store, durable, 201, staged_file_result(id, meta)) end

    case Uploads.stage(state.store, person, meta, tmp, who.key, capture) do
      {:ok, id} -> {:ok, 201, staged_file_result(id, meta)}
      error -> error
    end
  end

  defp stage_app_result(state, durable, reply) do
    with {:ok, status, body} <- materialize_app_receipt(durable, {:ok, reply}, state),
         :ok <- save_app_receipt(state.store, durable, status, body) do
      {:ok, status, body}
    end
  end

  defp save_app_receipt(store, receipt, status, body),
    do: Idempotency.save_retained(store.db, receipt.person, receipt.key, receipt.digest, status, body)

  defp remember_reply_intent(store, %{person: person, key: key, digest: digest,
         operation: {:reply, item, text, _files}}, marked?) do
    intent = Idempotency.digest("POST", ["items", item, "replies"], %{"text" => text})
    Idempotency.accept_app_reply_attempt(store.db, person, key, digest, intent, marked?)
  end

  defp remember_reply_intent(_store, _receipt, _marked?), do: :ok

  defp app_receipt(state, %{kind: :device, key: device} = who, %{person: person}, key, digest, operation)
       when is_binary(key) do
    case state.store do
      %{mode: :keyed, auth_schema: %{}, db: db} ->
        if is_binary(Map.get(who, :session_id)) or AttentionServer.DeviceMigration.eligible?(db, person, device) do
          %{person: person, key: key, digest: digest, who: who, operation: operation}
        end

      _ ->
        nil
    end
  end

  defp app_receipt(_, _, _, _, _, _), do: nil

  @doc false
  def lookup_app_receipt(state, receipt) do
    stored(state, receipt.person, receipt.key, receipt.digest, receipt.who, nil)
  end

  @doc false
  def materialize_app_receipt(%{operation: operation, who: who, person: person}, {:ok, reply}, state) do
    Projection.capture(fn -> render(operation, who, person, reply, nil, state) end)
  end

  def materialize_app_receipt(%{who: who}, {:error, _reason, _field, terminal} = reply, _state)
      when is_map(terminal) do
    case apply_reply(reply) do
      {:error, token, field} -> retained_error(who, token, field)
      {:error, token} -> retained_error(who, token, nil)
    end
  end

  def materialize_app_receipt(_metadata, _reply, _state), do: {:error, :not_accepted}

  defp retained_error(who, token, field) do
    body = %{"error" => token, "retryable" => Errors.retryable?(token)}
    body = if field, do: Map.put(body, "field", field), else: body
    body = if request_id = Map.get(who, :request_id), do: Map.put(body, "request_id", request_id), else: body
    {:ok, Errors.status(token), body}
  end

  defp discard_owner(%{kind: :device, engine_key: device}), do: device
  defp discard_owner(_principal), do: nil

  @doc "Discard within Relay after the caller has authorized the principal."
  def discard_staged_upload(state, person, file_id, key, digest, owner \\ nil, retained? \\ false) do
    with {:ok, nil} <- stored(state, person, key, digest, nil, nil),
         :ok <- Uploads.verify_discard_owner(state.store, file_id, owner),
         false <- Relay.staged_upload_attached?(state, person, file_id),
         :ok <- Uploads.discard(state.store, person, file_id, key, digest, retained?) do
      {:ok, 204, %{}}
    else
      true -> {:error, :already_closed}
      {:error, :disabled} -> {:error, :not_found}
      other -> other
    end
  end

  # Seen at the item's current request revision, for any ordinary item the
  # person can read. Shared items are outside Seen.
  defp view_item(_state, _who, "shared_" <> _, _revision), do: {:error, :unsupported}

  defp view_item(state, who, item, revision) do
    engine = state.store.engine

    with {:ok, %{person: person, engine_key: actor}} <- principal(engine, who),
         true <- not Engine.delivery_stopped?(engine, person) || {:error, :account_paused},
         {:ok, key, record} <- RecipientItems.fetch(engine, person, item),
         true <- Map.get(record, :revision, 1) == revision || {:error, :stale_request, "request_revision"},
         false <- Engine.viewed?(engine, key, record) do
      next = Engine.put_viewed(engine, key, revision, AttentionServer.Clock.now_ms())
      audit = %{person: person, actor: actor, action: "item_viewed"}

      case Store.commit(state.store, next, audit) do
        {:ok, store} -> {:viewed, person, %{state | store: store}}
        {:error, _reason, _store} -> {:error, :storage_unavailable}
      end
    else
      true -> :already_viewed
      error -> error
    end
  end

  defp unview_item(_state, _who, "shared_" <> _, _revision), do: {:error, :unsupported}

  defp unview_item(state, who, item, revision) do
    engine = state.store.engine

    with {:ok, %{person: person, engine_key: actor}} <- principal(engine, who),
         true <- not Engine.delivery_stopped?(engine, person) || {:error, :account_paused},
         {:ok, key, record} <- RecipientItems.fetch(engine, person, item),
         true <- Map.get(record, :revision, 1) == revision || {:error, :stale_request, "request_revision"},
         true <- Engine.viewed?(engine, key, record) do
      next = Engine.delete_viewed(engine, key, AttentionServer.Clock.now_ms())
      audit = %{person: person, actor: actor, action: "item_unviewed"}

      case Store.commit(state.store, next, audit) do
        {:ok, store} -> {:unviewed, %{state | store: store}}
        {:error, _reason, _store} -> {:error, :storage_unavailable}
      end
    else
      false -> :already_unviewed
      error -> error
    end
  end

  defp dismiss_target(state, person, "shared_" <> _ = item, capability) do
    engine = state.store.engine

    with true <- capability.shared? || {:error, :not_found},
         true <- SharedCapability.readable?(state, person, capability) || {:error, :unsupported},
         {:ok, record, recipient} <- SharedMessages.recipient_message(engine, person, item),
         true <- SharedCapability.visible?(record, capability) || {:error, :not_found},
         true <- (not Map.has_key?(recipient, :frozen) and
                   MapSet.member?(SharedMessages.organizations(engine, person), record.organization_id)) ||
                   {:error, :forbidden} do
      {:ok, {:shared, record.id}, record, recipient}
    end
  end

  defp dismiss_target(state, person, item, _capability) do
    with {:ok, key, record} <- RecipientItems.fetch(state.store.engine, person, item) do
      {:ok, {:ordinary, key}, record, record}
    end
  end

  defp dismiss_eligible(record, revision) do
    cond do
      record.revision != revision -> {:error, :stale_request, "request_revision"}
      not Message.progress_message?(record.message) -> {:error, :unsupported}
      true -> :ok
    end
  end

  defp commit_dismissal(store, %{progress_dismissed_revision: _}, _revision, %{
         progress_dismissal: {person, key, digest, receipt, _}
       }) do
    case Idempotency.save(store, person, key, digest, 200, receipt) do
      :ok -> {:ok, store}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp commit_dismissal(store, recipient, revision, audit) do
    {person, _, _, _, resource} = audit.progress_dismissal

    next =
      case resource do
        {:ordinary, key} ->
          Engine.put_message(store.engine, key, Map.put(recipient, :progress_dismissed_revision, revision))

        {:shared, id} ->
          Engine.put_row(store.engine, :shared_recipients, {id, person},
            Map.put(recipient, :progress_dismissed_revision, revision))
      end

    case Store.commit(store, next, audit) do
      {:ok, _} = committed -> committed
      {:error, reason, _} -> {:error, reason}
    end
  end

  defp stored(_state, _person, nil, _digest, _who, _from), do: {:ok, nil}

  defp stored(%{store: %{auth_schema: %{}, db: db}} = state, person, key, digest, who, from) do
    case Idempotency.lookup_retained(db, person, key) do
      {:ok, nil} ->
        stored_recent(state, person, key, digest, who, from)

      {:ok, %{digest: ^digest, status: status, body: encoded, original_response: original?}} ->
        case JSON.decode_line(encoded <> "\n") do
          {:ok, body} when is_map(body) ->
            if original? do
              {:replay, status, body}
            else
              render_receipt(body, status, :retained, &replay(&1, who, person, from, state))
            end

          _ ->
            {:error, :storage_unavailable}
        end

      {:ok, _other} ->
        {:error, :idempotency_conflict}

      {:error, _} ->
        {:error, :storage_unavailable}
    end
  end

  defp stored(state, person, key, digest, who, from),
    do: stored_recent(state, person, key, digest, who, from)

  @doc false
  def render_receipt(receipt, status, retention, project) do
    case Projection.capture(fn -> project_receipt(receipt, project) end) do
      {:ok, body} -> {:replay, status, body}
      {:error, :idempotency_conflict} = error -> error
      _ when retention == :retained -> {:replay, 202, %{"code" => "accepted_reconcile"}}
      error -> error
    end
  end

  defp project_receipt(%{"file" => body}, _project), do: {:ok, body}
  defp project_receipt(%{"discarded_file" => true}, _project), do: {:ok, %{}}
  defp project_receipt(receipt, project), do: project.(receipt)

  defp stored_recent(state, person, key, digest, who, from) do
    case Idempotency.lookup(state.store, person, key) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %{digest: ^digest, status: status, body: receipt}} ->
        render_receipt(receipt, status, :recent, &replay(&1, who, person, from, state))

      {:ok, _other} ->
        {:error, :idempotency_conflict}

      {:error, :disabled} ->
        {:error, :not_found}

      {:error, _} ->
        {:error, :storage_unavailable}
    end
  end

  # Only a committed success is stored under the key, as today's engine keeps
  # operation receipts only on success: a refused request retried with the
  # same key is evaluated again. The receipt is compact (what the write
  # changed); a replay renders those resources from current state.
  defp remember(state, person, key, digest, {:ok, status, _body} = result, receipt),
    do: remember_committed(state, person, key, digest, status, result, receipt)

  defp remember(state, person, key, digest, {:error, %Projection{}} = result, receipt),
    do: remember_committed(state, person, key, digest, 200, result, receipt)

  defp remember(_state, _person, _key, _digest, result, _receipt), do: result

  defp remember_committed(_state, _person, nil, _digest, _status, result, _receipt), do: result

  defp remember_committed(state, person, key, digest, status, result, receipt) do
    case Idempotency.save(state.store, person, key, digest, status, receipt) do
      :ok -> result
      _ -> {:error, :storage_unavailable}
    end
  end

  # A push response identifies the binding at the time of the write. Keep
  # that small response so a rebind or later delivery cannot rewrite a replay.
  defp receipt(operation, _reply, {:ok, 200, body}, %{engine_key: device})
       when operation == :remove_push or elem(operation, 0) == :push,
       do: %{"push_result" => body, "device" => device}

  defp receipt(operation, _reply, {:error, %Projection{}}, %{engine_key: device})
       when operation == :remove_push or elem(operation, 0) == :push,
       do: %{"push_projection_failed" => device}

  defp receipt(operation, reply, result, _principal), do: receipt(operation, reply, result)

  defp receipt({:reply, item_id, _text, _files}, %{"seq" => seq}, _result),
    do: %{"item_id" => item_id, "entry_seq" => seq}

  defp receipt({:acknowledge, item_id}, _reply, _result), do: %{"item_id" => item_id}
  defp receipt({:read_position, item_id, _}, _reply, _result), do: %{"item_id" => item_id}
  defp receipt({:answer_files, item, revision, value, _}, reply, result),
    do: receipt({:answer, item, revision, value}, reply, result)

  defp receipt({:answer, item_id, _, _}, _reply, _result), do: %{"item_id" => item_id}
  defp receipt({:file, _meta, _tmp}, _reply, {:ok, _status, body}), do: %{"file" => body}
  defp receipt(_settings_write, _reply, _result), do: %{"settings" => true}

  defp replay(%{"push_projection_failed" => device}, who, _person, _from, state) do
    case principal(state.store.engine, who) do
      {:ok, %{kind: :device, engine_key: ^device}} ->
        {:error, %Projection{key: :settings, cause: "committed_projection_failed"}}

      {:ok, _} ->
        {:error, :idempotency_conflict}

      error ->
        error
    end
  end

  defp replay(%{"push_result" => body, "device" => device}, who, _person, _from, state) do
    case principal(state.store.engine, who) do
      {:ok, %{kind: :device, engine_key: ^device}} -> {:ok, body}
      {:ok, _} -> {:error, :idempotency_conflict}
      error -> error
    end
  end

  defp replay(%{"settings" => true}, who, _person, from, state) do
    case Reads.handle_call({:settings, who}, from, state) do
      {:reply, {:ok, body}, _state} -> {:ok, body}
      {:reply, error, _state} -> error
    end
  end

  defp replay(%{"dismissed_shared_item_id" => item}, who, _person, from, state) do
    capability = %{shared?: true, groups?: Map.get(state, :groups, false)}

    case SharedReads.handle_call({who, :person, :summary, item, capability}, from, state) do
      {:reply, result, _state} -> result
    end
  end

  defp replay(%{"item_id" => item_id} = receipt, who, person, from, state) do
    with {:ok, _status, body} <- render_item(item_id, who, from, state) do
      case receipt do
        %{"entry_seq" => seq} ->
          with {:ok, entry} <- render_entry(state, who, person, seq),
               do: {:ok, Map.put(body, "entry", entry)}

        _ ->
          {:ok, body}
      end
    end
  end

  defp render({:acknowledge, item_id}, who, _person, _reply, from, state),
    do: render_item(item_id, who, from, state)

  defp render({:read_position, item_id, _entry_id}, who, _person, _reply, from, state),
    do: render_item(item_id, who, from, state)

  defp render({:answer_files, item, revision, value, _}, who, person, reply, from, state),
    do: render({:answer, item, revision, value}, who, person, reply, from, state)

  defp render({:answer, item_id, _revision, _value}, who, _person, _reply, from, state),
    do: render_item(item_id, who, from, state)

  defp render({:file, meta, tmp_path}, who, person, _reply, _from, state) do
    owner = if match?(%{kind: :device}, who), do: who.key, else: nil

    case Uploads.stage(state.store, person, meta, tmp_path, owner) do
      {:ok, file_id} ->
        {:ok, 201, staged_file_result(file_id, meta)}

      {:error, :disabled} ->
        {:error, :not_found}

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp render(operation, who, _person, _reply, from, state)
       when operation == :remove_push or elem(operation, 0) in [:priority_levels, :alerts, :push] do
    case Reads.handle_call({:settings, who}, from, state) do
      {:reply, {:ok, body}, _state} -> {:ok, 200, body}
      {:reply, error, _state} -> error
    end
  end

  defp render({:reply, item_id, _text, _files}, who, person, %{"seq" => seq}, from, state) do
    with {:ok, 200, body} <- render_item(item_id, who, from, state),
         {:ok, entry} <- render_entry(state, who, person, seq) do
      {:ok, 200, Map.put(body, "entry", entry)}
    end
  end

  defp staged_file_result(file_id, meta),
    do: %{"file_id" => file_id, "name" => meta.name, "sha256" => meta.sha256, "size" => meta.size}

  defp render_item(item_id, who, from, state) do
    case Reads.handle_call({:item, who, item_id}, from, state) do
      {:reply, {:ok, body}, _state} -> {:ok, 200, body}
      {:reply, error, _state} -> error
    end
  end

  # The entry a write created, rendered from the same state as its item, by
  # the renderer the reads and the feed use. Its rev is the newest of the
  # facts folded into it.
  defp render_entry(state, who, person, seq) do
    Projection.run({:entry, Resources.entry_id(seq)}, fn ->
      engine = state.store.engine
      view = Map.get(state.priority_views, person)

      with %{} = entry <- Resources.entry_for_fact(engine, person, seq, view),
           {:ok, rev} <- entry_rev(state, person, entry),
           context = %{engine: engine, store: state.store, view: view},
           row = %{rev: rev, kind: :entry, resource_id: ChangeLog.entry_resource(seq)},
           {:ok, rendered} <- FeedRenderer.render(context, who, row) do
        {:ok, Map.delete(rendered, "client_operation_id")}
      else
        {:error, _} = error -> error
        _ -> {:error, :not_found}
      end
    end)
  end

  defp entry_rev(state, person, entry) do
    entry
    |> Resources.entry_sources()
    |> Enum.reduce_while({:ok, 1}, fn source, {:ok, max} ->
      case ChangeLog.rev(state.store, person, ChangeLog.entry_resource(source)) do
        {:ok, rev} -> {:cont, {:ok, Kernel.max(rev, max)}}
        {:error, :not_found} -> {:cont, {:ok, max}}
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end

  ## Preconditions checked in the begin step

  # If-Match is compared with the ETag of the Settings this principal reads
  # now, the same value GET /v2/settings sends.
  defp precondition(state, who, _principal, {kind, _value, if_match})
       when kind in [:priority_levels, :alerts] do
    case Reads.handle_call({:settings, who}, nil, state) do
      {:reply, {:ok, %{"settings" => settings}}, _state} ->
        Projection.capture(fn ->
          Projection.run(:settings, fn ->
            if settings_match?(settings, if_match),
              do: :ok,
              else: {:error, :precondition_failed}
          end)
        end)

      {:reply, error, _state} ->
        error
    end
  end

  defp precondition(state, _who, principal, operation)
       when operation == :remove_push or elem(operation, 0) == :push do
    cond do
      principal.kind != :device -> {:error, :forbidden}
      not Map.get(state, :push_enabled, false) -> {:error, :unsupported}
      shared_push?(operation) and not Reads.shared_available?(state, principal.person) ->
        {:error, :unsupported, "features"}
      group_push?(operation) and not Map.get(state, :groups, false) ->
        {:error, :unsupported, "features"}
      true -> :ok
    end
  end

  defp precondition(_state, _who, _principal, _operation), do: :ok

  defp shared_push?({:push, _, _, _, features, _}) when is_list(features), do: "shared_messages" in features
  defp shared_push?(_operation), do: false

  defp group_push?({:push, _, _, _, features, _}) when is_list(features), do: "groups" in features
  defp group_push?(_operation), do: false

  @doc false
  def settings_match?(settings, if_match),
    do: if_match == "*" or Reads.etag(settings) in Enum.map(String.split(if_match, ","), &String.trim/1)

  ## Operations, as today's engine frames

  defp frame(engine, principal, key, {:acknowledge, item_id}) do
    with {:ok, {_person, sender, message_id}, record} <-
           RecipientItems.fetch(engine, principal.person, item_id) do
      %{revision: revision} = record

      {:ok,
       %{
         "type" => "message_open",
         "op_id" => op_id(key),
         "sender_id" => sender,
         "message_id" => message_id,
         "request_revision" => revision
       }}
    end
  end

  # The read position moves to the newest agent reply at or before the entry,
  # never backward. With none past the current position nothing changes.
  defp frame(engine, principal, key, {:read_position, item_id, entry_id}) do
    person = principal.person

    with {:ok, {_person, sender, message_id} = message_key} <-
           Resources.person_item_key(engine, person, item_id),
         {:ok, reply_seq} <- RecipientItems.read_through(engine, message_key, entry_id) do
      case reply_seq do
        nil ->
          {:ok, :unchanged}

        through ->
          {:ok,
           %{
             "type" => "conversation_read",
             "op_id" => op_id(key),
             "sender_id" => sender,
             "message_id" => message_id,
             "read_through_conversation_seq" => through
           }}
      end
    end
  end

  # The reply goes to the item's current revision in any state until Chat
  # closes, 10 minutes after the item closes (the engine refuses it after that
  # with already_closed). It stores it for the agent whether or not it is
  # listening.
  # An item sent without a session has no conversation at all: a reply there
  # is 400 unsupported (contract rulings round 13); not_found is only for an
  # item the person cannot see.
  defp frame(engine, principal, key, {:reply, item_id, text, _file_ids}) do
    with {:ok, {_person, sender, message_id}, record} <-
           RecipientItems.fetch(engine, principal.person, item_id),
         :ok <- has_conversation(record) do
      {:ok,
       %{
         "type" => "discussion",
         "op_id" => op_id(key),
         "sender_id" => sender,
         "message_id" => message_id,
         "request_revision" => record.revision,
         "text" => text,
         :client_operation_id => key
       }}
    end
  end

  # An answer goes to the engine as today's answer (or answer_no_comment)
  # frame, which keeps the first-answer-settles, stale-revision and
  # retraction rules. A settled item goes straight to the engine, so its
  # refusal is today's.
  defp frame(engine, principal, key, {:answer_files, item, revision, value, _}),
    do: frame(engine, principal, key, {:answer, item, revision, value})

  defp frame(engine, principal, key, {:answer, item_id, revision, value}) do
    with {:ok, {_person, sender, message_id}, record} <-
           RecipientItems.fetch(engine, principal.person, item_id) do
      recipient_answer_frame(record, key, sender, message_id, revision, value)
    end
  end

  defp frame(_engine, _principal, key, {:priority_levels, levels, _if_match}) do
    {:ok,
     %{
       "type" => "levels_set",
       "op_id" => op_id(key),
       "levels" => levels
     }}
  end

  defp frame(_engine, _principal, key, {:alerts, alerts, _if_match}) do
    {:ok,
     %{
       "type" => "alerts_set",
       "op_id" => op_id(key),
       "alerts" => alerts
     }}
  end

  # PUT is idempotent: the same binding at the same revision is an unchanged
  # success, so a retry after a lost response is not a stale 412.
  defp frame(engine, principal, key, {:push, token, environment, revision, _features, api_version} = operation) do
    shared? = shared_push?(operation)
    groups? = group_push?(operation)

    case Map.get(engine.push_bindings, {principal.person, principal.engine_key}) do
      %{revision: ^revision, active: true, address: address, profile_id: profile_id} = binding ->
        if address == String.downcase(token) and profile_id == "harklight-" <> environment and
             Map.get(binding, :shared_messages, false) == shared? and
             Map.get(binding, :groups, false) == groups? and
             Map.get(binding, "api_version") == api_version,
          do: {:ok, :unchanged},
          else: push_frame(key, token, environment, revision, shared?, groups?, api_version)

      _ ->
        push_frame(key, token, environment, revision, shared?, groups?, api_version)
    end
  end

  # The binding is removed at the next revision; DELETE carries none. An
  # invalidated endpoint still has a binding ID until removed.
  defp frame(engine, principal, key, :remove_push) do
    case Map.get(engine.push_bindings, {principal.person, principal.engine_key}) do
      %{revision: current, binding_id: id} when is_binary(id) ->
        {:ok,
         %{"type" => "push_remove", "op_id" => op_id(key), "revision" => current + 1}}

      _ ->
        {:ok, :unchanged}
    end
  end

  defp frame(_engine, _principal, _key, {:file, _meta, _tmp_path}), do: {:ok, :unchanged}

  defp has_conversation(record) do
    if is_binary(Map.get(record, :session_handle)), do: :ok, else: {:error, :unsupported}
  end

  defp push_frame(key, token, environment, revision, shared?, groups?, api_version) do
    frame = %{
      "type" => "push_register",
      "op_id" => op_id(key),
      "revision" => revision,
      "address_kind" => "apns_token",
      "address" => token,
      "profile_id" => "harklight-" <> environment
    }
    frame = if shared?, do: Map.put(frame, :shared_messages, true), else: frame
    frame = if is_nil(api_version), do: frame, else: Map.put(frame, :api_version, api_version)
    {:ok, if(groups?, do: Map.put(frame, :groups, true), else: frame)}
  end

  # Which answer path stored the value, so a UI/1 result and a plain-text
  # answer stay distinguishable (contract rulings round 16 addendum).
  defp answer_path({:result, _}), do: "result"
  defp answer_path({:result, _, _}), do: "result"
  defp answer_path({:comment, _}), do: "comment"
  defp answer_path({:choice, _}), do: "choice"
  defp answer_path({:choice, _, _}), do: "choice"
  defp answer_path({:groups, _}), do: "groups"

  # A choice's optional note travels beside the choice's raw value, so
  # `answer` keeps exactly the shape existing senders parse.
  defp put_answer_note(frame, {:choice, _id, note}), do: Map.put(frame, "answer_note", note)

  # The UI/1 selections the client sent with its result (features.ui1_selections).
  defp put_answer_note(frame, {:result, _result, selections}),
    do: Map.put(frame, "answer_selections", selections)

  # A grouped answer's per-group outcomes (docs/grouped-choices.md).
  defp put_answer_note(frame, {:groups_outcome, outcomes}), do: Map.put(frame, "answer_groups", outcomes)

  defp put_answer_note(frame, _value), do: frame

  defp answer_frame(key, sender, message_id, revision, answer) do
    %{
      "type" => "answer",
      "op_id" => op_id(key),
      "sender_id" => sender,
      "message_id" => message_id,
      "request_revision" => revision,
      "answer" => answer
    }
  end

  @doc false
  def recipient_answer_frame(record, key, sender, message_id, revision, value) do
    cond do
      not answerable?(record) ->
        {:ok, answer_frame(key, sender, message_id, revision, nil)}

      revision != record.revision ->
        {:error, :stale_request}

      true ->
        with {:ok, stored} <- stored_answer(record, value) do
          case stored do
            :no_comment ->
              {:ok,
               %{
                 "type" => "answer_no_comment",
                 "request_id" => message_id,
                 "request_revision" => revision
               }}

            {:answer, answer} ->
              frame =
                key
                |> answer_frame(sender, message_id, revision, answer)
                |> Map.put("answer_path", answer_path(value))

              {:ok, put_answer_note(frame, value)}

            {:answer, answer, outcomes} ->
              frame =
                key
                |> answer_frame(sender, message_id, revision, answer)
                |> Map.put("answer_path", answer_path(value))

              {:ok, put_answer_note(frame, {:groups_outcome, outcomes})}
          end
        end
    end
  end

  # An item is answerable while it has no terminal state, exactly today's
  # engine rule, FYIs included (contract rulings round 10). A settled item
  # goes to the engine, so its refusal is today's.
  defp answerable?(record), do: is_nil(record.terminal)

  # The value today's answer stores: a choice stores its action's value, a
  # comment its text, a UI/1 result the result object.
  defp stored_answer(_record, :no_comment), do: {:ok, :no_comment}
  defp stored_answer(_record, {:comment, text}), do: {:ok, {:answer, text}}

  defp stored_answer(record, {:groups, _} = value) do
    case ChoiceGroups.answer(record.message, value) do
      {:ok, raw, outcomes} -> {:ok, {:answer, raw, outcomes}}
      error -> error
    end
  end

  defp stored_answer(record, {:choice, id}) do
    case Map.get(record.message, "answer_ui") do
      %{"schema" => "attention-client.actions/1", "actions" => actions} when is_list(actions) ->
        case Enum.find(actions, &(is_map(&1) and &1["id"] == id and &1["kind"] == "value")) do
          %{} = action -> {:ok, {:answer, Map.get(action, "value")}}
          nil -> {:error, :invalid_field, "choice"}
        end

      _ ->
        {:error, :invalid_field, "choice"}
    end
  end

  # A note goes with a listed choice only: not with Seen, not on UI/1.
  defp stored_answer(record, {:choice, id, _note}) do
    with {:ok, stored} <- stored_answer(record, {:choice, id}) do
      if Message.note_choice?(record.message, id),
        do: {:ok, stored},
        else: {:error, :invalid_field, "comment"}
    end
  end

  defp stored_answer(record, {:result, result, _selections}),
    do: stored_answer(record, {:result, result})

  defp stored_answer(record, {:result, result}) do
    case Map.get(record.message, "answer_ui") do
      %{"schema" => "attention-client.ui/1"} -> {:ok, {:answer, result}}
      _ -> {:error, :invalid_field, "result"}
    end
  end

  # The staged files a reply names, resolved for its person.
  defp staged_files(state, principal, {:answer_files, item, _revision, _value, ids}),
    do: staged_files(state, principal, {:reply, item, nil, ids})

  defp staged_files(state, principal, {:reply, _item_id, _text, file_ids}) do
    Enum.reduce_while(file_ids, {:ok, []}, fn file_id, {:ok, acc} ->
      case Uploads.fetch(state.store, principal.person, file_id) do
        {:ok, staged} -> {:cont, {:ok, [staged | acc]}}
        {:error, :not_found} -> {:halt, {:error, :invalid_field, "file_ids"}}
        {:error, :disabled} -> {:halt, {:error, :not_found}}
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
    |> case do
      {:ok, staged} ->
        staged = Enum.reverse(staged)

        # One name per reply, as today's engine requires; a duplicate is the
        # client's to fix, never a retry.
        if length(Enum.uniq_by(staged, & &1.name)) == length(staged),
          do: {:ok, staged},
          else: {:error, :invalid_field, "file_ids"}

      error ->
        error
    end
  end

  defp staged_files(_state, _principal, _operation), do: {:ok, []}

  defp staging_dir(state) do
    case Uploads.dir(state.store) do
      {:ok, dir} -> {:ok, dir}
      {:error, :disabled} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  # A PUT or DELETE may come without a key; the engine still needs an op_id.
  defp op_id(key) when is_binary(key), do: key
  defp op_id(nil), do: Ecto.UUID.generate()

  ## Principals
  #
  # The engine key a write is applied as: the device's key, or for a browser
  # session a browser-recipient key derived from the session, so the same
  # session always acts as the same recipient.

  @doc "The key a principal's own writes are recorded under."
  def actor_key(engine, who) do
    with {:ok, %{engine_key: key}} <- principal(engine, who), do: {:ok, key}
  end

  defp principal(engine, %{kind: :browser, person: person, key: owner_key} = who)
       when is_binary(person) do
    pinned = Map.get(who, :owner_revision)
    session = to_string(Map.get(who, :session_id))

    case Engine.owner_revision(engine, person, owner_key) do
      {:ok, ^pinned} when session != "" ->
        {:ok,
         %{
           person: person,
           kind: :browser,
           engine_key: browser_actor_key(person, session)
         }}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp principal(engine, %{kind: :device, key: key}), do: principal(engine, key)

  defp principal(engine, key) when is_binary(key) do
    case Resources.principal(engine, key) do
      {:ok, %{kind: :device, person: person}} ->
        {:ok, %{person: person, kind: :device, engine_key: key}}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp principal(_engine, _who), do: {:error, :unauthorized}

  @doc false
  def browser_actor_key(person, session) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, "client_api_v2:" <> session)

    recipient = Ecto.UUID.load!(<<a::48, 4::4, b::12, 2::2, c::62>>)
    BrowserRecipient.key(person, session, recipient)
  end

  ## HTTP helpers

  def required_key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [key] ->
        if Idempotency.valid_key?(key),
          do: {:ok, key},
          else: {:error, "invalid_field", "Idempotency-Key"}

      _ ->
        {:error, "invalid_field", "Idempotency-Key"}
    end
  end

  def optional_key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [] -> {:ok, nil}
      _ -> required_key(conn)
    end
  end

  defp string_member(body, name) do
    case Map.get(body, name) do
      value when is_binary(value) -> {:ok, value}
      _ -> {:error, "invalid_field", name}
    end
  end

  @doc false
  def request_revision(body) do
    case Map.get(body, "request_revision") do
      n when is_integer(n) and n >= 1 -> {:ok, n}
      _ -> {:error, "invalid_field", "request_revision"}
    end
  end

  # At most one of choice, comment and result, counted by presence; none is no
  # comment. A result is any JSON value, null included, stored unchanged
  # (contract rulings round 16). A UI/1 result may carry `selections`, an
  # array of objects stored unchanged (features.ui1_selections).
  @doc false
  def answer_value(%{"selections" => selections} = body) do
    with true <- is_list(selections) and Enum.all?(selections, &is_map/1),
         {:ok, {:result, result}} <- answer_value(Map.delete(body, "selections")) do
      {:ok, {:result, result, selections}}
    else
      {:error, _, _} = error -> error
      _ -> {:error, "invalid_field", "selections"}
    end
  end

  def answer_value(%{"groups" => groups} = body) do
    if Enum.any?(["choice", "comment", "result"], &Map.has_key?(body, &1)),
      do: {:error, "invalid_field", "groups"},
      else: ChoiceGroups.parse(groups)
  end

  def answer_value(body) do
    case Map.take(body, ["choice", "comment", "result"]) |> Map.to_list() |> Enum.sort() do
      [] ->
        {:ok, :no_comment}

      # A choice with a note (features.choice_notes). An empty note is no note.
      [{"choice", id}, {"comment", ""}] when is_binary(id) and id != "" ->
        {:ok, {:choice, id}}

      [{"choice", id}, {"comment", note}] when is_binary(id) and id != "" and is_binary(note) ->
        {:ok, {:choice, id, note}}

      [{"choice", _}, {"comment", note}] when is_binary(note) ->
        {:error, "invalid_field", "choice"}

      [{"choice", _}, {"comment", _}] ->
        {:error, "invalid_field", "comment"}

      [{"choice", id}] when is_binary(id) and id != "" ->
        {:ok, {:choice, id}}

      [{"comment", text}] when is_binary(text) ->
        {:ok, {:comment, text}}

      [{"result", result}] ->
        {:ok, {:result, result}}

      [{name, _}] ->
        {:error, "invalid_field", name}

      _ ->
        {:error, "invalid_field", nil}
    end
  end

  # Content-Disposition: attachment; filename*=UTF-8''<percent-encoded name>
  # (RFC 6266, RFC 5987).
  defp file_name(conn) do
    with [value | _] <- get_req_header(conn, "content-disposition"),
         [_, encoded] <- Regex.run(~r/filename\*\s*=\s*UTF-8''([^;\s]+)/i, value),
         name when is_binary(name) <- percent_decode(encoded),
         true <- name != "" and String.valid?(name) and ConversationFiles.valid_name?(name) do
      {:ok, name}
    else
      _ -> {:error, "invalid_field", "name"}
    end
  end

  defp percent_decode(encoded) do
    URI.decode(encoded)
  rescue
    ArgumentError -> nil
  end

  defp content_length(conn) do
    with [value] <- get_req_header(conn, "content-length"),
         {n, ""} when n >= 0 <- Integer.parse(value) do
      {:ok, n}
    else
      _ -> {:error, "invalid_field", "Content-Length"}
    end
  end

  defp content_type(conn) do
    case get_req_header(conn, "content-type") do
      [value | _] when value != "" -> value
      _ -> "application/octet-stream"
    end
  end

  defp within_cap(_length, :none), do: :ok
  defp within_cap(length, cap) when is_integer(cap) and length <= cap, do: :ok
  defp within_cap(_length, _cap), do: {:error, "payload_too_large", nil}

  # Streams the body to `tmp`, hashing it, and checks it is exactly
  # Content-Length bytes and within the upload cap.
  defp receive_file(conn, tmp, length, cap) do
    case File.open(tmp, [:write, :binary, :exclusive]) do
      {:ok, io} ->
        try do
          receive_chunks(conn, io, :crypto.hash_init(:sha256), 0, length, cap)
        after
          File.close(io)
        end

      _ ->
        {:error, "storage_unavailable", nil, conn}
    end
  end

  defp receive_chunks(conn, io, hash, size, length, cap) do
    case read_body(conn, length: 1_000_000, read_length: 1_000_000) do
      {status, data, conn} when status in [:ok, :more] ->
        size = size + byte_size(data)

        cond do
          is_integer(cap) and size > cap ->
            {:error, "payload_too_large", nil, conn}

          size > length ->
            {:error, "invalid_field", "Content-Length", conn}

          IO.binwrite(io, data) != :ok ->
            {:error, "storage_unavailable", nil, conn}

          status == :more ->
            receive_chunks(conn, io, :crypto.hash_update(hash, data), size, length, cap)

          size != length ->
            {:error, "invalid_field", "Content-Length", conn}

          true ->
            digest = hash |> :crypto.hash_update(data) |> :crypto.hash_final()
            {:ok, size, Base.encode16(digest, case: :lower), conn}
        end

      {:error, _} ->
        {:error, "invalid_field", nil, conn}
    end
  end

  @focus_screens ~w(inbox fyi message chat settings signed_out not_in_front)

  # Today's focus_report shape rules (focus spec r6 V2), with item_id for the
  # pair and visible_entry_id for visible_event_id.
  defp focus_report(body, browser?) do
    screen = body["screen"]
    pair? = screen in ["message", "chat"]
    fields = ~w(screen item_id visible_entry_id ttl_s)
    fields = if browser?, do: ["device_name" | fields], else: fields

    cond do
      member = Enum.find(Map.keys(body), &(&1 not in fields)) ->
        {:error, "invalid_field", member}

      screen not in @focus_screens ->
        {:error, "invalid_field", "screen"}

      pair? and not (is_binary(body["item_id"]) and body["item_id"] != "") ->
        {:error, "invalid_field", "item_id"}

      not pair? and Map.has_key?(body, "item_id") ->
        {:error, "invalid_field", "item_id"}

      Map.has_key?(body, "visible_entry_id") and
          not (screen == "chat" and is_binary(body["visible_entry_id"])) ->
        {:error, "invalid_field", "visible_entry_id"}

      not (is_integer(body["ttl_s"]) and body["ttl_s"] in 1..3600) ->
        {:error, "invalid_field", "ttl_s"}

      browser? and (screen != "signed_out" or Map.has_key?(body, "device_name")) and
          not focus_device_name?(body["device_name"]) ->
        {:error, "invalid_field", "device_name"}

      true ->
        {:ok, body}
    end
  end

  defp focus_device_name?(name),
    do: is_binary(name) and byte_size(name) in 1..128 and String.trim(name) != ""

  defp focus_reporter(%{kind: :browser} = who, _principal, report) do
    browser = %{owner: who.key, revision: who.owner_revision, name: report["device_name"]}
    {Focus.recipient_key(who), browser}
  end

  defp focus_reporter(_who, principal, _report), do: {principal.engine_key, nil}

  # The report in today's identifiers, which the origin focus APIs read.
  defp reported_focus(engine, person, report) do
    base = %{"screen" => report["screen"]}

    case report["item_id"] do
      nil ->
        {:ok, base}

      item_id ->
        with {:ok, {_person, sender, message_id} = message_key} <-
               item_or_invalid(engine, person, item_id),
             {:ok, visible} <- visible_event(engine, person, message_key, report) do
          base
          |> Map.merge(%{"sender_id" => sender, "message_id" => message_id})
          |> then(&if(visible, do: Map.put(&1, "visible_event_id", visible), else: &1))
          |> then(&{:ok, &1})
        end
    end
  end

  defp item_or_invalid(engine, person, item_id) do
    case Resources.person_item_key(engine, person, item_id) do
      {:ok, key} -> {:ok, key}
      _ -> {:error, :invalid_field, "item_id"}
    end
  end

  defp visible_event(engine, person, message_key, %{"visible_entry_id" => entry_id}) do
    with {:ok, seq} <- Resources.entry_seq(entry_id),
         %{key: ^message_key, payload: %{"event_id" => event_id}} when is_binary(event_id) <-
           AttentionServer.ParkedChats.event(engine, {person, seq}) do
      {:ok, event_id}
    else
      _ -> {:error, :invalid_field, "visible_entry_id"}
    end
  end

  defp visible_event(_engine, _person, _message_key, _report), do: {:ok, nil}

  defp position(state, person) do
    case ChangeLog.head(state.store, person) do
      {:ok, head} -> {:ok, head}
      {:error, :disabled} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp if_match(conn) do
    case get_req_header(conn, "if-match") do
      [value | _] when value != "" -> {:ok, Enum.join(get_req_header(conn, "if-match"), ",")}
      _ -> {:error, "invalid_field", "If-Match"}
    end
  end

  defp list_member(body, name) do
    case Map.get(body, name) do
      value when is_list(value) -> {:ok, value}
      _ -> {:error, "invalid_field", name}
    end
  end

  defp environment(body) do
    case Map.get(body, "environment") do
      value when value in ["production", "sandbox"] -> {:ok, value}
      _ -> {:error, "invalid_field", "environment"}
    end
  end

  defp push_revision(body) do
    case Map.get(body, "revision") do
      n when is_integer(n) and n >= 1 -> {:ok, n}
      _ -> {:error, "invalid_field", "revision"}
    end
  end

  def device_only(%{kind: :device}), do: :ok
  def device_only(_principal), do: {:error, "forbidden", nil}

  defp file_ids(body) do
    case Map.get(body, "file_ids", []) do
      ids when is_list(ids) ->
        if Enum.all?(ids, &(is_binary(&1) and &1 != "")),
          do: {:ok, ids},
          else: {:error, "invalid_field", "file_ids"}

      _ ->
        {:error, "invalid_field", "file_ids"}
    end
  end

  @doc false
  def json_body(conn) do
    case read_body(conn, length: @max_body_bytes) do
      {:ok, "", conn} ->
        {:ok, AttentionServer.ApiVersions.request(conn, %{}), conn}

      {:ok, raw, conn} ->
        case JSON.decode_line(raw <> "\n") do
          {:ok, body} when is_map(body) and not is_struct(body) ->
            {:ok, AttentionServer.ApiVersions.request(conn, body), conn}

          _ ->
            {:error, "invalid_field", nil, conn}
        end

      {:more, _partial, conn} ->
        {:error, "payload_too_large", nil, conn}

      {:error, _} ->
        {:error, "invalid_field", nil}
    end
  end

  def only_members(body, allowed) do
    case Enum.find(Map.keys(body), &(&1 not in allowed)) do
      nil -> :ok
      member -> {:error, "invalid_field", member}
    end
  end

  def respond(conn, {:ok, status, {:encoded_json, body}, true}),
    do: conn |> replayed(true) |> Errors.send_stored_json(status, body)

  def respond(conn, {:ok, status, {:encoded_json_ref, ref}, replayed?}) do
    case Projection.capture(fn ->
           conn |> replayed(replayed?) |> Errors.send_stored_json_ref(status, ref)
         end) do
      {:error, %Projection{} = fault} -> Errors.projection_error(conn, fault)
      response -> response
    end
  end

  def respond(conn, {:ok, status, body, replayed?}),
    do: conn |> replayed(replayed?) |> Errors.send_json(status, body)

  def respond(conn, {:error, %Projection{} = fault}), do: Errors.projection_error(conn, fault)

  def respond(conn, {:error, {token, details}, field, replayed?}) when is_map(details),
    do: conn |> replayed(replayed?) |> Errors.send_error(token, field: field, details: details)

  def respond(conn, {:error, token, field, replayed?}),
    do: conn |> replayed(replayed?) |> Errors.send_error(token, field: field)

  defp replayed(conn, true), do: put_resp_header(conn, "idempotent-replayed", "true")
  defp replayed(conn, false), do: conn
end
