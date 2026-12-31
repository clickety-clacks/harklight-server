defmodule AttentionServer.ClientAPI.Routes do
  @moduledoc """
  The route-registration interface of the client API router.

  A component exposes its endpoints from one module that implements this
  behaviour, and adds that module to `AttentionServer.ClientAPI.Router`'s
  `@route_modules`. Nothing else is registered anywhere.

      defmodule AttentionServer.ClientAPI.Reads do
        @behaviour AttentionServer.ClientAPI.Routes

        @impl true
        def routes do
          [
            {"GET", ["inbox"], :inbox},
            {"GET", ["items", :item_id], :item},
            {"GET", ["items", :item_id, "entries"], :entries}
          ]
        end

        def item(conn, %AttentionServer.ClientAPI.Context{} = ctx) do
          # ctx.principal, ctx.relay, ctx.params.item_id, ctx.request_id
          AttentionServer.ClientAPI.Errors.send_json(conn, 200, %{...})
        end
      end

  A route is `{method, segments, handler}` or `{method, segments, handler, opts}`:

  - `segments` is the path after `/v2`. A string matches literally. An atom
    captures that segment, percent-decoded, into `ctx.params` under that atom.
  - `handler` is a function of the module, called as `handler(conn, ctx)`. It
    must send the response, using `ClientAPI.Errors.send_json/3` or
    `send_error/3`, or for a stream `Plug.Conn.send_chunked/2`.
  - `opts`: `stream: true` exempts a long-lived response, such as the change
    feed, from the in-flight request limit. Every other request, matched or
    not, counts toward the limit from before authentication.

  Before a handler runs, the router has set `Request-Id`, authenticated the
  principal (401 otherwise), refused a paused account (403 `account_paused`,
  on every request except `GET /v2/me`), applied the browser write-origin check
  (403) and the load limit (503 with `Retry-After`). Unmatched requests get 404
  `not_found`. A handler that raises, or exits from a Relay call, answers 503
  `retry_later`. Request bodies are not read by the router.
  """

  @type segment :: String.t() | atom()
  @type route ::
          {String.t(), [segment()], atom()}
          | {String.t(), [segment()], atom(), keyword()}

  @callback routes() :: [route()]
end

defmodule AttentionServer.ClientAPI.Context do
  @moduledoc "What a client API handler receives besides the connection."

  @enforce_keys [:principal, :relay, :request_id]
  defstruct [:principal, :relay, :request_id, :shared_features, params: %{}]

  @type t :: %__MODULE__{
          principal: AttentionServer.ClientAPI.Principal.t() | nil,
          relay: GenServer.server() | nil,
          request_id: String.t(),
          shared_features: %{shared_messages: boolean(), groups: boolean()} | nil,
          params: %{optional(atom()) => String.t()}
        }
end

defmodule AttentionServer.ClientAPI.Router do
  @moduledoc """
  The one Plug router for `/v2`, mounted on the device listener (mutual TLS)
  and on the web origin (sign-in cookie). See `AttentionServer.ClientAPI.Routes`
  for how components add endpoints.

  Options:

  - `relay` (required)
  - `auth`: `:device`, `:connector` (the Hosted loopback listener: a
    connector grant's agent connection, named by `Harklight-Connector-Grant`),
    or `{:browser, backend, expected_origin}`
  - `deployment_mode`: `:self_hosted` or `:saas` for explicit PostgreSQL device reads
  - `routes`: route modules, replacing `@route_modules` (tests)
  - `max_in_flight`: concurrent non-stream requests before `503 retry_later`
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias AttentionServer.ClientAPI.{AgentReads, AgentWrites, Auth, Context, Errors, Feed, GroupRoutes, Projection, Reads, SharedReads, Writes}
  alias AttentionServer.{ApiVersions, Diagnostics, Relay}
  alias AttentionServer.Repository.Postgres.{Identities, Settings}

  # Components add their route module here: C3 reads, C4 writes, C5 the feed.
  @route_modules [
    AttentionServer.ClientAPI.Reads,
    AttentionServer.ClientAPI.PeopleProfiles,
    AttentionServer.ClientAPI.GroupRoutes,
    AttentionServer.ClientAPI.Devices,
    AttentionServer.ClientAPI.BrowserPush,
    AttentionServer.ClientAPI.SignIn,
    AttentionServer.ClientAPI.FirstAgent,
    AttentionServer.ClientAPI.AgentReads,
    AttentionServer.ClientAPI.AgentShow,
    AttentionServer.ClientAPI.AgentWrites,
    AttentionServer.ClientAPI.AgentFeedback,
    AttentionServer.ClientAPI.Writes,
    AttentionServer.ClientAPI.Importance,
    AttentionServer.ClientAPI.Feed,
    AttentionServer.AgentAPI.Feed,
    AttentionServer.AgentAPI.DeliveryBaseline,
    AttentionServer.AgentAPI.Focus
  ]

  @default_max_in_flight 512
  @postgres_settings_writes %{
    put_alerts: :put_postgres_alerts,
    put_priority_levels: :put_postgres_priority_levels
  }
  @postgres_device_reads %{
    get_item: :get_postgres_item,
    get_entries: :get_postgres_entries,
    get_revision: :get_postgres_revision
  }

  @doc false
  # Matches the device listener's HTTP/2 writer wait default.
  def request_timeout_ms,
    do: Application.get_env(:attention_server, :client_api_request_timeout_ms, 15_000)

  @impl Plug
  def init(opts) do
    modules = Keyword.get(opts, :routes, @route_modules)

    %{
      relay: Keyword.fetch!(opts, :relay),
      repository: Keyword.get(opts, :repository, :format32),
      auth: auth_option(Keyword.get(opts, :auth, :device)),
      agent_connect: Keyword.get(opts, :agent_connect, false),
      deployment_mode: Keyword.get(opts, :deployment_mode),
      feature_flags_path: Keyword.get(opts, :feature_flags_path),
      upload_cap: Keyword.get(opts, :upload_cap, :none),
      shared_features: %{
        shared_messages: Keyword.get(opts, :shared_messages) == true,
        groups: Keyword.get(opts, :groups) == true
      },
      routes: modules |> compile_routes() |> ApiVersions.route_tables(),
      max_in_flight: Keyword.get(opts, :max_in_flight, @default_max_in_flight),
      in_flight: :atomics.new(1, signed: true)
    }
  end

  # Hosted passes `true` and builds approval URLs from its public origin. A
  # self-hosted dashboard passes `{:self_hosted, expected_origin}` and builds
  # them from the origin the agent reached, such as a LAN address.
  defp agent_connect_origin(conn, {:self_hosted, expected_origin}) do
    case AttentionServer.BrowserOrigin.normalize(
           AttentionServer.BrowserOrigin.expected(conn, %{expected_origin: expected_origin})
         ) do
      "https://" <> _ = origin -> origin
      _ -> nil
    end
  end

  defp agent_connect_origin(_conn, _agent_connect), do: nil

  @impl Plug
  def call(conn, opts) do
    started = System.monotonic_time()
    request_id = new_request_id()

    conn =
      conn
      |> assign(:client_api_request_id, request_id)
      |> put_resp_header("request-id", request_id)
      |> ApiVersions.resolve()
      |> register_before_send(&log_response(&1, started))

    case conn.path_info do
      ["v2", "agent-connect", operation] when opts.agent_connect != false ->
        case {conn.method, operation} do
          {"POST", operation} when operation in ["start", "status", "cancel"] ->
            limited(conn, opts, fn ->
              AttentionServer.HostedAgentConnect.public_request(
                conn,
                opts.relay,
                String.to_existing_atom(operation),
                agent_connect_origin(conn, opts.agent_connect)
              )
            end)

          _ ->
            Errors.send_error(conn, "not_found")
        end

      ["v2" | segments] ->
        route = match(ApiVersions.routes(conn, opts.routes), conn.method, segments)
        conn = ApiVersions.put_operation(conn, route)
        conn =
          if segments == ["onboarding", "first-agent"],
            do: put_resp_header(conn, "cache-control", "no-store"),
            else: conn

        case required_ios_app_build(conn, segments) do
          nil ->
            # The load limit is counted before authentication, which calls the
            # Relay, so a saturated server sheds requests instead of queueing them.
            if stream?(route),
              do: authenticated(conn, opts, segments, route, request_id),
              else:
                limited(conn, opts, fn -> authenticated(conn, opts, segments, route, request_id) end)

          minimum ->
            Errors.send_error(conn, "app_update_required", details: %{"min_ios_app_build" => minimum})
        end

      _ ->
        Errors.send_error(conn, "not_found")
    end
  end

  defp stream?({:ok, _module, _handler, _params, route_opts}),
    do: Keyword.get(route_opts, :stream, false)

  defp stream?(:nomatch), do: false

  defp required_ios_app_build(%Plug.Conn{method: "GET"}, ["me"]), do: nil

  defp required_ios_app_build(conn, _segments) do
    with minimum when is_integer(minimum) <- Application.get_env(:attention_server, :min_ios_app_build),
         [value] <- get_req_header(conn, "harklight-ios-app-build"),
         {build, ""} when build > 0 and build < minimum <- Integer.parse(value) do
      minimum
    else
      _ -> nil
    end
  end

  # The isolated PostgreSQL router exposes only completed projections.
  # Each projection authorizes the request in the same database snapshot
  # as its data. Server startup still uses the normal FORMAT32 router.
  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}} = opts,
         _segments,
         {:ok, Reads, :get_settings, _, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id}
    run(conn, Reads, :get_postgres_settings, ctx, opts)
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}} = opts,
         ["items", "i" <> _, "revisions", _],
         {:ok, Reads, :get_revision, params, _},
         request_id
       ) do
    ctx = %Context{
      principal: nil, relay: nil, request_id: request_id, params: params, shared_features: opts.shared_features
    }
    run(conn, Reads, :get_postgres_revision, ctx, opts)
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, Reads, :get_me, _, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    args = [mode, opts.feature_flags_path, opts.upload_cap]
    run(on_device_refusal(conn), Reads, :get_postgres_me, ctx, opts, args)
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}, deployment_mode: mode} = opts,
         _segments,
         {:ok, Reads, :get_me, _, _},
         request_id
       ) when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(conn, Reads, :get_postgres_web_me, ctx, opts, [mode, opts.feature_flags_path, opts.upload_cap])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, GroupRoutes, :list, _, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(on_device_refusal(conn), GroupRoutes, :postgres_list, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, Feed, :changes, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id,
      shared_features: opts.shared_features}
    run(on_device_refusal(conn), Feed, :postgres_device_changes, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: :self_hosted} = opts,
         _segments,
         {:ok, AttentionServer.AgentAPI.Feed, :changes, params, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id,
      shared_features: opts.shared_features}
    run(on_device_refusal(conn), AgentReads, :postgres_changes, ctx, opts, [:self_hosted])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: :self_hosted} = opts,
         _segments,
         {:ok, AttentionServer.AgentAPI.DeliveryBaseline, :baseline, _, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(on_device_refusal(conn), AgentReads, :postgres_shared_baseline, ctx, opts)
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, Reads, :get_inbox, _, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(on_device_refusal(conn), Reads, :get_postgres_inbox, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         ["files", "fu" <> _],
         {:ok, Reads, :get_file, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id}
    run(on_device_refusal(conn), Reads, :get_postgres_file, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, AgentWrites, :send_message, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id,
      shared_features: opts.shared_features}
    run(on_device_refusal(conn), AgentWrites, :postgres_send, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         ["agent", "messages", "i" <> _, "entries", _, "receipt"],
         {:ok, AgentWrites, :chat_receipt, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id}
    run(on_device_refusal(conn), AgentWrites, :postgres_handoff_replay, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         ["agent", "messages", "i" <> _],
         {:ok, AgentReads, :message, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{
      principal: nil,
      relay: nil,
      params: params,
      request_id: request_id,
      shared_features: opts.shared_features
    }

    run(on_device_refusal(conn), AgentReads, :postgres_message, ctx, opts, [mode])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: :self_hosted} = opts,
         ["items", "shared_" <> _],
         {:ok, Reads, :get_item, params, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id,
      shared_features: opts.shared_features}
    run(on_device_refusal(conn), Reads, :get_postgres_shared_item, ctx, opts, [:self_hosted])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         ["items", "shared_" <> _, "revisions", _],
         {:ok, Reads, :get_revision, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, params: params, request_id: request_id}
    run(on_device_refusal(conn), SharedReads, :get_postgres_revision, ctx, opts,
      [opts.shared_features, {:certificate, mode}])
  end

  defp authenticated(
         %{method: "GET"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         ["items", "i" <> _ | _],
         {:ok, Reads, handler, params, _},
         request_id
       )
       when mode in [:self_hosted, :saas] and is_map_key(@postgres_device_reads, handler) do
    ctx = %Context{
      principal: nil,
      relay: nil,
      request_id: request_id,
      params: params,
      shared_features: opts.shared_features
    }

    run(on_device_refusal(conn), Reads, Map.fetch!(@postgres_device_reads, handler), ctx, opts, [{:certificate, mode}])
  end

  defp authenticated(
         %{method: "PUT"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}} = opts,
         segments,
         {:ok, Writes, handler, _, _},
         request_id
       )
       when is_map_key(@postgres_settings_writes, handler) do
    with {:ok, principal} <- Auth.web(conn, Identities, :postgres),
         :ok <- postgres_settings_scope(principal),
         :ok <- Settings.check_active(principal.person),
         true <- pending_allowed?(conn.method, segments, principal) and
                   origin_ok?(conn, opts.auth, principal) do
      ctx = %Context{principal: principal, relay: nil, request_id: request_id}
      run(conn, Writes, Map.fetch!(@postgres_settings_writes, handler), ctx, opts)
    else
      false -> Errors.send_error(conn, "forbidden")
      {:error, :unavailable} -> Errors.send_error(conn, "retry_later")
      {:error, reason} -> Errors.send_error(conn, to_string(reason))
    end
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, Writes, :post_bulk_acknowledge, _, _},
         request_id
       ) when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(on_device_refusal(conn), Writes, :post_postgres_bulk_acknowledge, ctx, opts, [{:certificate, mode}])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: :self_hosted} = opts,
         ["items", "shared_" <> _, "answer"],
         {:ok, Writes, :post_answer, params, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, params: params,
      shared_features: opts.shared_features}
    run(on_device_refusal(conn), Writes, :post_postgres_group_answer, ctx, opts)
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: :self_hosted} = opts,
         ["items", "i" <> _, "answer"],
         {:ok, Writes, :post_answer, params, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, params: params}
    run(on_device_refusal(conn), Writes, :post_postgres_comment_answer, ctx, opts, [:self_hosted])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}} = opts,
         _segments,
         {:ok, Writes, :post_bulk_acknowledge, _, _},
         request_id
       ) do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id, shared_features: opts.shared_features}
    run(conn, Writes, :post_postgres_bulk_acknowledge, ctx, opts, [:web])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         {:ok, Writes, :post_dismiss_progress, params, _},
         request_id
       ) when mode in [:self_hosted, :saas] do
    ctx = %Context{principal: nil, relay: nil, request_id: request_id,
      params: params, shared_features: opts.shared_features}
    run(on_device_refusal(conn), Writes, :post_postgres_dismiss_progress, ctx, opts, [{:certificate, mode}])
  end

  defp authenticated(
         %{method: "POST"} = conn,
         %{repository: :postgres, auth: {:browser, _, _}} = opts,
         segments,
         {:ok, Writes, :post_dismiss_progress, params, _},
         request_id
       ) do
    with {:ok, principal} <- Auth.web(conn, Identities, :postgres),
         :ok <- postgres_settings_scope(principal),
         :ok <- Settings.check_active(principal.person),
         true <- pending_allowed?(conn.method, segments, principal) and origin_ok?(conn, opts.auth, principal) do
      ctx = %Context{principal: principal, relay: nil, request_id: request_id,
        params: params, shared_features: opts.shared_features}
      run(conn, Writes, :post_postgres_dismiss_progress, ctx, opts, [:web])
    else
      false -> Errors.send_error(conn, "forbidden")
      {:error, :unavailable} -> Errors.send_error(conn, "retry_later")
      {:error, reason} -> Errors.send_error(conn, to_string(reason))
    end
  end

  defp authenticated(
         conn,
         %{repository: :postgres, auth: :device, deployment_mode: mode} = opts,
         _segments,
         _route,
         _request_id
       )
       when mode in [:self_hosted, :saas] do
    case authenticate(conn, opts) do
      {:ok, _} ->
        Errors.send_error(conn, "not_found")

      {:error, :unauthorized} ->
        conn |> close_after_device_refusal(:device) |> Errors.send_error("unauthorized")

      {:error, :unavailable} ->
        Errors.send_error(conn, "retry_later")
    end
  end

  defp authenticated(conn, %{repository: :postgres}, _segments, _route, _request_id),
    do: Errors.send_error(conn, "not_found")

  defp authenticated(
         %{method: "GET"} = conn,
         %{auth: {:browser, _, _}, relay: relay},
         ["auth", "methods"],
         _route,
         _request_id
       ),
       do: AttentionServer.ClientAPI.SignIn.methods(conn, relay)

  defp authenticated(
         %{method: "POST"} = conn,
         %{auth: {:browser, _, _}, relay: relay},
         ["auth", "transactions"],
         _route,
         _request_id
       ),
       do: AttentionServer.ClientAPI.SignIn.create_transaction(conn, relay)

  defp authenticated(
         %{method: "POST"} = conn,
         %{auth: {:browser, _, _}, relay: relay},
         ["auth", "sign-in"],
         _route,
         _request_id
       ),
       do: AttentionServer.ClientAPI.SignIn.redeem(conn, relay)

  defp authenticated(
         %{method: "GET"} = conn,
         %{auth: {:browser, _, _}, relay: relay},
         ["browser-accounts"],
         _route,
         _request_id
       ),
       do: AttentionServer.ClientAPI.BrowserAccounts.read(conn, relay)

  defp authenticated(conn, opts, segments, route, request_id) do
    case authenticate(conn, opts) do
      {:ok, principal} ->
        :ok = AttentionServer.ClientAPI.AgentFeedback.note_intent(conn, opts.relay)
        paused = paused?(conn, opts, segments, principal)

        cond do
          paused == :unavailable ->
            Errors.send_error(conn, "retry_later")

          paused ->
            Errors.send_error(conn, "account_paused")

          not pending_allowed?(conn.method, segments, principal) ->
            Errors.send_error(conn, "forbidden")

          not origin_ok?(conn, opts.auth, principal) ->
            Errors.send_error(conn, "forbidden")

          true ->
            ApiVersions.note_connection(conn, opts.relay, principal)

            dispatch(conn, opts, route, %Context{
              principal: Map.put(principal, :request_id, request_id),
              relay: opts.relay,
              request_id: request_id
            })
        end

      {:error, :unauthorized} ->
        conn
        |> close_after_device_refusal(opts.auth)
        |> Errors.send_error("unauthorized")

      {:error, :grant_revoked} ->
        Errors.send_error(conn, "grant_revoked")

      {:error, :unavailable} ->
        Errors.send_error(conn, "retry_later")
    end
  end

  defp authenticate(conn, %{repository: :postgres, auth: :device, deployment_mode: mode}) do
    Auth.device(conn, {:postgres, mode})
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp authenticate(conn, %{auth: :device, relay: relay}) do
    Auth.device(conn, relay)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp authenticate(conn, %{auth: :connector, relay: relay}) do
    Auth.connector(conn, relay)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp authenticate(conn, %{auth: {:browser, backend, _origin}, relay: relay}) do
    Auth.web(conn, backend, relay)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # A paused account may still read who it is: `GET /v2/me` reports the pause.
  defp paused?(%Plug.Conn{method: "GET"}, _opts, ["me"], _principal), do: false

  defp paused?(_conn, opts, _segments, principal) do
    Relay.account_paused?(opts.relay, principal.person) == true
  catch
    :exit, _reason -> :unavailable
  end

  defp pending_allowed?("POST", ["auth", "migration-complete"], _principal), do: true
  defp pending_allowed?(method, _segments, %{pending: true}), do: method in ["GET", "HEAD"]
  defp pending_allowed?(_method, _segments, _principal), do: true

  defp postgres_settings_scope(%{kind: kind}) when kind in [:browser, :device], do: :ok
  defp postgres_settings_scope(_principal), do: {:error, :not_found}

  defp origin_ok?(conn, {:browser, _backend, origin}, %{kind: :browser}),
    do: Auth.browser_origin_ok?(conn, origin)

  defp origin_ok?(_conn, _auth, _principal), do: true

  # A device whose enrollment ended while its connection was open: refuse, and
  # end an HTTP/1.1 connection so the next attempt meets the TLS handshake.
  defp on_device_refusal(conn) do
    register_before_send(conn, fn
      %{status: 401} = conn -> close_after_device_refusal(conn, :device)
      conn -> conn
    end)
  end

  defp close_after_device_refusal(conn, :device) do
    if get_http_protocol(conn) == :"HTTP/1.1",
      do: put_resp_header(conn, "connection", "close"),
      else: conn
  end

  defp close_after_device_refusal(conn, _auth), do: conn

  defp dispatch(conn, opts, route, ctx) do
    case route do
      {:ok, module, handler, params, _route_opts} ->
        run(conn, module, handler, %{ctx | params: params}, opts)

      :nomatch ->
        Errors.send_error(conn, "not_found")
    end
  end

  defp limited(conn, %{in_flight: counter, max_in_flight: max}, fun) do
    if :atomics.add_get(counter, 1, 1) > max do
      :atomics.sub(counter, 1, 1)
      Errors.send_error(conn, "retry_later")
    else
      try do
        fun.()
      after
        :atomics.sub(counter, 1, 1)
      end
    end
  end

  defp run(conn, module, handler, ctx, opts, args \\ []) do
    case apply(module, handler, [conn, ctx | args]) do
      %Plug.Conn{state: state} = sent when state in [:sent, :chunked, :file] ->
        sent

      %Plug.Conn{} = unsent ->
        Errors.projection_error(unsent, %Projection{
          key: Projection.resource(ctx.params),
          cause: "no_response"
        })
    end
  rescue
    error ->
      if client_closed_during_send?(error, __STACKTRACE__) do
        client_disconnected(conn, module, handler)
      else
        fault = Projection.from_exception(Projection.resource(ctx.params), error, __STACKTRACE__)

        unless_sent(conn, &Errors.projection_error(&1, fault))
      end
  catch
    %Projection{} = fault ->
      unless_sent(conn, &Errors.projection_error(&1, fault))

    :exit, reason ->
      Diagnostics.failure(:client_api, :relay_boundary, reason, :outcome_unknown, nil, opts.relay)
      unless_sent(conn, &Errors.send_error(&1, "retry_later"))
  end

  # Match Bandit's client-closure reasons, including normal HTTP/2 RST_STREAM.
  # A transport failure while reading or in handler work keeps the usual handling.
  defp client_closed_during_send?(%Bandit.TransportError{error: reason}, stacktrace)
       when reason in [:closed, :enotconn, :einval, :econnaborted, :econnreset] do
    Enum.any?(stacktrace, fn
      {Plug.Conn, function, _arity, _location}
      when function in [:send_resp, :send_file, :send_chunked] ->
        true

      _ ->
        false
    end)
  end

  defp client_closed_during_send?(_error, _stacktrace), do: false

  defp client_disconnected(conn, module, handler) do
    Logger.info(
      "event=harklight_client_api_disconnect request_id=#{Errors.request_id(conn)} " <>
        "route=#{inspect(module)}.#{handler} reason=client_closed_before_response_sent"
    )

    # The send raised before Plug could return its updated conn. Mark it complete
    # without sending again, and prevent Bandit from draining a dead connection
    # or finishing an HTTP/2 stream whose reset has already been consumed.
    {adapter_module, adapter} = conn.adapter

    transport =
      case adapter.transport do
        %Bandit.HTTP1.Socket{} = socket -> %{socket | keepalive: false}
        %Bandit.HTTP2.Stream{} = stream -> %{stream | state: :closed}
      end

    %{conn | state: :sent, adapter: {adapter_module, %{adapter | transport: transport}}}
  end

  defp unless_sent(%Plug.Conn{state: :unset} = conn, fun), do: fun.(conn)
  defp unless_sent(%Plug.Conn{state: :set} = conn, fun), do: fun.(conn)
  defp unless_sent(conn, _fun), do: conn

  @doc false
  def match(routes, method, segments) do
    Enum.find_value(routes, :nomatch, fn {route_method, pattern, module, handler, route_opts} ->
      with true <- route_method == method,
           {:ok, params} <- match_segments(pattern, segments, %{}) do
        {:ok, module, handler, params, route_opts}
      else
        _ -> nil
      end
    end)
  end

  defp match_segments([], [], params), do: {:ok, params}

  defp match_segments([literal | pattern], [literal | segments], params)
       when is_binary(literal),
       do: match_segments(pattern, segments, params)

  defp match_segments([capture | pattern], [segment | segments], params)
       when is_atom(capture) do
    case decode_segment(segment) do
      {:ok, value} -> match_segments(pattern, segments, Map.put(params, capture, value))
      :error -> :nomatch
    end
  end

  defp match_segments(_pattern, _segments, _params), do: :nomatch

  defp decode_segment(segment) do
    value = URI.decode(segment)
    if value != "" and String.valid?(value), do: {:ok, value}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp compile_routes(modules) do
    Enum.flat_map(modules, fn module ->
      Enum.map(module.routes(), fn
        {method, pattern, handler} -> {method, pattern, module, handler, []}
        {method, pattern, handler, route_opts} -> {method, pattern, module, handler, route_opts}
      end)
    end)
  end

  defp auth_option(:device), do: :device
  defp auth_option(:connector), do: :connector

  defp auth_option({:browser, backend, origin}) when is_binary(origin) or is_nil(origin),
    do: {:browser, backend, origin}

  # Opaque, server-issued and free of identity: 128 random bits.
  defp new_request_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp log_response(conn, started) do
    if conn.status >= 400 do
      duration_ms =
        System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

      Logger.info(
        "event=harklight_client_api request_id=#{conn.assigns.client_api_request_id} " <>
          "status=#{conn.status} error=#{conn.assigns[:client_api_error] || "none"} " <>
          "duration_ms=#{duration_ms}"
      )
    end

    conn
  end
end

defmodule AttentionServer.ClientAPI.WebOrigin do
  @moduledoc """
  The web origin's plug sends `/v2` to the client API router, `/push-relay`
  to the push relay, and all other paths to the dashboard.
  """

  @behaviour Plug

  alias AttentionServer.{ClientAPI.Router, PushRelay}

  @impl Plug
  def init(opts) do
    {dashboard, dashboard_opts} = Keyword.fetch!(opts, :dashboard)

    client_api =
      [
        relay: Keyword.fetch!(opts, :relay),
        auth: {:browser, Keyword.fetch!(opts, :backend), Keyword.get(opts, :expected_origin)}
      ]
      |> Keyword.merge(Keyword.take(opts, [:routes, :max_in_flight, :agent_connect]))
      |> Router.init()

    push_relay =
      case Keyword.get(opts, :push_relay_dispatcher) do
        nil -> nil
        dispatcher -> PushRelay.init(dispatcher)
      end

    %{
      dashboard: {dashboard, dashboard.init(dashboard_opts)},
      client_api: client_api,
      push_relay: push_relay
    }
  end

  @impl Plug
  def call(%Plug.Conn{path_info: ["push-relay" | _]} = conn, %{push_relay: push_relay}),
    do: PushRelay.call(conn, push_relay)

  def call(%Plug.Conn{path_info: ["v2" | _]} = conn, %{client_api: client_api}),
    do: Router.call(conn, client_api)

  def call(conn, %{dashboard: {dashboard, dashboard_opts}}),
    do: dashboard.call(conn, dashboard_opts)
end
