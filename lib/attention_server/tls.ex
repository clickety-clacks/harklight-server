defmodule AttentionServer.TLS do
  @moduledoc false

  alias AttentionServer.Diagnostics

  # Retain the runtime's classical groups on older supported installations.
  def groups do
    groups = :ssl.groups(:default)

    if :x25519mlkem768 in :ssl.groups() do
      [:x25519mlkem768 | List.delete(groups, :x25519mlkem768)]
    else
      groups
    end
  end

  def start_acceptor(listener, operation, serve) do
    with {:ok, {_ip, port}} <-
           Diagnostics.result(operation, :listener_address, :ssl.sockname(listener), :unavailable),
         {:ok, supervisor} <-
           Diagnostics.result(operation, :worker_start, Task.Supervisor.start_link(), :unavailable) do
      state = %{listener: listener, supervisor: supervisor, port: port}

      result =
        Task.Supervisor.start_child(supervisor, fn ->
          accept_loop(listener, supervisor, operation, serve)
        end)

      case Diagnostics.result(operation, :worker_start, result, :unavailable) do
        {:ok, _} ->
          {:ok, state}

        error ->
          stop_acceptor(state)
          {:stop, error}
      end
    else
      error -> {:stop, error}
    end
  end

  def stop_acceptor(state) do
    :ssl.close(state.listener)
    Supervisor.stop(state.supervisor, :normal)
  end

  defp accept_loop(listener, supervisor, operation, serve) do
    case :ssl.transport_accept(listener) do
      {:ok, socket} ->
        case Task.Supervisor.start_child(supervisor, fn -> await_socket(serve) end) do
          {:ok, worker} ->
            case :ssl.controlling_process(socket, worker) do
              :ok ->
                send(worker, {:socket, socket})

              {:error, reason} ->
                Diagnostics.failure(operation, :socket_control, reason, :closed)
                send(worker, :abort)
                :ssl.close(socket)
            end

          {:error, reason} ->
            Diagnostics.failure(operation, :worker_start, reason, :closed)
            :ssl.close(socket)
        end

        accept_loop(listener, supervisor, operation, serve)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Diagnostics.failure(operation, :accept, reason, :retry_100ms)
        Process.sleep(100)
        accept_loop(listener, supervisor, operation, serve)
    end
  end

  defp await_socket(serve) do
    receive do
      {:socket, socket} -> serve.(socket)
      :abort -> :ok
    end
  end
end
