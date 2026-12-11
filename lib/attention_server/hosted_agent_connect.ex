defmodule AttentionServer.HostedAgentConnect do
  @moduledoc """
  Hosted browser approval for a pending agent certificate. A browser reference
  selects an attempt for the Hosted component. Only the initiating agent's
  secret can read or cancel it on the public transport.
  """

  import Plug.Conn

  alias AttentionServer.{Engine, EnrollmentHTTPS, JSON, Relay}
  alias AttentionServer.ClientAPI.Errors

  # Match the enrollment listener's JSON request size.
  @max_body 32 * 1024

  def public_request(conn, relay, operation, mode \\ true) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case public_body(conn) do
      {:ok, request, conn} ->
        result =
          if mode == :standalone,
            do: Relay.standalone_agent_connect(relay, operation, request),
            else: Relay.hosted_agent_connect(relay, operation, request)

        case result do
          {:ok, response} -> Errors.send_json(conn, 200, response)
          {:error, error} -> Errors.send_error(conn, to_string(error))
        end

      {:error, error, conn} ->
        Errors.send_error(conn, to_string(error))
    end
  end

  defp public_body(conn) do
    case read_body(conn, length: @max_body, read_length: @max_body) do
      {:ok, raw, conn} ->
        case JSON.decode_line(raw <> "\n", @max_body + 1) do
          {:ok, request} when is_map(request) -> {:ok, request, conn}
          _ -> {:error, :invalid_field, conn}
        end

      {:more, _, conn} ->
        {:error, :payload_too_large, conn}

      {:error, _} ->
        {:error, :invalid_field, conn}
    end
  end

  @doc false
  def execute(
        engine,
        %{native: native} = configuration,
        :start,
        %{
          "request_id" => request_id,
          "public_certificate" => pem,
          "label" => label,
          "status_secret_hash" => hash
        } = request,
        _now
      )
      when map_size(request) == 4 and is_binary(request_id) and byte_size(request_id) > 0 and
             is_binary(pem) and is_binary(label) and byte_size(label) > 0 do
    with {:ok, cert} <- EnrollmentHTTPS.certificate_der(pem),
         {:ok, secret_hash} <- decode_proof(hash) do
      intent = :crypto.hash(:sha256, :erlang.term_to_binary({cert, label, secret_hash}))

      case find_attempt(engine, "request_id", request_id) do
        {_, %{agent_connect: %{"intent" => ^intent} = attempt} = item} ->
          with :ok <- attempt_scope(item, configuration), do: {:ok, engine, started(attempt)}

        {_, _} ->
          {:error, :conflict}

        nil ->
          if is_map(native),
            do: create_attempt(engine, configuration, request_id, intent, cert, label, secret_hash),
            else: {:error, :storage_unavailable}
      end
    else
      _ -> {:error, :invalid_field}
    end
  end

  def execute(
        engine,
        %{native: native} = configuration,
        operation,
        %{"attempt_id" => id, "status_secret" => secret} = request,
        _now
      )
      when operation in [:status, :cancel] and map_size(request) == 2 and is_binary(id) do
    with {code, %{} = item} <- find_attempt(engine, "attempt_id", id) || {:error, :not_found},
         :ok <- attempt_scope(item, configuration),
         :ok <- verify_proof(item.secret_hash, secret) do
      private_result(engine, native, operation, code, item)
    end
  end

  def execute(
        engine,
        configuration,
        operation,
        %{"browser_attempt_ref" => ref, "person_id" => person} = request,
        now
      )
      when operation in [:inspect, :approve, :decline] and
             is_binary(ref) and is_binary(person) and
             (map_size(request) == 2 or (is_map_key(configuration, :owner_person) and map_size(request) == 3)) do
    with {code, %{} = item} <- find_attempt(engine, "browser_ref", ref) || {:error, :not_found},
         :ok <- attempt_scope(item, configuration),
         {:ok, owner} <- browser_owner(engine, configuration, request, person),
         {:ok, _revision} <- Engine.owner_revision(engine, person, owner),
         :ok <- eligible(engine, person, item) do
      browser_result(engine, operation, code, item, person, owner, now)
    end
  end

  def execute(_engine, _origin, _operation, _request, _now), do: {:error, :invalid_field}

  @doc false
  def valid_metadata?(nil), do: true

  def valid_metadata?(
        %{
          "request_id" => request_id,
          "intent" => intent,
          "attempt_id" => id,
          "browser_ref" => ref,
          "approval_url" => url
        } = attempt
      ) do
    map_size(attempt) == 5 and is_binary(request_id) and byte_size(request_id) > 0 and
      is_binary(intent) and byte_size(intent) == 32 and is_binary(id) and is_binary(ref) and
      is_binary(url)
  end

  def valid_metadata?(_), do: false

  defp create_attempt(engine, configuration, request_id, intent, certificate, label, secret_hash) do
    code = :crypto.strong_rand_bytes(7) |> Base.encode32(padding: false) |> binary_part(0, 10)

    case Engine.pending_enroll(engine, certificate, label, code, secret_hash, "agent") do
      {:ok, next} ->
        ref = random_ref()

        attempt = %{
          "request_id" => request_id,
          "intent" => intent,
          "attempt_id" => random_ref(),
          "browser_ref" => ref,
          "approval_url" => configuration.origin <> approval_path(configuration) <> ref
        }

        item =
          next.pending_enrollments[code]
          |> Map.put(:agent_connect, attempt)
          |> Map.put(:person, Map.get(configuration, :owner_person))
        {:ok, Engine.put_row(next, :pending_enrollments, code, item), started(attempt)}

      {:error, error} when error in [:key_pending, :key_in_use, :collision] ->
        {:error, :conflict}

      {:error, :invalid_request} ->
        {:error, :invalid_field}
    end
  end

  defp approval_path(%{owner_person: _}), do: "/connections/agent-connect/"
  defp approval_path(_), do: "/account/agents/connect/"

  defp attempt_scope(item, %{owner_person: person, origin: origin} = configuration) do
    if item.person == person and
         String.starts_with?(item.agent_connect["approval_url"], origin <> approval_path(configuration)),
      do: :ok,
      else: {:error, :not_found}
  end

  defp attempt_scope(item, configuration) do
    case URI.parse(item.agent_connect["approval_url"]).path do
      path when is_binary(path) ->
        if String.starts_with?(path, approval_path(configuration)), do: :ok, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  defp browser_owner(_engine, %{owner_person: person}, %{"owner_key" => key} = request, person)
       when map_size(request) == 3 and is_binary(key),
       do: {:ok, key}

  defp browser_owner(_engine, %{owner_person: _}, _request, _person),
    do: {:error, :unauthorized}

  defp browser_owner(engine, _configuration, request, person) when map_size(request) == 2 do
    case Engine.hosted_owner_key(engine, person) do
      key when is_binary(key) -> {:ok, key}
      _ -> {:error, :unauthorized}
    end
  end

  defp browser_owner(_engine, _configuration, _request, _person), do: {:error, :invalid_field}

  defp started(attempt) do
    %{
      "attempt_id" => attempt["attempt_id"],
      "approval_url" => attempt["approval_url"],
      "state" => "pending"
    }
  end

  defp random_ref, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp find_attempt(engine, field, value) do
    matches = fn {_code, item} -> get_in(item, [:agent_connect, field]) == value end
    Enum.find(engine.pending_enrollments, matches) || Enum.find(engine.pending_history, matches)
  end

  defp decode_proof(value) when is_binary(value) and byte_size(value) == 64,
    do: Base.decode16(value, case: :lower)

  defp decode_proof(_), do: :error

  defp verify_proof(expected, secret) do
    with {:ok, raw} <- decode_proof(secret),
         true <- Plug.Crypto.secure_compare(expected, :crypto.hash(:sha256, raw)) do
      :ok
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp eligible(engine, person, item) do
    cond do
      item.person not in [nil, person] ->
        {:error, :conflict}

      item.state == :approved and
          not match?(%{person: ^person, revoked: false}, engine.devices[item.key]) ->
        {:error, :not_found}

      Engine.delivery_stopped?(engine, person) ->
        {:error, :unauthorized}

      true ->
        :ok
    end
  end

  defp private_result(engine, _native, :cancel, code, %{state: :pending} = item) do
    Engine.pending_cancel(engine, item.secret_hash, code, item.key, item.expires_at)
  end

  defp private_result(engine, native, _operation, _code, item) do
    with {:ok, result} <- Engine.pending_status(engine, item.secret_hash) do
      case result do
        %{"state" => "revoked"} ->
          {:error, :not_found}

        %{"state" => "approved", "person_id" => person} ->
          result =
            case Engine.hosted_account(engine, person) do
              %{label: label} when is_binary(label) -> Map.put(result, "account_name", label)
              _ -> result
            end

          if is_map(native) do
            trust = Map.take(native, ~w(server_name device_url ca_pem ca_sha256))
            {:ok, engine, Map.merge(result, trust)}
          else
            {:error, :storage_unavailable}
          end

        _ ->
          {:ok, engine, result}
      end
    end
  end

  defp browser_result(engine, :inspect, _code, item, _person, _owner, _now),
    do: {:ok, engine, %{"state" => to_string(item.state), "label" => item.label}}

  defp browser_result(engine, :approve, code, %{state: :pending} = item, person, owner, now) do
    bound = Engine.put_row(engine, :pending_enrollments, code, %{item | person: person})

    case Engine.pending_approve(bound, person, owner, code, item.key, item.expires_at, [], now) do
      {:ok, next, key} -> {:ok, next, %{"state" => "approved", "connection_id" => key}}
      {:error, :key_in_use} -> {:error, :conflict}
      {:error, :forbidden} -> {:error, :unauthorized}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp browser_result(
         engine,
         :approve,
         _code,
         %{state: :approved, key: key},
         _person,
         _owner,
         _now
       ),
       do: {:ok, engine, %{"state" => "approved", "connection_id" => key}}

  defp browser_result(engine, :decline, code, %{state: :pending} = item, person, owner, _now) do
    bound = Engine.put_row(engine, :pending_enrollments, code, %{item | person: person})

    with {:ok, next} <-
           Engine.pending_decline(bound, person, owner, code, item.key, item.expires_at) do
      {:ok, next, %{"state" => "declined"}}
    end
  end

  defp browser_result(engine, _operation, _code, item, _person, _owner, _now),
    do: {:ok, engine, %{"state" => to_string(item.state)}}
end
