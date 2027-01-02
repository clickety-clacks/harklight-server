defmodule AttentionServer.AgentAPI.Feed do
  @moduledoc false

  @behaviour AttentionServer.ClientAPI.Routes

  import Plug.Conn

  alias AttentionServer.AgentAPI.{FeedActivity, FeedStep, Owners}
  alias AttentionServer.ClientAPI.{Errors, Feed, FeedStream, SharedCapability}
  alias AttentionServer.Message

  @impl true
  def routes,
    do: [
      {"GET", ["agent", "changes"], :changes, stream: true},
      {"POST", ["agent", "changes"], :declared_changes, stream: true}
    ]

  # The account-wide feed for a reader that declares its owners in the body.
  def declared_changes(conn, %{principal: %{kind: :device}} = ctx) do
    case Owners.parse(conn) do
      {:ok, owners, conn} ->
        if get_req_header(conn, "harklight-ack2") == ["observe"] do
          case listening_sessions(conn.assigns[:declared_body]) do
            {:ok, sessions} ->
              ctx = %{ctx | params: Map.put(ctx.params, :listening_sessions, sessions)}
              changes(conn, ctx, nil)

            {:error, field} -> Errors.send_error(conn, "invalid_field", field: field)
          end
        else
          changes(conn, ctx, owners)
        end
      {:error, field} -> Errors.send_error(conn, "invalid_field", field: field)
    end
  end

  def declared_changes(conn, _ctx), do: Errors.send_error(conn, "forbidden")

  def changes(conn, ctx), do: changes(conn, ctx, nil)

  defp changes(conn, %{principal: %{kind: :device}} = ctx, owners) do
    conn = fetch_query_params(conn)

    with {:ok, shared} <- SharedCapability.parse(conn),
         {:ok, cursor} <- Feed.cursor(conn),
         {:ok, limit} <- Feed.limit(conn.query_params["limit"]),
         {:ok, session} <- session(conn.query_params["session"]),
         {:ok, focus} <- focus_opt_in(conn.query_params["focus"]),
         {:ok, ack2} <- capability(conn, is_nil(owners)) do
      ctx = %{
        ctx
        | params:
            Map.merge(ctx.params, %{
              session: session,
              ack2: ack2,
              listening_sessions: Map.get(ctx.params, :listening_sessions, []),
              shared_capability: shared,
              focus: focus,
              owners: owners
            })
      }

      if Feed.event_stream?(conn) do
        stream_ctx = %{ctx | params: Map.put(ctx.params, :stream, true)}
        FeedStream.serve(conn, stream_ctx, cursor, FeedStep)
      else
        batch(conn, ctx, cursor, limit)
      end
    else
      {:error, "invalid_field", field} -> Errors.send_error(conn, "invalid_field", field: field)
      {:error, field} -> Errors.send_error(conn, "invalid_field", field: field)
    end
  end

  defp changes(conn, _ctx, _owners), do: Errors.send_error(conn, "forbidden")

  defp batch(conn, ctx, cursor, limit) do
    case FeedStep.read(ctx, cursor, limit) do
      {:ok, changes, more, position} ->
        conn =
          conn |> echo_capability(ctx.params.ack2) |> Feed.send_batch(changes, more, position)

        FeedActivity.observe(ctx, :batch)

        conn

      {:error, reason} ->
        Feed.send_read_error(conn, reason)
    end
  end

  # Observation may advertise only the sessions the integration can deliver.
  defp listening_sessions(%{"listening_sessions" => sessions}) when is_list(sessions) do
    if Enum.all?(sessions, &Message.uuid_v4?/1),
      do: {:ok, Enum.uniq(sessions)},
      else: {:error, "listening_sessions"}
  end

  defp listening_sessions(_), do: {:error, "listening_sessions"}

  @doc false
  def session(nil), do: {:ok, nil}

  def session(value) do
    if Message.uuid_v4?(value), do: {:ok, value}, else: {:error, "session"}
  end

  # Focus frames go only to a feed that asks for them with focus=1.
  @doc false
  def focus_opt_in(nil), do: {:ok, false}
  def focus_opt_in("1"), do: {:ok, true}
  def focus_opt_in(_), do: {:error, "focus"}

  @doc false
  def capability(conn, observe? \\ false) do
    case get_req_header(conn, "harklight-ack2") do
      [] -> {:ok, nil}
      ["true"] -> {:ok, true}
      ["false"] -> {:ok, false}
      ["observe"] when observe? -> {:ok, :observe}
      _ -> {:error, "harklight_ack2"}
    end
  end

  @doc false
  def echo_capability(conn, nil), do: conn

  def echo_capability(conn, value),
    do: put_resp_header(conn, "harklight-ack2", to_string(value))
end

defmodule AttentionServer.AgentAPI.FeedStep do
  @moduledoc false

  alias AttentionServer.{AgentChangeLog, Diagnostics, Engine, Relay, SharedAnswers, SharedMessages, Store}
  alias AttentionServer.AgentAPI.{FeedActivity, FeedRenderer, Focus, Owners}
  alias AttentionServer.ClientAPI.{FeedStep, Projection, Resources, SharedCapability, SharedContinuation}

  def scope(%{principal: %{person: person}, params: %{owners: %Owners{}}}), do: {:agent_account, person}
  def scope(%{principal: %{person: person, key: key}}), do: {:agent, person, key}

  def read(
        %{relay: relay, principal: principal, params: %{session: session} = params},
        cursor,
        limit
      ),
      do:
        call(
          relay,
          {:read, principal, session, cursor, limit,
           Keyword.new(Map.take(params, [:ack2, :stream, :shared_capability, :owners]))}
        )

  def opened(ctx) do
    FeedActivity.observe(ctx, :open)
    attach_focus(ctx)
  end

  defp attach_focus(%{params: %{focus: true}, relay: relay, principal: %{key: key}}) do
    case Relay.focus_stream_attach(relay, key, self()) do
      {:ok, data} -> send(self(), {:focus_change, data})
      _ -> :ok
    end
  end

  defp attach_focus(_ctx), do: :ok

  def closed(ctx), do: FeedActivity.observe(ctx, :close)

  def focus(%{relay: relay, principal: principal}) do
    case Focus.get(relay, principal) do
      {:ok, projection} -> {:ok, %{"focus" => projection}}
      error -> error
    end
  end

  defp call(relay, request),
    do: GenServer.call(relay, {:client_api, __MODULE__, request}, :infinity)

  def handle_call({:read, principal, session, cursor, limit, opts}, from, state) do
    case opts[:owners] do
      %Owners{} = owners -> read_declared(principal, session, cursor, limit, owners, opts, state)
      nil -> read_connection(principal, session, cursor, limit, opts, from, state)
    end
  end

  defp read_declared(principal, session, cursor, limit, owners, opts, %{store: store} = state) do
    capability = opts[:shared_capability]

    with :ok <- validate_declared(state, principal, session, owners, cursor, capability),
         {:ok, {person, key}, changes, more, position} <-
           read_account(state, principal, session, cursor, limit, owners, capability),
         owned = for({change, agent} <- changes, change["owned"], t <- delivery_target(change), do: {agent, t}),
         {:ok, store} <- commit_account_delivery(store, person, key, owned, opts) do
      {:reply, {:ok, Enum.map(changes, &elem(&1, 0)), more, position}, %{state | store: store}}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @doc "The continuation scope of a declared reader's shared activity."
  def declared_scope(capability, session, %Owners{} = owners),
    do: SharedCapability.scope(capability, %{session: session, owner: owners.owner, filter_owner: owners.filter_owner})

  defp validate_declared(state, principal, session, owners, cursor, %{shared?: true, continuation: token} = capability) do
    if SharedCapability.readable?(state, principal.person, capability) do
      SharedContinuation.validate(token, state.store.engine.agent_cursor_key, principal,
        :agent_account_changes, declared_scope(capability, session, owners), cursor, state.clock.())
    else
      {:error, :unsupported}
    end
  end

  defp validate_declared(state, principal, session, _owners, cursor, capability),
    do: validate_capability(state, principal, session, cursor, capability)

  defp read_connection(principal, session, cursor, limit, opts, _from, %{store: store} = state) do
    with {:ok, agent, changes, more, position} <-
           read_rows(state, principal, session, cursor, limit, opts[:shared_capability]),
         targets = Enum.flat_map(changes, &delivery_target/1),
         {:ok, store} <- commit_delivery(store, agent, targets, opts) do
      {:reply, {:ok, changes, more, position}, %{state | store: store}}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @doc false
  def commit_delivery(store, _agent, [], _opts), do: {:ok, store}

  # As in the legacy origin fetch, the page's cursor and payload are selected
  # before ACK1, but neither is returned until the receipt commit succeeds.
  def commit_delivery(store, scope, targets, opts) do
    if opts[:ack2] == :observe do
      {:ok, store}
    else
      commit_served(store, scope, targets, opts)
    end
  end

  defp commit_served(store, {person, key} = scope, targets, opts) do
    {shared, legacy} = Enum.split_with(targets, fn {kind, _} -> kind in [:shared_entry, :shared_answer] end)

    with {:ok, store} <- commit_legacy_delivery(store, scope, legacy, opts) do
      entries = for {:shared_entry, id} <- shared, do: id
      answers = for {:shared_answer, id} <- shared, do: id
      updated =
        store.engine
        |> SharedMessages.mark_served(entries)
        |> SharedAnswers.mark_served(answers)

      case if(updated == store.engine, do: {:ok, store}, else: Store.commit(store, updated, %{person: person, actor: key, action: "shared_chat_served"})) do
        {:ok, committed} -> {:ok, committed}
        {:error, reason, _} -> delivery_failure(reason)
      end
    end
  end

  defp commit_legacy_delivery(store, _scope, [], _opts), do: {:ok, store}

  defp commit_legacy_delivery(store, {person, key}, targets, opts) do
    targets = resolve_answers(store.engine, person, targets)

    with {:ok, next} <- Engine.agent_feed_delivered(store.engine, person, key, targets, opts),
         audit = delivery_audit(store.engine, next, person, key),
         {:ok, store} <- Store.commit(store, next, audit) do
      {:ok, store}
    else
      {:error, reason, _store} -> delivery_failure(reason)
      {:error, reason} -> delivery_failure(reason)
    end
  end

  defp delivery_audit(previous, next, person, key) do
    # ACK1 only appends conversation facts for this person. Pass their
    # canonical keys to the shared commit without inspecting retained history.
    before = Map.get(previous.conversation_highs, person, 0)
    latest = Map.get(next.conversation_highs, person, 0)

    %{
      person: person,
      actor: key,
      action: "agent_feed_delivered",
      conversation_entry_keys: for(seq <- (before + 1)..latest//1, do: {person, seq})
    }
  end

  defp delivery_failure(reason) do
    Diagnostics.failure(:client_api, :state_commit, reason, :failed)
    {:error, :delivery_unavailable}
  end

  @doc false
  # Records Delivered for owned turns under each conversation's own connection,
  # so the same owner gets the same result from any connection. Turns from
  # every connection on the page are recorded in one commit.
  def commit_account_delivery(store, _person, _actor, [], _opts), do: {:ok, store}

  def commit_account_delivery(store, person, actor, owned, opts) do
    {shared, legacy} =
      Enum.split_with(owned, fn {_agent, {kind, _}} -> kind in [:shared_entry, :shared_answer] end)

    delivered =
      legacy
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce_while({:ok, store.engine}, fn {agent, targets}, {:ok, engine} ->
        case Engine.agent_feed_delivered(engine, person, agent, resolve_answers(engine, person, targets), opts) do
          {:ok, next} -> {:cont, {:ok, next}}
          error -> {:halt, error}
        end
      end)

    with {:ok, next} <- delivered,
         {:ok, store} <- commit_if_changed(store, next, delivery_audit(store.engine, next, person, actor)) do
      entries = for {_, {:shared_entry, id}} <- shared, do: id
      answers = for {_, {:shared_answer, id}} <- shared, do: id
      next = store.engine |> SharedMessages.mark_served(entries) |> SharedAnswers.mark_served(answers)
      commit_if_changed(store, next, %{person: person, actor: actor, action: "shared_chat_served"})
    else
      {:error, reason} -> delivery_failure(reason)
      error -> error
    end
  end

  defp commit_if_changed(%{engine: engine} = store, engine, _audit), do: {:ok, store}

  defp commit_if_changed(store, next, audit) do
    case Store.commit(store, next, audit) do
      {:ok, store} -> {:ok, store}
      {:error, reason, _} -> delivery_failure(reason)
    end
  end

  # A conversation whose connection was removed can still be heard, but
  # nothing can be recorded for it, so it is never anyone's work.
  @doc false
  def recordable?(engine, person, agent), do: Engine.authorized_person(engine, agent) == {:ok, person}

  @shared_kinds [:shared_message, :shared_entry, :shared_answer, :shared_seen, :shared_advisory]

  defp read_account(%{store: store} = state, principal, session, cursor, limit, owners, capability) do
    engine = store.engine
    shared? = match?(%{shared?: true}, capability)

    with {:ok, {person, _} = agent} <- authorized(engine, principal),
         keep = fn row ->
           not is_nil(row.rev) and (shared? or row.kind not in @shared_kinds) and
             Owners.heard?(owners, Owners.of(engine, person, row.resource, row.agent, row.session))
         end,
         {:ok, rows, more, position} <-
           AgentChangeLog.read_account(store, person, cursor, limit, session, keep),
         {:ok, changes} <- render_account(Map.put(state, :shared_projection, capability), person, owners, rows) do
      {:ok, agent, changes, more, position}
    else
      {:error, %Projection{}} = error ->
        error

      {:error, reason}
      when reason in [:cursor_expired, :account_paused, :unauthorized, :disabled, :unsupported] ->
        {:error, reason}

      {:error, reason} ->
        Diagnostics.failure(:client_api, :stream_read, reason, :failed)
        {:error, :storage_unavailable}
    end
  rescue
    error ->
      Diagnostics.failure(:client_api, :stream_read, error, :failed)
      {:error, :storage_unavailable}
  end

  # Each row renders as its own connection sees it. The change's `rev` is the
  # account position; `owner` and `owned` tell the reader whose it is.
  defp render_account(state, person, owners, rows) do
    engine = state.store.engine

    Projection.capture(fn ->
      Projection.run(:feed, fn ->
        rows
        |> Enum.group_by(& &1.agent)
        |> Enum.flat_map(fn {agent, group} ->
          FeedRenderer.render_many(state, %{person: person, key: agent}, group)
        end)
        |> Enum.sort_by(fn {row, _} -> row.account_rev end)
        |> account_changes(engine, person, owners)
      end)
    end)
  end

  defp account_changes(results, engine, person, owners) do
    if Enum.any?(results, &match?({_row, {:error, :storage_unavailable}}, &1)) do
      {:error, :storage_unavailable}
    else
      changes =
        for {%{kind: kind} = row, {:ok, data}} when is_map(data) <- results do
          owner = Owners.of(engine, person, row.resource, row.agent, row.session)

          change = %{
            "rev" => row.account_rev,
            "kind" => Atom.to_string(kind),
            "data" => account_rev(data, row.account_rev),
            "owner" => owner,
            "owned" => Owners.owned?(owners, owner) and recordable?(engine, person, row.agent)
          }

          {change, row.agent}
        end

      {:ok, changes}
    end
  end

  # On the account feed a resource's revision is its account position.
  @doc false
  def account_rev(%{"rev" => _} = data, rev), do: Map.put(data, "rev", rev)
  def account_rev(data, _rev), do: data

  defp read_rows(%{store: store} = state, principal, session, cursor, limit, capability) do
    with {:ok, agent} <- authorized(store.engine, principal),
         :ok <- validate_capability(state, principal, session, cursor, capability),
         {:ok, rows, more, position} <-
           AgentChangeLog.read(store, agent, cursor, limit, session, match?(%{shared?: true}, capability)),
         {:ok, changes} <- render_changes(Map.put(state, :shared_projection, capability), principal, rows) do
      {:ok, agent, changes, more, position}
    else
      {:error, %Projection{}} = error ->
        error

      {:error, reason}
      when reason in [:cursor_expired, :account_paused, :unauthorized, :disabled, :unsupported] ->
        {:error, reason}

      {:error, reason} ->
        Diagnostics.failure(:client_api, :stream_read, reason, :failed)
        {:error, :storage_unavailable}
    end
  rescue
    error ->
      Diagnostics.failure(:client_api, :stream_read, error, :failed)
      {:error, :storage_unavailable}
  end

  defp validate_capability(state, principal, session, cursor, %{shared?: true, continuation: token} = capability) do
    if SharedCapability.readable?(state, principal.person, capability) do
      SharedContinuation.validate(token, state.store.engine.agent_cursor_key, principal,
        :agent_changes, SharedCapability.scope(capability, %{session: session}), cursor, state.clock.())
    else
      {:error, :unsupported}
    end
  end

  defp validate_capability(_state, _principal, _session, _cursor, %{continuation: token})
       when is_binary(token),
       do: {:error, :cursor_expired}

  defp validate_capability(_state, _principal, _session, _cursor, _capability), do: :ok

  defp render_changes(state, principal, rows) do
    Projection.capture(fn ->
      Projection.run(:feed, fn ->
        state |> FeedRenderer.render_many(principal, rows) |> FeedStep.changes()
      end)
    end)
  end

  @doc false
  def authorized(engine, %{kind: :device, person: person, key: key}) do
    case Engine.authorized_person(engine, key) do
      {:ok, ^person} ->
        if Map.get(engine.delivery_states, person) == "STOPPED",
          do: {:error, :account_paused},
          else: {:ok, {person, key}}

      _ ->
        {:error, :unauthorized}
    end
  end

  def authorized(_engine, _principal), do: {:error, :unauthorized}

  defp delivery_target(%{"kind" => "answer", "data" => %{"answer_id" => id,
                           "terminal" => %{"delivery" => %{"delivered" => false}}}}),
    do: [{:shared_answer, id}]

  defp delivery_target(%{"data" => %{"shared_entry_id" => id, "author" => "person",
                           "delivery" => %{"delivered" => false}}}),
    do: [{:shared_entry, id}]

  defp delivery_target(%{"data" => %{"shared_entry_id" => _}}), do: []

  defp delivery_target(%{
         "kind" => "entry",
         "data" => %{
           "kind" => "reply",
           "author" => "person",
           "position" => position,
           "delivery" => %{"delivered" => false}
         }
       }),
       do: [{:entry, position}]

  defp delivery_target(%{
         "kind" => "message",
         "data" => %{
           "item_id" => id,
           "session" => _,
           "terminal" => %{"state" => "answered"} = terminal
         }
       }) do
    if get_in(terminal, ["delivery", "delivered"]) == true, do: [], else: [{:answer, id}]
  end

  defp delivery_target(_change), do: []

  defp resolve_answers(engine, person, targets) do
    Enum.flat_map(targets, fn
      {:answer, id} ->
        case Resources.item_key(engine, person, id) do
          {:ok, key} -> [{:answer, key}]
          _ -> []
        end

      {:entry, _} = target ->
        [target]
    end)
  end
end
