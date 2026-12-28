defmodule AttentionServer.Server do
  @moduledoc """
  Opt-in supervised Relay, device listener and separate owner TLS listener.

  The device port serves client API v2 (`/v2`) through `ClientAPI.Listener`,
  for devices and registered agents alike.

  Certificate paths and a durable store path are explicit operator config.
  Production deployment remains separate work.
  """

  use Supervisor
  require Logger

  alias AttentionServer.{
    BrowserOrigin,
    ClientAPI,
    DashboardHTTPS,
    EnrollmentHTTPS,
    Diagnostics,
    HostedHTTP,
    OwnerTLS,
    PushDispatcher,
    Relay
  }

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Acceptor options for each HTTP listener. An acceptor only takes a new
  connection off the listening socket and hands it to a process of its own.
  The library's default of 100 acceptors, each with two supervisors, is 300
  idle processes and about 12 MB of resident memory per listener. Its
  connection ceiling is per acceptor (100 x 16,384), so ten acceptors each
  take ten times as many and the ceiling of a listener stays where it was.
  """
  def acceptor_options, do: [num_acceptors: 10, num_connections: 163_840]

  def relay(server), do: child(server, :relay)

  def port(server), do: server |> child(:client_api) |> ClientAPI.Listener.port()

  def enroll_port(server), do: server |> child(:enrollment_https) |> EnrollmentHTTPS.port()
  def owner_port(server), do: server |> child(:owner_tls) |> OwnerTLS.port()
  def hosted_port(server), do: server |> child(:hosted_http) |> HostedHTTP.port()

  @impl true
  def init(opts) do
    relay_name = Keyword.get(opts, :relay_name, AttentionServer.SupervisedRelay)

    with {:ok, store_path} <-
           Diagnostics.result(
             :server_startup,
             :configuration,
             Keyword.fetch(opts, :store_path),
             :unavailable
           ),
         {:ok, certfile} <-
           Diagnostics.result(
             :server_startup,
             :configuration,
             Keyword.fetch(opts, :certfile),
             :unavailable
           ),
         {:ok, keyfile} <-
           Diagnostics.result(
             :server_startup,
             :configuration,
             Keyword.fetch(opts, :keyfile),
             :unavailable
           ),
         {:ok, cacertfile} <-
           Diagnostics.result(
             :server_startup,
             :configuration,
             Keyword.fetch(opts, :cacertfile),
             :unavailable
           ) do
      deployment_mode =
        normalize_deployment_mode(Keyword.get(opts, :deployment_mode, :self_hosted))

      upload_cap = normalize_upload_cap(Keyword.get(opts, :upload_cap, :none))
      public_origin = normalize_public_origin(Keyword.get(opts, :public_base_url))

      {hosted_port, hosted_addresses, hosted_test_account} =
        hosted_configuration(opts, deployment_mode, upload_cap, public_origin)

      apns_opts = Keyword.get(opts, :apns)
      push_relay_url = Keyword.get(opts, :push_relay_url)
      dispatcher_name = {:global, {PushDispatcher, relay_name}}

      dispatcher =
        cond do
          apns_opts ->
            if push_relay_url, do: optional_warning("push_relay", "direct_apns_configured")
            {:apns_dispatch, [name: dispatcher_name, relay: relay_name, apns: apns_opts]}

          push_relay_url ->
            {:push_relay,
             [
               relay: relay_name,
               push_relay_url: push_relay_url,
               push_relay_cacerts: Keyword.get(opts, :push_relay_cacerts)
             ]}

          true ->
            nil
        end

      relay_opts = [
        name: relay_name,
        store_path: store_path,
        push_enabled: false,
        browser_push: Keyword.get(opts, :browser_push),
        deployment_mode: deployment_mode,
        hosted_agent_connect_origin: if(deployment_mode == :saas, do: public_origin),
        sign_in_s1: Keyword.get(opts, :sign_in_s1, false),
        hosted_phone_configure: Keyword.get(opts, :hosted_phone_configure, false),
        native_passkeys: Keyword.get(opts, :native_passkeys, false),
        hosted_sign_in_methods: Keyword.get(opts, :hosted_sign_in_methods),
        first_agent_socket: Keyword.get(opts, :first_agent_socket),
        auth_migration_devices: Keyword.get(opts, :auth_migration_devices, []),
        jev_endpoint: Keyword.get(opts, :jev_endpoint),
        jev_model: Keyword.get(opts, :jev_model),
        jev_score_record_path: Keyword.get(opts, :jev_score_record_path),
        feature_flags_path: Keyword.get(opts, :feature_flags_path),
        shared_messages: Keyword.get(opts, :shared_messages, false),
        groups: Keyword.get(opts, :groups, false),
        progress_seen: Keyword.get(opts, :progress_seen, false),
        park_closed_chats: Keyword.get(opts, :park_closed_chats, false),
        park_closed_chats_after_ms: Keyword.get(opts, :park_closed_chats_after_ms),
        agent_fixture_mode: Keyword.get(opts, :agent_fixture_mode, false),
        upload_cap: upload_cap
      ]

      relay_opts =
        case hosted_test_account do
          nil -> relay_opts
          account_ref -> Keyword.put(relay_opts, :hosted_test_account, account_ref)
        end

      {dashboard_opts, dashboard_origin} =
        dashboard_configuration(
          Keyword.get(opts, :dashboard),
          Keyword.get(opts, :join_name),
          public_origin,
          deployment_mode,
          certfile,
          keyfile
        )

      relay_opts =
        case {public_origin, dashboard_origin} do
          {origin, _dashboard_origin} when is_binary(origin) ->
            Keyword.put(relay_opts, :dashboard_origin, origin)

          {_public_origin, origin} when is_binary(origin) ->
            Keyword.put(relay_opts, :dashboard_origin, origin)

          _ ->
            relay_opts
        end

      relay_opts =
        maybe_add_join_configuration(relay_opts, opts, cacertfile)

      relay_opts =
        relay_opts
        |> Keyword.put(
          :company_recovery_owner_person,
          Keyword.get(dashboard_opts || [], :owner_person)
        )
        |> Keyword.put(:clock, Keyword.get(opts, :clock, &AttentionServer.Clock.now_ms/0))

      dashboard_opts =
        if dashboard_opts do
          dashboard_opts
          |> Keyword.put(:deployment_mode, deployment_mode)
          |> Keyword.put(:people, Keyword.get(opts, :people, false))
          |> Keyword.put(
            :push_relay_dispatcher,
            if(deployment_mode == :saas and apns_opts != nil, do: dispatcher_name)
          )
          |> Keyword.put(:public_origin, public_origin)
          |> Keyword.put(:hosted_addresses, hosted_addresses)
          |> Keyword.put(:invitations_configured, Keyword.has_key?(relay_opts, :join_configuration))
          |> Keyword.put(
            :hosted_testflight_url,
            if(deployment_mode == :saas,
              do: Keyword.get(dashboard_opts, :hosted_testflight_url),
              else: nil
            )
          )
        end

      web_opts = [
        relay: relay_name,
        certfile: certfile,
        keyfile: keyfile,
        cacertfile: cacertfile,
        port: Keyword.get(opts, :port, 0),
        ip: Keyword.get(opts, :ip, {127, 0, 0, 1})
      ]

      enroll_opts = [
        relay: relay_name,
        certfile: certfile,
        keyfile: keyfile,
        cacertfile: cacertfile,
        port: Keyword.get(opts, :enroll_port, 0),
        ip: Keyword.get(opts, :enroll_ip, {127, 0, 0, 1})
      ]

      owner_opts = [
        relay: relay_name,
        certfile: certfile,
        keyfile: keyfile,
        cacertfile: cacertfile,
        port: Keyword.get(opts, :owner_port, 0),
        ip: Keyword.get(opts, :owner_ip, {127, 0, 0, 1})
      ]

      children = [
        Supervisor.child_spec({Relay, relay_opts}, id: :relay),
        Supervisor.child_spec({ClientAPI.Listener, web_opts}, id: :client_api),
        Supervisor.child_spec({OwnerTLS, owner_opts}, id: :owner_tls)
      ]

      children =
        if dispatcher do
          {operation, dispatcher_opts} = dispatcher

          children ++
            [
              optional_child_spec(
                :push_dispatcher,
                PushDispatcher,
                dispatcher_opts,
                operation,
                :configuration,
                :worker
              )
            ]
        else
          children
        end

      children =
        if Keyword.get(opts, :enrollment_enabled, true) do
          children ++
            [
              optional_child_spec(
                :enrollment_https,
                EnrollmentHTTPS,
                enroll_opts,
                :enrollment_https,
                :listener_start,
                :worker
              )
            ]
        else
          children
        end

      children =
        if dashboard_opts do
          children ++
            [
              optional_child_spec(
                :dashboard_https,
                DashboardHTTPS,
                Keyword.put(dashboard_opts, :relay, relay_name),
                :dashboard_http,
                :listener_start,
                :supervisor
              )
            ]
        else
          children
        end

      children =
        if hosted_port do
          children ++
            [
              optional_child_spec(
                :hosted_http,
                HostedHTTP,
                [relay: relay_name, port: hosted_port, ip: {127, 0, 0, 1},
                 groups: Keyword.get(opts, :groups) == true and Keyword.get(opts, :shared_messages) == true],
                :hosted_http,
                :listener_start,
                :supervisor
              )
            ]
        else
          children
        end

      children =
        case {deployment_mode, Keyword.get(opts, :company_observer), dashboard_opts} do
          {:self_hosted, {module, _} = observer, dashboard}
          when is_atom(module) and is_list(dashboard) ->
            children ++
              [
                Supervisor.child_spec(
                  {AttentionServer.CompanyObserver.Worker,
                   [relay: relay_name, observer: observer]},
                  id: :company_observer
                )
              ]

          _ ->
            children
        end

      # Last, so it stops first: open change feeds get closing: server_shutdown
      # before the listeners carrying them stop.
      children =
        children ++
          [Supervisor.child_spec(ClientAPI.FeedShutdown, id: :client_api_feed_shutdown)]

      Supervisor.init(children, strategy: :rest_for_one)
    else
      _ -> raise ArgumentError, "missing server certificate or store configuration"
    end
  rescue
    error ->
      Diagnostics.failure(:server_startup, :configuration, error, :unavailable)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      Diagnostics.failure(:server_startup, :configuration, {kind, reason}, :unavailable)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp normalize_deployment_mode(mode) when mode in [:self_hosted, :saas], do: mode

  defp normalize_deployment_mode(_mode) do
    optional_warning("hosted_account", "invalid_deployment_mode")
    :invalid
  end

  defp normalize_upload_cap(:none), do: :none
  defp normalize_upload_cap(cap) when is_integer(cap) and cap > 0, do: cap

  defp normalize_upload_cap(_cap) do
    optional_warning("hosted_account", "invalid_upload_cap")
    :none
  end

  defp normalize_public_origin(value) do
    public_origin(value)
  end

  defp hosted_configuration(opts, deployment_mode, upload_cap, public_origin) do
    hosted_port = Keyword.get(opts, :hosted_port)
    hosted_test_account = Keyword.get(opts, :hosted_test_account)

    hosted_addresses =
      Map.new(
        [
          {:sign_in, :hosted_sign_in_url},
          {:sign_out, :hosted_sign_out_url},
          {:account, :hosted_account_url}
        ],
        fn {key, option} ->
          {key, hosted_address(Keyword.get(opts, option), public_origin)}
        end
      )

    requested? =
      not is_nil(hosted_port) or not is_nil(hosted_test_account) or
        Enum.any?(hosted_addresses, fn {_key, value} -> not is_nil(value) end)

    if deployment_mode == :saas and upload_cap == :none do
      Logger.notice("event=harklight_upload_cap_unconfigured feature=hosted_account")
    end

    cond do
      deployment_mode == :invalid ->
        {nil, %{}, nil}

      deployment_mode != :saas and requested? ->
        optional_warning("hosted_account", "saas_mode_required")
        {nil, %{}, nil}

      requested? and public_origin == :invalid ->
        optional_warning("hosted_account", "invalid_public_origin")
        {nil, %{}, nil}

      not is_nil(hosted_port) and
          not (is_integer(hosted_port) and hosted_port in 0..65_535) ->
        optional_warning("hosted_account", "invalid_listener_port")
        {nil, %{}, nil}

      Enum.any?(hosted_addresses, fn {_key, value} -> value == :invalid end) ->
        optional_warning("hosted_account", "invalid_address")
        {nil, %{}, nil}

      true ->
        {hosted_port, hosted_addresses, hosted_test_account}
    end
  end

  defp dashboard_configuration(nil, _join_name, _origin, _mode, _cert, _key), do: {nil, nil}

  defp dashboard_configuration(opts, join_name, origin, mode, certfile, keyfile)
       when is_list(opts) do
    if Keyword.keyword?(opts) do
      dashboard_port = Keyword.get(opts, :port)
      skill_path = Keyword.get(opts, :skill_path)
      owner_person = Keyword.get(opts, :owner_person)

      dashboard_origin =
        cond do
          is_binary(origin) ->
            origin

          origin == :invalid ->
            nil

          valid_join_name?(join_name) and is_integer(dashboard_port) and
              dashboard_port in 1..65_535 ->
            "https://#{join_name}:#{dashboard_port}"

          true ->
            nil
        end

      configured? =
        mode in [:self_hosted, :saas] and origin != :invalid and
          is_integer(dashboard_port) and dashboard_port in 0..65_535 and
          is_binary(skill_path) and skill_path != "" and is_binary(dashboard_origin) and
          (mode == :saas or (is_binary(owner_person) and owner_person != ""))

      if configured? do
        {Keyword.merge(opts,
           certfile: Keyword.get(opts, :certfile, certfile),
           keyfile: Keyword.get(opts, :keyfile, keyfile)
         ), dashboard_origin}
      else
        optional_warning("dashboard", "invalid_or_incomplete_configuration")
        {nil, nil}
      end
    else
      optional_warning("dashboard", "invalid_configuration")
      {nil, nil}
    end
  end

  defp dashboard_configuration(_opts, _join_name, _origin, _mode, _cert, _key) do
    optional_warning("dashboard", "invalid_configuration")
    {nil, nil}
  end

  defp valid_join_name?(name) when is_binary(name) do
    Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}\z/, name)
  end

  defp valid_join_name?(_), do: false

  defp maybe_add_join_configuration(relay_opts, opts, cacertfile) do
    case Keyword.get(opts, :join_name) do
      nil ->
        relay_opts

      name ->
        result =
          with true <- Keyword.get(opts, :enrollment_enabled, true),
               {:ok, ca} <- File.read(cacertfile),
               {:ok, configuration} <-
                 AttentionServer.GuidedJoin.configuration(
                   name,
                   Keyword.get(opts, :enroll_port),
                   Keyword.get(opts, :port, 0),
                   ca
                 ) do
            {:ok, configuration}
          else
            _ -> {:error, :invalid_join_configuration}
          end

        case result do
          {:ok, configuration} ->
            Keyword.put(relay_opts, :join_configuration, configuration)

          {:error, _reason} ->
            optional_warning("guided_join", "invalid_or_unreadable_configuration")
            relay_opts
        end
    end
  rescue
    _error ->
      optional_warning("guided_join", "invalid_configuration")
      relay_opts
  end

  defp optional_child_spec(id, module, opts, operation, phase, type) do
    %{
      id: id,
      start: {__MODULE__, :start_optional_child, [module, opts, operation, phase]},
      restart: :permanent,
      shutdown: 5_000,
      type: type,
      modules: [module]
    }
  end

  @doc false
  def start_optional_child(module, opts, operation, phase) do
    case apply(module, :start_link, [opts]) do
      {:ok, _pid} = started ->
        started

      {:ok, _pid, _state} = started ->
        started

      :ignore ->
        :ignore

      {:error, reason} ->
        Diagnostics.failure(operation, phase, reason, :unavailable)
        :ignore

      _other ->
        Diagnostics.failure(operation, phase, :invalid_configuration, :unavailable)
        :ignore
    end
  rescue
    error ->
      Diagnostics.failure(operation, phase, error, :unavailable)
      :ignore
  catch
    kind, reason ->
      Diagnostics.failure(operation, phase, {kind, reason}, :unavailable)
      :ignore
  end

  defp optional_warning(feature, reason) do
    Logger.warning(
      "event=harklight_optional_feature_disabled feature=#{feature} reason=#{reason}"
    )
  end

  # The configured public base address, normalized to an origin, or nil when unset.
  defp public_origin(url), do: BrowserOrigin.normalize(url)

  # A hosted address is an absolute https URL or a path resolved against the
  # public base address; nil when unset.
  defp hosted_address(nil, _origin), do: nil

  defp hosted_address("/" <> _ = path, origin) when is_binary(origin) do
    if String.contains?(path, [" ", "#", "//"]), do: :invalid, else: origin <> path
  end

  defp hosted_address("https://" <> _ = url, _origin) do
    case URI.parse(url) do
      %URI{host: host, userinfo: nil, fragment: nil} when is_binary(host) and host != "" -> url
      _ -> :invalid
    end
  end

  defp hosted_address(_, _), do: :invalid

  defp child(server, id) do
    case Enum.find(Supervisor.which_children(server), fn {child_id, _, _, _} -> child_id == id end) do
      {^id, pid, _, _} when is_pid(pid) -> pid
      _ -> raise "#{id} child is unavailable"
    end
  end
end
