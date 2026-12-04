defmodule AttentionServer.Repository.Postgres.Pool do
  @moduledoc false

  use GenServer

  alias AttentionServer.Repository.Postgres.{Config, Repo, ServePublication, Transaction}

  @ready_timeout 5_000

  def start_from_env(env \\ System.get_env()) do
    case Config.from_env(env) do
      {:ok, {:postgres, opts}} -> start_ready(opts)
      {:ok, :sqlite} -> {:error, :postgres_disabled}
      {:error, _} = error -> error
    end
  end

  def child_spec(config) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}, type: :supervisor}
  end

  # The normal Server supervisor still selects FORMAT32. Isolated backend
  # callers start this pool explicitly after applying the migration.
  def start_link(config) do
    if Application.get_env(:attention_server, :postgres_repository, false) == true do
      start_ready(config)
    else
      {:error, :postgres_disabled}
    end
  end

  def start_serving(expected) do
    with {:ok, {:postgres, config}} <- Config.from_env(System.get_env()) do
      GenServer.start_link(__MODULE__, {config, expected})
    else
      {:ok, :sqlite} -> {:error, :postgres_disabled}
      {:error, _} = error -> error
    end
  end

  @impl true
  def init({config, expected}) do
    Process.flag(:trap_exit, true)
    owner = self()
    opts = Keyword.put(config, :after_connect, &admit_connection(&1, expected, owner))

    case Repo.start_link(repo_options(opts)) do
      {:ok, repo} ->
        receive do
          {:publication_checked, :ok} ->
            {:ok, repo}

          {:publication_checked, {:error, reason}} ->
            Supervisor.stop(repo)
            {:stop, reason}

          {:EXIT, ^repo, reason} ->
            {:stop, reason}
        after
          @ready_timeout ->
            Supervisor.stop(repo)
            {:stop, :postgres_runtime_database_unavailable}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info({:publication_checked, :ok}, repo), do: {:noreply, repo}

  def handle_info({:publication_checked, {:error, reason}}, repo),
    do: {:stop, {:shutdown, reason}, repo}

  def handle_info({:EXIT, repo, reason}, repo), do: {:stop, reason, nil}

  @impl true
  def terminate(_reason, nil), do: :ok
  def terminate(_reason, repo), do: Supervisor.stop(repo)

  # DBConnection runs this on the new session before adding it to the pool.
  # Query that session directly so the check also applies after reconnect.
  defp admit_connection(connection, expected, owner) do
    result =
      Postgrex.transaction(connection, fn checked_out ->
        query = &Postgrex.query(checked_out, &1, &2, log: false)

        with {:ok, _} <- query.("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", []) do
          ServePublication.verify_active(query, expected)
        end
      end)

    case result do
      {:ok, :ok} ->
        send(owner, {:publication_checked, :ok})
        :ok

      {:ok, {:error, reason}} when is_atom(reason) ->
        send(owner, {:publication_checked, {:error, reason}})
        refuse_connection()

      _ ->
        refuse_connection()
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> refuse_connection()
  end

  defp refuse_connection do
    # DBConnection.run/3 checks in on ordinary exceptions and exits. Terminate
    # its admission task so the connection monitor disconnects the socket.
    Process.exit(self(), :kill)
  end

  defp repo_options(config), do: config |> Keyword.put_new(:pool_size, 4) |> Keyword.put(:name, Repo)

  defp start_ready(config) do
    with {:ok, pid} <- Repo.start_link(repo_options(config)) do
      case Transaction.verify_ready() do
        :ok ->
          {:ok, pid}

        {:error, _} = error ->
          Supervisor.stop(pid)
          error
      end
    end
  end
end
