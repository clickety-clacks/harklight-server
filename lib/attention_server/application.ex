defmodule AttentionServer.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The release loads library code on first use (rel/env.sh.eex). The
    # Server's own modules are all loaded here, as they were when the release
    # loaded everything, so `function_exported?/3` and existing-atom lookups
    # on them do not depend on what has run so far.
    :ok = :code.ensure_modules_loaded(Application.spec(:attention_server, :modules))

    # Change-log subscribers (client API v2 feeds) register here per person.
    registry = {Registry, keys: :duplicate, name: AttentionServer.ChangeLog.Registry}
    :ok = AttentionServer.ApiVersions.Connections.init_cache()

    children =
      if Application.get_env(:attention_server, :postgres_server, false) do
        [registry, {AttentionServer.PostgresServer, []}]
      else
        case Application.get_env(:attention_server, :server) do
          nil -> [registry]
          opts when is_list(opts) -> [registry, {AttentionServer.Server, opts}]
        end
      end

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AttentionServer.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
