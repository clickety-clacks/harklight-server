defmodule AttentionServer.ClientAPI.BrowserPush do
  @moduledoc false
  @behaviour AttentionServer.ClientAPI.Routes
  import Plug.Conn
  alias AttentionServer.{BrowserAuth, JSON, Relay}
  alias AttentionServer.ClientAPI.Errors

  @impl true
  def routes do
    [
      {"GET", ["browser-push", "subscription"], :get},
      {"PUT", ["browser-push", "subscription"], :put},
      {"DELETE", ["browser-push", "subscription"], :delete},
      {"GET", ["browser-push", "intents", :intent_id], :intent}
    ]
  end

  def intent(conn, ctx), do: request(conn, ctx, {:intent, ctx.params.intent_id})
  def get(conn, ctx), do: request(conn, ctx, :get)

  def delete(conn, ctx),
    do: request(conn, ctx, {:delete, get_req_header(conn, "harklight-push-session")})

  def put(conn, %{principal: %{kind: :browser}} = ctx) do
    # Check capability before reading a body so disabled mutations always return 404.
    case Relay.browser_push(ctx.relay, ctx.principal, :get) do
      {:ok, %{"supported" => true}} ->
        headers = get_req_header(conn, "harklight-push-session")

        case Relay.browser_push(ctx.relay, ctx.principal, {:check_guard, headers}) do
          {:ok, _guard} ->
            with {:ok, body, conn} <- read_body(conn),
                 {:ok, input} <- JSON.decode_line(body <> "\n") do
              request(conn, ctx, {:put, input, headers, presented(conn)})
            else
              _ -> Errors.send_error(conn, "invalid_field", field: "subscription")
            end

          error ->
            respond(conn, error)
        end

      {:ok, _} ->
        Errors.send_error(conn, "not_found")

      error ->
        respond(conn, error)
    end
  end

  def put(conn, ctx),
    do: request(conn, ctx, {:put, nil, get_req_header(conn, "harklight-push-session"), []})

  # The session of every account this browser is signed in to.
  defp presented(conn) do
    {newest, accounts} = BrowserAuth.all_cookies(conn)

    for value <- [newest | Enum.map(accounts, &elem(&1, 1))],
        is_binary(value),
        do: BrowserAuth.hash(value)
  end

  defp request(conn, ctx, operation),
    do: respond(conn, Relay.browser_push(ctx.relay, ctx.principal, operation))

  defp respond(conn, {:ok, body}),
    do: Errors.send_json(put_resp_header(conn, "cache-control", "no-store"), 200, body)

  defp respond(conn, :ok),
    do: conn |> put_resp_header("cache-control", "no-store") |> send_resp(204, "")

  defp respond(conn, {:error, reason})
       when reason in [:forbidden, :unauthorized, :not_found, :stale_request],
       do: Errors.send_error(conn, Atom.to_string(reason))

  defp respond(conn, {:error, :invalid_session_guard}),
    do: Errors.send_error(conn, "invalid_field", field: "session_guard")

  defp respond(conn, {:error, :invalid_field}),
    do: Errors.send_error(conn, "invalid_field", field: "subscription")

  defp respond(conn, _), do: Errors.send_error(conn, "storage_unavailable")
end
