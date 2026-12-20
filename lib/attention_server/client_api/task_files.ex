defmodule AttentionServer.ClientAPI.TaskFiles do
  @moduledoc "Task files resolve through an authorized anchor; thread IDs grant no access."
  @behaviour AttentionServer.ClientAPI.Routes
  alias AttentionServer.{Engine, FeatureFlags, Placement, Relay, SharedMessages}
  alias AttentionServer.Repository.AgentItems

  alias AttentionServer.ClientAPI.{
    AgentResources,
    Errors,
    Projection,
    Idempotency,
    Reads,
    Resources,
    SharedAttachments,
    SharedCapability,
    Writes
  }

  def routes,
    do: [
      {"GET", ["agent", "messages", :item_id, "files"], :list},
      {"POST", ["agent", "messages", :item_id, "files"], :save}
    ]

  def list(conn, ctx) do
    with {:ok, capability} <- SharedCapability.parse(conn) do
      Reads.respond(conn, call(ctx, {:list, ctx.params.item_id, capability}))
    else
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
    end
  end

  def save(conn, ctx) do
    with {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, key} <- Writes.required_key(conn),
         {:ok, body, conn} <- Writes.json_body(conn),
         :ok <- Writes.only_members(body, ["file_ids"]),
         :ok <- SharedAttachments.validate_ids(body["file_ids"]) do
      digest = Idempotency.digest(conn.method, conn.path_info, body)
      request = {ctx.params.item_id, capability, key, digest, body["file_ids"]}

      result =
        case call(ctx, {:prepare, request}) do
          {:ok, dir, files} ->
            SharedAttachments.stage_and_apply(
              dir,
              files,
              &call(ctx, {:save, request, &1}),
              &SharedAttachments.uncommitted/2
            )

          other ->
            other
        end

      result =
        case result do
          {:error, {:storage_quota_exceeded, details}} ->
            {:error, {"storage_quota_exceeded", details}, nil, false}

          {:error, token} when is_atom(token) or is_binary(token) ->
            {:error, to_string(token), nil, false}

          {:error, token, field} ->
            {:error, to_string(token), field, false}

          other ->
            other
        end

      Writes.respond(conn, result)
    else
      {:error, token, field, response} -> Errors.send_error(response, token, field: field)
      {:error, token, field} -> Errors.send_error(conn, to_string(token), field: field)
    end
  end

  defp call(%{principal: %{kind: :device} = who, relay: relay}, request),
    do: GenServer.call(relay, {:client_api, __MODULE__, {who, request}}, :infinity)

  defp call(_, _), do: {:error, :forbidden}

  def handle_call({%{person: person, key: actor}, request}, _from, state) do
    result =
      with true <- enabled?(state) || {:error, :not_found},
           {:ok, %{person: ^person, kind: :device}} <- Engine.principal(state.store.engine, actor),
           false <- Engine.delivery_stopped?(state.store.engine, person) do
        execute(state, {person, actor}, request)
      else
        true -> {:error, :account_paused}
        {:error, _} = error -> error
        _ -> {:error, :unauthorized}
      end

    case result do
      {:committed, reply, next} -> {:reply, reply, next}
      reply -> {:reply, reply, state}
    end
  end

  defp enabled?(state) do
    {flags, _} = FeatureFlags.read(state.feature_flags_path, true)
    available?(state.store, flags)
  end

  def available?(%{mode: :keyed, change_log: true}, flags),
    do: Application.get_env(:attention_server, :task_files, false) or flags["task_files"] == true

  def available?(_, _), do: false

  defp execute(state, scope, {:list, item, capability}) do
    Projection.capture(fn ->
      with {:ok, anchor} <- anchor(state, scope, item, capability) do
        files =
          candidates(state, scope, anchor, capability)
          |> Enum.flat_map(&files(state, scope, &1))
          |> Enum.uniq_by(& &1["file_id"])

        {:ok, %{"files" => files}}
      end
    end)
  end

  defp execute(state, {person, actor} = scope, {:prepare, {item, capability, key, digest, ids}}) do
    with {:ok, {field, address, record}} <- anchor(state, scope, item, capability),
         :ok <- writable(state, field, record, person) do
      case Idempotency.lookup(state.store, Idempotency.agent_scope(person, actor), key) do
        {:ok, nil} ->
          sender = if field == :messages, do: elem(address, 1), else: record.sender_id
          message = if field == :messages, do: elem(address, 2), else: record.id

          attrs = %{
            message_id: message,
            sender: sender,
            revision: record.revision,
            op_id: key,
            now: state.clock.(),
            kind: "agent"
          }

          case SharedAttachments.prepare(state.store, scope, ids, attrs) do
            {:ok, files} -> {:ok, state.store.upload_dir, files}
            error -> error
          end

        {:ok, %{digest: ^digest, body: body, status: status}} ->
          {:ok, status, body, true}

        {:ok, %{}} ->
          {:error, :idempotency_conflict}

        error ->
          error
      end
    end
  end

  defp execute(
         state,
         {person, actor} = scope,
         {:save, {item, capability, key, digest, _}, staged}
       ) do
    # Reauthorize and check replay before any commit; every early failure is
    # explicit non-commit for the connection's newly published objects.
    prepared =
      with {:ok, {field, address, record}} <- anchor(state, scope, item, capability),
           :ok <- writable(state, field, record, person),
           {:ok, receipt} <-
             Idempotency.lookup(state.store, Idempotency.agent_scope(person, actor), key) do
        case receipt do
          nil -> {:new, field, address, record}
          %{digest: ^digest, body: body, status: status} -> {:ok, status, body, true}
          %{} -> {:error, :idempotency_conflict}
        end
      end

    case prepared do
      {:new, field, address, record} ->
        refs =
          SharedAttachments.references(staged)
          |> Enum.map(fn ref ->
            if field == :messages,
              do: Map.put(ref, "file_id", "fu" <> ref["upload_id"]),
              else: ref
          end)

        updated = Map.put(record, :task_files, Map.get(record, :task_files, []) ++ refs)

        next =
          Engine.put_row(
            %{state.store.engine | touched_keys: MapSet.new()},
            field,
            address,
            updated
          )

        body = %{"files" => SharedAttachments.wire(refs)}

        audit = %{
          person: person,
          actor: actor,
          action: "task_files_save",
          task_file_receipt: {Idempotency.agent_scope(person, actor), key, digest, body}
        }

        case SharedAttachments.commit(state.store, next, audit, staged) do
          {:ok, store} ->
            {:committed, {:ok, 200, body, false},
             Relay.refresh_shared_upload_index(%{state | store: store})}

          {:error, {:storage_quota_exceeded, _} = reason, _} ->
            SharedAttachments.not_committed({:error, reason}, staged)

          _ ->
            {:error, :storage_unavailable}
        end

      reply ->
        SharedAttachments.not_committed(reply, staged)
    end
  end

  defp anchor(state, {person, actor}, "shared_" <> _ = item, capability) do
    with true <- SharedCapability.readable?(state, person, capability),
         %{sender_person: ^person, sender_key: ^actor} = record <-
           state.store.engine.shared_messages[item],
         true <- SharedCapability.visible?(record, capability) do
      {:ok, {:shared_messages, item, record}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp anchor(state, scope, item, _capability) do
    with {:ok, key, record} <- AgentItems.owned_item(state.store.engine, scope, item),
         do: {:ok, {:messages, key, record}}
  end

  defp writable(state, :shared_messages, record, person) do
    if not Map.has_key?(record, :sender_frozen_revision) and
         MapSet.member?(
           SharedMessages.organizations(state.store.engine, person),
           record.organization_id
         ), do: :ok, else: {:error, :not_found}
  end

  defp writable(_, _, _, _), do: :ok

  # This is the replaceable task resolver. Filter authority before grouping.
  defp candidates(state, scope, anchor, capability) do
    case thread(state, anchor) do
      nil ->
        [anchor]

      thread ->
        ordinary =
          for {key, record} <- state.store.engine.messages,
              AgentItems.owned_record(state.store.engine, scope, key) != {:error, :not_found},
              do: {:messages, key, record}

        shared =
          for {id, _} <- state.store.engine.shared_messages,
              {:ok, entry} <- [anchor(state, scope, id, capability)],
              do: entry

        (ordinary ++ shared)
        |> Enum.filter(&(thread(state, &1) == thread))
        |> Enum.sort_by(&elem(&1, 1))
    end
  end

  defp thread(state, {:messages, key, record}) do
    case Placement.thread(state.store.engine, key, record) do
      nil -> nil
      value -> {record.message["sender_id"], value}
    end
  end

  defp thread(_, {:shared_messages, _, record}) do
    case record.message["thread"] do
      nil -> nil
      value -> {record.sender_id, value}
    end
  end

  defp files(state, _scope, {:messages, key, record}) do
    revisions =
      for n <- 1..AttentionServer.Mementos.agent_revision(record),
          {:ok, snapshot} <- [AgentResources.revision(state, key, n)],
          file <- snapshot["files"],
          do: file

    entries =
      case AgentResources.raw_entries(state, {elem(key, 0), record.origin}, key) do
        {:ok, entries} -> Enum.flat_map(entries, &Map.get(&1, "files", []))
        _ -> []
      end

    revisions ++ entries ++ SharedAttachments.wire(Map.get(record, :task_files, []))
  end

  defp files(state, _scope, {:shared_messages, _, record}) do
    high = Map.get(record, :sender_frozen_revision, record.revision)
    cutoff = Map.get(record, :sender_frozen_entry_high)
    revisions = for n <- 1..high, file <- SharedAttachments.from_revision(record, n), do: file

    entries =
      for {_, entry} <- state.store.engine.shared_entries,
          entry.shared_id == record.id,
          entry.request_revision <= high,
          is_nil(cutoff) or entry.position <= cutoff,
          file <- Map.get(entry, :files, []),
          do: file

    SharedAttachments.wire(revisions ++ entries ++ Map.get(record, :task_files, []))
  end
end
