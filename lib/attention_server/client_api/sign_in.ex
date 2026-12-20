defmodule AttentionServer.ClientAPI.SignIn do
  @moduledoc false

  import Plug.Conn

  alias AttentionServer.{JSON, Relay}
  alias AttentionServer.ClientAPI.{Auth, Errors}
  @behaviour AttentionServer.ClientAPI.Routes

  @request_limit 4 * 1024

  @impl true
  def routes do
    [
      {"POST", ["auth", "migration-grants"], :migration_grant},
      {"POST", ["auth", "migration-complete"], :migration_complete}
    ]
  end

  def migration_grant(conn, ctx) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Relay.migration_grant(ctx.relay, ctx.principal) do
      {:ok, grant} -> Errors.send_json(conn, 200, grant)
      {:error, :unauthorized} ->
        cause = if ctx.principal.session_id, do: :certificate_required, else: :migration_grant_unauthorized
        Auth.refused(conn, cause)
        Errors.send_error(conn, "unauthorized")
      error -> send_failure(conn, error)
    end
  end

  def migration_complete(conn, ctx) do
    handle_json(conn, fn
      conn, %{"signature" => signature} when is_binary(signature) ->
        case Relay.finish_migration(ctx.relay, ctx.principal, signature) do
          :ok -> send_resp(conn, 204, "")
          {:error, :unauthorized} ->
            Auth.refused(conn, :migration_activation_unauthorized, ctx.principal.key)
            Errors.send_error(conn, "unauthorized")
          error -> send_failure(conn, error)
        end

      conn, _ ->
        Errors.send_error(conn, "invalid_field", field: "signature")
    end)
  end

  def methods(conn, relay) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Relay.native_sign_in_methods(relay) do
      {:ok, methods} -> Errors.send_json(conn, 200, %{"methods" => methods})
      error -> send_failure(conn, error)
    end
  catch
    :exit, _ -> Errors.send_error(conn, "retry_later")
  end

  def create_transaction(conn, relay) do
    handle_json(conn, fn
      conn, %{"verifier_hash" => hash} ->
        case Relay.create_native_transaction(relay, hash) do
          {:ok, reference} -> Errors.send_json(conn, 200, %{"transaction" => reference})
          {:error, :invalid_verifier_hash} -> Errors.send_error(conn, "invalid_field", field: "verifier_hash")
          error -> send_failure(conn, error)
        end

      conn, _ ->
        Errors.send_error(conn, "invalid_field", field: "verifier_hash")
    end)
  end

  def redeem(conn, relay) do
    handle_json(conn, fn conn, request ->
      case Relay.redeem_native_transaction(relay, request) do
        {:ok, result} ->
          record_redemption(conn, relay, request, result)
          Errors.send_json(conn, 200, result)

        {:error, :disabled} = error ->
          send_failure(conn, error)

        error ->
          record_refusal(conn, relay, request, error)
          send_failure(conn, error)
      end
    end)
  end

  # A "token" request is the app swapping its device certificate for a session on
  # its own, not a person signing in. A repeat of a redemption that already
  # succeeded is the same sign-in.
  defp record_redemption(_conn, _relay, %{"token" => _}, _result), do: :ok
  defp record_redemption(_conn, _relay, _request, %{"duplicate" => true}), do: :ok

  defp record_redemption(conn, relay, _request, result) do
    Relay.record_activity(relay, %{
      kind: "sign_in",
      actor_person_id: result["person_id"],
      device_id: result["device_id"],
      method: "app",
      address: conn.remote_ip,
      detail: proved_by(result["method"])
    })
  end

  defp record_refusal(_conn, _relay, %{"token" => _}, _error), do: :ok

  defp record_refusal(conn, relay, request, {:error, reason}) do
    Relay.record_activity(relay, %{
      kind: "sign_in_failed",
      native_transaction: request["transaction"],
      method: "app",
      address: conn.remote_ip,
      detail: refusal(reason)
    })
  end

  defp record_refusal(_conn, _relay, _request, _error), do: :ok

  defp proved_by("owner_code"), do: "with a one-time code"
  defp proved_by("passkey"), do: "with a passkey"
  defp proved_by(_), do: nil

  defp refusal(:unauthorized), do: "refused"
  defp refusal(:invalid_request), do: "request refused"
  defp refusal(:storage_unavailable), do: "server could not check it"
  defp refusal(reason) when is_atom(reason), do: String.replace(Atom.to_string(reason), "_", " ")
  defp refusal(_), do: "refused"

  defp handle_json(conn, handler) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case read_body(conn, length: @request_limit, read_length: @request_limit) do
      {:ok, raw, conn} ->
        case JSON.decode_line(raw <> "\n") do
          {:ok, %{} = request} -> handler.(conn, request)
          _ -> Errors.send_error(conn, "invalid_field")
        end

      {:more, _raw, conn} ->
        Errors.send_error(conn, "payload_too_large")

      {:error, _reason} ->
        Errors.send_error(conn, "invalid_field")
    end
  catch
    :exit, _ -> Errors.send_error(conn, "retry_later")
  end

  defp send_failure(conn, {:error, :disabled}), do: Errors.send_error(conn, "not_found")
  defp send_failure(conn, {:error, :invalid_request}), do: Errors.send_error(conn, "invalid_field")
  defp send_failure(conn, {:error, :unauthorized}), do: Errors.send_error(conn, "unauthorized")
  defp send_failure(conn, {:error, reason}) when reason in [:link_expired, :link_invalid, :link_used],
    do: Errors.send_error(conn, Atom.to_string(reason))

  defp send_failure(conn, {:error, :already_migrated}), do: Errors.send_error(conn, "already_migrated")
  defp send_failure(conn, _), do: Errors.send_error(conn, "storage_unavailable")
end
