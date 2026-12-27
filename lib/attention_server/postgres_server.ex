defmodule AttentionServer.PostgresServer do
  @moduledoc false

  use Supervisor

  alias AttentionServer.{BrowserOrigin, ClientAPI, HTTP2FeedHandler}
  alias AttentionServer.PostgresServer.Handoff
  alias AttentionServer.Repository.Postgres.{Config, Identities, Pool, WakeListener}

  def start_link([]) do
    env = System.get_env()
    build_info = Path.expand("../../BUILD_INFO", Application.app_dir(:attention_server))

    with {:ok, plan} <- Handoff.load(env, build_info),
         {:ok, {:postgres, database}} <- Config.from_env(env),
         {:ok, device, web} <- listener_options(env) do
      Supervisor.start_link(__MODULE__, {plan, database, device, web})
    end
  end

  @impl true
  def init({plan, database, device, web}) do
    children = [
      %{id: :postgres_pool, start: {Pool, :start_serving, [plan.publication]}, shutdown: :infinity},
      # Wakes from other Servers sharing the database (see Postgres.Wake).
      Supervisor.child_spec({WakeListener, database}, id: :postgres_wake_listener),
      Supervisor.child_spec({ClientAPI.Listener, device}, id: :client_api),
      Supervisor.child_spec({Bandit, web}, id: :web_listener),
      Supervisor.child_spec({Handoff, plan}, id: :startup_acknowledgement)
    ]

    # A child failure closes the entire subtree. The application supervisor
    # restarts through start_link so the cutoff, package and pool are rechecked.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 0)
  end

  @doc false
  def listener_options(env) do
    with "self_hosted" <- Map.get(env, "ATTENTION_SERVER_DEPLOYMENT_MODE", "self_hosted"),
         {:ok, device_port} <- port(env["ATTENTION_SERVER_PORT"]),
         {:ok, web_port} <- port(env["ATTENTION_SERVER_DASHBOARD_PORT"]),
         {:ok, device_ip} <- bind(env["ATTENTION_SERVER_BIND"]),
         {:ok, web_ip} <- bind(env["ATTENTION_SERVER_DASHBOARD_BIND"]),
         {:ok, origin} <- origin(env, web_port),
         {:ok, tls} <- tls(env),
         {:ok, cap} <- upload_cap(Map.get(env, "ATTENTION_SERVER_UPLOAD_CAP_BYTES", "none")) do
      shared? = env["ATTENTION_SERVER_SHARED_MESSAGES"] == "1"

      router = [
        repository: :postgres,
        deployment_mode: :self_hosted,
        feature_flags_path: env["ATTENTION_SERVER_FEATURE_FLAGS_PATH"],
        upload_cap: cap,
        shared_messages: shared?,
        groups: shared? and env["ATTENTION_SERVER_GROUPS"] == "1"
      ]

      device =
        [
          ip: device_ip,
          port: device_port,
          certfile: tls.cert,
          keyfile: tls.key,
          cacertfile: tls.ca
        ] ++ router

      web = [
        ip: web_ip,
        port: web_port,
        scheme: :https,
        certfile: tls.web_cert,
        keyfile: tls.web_key,
        plug: {ClientAPI.Router, [relay: nil, auth: {:browser, Identities, origin}] ++ router},
        thousand_island_options: [
          handler_module: HTTP2FeedHandler,
          transport_options: [supported_groups: AttentionServer.TLS.groups()]
        ] ++ AttentionServer.Server.acceptor_options(),
        startup_log: false
      ]

      {:ok, device, web}
    else
      {:error, _} = error -> error
      _ -> {:error, :postgres_self_hosted_required}
    end
  end

  defp port(value) when is_binary(value) do
    case Integer.parse(value) do
      {port, ""} when port in 0..65_535 -> {:ok, port}
      _ -> {:error, :postgres_listener_port_required}
    end
  end

  defp port(_), do: {:error, :postgres_listener_port_required}

  defp bind(value) do
    case :inet.parse_address(String.to_charlist(value || "127.0.0.1")) do
      {:ok, _} = result -> result
      _ -> {:error, :postgres_listener_bind_invalid}
    end
  end

  defp origin(env, port) do
    configured = env["ATTENTION_SERVER_PUBLIC_BASE_URL"]
    join_name = env["ATTENTION_SERVER_JOIN_NAME"]
    fallback = if join_name && port > 0, do: "https://#{join_name}:#{port}"

    case BrowserOrigin.normalize(configured || fallback) do
      value when is_binary(value) -> {:ok, value}
      _ -> {:error, :postgres_web_origin_required}
    end
  end

  defp tls(env) do
    cert = env["ATTENTION_SERVER_CERTFILE"]
    key = env["ATTENTION_SERVER_KEYFILE"]
    ca = env["ATTENTION_SERVER_CACERTFILE"]
    web_cert = env["ATTENTION_SERVER_DASHBOARD_CERTFILE"] || cert
    web_key = env["ATTENTION_SERVER_DASHBOARD_KEYFILE"] || key

    if Enum.all?([cert, key, ca, web_cert, web_key], &(is_binary(&1) and File.regular?(&1))) do
      {:ok, %{cert: cert, key: key, ca: ca, web_cert: web_cert, web_key: web_key}}
    else
      {:error, :postgres_listener_tls_required}
    end
  end

  defp upload_cap("none"), do: {:ok, :none}

  defp upload_cap(value) do
    case Integer.parse(value) do
      {cap, ""} when cap > 0 -> {:ok, cap}
      _ -> {:error, :postgres_upload_cap_invalid}
    end
  end
end
