defmodule AttentionServer.ClientAPI.Importance do
  @moduledoc """
  The Not pressing and Buried marks and the opened report
  (docs/client-api-v2.md, "Importance feedback"). A person whose switch is off
  gets an unknown route's answer.
  """

  @behaviour AttentionServer.ClientAPI.Routes

  alias AttentionServer.{ChangeLog, Engine, ImportanceFeedback, Message, Relay, Store}
  alias AttentionServer.ClientAPI.{Context, Errors, Reads, SharedCapability, Writes}
  alias AttentionServer.Repository.RecipientItems

  @marks %{"not_pressing" => "not_pressing", "buried" => "buried", "none" => nil}

  @impl true
  def routes do
    [
      {"POST", ["items", :item_id, "importance-mark"], :post_mark},
      {"POST", ["items", :item_id, "opened"], :post_opened}
    ]
  end

  @doc false
  def post_mark(conn, %Context{} = ctx) do
    with true <- call(ctx.relay, {:offered, ctx.principal}),
         {:ok, body, conn} <- Writes.json_body(conn),
         :ok <- Writes.only_members(body, ~w(mark request_revision context)),
         {:ok, mark} <- mark(body),
         {:ok, revision} <- Writes.request_revision(body),
         {:ok, context} <- context(body) do
      request = {:mark, ctx.principal, ctx.params.item_id, mark, revision, context}

      # A commit's ranks are stored as its Relay step ends, so the item and its
      # new place are read in the next step.
      with :ok <- call(ctx.relay, request),
           {:ok, body} <-
             GenServer.call(
               ctx.relay,
               {:client_api, Reads, {:item, ctx.principal, ctx.params.item_id}},
               :infinity
             ) do
        Errors.send_json(conn, 200, body)
      else
        error -> Writes.respond(conn, refusal(error))
      end
    else
      error -> refuse(conn, error)
    end
  end

  @doc false
  def post_opened(conn, %Context{} = ctx) do
    with true <- call(ctx.relay, {:offered, ctx.principal}),
         {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, body, conn} <- Writes.json_body(conn),
         :ok <- Writes.only_members(body, ~w(request_revision context)),
         {:ok, revision} <- Writes.request_revision(body),
         {:ok, context} <- context(body) do
      case call(
             ctx.relay,
             {:opened, ctx.principal, ctx.params.item_id, revision, context, capability}
           ) do
        {:ok, rev} -> Errors.send_json(conn, 200, %{"rev" => rev})
        error -> Writes.respond(conn, refusal(error))
      end
    else
      error -> refuse(conn, error)
    end
  end

  defp refuse(conn, false), do: Errors.send_error(conn, "not_found")

  defp refuse(_conn, {:error, token, field, conn}),
    do: Errors.send_error(conn, token, field: field)

  defp refuse(conn, {:error, token, field}), do: Errors.send_error(conn, token, field: field)

  defp refusal({:error, token, field}), do: {:error, to_string(token), field, false}
  defp refusal({:error, token}) when is_atom(token), do: {:error, to_string(token), nil, false}
  defp refusal({:error, _projection} = fault), do: fault

  defp mark(body) do
    case Map.fetch(@marks, body["mark"]) do
      {:ok, mark} -> {:ok, mark}
      :error -> {:error, "invalid_field", "mark"}
    end
  end

  # Only the contract's members and types, so no text can reach the trace.
  defp context(%{"context" => %{"via" => via} = context}) do
    place = Map.delete(context, "via")

    valid? =
      if via == "list",
        do: Enum.all?(place, &list_member?/1),
        else: via in ~w(notification agent other) and place == %{}

    if valid?, do: {:ok, context}, else: {:error, "invalid_field", "context"}
  end

  defp context(_body), do: {:error, "invalid_field", "context"}

  defp list_member?({"order", order}), do: order in ~w(priority posted)
  defp list_member?({"position", position}), do: is_integer(position) and position >= 1
  defp list_member?({"waiting_above", count}), do: is_integer(count) and count >= 0
  defp list_member?(_member), do: false

  defp call(relay, request),
    do: GenServer.call(relay, {:client_api, __MODULE__, request}, :infinity)

  ## Inside the relay

  def handle_call({:offered, who}, _from, state) do
    offered? =
      case Reads.client_principal(state.store.engine, who) do
        {:ok, principal} -> ImportanceFeedback.offered?(state, principal)
        _ -> false
      end

    {:reply, offered?, state}
  end

  def handle_call({:mark, who, item, mark, revision, context}, _from, state) do
    with {:ok, %{person: person}} <- person(state, who),
         {:ok, actor} <- Writes.actor_key(state.store.engine, who),
         :ok <- ordinary(item),
         {:ok, key, record} <- RecipientItems.fetch(state.store.engine, person, item),
         :ok <- markable(record, revision) do
      case ImportanceFeedback.mark(record) do
        ^mark -> {:reply, :ok, state}
        current -> set_mark(state, {person, actor}, key, current, mark, context)
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:opened, who, item, revision, context, capability}, _from, state) do
    with {:ok, %{person: person}} <- person(state, who),
         {:ok, row} <- opened_row(state, person, item, revision, context, capability),
         {:ok, rev} <- ChangeLog.head(state.store, person),
         :ok <- ImportanceFeedback.append(state.store.db, [row]) do
      {:reply, {:ok, rev}, state}
    else
      {:error, token} when token in [:not_found, :unauthorized, :account_paused] ->
        {:reply, {:error, token}, state}

      {:error, _, _} = error ->
        {:reply, error, state}

      _ ->
        {:reply, {:error, :storage_unavailable}, state}
    end
  end

  # The switch is read again here: it can change after the route answered.
  defp person(state, who) do
    with {:ok, principal} <- Reads.client_principal(state.store.engine, who) do
      cond do
        not ImportanceFeedback.offered?(state, principal) ->
          {:error, :not_found}

        Engine.delivery_stopped?(state.store.engine, principal.person) ->
          {:error, :account_paused}

        true ->
          {:ok, principal}
      end
    end
  end

  defp ordinary("shared_" <> _), do: {:error, :unsupported}
  defp ordinary(_item), do: :ok

  defp markable(record, revision) do
    cond do
      Message.progress_message?(record.message) -> {:error, :unsupported}
      not is_nil(record.terminal) -> {:error, :already_closed}
      Map.get(record, :revision, 1) != revision -> {:error, :stale_request, "request_revision"}
      true -> :ok
    end
  end

  defp set_mark(state, {person, actor}, key, current, mark, context) do
    event = if mark, do: %{event: mark}, else: %{event: "undo", undone: current}

    row = ImportanceFeedback.row(state, key, event.event, Map.put(event, :context, context))
    next = ImportanceFeedback.put_mark(state.store.engine, key, mark)
    audit = %{person: person, actor: actor, action: "importance_mark", importance_trace: [row]}

    case Store.commit(state.store, next, audit) do
      {:ok, store} -> {:reply, :ok, Relay.reapply_marks(%{state | store: store}, person)}
      {:error, _reason, _store} -> {:reply, {:error, :storage_unavailable}, state}
    end
  end

  defp opened_row(state, person, "shared_" <> _ = item, revision, context, capability) do
    with true <- capability.shared? and SharedCapability.readable?(state, person, capability),
         {:ok, record} <- ImportanceFeedback.shared_item(state.store.engine, person, item),
         true <- SharedCapability.visible?(record, capability) do
      if record.revision == revision,
        do:
          {:ok,
           ImportanceFeedback.shared_row(state, person, record, "opened", %{context: context})},
        else: {:error, :stale_request, "request_revision"}
    else
      _ -> {:error, :not_found}
    end
  end

  defp opened_row(state, person, item, revision, context, _capability) do
    with {:ok, key, record} <- RecipientItems.fetch(state.store.engine, person, item) do
      if Map.get(record, :revision, 1) == revision,
        do: {:ok, ImportanceFeedback.row(state, key, "opened", %{context: context})},
        else: {:error, :stale_request, "request_revision"}
    end
  end
end
