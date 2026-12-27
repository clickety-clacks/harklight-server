defmodule AttentionServer.ClientAPI.Listener do
  @moduledoc """
  The device listener for client API v2: Bandit over TLS 1.3 with mutual TLS,
  HTTP/2 through ALPN and HTTP/1.1, serving `/v2` only.

  It is the only listener on the device port. It admits enrolled device
  certificates and owner-registered agent certificates.
  """

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.{EnrolledLeafVerify, HTTP2FeedHandler}

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Options: `relay`, `certfile`, `keyfile`, `cacertfile`, `port` (default 0),
  `ip` (default loopback), and `routes` / `max_in_flight` for the router.
  With `repository: :postgres`, supply `deployment_mode` and start the pool
  before the listener. Certificate authority and request dispatch use PostgreSQL.
  Tests can shorten the transport deadline with `read_timeout`.
  """
  def start_link(opts) do
    {authority, router_opts} = router_options(opts)

    Bandit.start_link(
      plug: {Router, router_opts ++ Keyword.take(opts, [:routes, :max_in_flight])},
      scheme: :https,
      ip: Keyword.get(opts, :ip, {127, 0, 0, 1}),
      port: Keyword.get(opts, :port, 0),
      certfile: Keyword.fetch!(opts, :certfile),
      keyfile: Keyword.fetch!(opts, :keyfile),
      startup_log: false,
      thousand_island_options:
        [
          handler_module: HTTP2FeedHandler,
          transport_options: [
            versions: [:"tlsv1.3"],
            supported_groups: AttentionServer.TLS.groups(),
            verify: :verify_peer,
            verify_fun: EnrolledLeafVerify.client_api(authority),
            fail_if_no_peer_cert: true,
            cacertfile: Keyword.fetch!(opts, :cacertfile),
            reuseaddr: true,
            session_tickets: :disabled,
            early_data: :disabled
          ]
        ] ++ AttentionServer.Server.acceptor_options() ++ Keyword.take(opts, [:read_timeout])
    )
  end

  defp router_options(opts) do
    case Keyword.get(opts, :repository, :format32) do
      :format32 ->
        relay = Keyword.fetch!(opts, :relay)
        {relay, [relay: relay, auth: :device]}

      :postgres ->
        mode = Keyword.fetch!(opts, :deployment_mode)

        router_opts =
          [relay: nil, auth: :device, repository: :postgres, deployment_mode: mode] ++
            Keyword.take(opts, [:feature_flags_path, :upload_cap, :shared_messages, :groups])

        {{:postgres, mode}, router_opts}
    end
  end

  @doc "The bound port."
  def port(listener) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    port
  end
end
