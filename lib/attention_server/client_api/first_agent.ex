defmodule AttentionServer.ClientAPI.FirstAgent do
  @moduledoc false

  import Plug.Conn

  alias AttentionServer.{JSON, Relay}
  alias AttentionServer.ClientAPI.{Errors, Router}
  alias Mint.HTTP1

  @behaviour AttentionServer.ClientAPI.Routes

  @impl true
  def routes do
    [
      {"GET", ["onboarding", "first-agent"], :handle},
      {"POST", ["onboarding", "first-agent"], :handle}
    ]
  end

  def handle(conn, ctx) do
    case Relay.first_agent_binding(ctx.relay, ctx.principal) do
      {:ok, socket, binding} -> dispatch(conn, socket, binding)
      {:error, reason} -> send_result(conn, {:error, reason})
    end
  end

  defp dispatch(%{query_string: ""} = conn, socket, binding) do
    case read_body(conn) do
      {:ok, raw, conn} ->
        case operation(conn.method, raw) do
          {:ok, request} ->
            # Hosted can ask this same Relay about historical agent connections.
            # Keep the socket wait on the request process, after the Relay read.
            send_result(conn, call_hosted(socket, Map.merge(binding, request)))

          :error ->
            send_result(conn, {:error, :invalid_request})
        end

      {_, _, conn} ->
        send_result(conn, {:error, :invalid_request})

      {:error, _} ->
        send_result(conn, {:error, :invalid_request})
    end
  end

  defp dispatch(conn, _socket, _binding), do: send_result(conn, {:error, :invalid_request})

  defp operation("GET", ""), do: {:ok, %{"operation" => "read"}}

  defp operation("POST", body) do
    case JSON.decode_line(body <> "\n") do
      {:ok, %{"action" => action} = input} when map_size(input) == 1 and action in ~w(opened dismissed) ->
        {:ok, %{"operation" => "record", "action" => action}}

      _ ->
        :error
    end
  end

  defp operation(_, _), do: :error

  defp call_hosted(path, request) do
    timeout = Router.request_timeout_ms()
    deadline = System.monotonic_time(:millisecond) + timeout

    options = [hostname: "localhost", mode: :passive, transport_opts: [timeout: timeout]]

    with {:ok, conn} <- HTTP1.connect(:http, {:local, path}, 0, options) do
      try do
        headers = [{"host", "localhost"}, {"content-type", "application/json"}, {"connection", "close"}]

        with {:ok, conn, ref} <-
               HTTP1.request(conn, "POST", "/internal/first-agent/v1", headers, JSON.encode!(request)),
             {:ok, status, body} <- receive_reply(conn, ref, deadline, nil, []) do
          result(request["operation"], status, body)
        else
          _ -> {:error, :unavailable}
        end
      after
        HTTP1.close(conn)
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp receive_reply(conn, ref, deadline, status, body) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    case HTTP1.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        case Enum.reduce(responses, {status, body, false}, &response_part(&1, ref, &2)) do
          {status, body, true} ->
            {:ok, status, body |> Enum.reverse() |> IO.iodata_to_binary()}

          {status, body, false} when remaining > 0 ->
            receive_reply(conn, ref, deadline, status, body)

          _ ->
            {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp response_part({:status, ref, status}, ref, {_, body, done}), do: {status, body, done}
  defp response_part({:data, ref, chunk}, ref, {status, body, done}), do: {status, [chunk | body], done}
  defp response_part({:done, ref}, ref, {status, body, _}), do: {status, body, true}
  defp response_part(_, _, response), do: response

  defp result("record", 204, ""), do: :ok

  defp result("read", 200, body) do
    case JSON.decode_line(body <> "\n") do
      {:ok, %{"eligible" => eligible} = dto} when is_boolean(eligible) and map_size(dto) == 1 ->
        {:ok, eligible}

      _ ->
        {:error, :unavailable}
    end
  end

  defp result(_, status, body) do
    case {status, JSON.decode_line(body <> "\n")} do
      {400, {:ok, %{"error" => "invalid_request"} = dto}} when map_size(dto) == 1 -> {:error, :invalid_request}
      {403, {:ok, %{"error" => "forbidden"} = dto}} when map_size(dto) == 1 -> {:error, :forbidden}
      {404, {:ok, %{"error" => "unsupported"} = dto}} when map_size(dto) == 1 -> {:error, :unsupported}
      _ -> {:error, :unavailable}
    end
  end

  defp send_result(conn, {:ok, eligible}), do: Errors.send_json(conn, 200, %{"eligible" => eligible})
  defp send_result(conn, :ok), do: send_resp(conn, 204, "")
  defp send_result(conn, {:error, :invalid_request}), do: Errors.send_error(conn, "invalid_field")
  defp send_result(conn, {:error, :forbidden}), do: Errors.send_error(conn, "forbidden")
  defp send_result(conn, {:error, :unsupported}), do: Errors.send_error(conn, "not_found")
  defp send_result(conn, {:error, :unavailable}), do: Errors.send_error(conn, "retry_later")
end
