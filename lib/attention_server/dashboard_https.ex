defmodule AttentionServer.DashboardHTTPS do
  @moduledoc """
  Opt-in HTTPS host page for one-use owner sign-in and authorized device metadata.

  The operator pins its name, TLS certificate, account-owner person and port.
  The listener does not start unless the server receives dashboard configuration.

  In `saas` deployment mode no account-owner person is configured, so the
  account-wide view is unreachable; a configured public origin replaces the
  listener's own host and port in links and in the form-origin check.

  The listener also serves client API v2 at `/v2` for signed-in browsers and
  offers HTTP/2 through ALPN beside HTTP/1.1.
  """

  use Supervisor

  alias AttentionServer.{
    ClientAPI,
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    Diagnostics,
    HTTP2FeedHandler,
    Relay
  }

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    relay = Keyword.fetch!(opts, :relay)
    hosted? = Keyword.get(opts, :deployment_mode, :self_hosted) == :saas
    owner_person = if hosted?, do: nil, else: Keyword.fetch!(opts, :owner_person)
    sessions_name = {:global, {__MODULE__, relay}}

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions_name,
      configured_owner_person: owner_person,
      origin: Relay.dashboard_origin(relay),
      people: not hosted? and Keyword.get(opts, :people, false),
      setup_secret_sha256: Keyword.get(opts, :setup_secret_sha256)
    }

    children = [
      Supervisor.child_spec(
        {DashboardBrowserSession,
         relay: relay,
         name: sessions_name},
        id: :dashboard_sessions
      ),
      Supervisor.child_spec(
        {Bandit,
         plug:
           {ClientAPI.WebOrigin,
            [
              dashboard:
                {DashboardReadHTTP,
                 backend: {DashboardBackend, backend},
                 skill_path: Keyword.fetch!(opts, :skill_path),
                 expected_origin: Keyword.get(opts, :public_origin),
                 hosted: hosted?,
                 invitations_configured: Keyword.get(opts, :invitations_configured, false),
                 hosted_addresses: Keyword.get(opts, :hosted_addresses, %{}),
                 hosted_testflight_url: Keyword.get(opts, :hosted_testflight_url),
                 skill_path_saas: Keyword.get(opts, :skill_path_saas),
                 skill_path_core: Keyword.get(opts, :skill_path_core)},
              relay: relay,
              push_relay_dispatcher: Keyword.get(opts, :push_relay_dispatcher),
              backend: {DashboardBackend, backend},
              agent_connect:
                if(hosted?,
                  do: is_binary(Keyword.get(opts, :public_origin)),
                  else: {:self_hosted, Keyword.get(opts, :public_origin)}
                ),
              expected_origin: Keyword.get(opts, :public_origin)
            ] ++ client_api_routes(opts)},
         scheme: :https,
         ip: Keyword.fetch!(opts, :ip),
         port: Keyword.fetch!(opts, :port),
         certfile: Keyword.fetch!(opts, :certfile),
         keyfile: Keyword.fetch!(opts, :keyfile),
         thousand_island_options: [
           handler_module: HTTP2FeedHandler,
           transport_options: [supported_groups: AttentionServer.TLS.groups()]
         ] ++ AttentionServer.Server.acceptor_options(),
         startup_log: false},
        id: :dashboard_listener
      )
    ]

    Diagnostics.result(
      :dashboard_http,
      :listener_start,
      Supervisor.init(children, strategy: :rest_for_one),
      :unavailable
    )
  rescue
    error ->
      Diagnostics.failure(:dashboard_http, :configuration, error, :unavailable)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      Diagnostics.failure(:dashboard_http, :configuration, {kind, reason}, :unavailable)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Test seam: client API route modules replacing the router's own.
  defp client_api_routes(opts) do
    case Keyword.fetch(opts, :client_api_routes) do
      {:ok, routes} -> [routes: routes]
      :error -> []
    end
  end
end
