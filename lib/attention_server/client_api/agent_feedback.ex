defmodule AttentionServer.ClientAPI.AgentFeedback do
  @moduledoc "Agent feedback and optional intent transport. Neither creates messages."
  @behaviour AttentionServer.ClientAPI.Routes
  import Plug.Conn, only: [get_req_header: 2]
  alias AttentionServer.{Relay, ClientAPI.AgentWrites, ClientAPI.Errors}

  def routes, do: [{"POST", ["agent", "feedback"], :send_feedback}]

  def tool(conn),
    do:
      List.first(get_req_header(conn, "harklight-tool")) ||
        conn.method <> " " <> conn.request_path

  def note_intent(conn, relay) do
    case get_req_header(conn, "harklight-intent") do
      [encoded] ->
        case :unicode.characters_to_binary(URI.decode(encoded), :utf8, :utf8) do
          text when is_binary(text) -> Relay.agent_log_append(relay, :intent, tool(conn), text)
          _ -> :ok
        end

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  def send_feedback(conn, ctx) do
    with {:ok, %{"feedback" => text}, conn} when is_binary(text) <-
           AgentWrites.json_body(conn, []),
         :ok <- Relay.agent_log_append(ctx.relay, :feedback, tool(conn), text) do
      Errors.send_json(conn, 200, %{"acknowledged" => true})
    else
      {:ok, _, conn} -> Errors.send_error(conn, "invalid_field", field: "feedback")
      {:error, reason, field, conn} -> Errors.send_error(conn, reason, field: field)
      {:error, _, _} -> Errors.send_error(conn, "invalid_field")
      _ -> Errors.send_error(conn, "retry_later")
    end
  end
end
