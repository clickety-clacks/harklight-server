defmodule AttentionServer.HostedRequests do
  @moduledoc """
  The requests the hosted account component may make to the loopback listener
  that `AttentionServer.HostedHTTP` runs. See that module for what each one
  may and may not reach.
  """

  @behaviour Plug

  import Plug.Conn

  alias AttentionServer.{BrowserAuth, ClientAPI, ConnectorGrants, Diagnostics, JSON, Relay}

  @max_body 4 * 1024
  @connector_operations %{"send" => :send, "updates" => :updates, "reply" => :reply}

  @impl Plug
  def init(opts) do
    relay = Keyword.fetch!(opts, :relay)

    %{
      relay: relay,
      groups: Keyword.get(opts, :groups, false) == true,
      client_api: ClientAPI.Router.init(relay: relay, auth: :connector)
    }
  end

  @impl Plug
  # `/v2` is the agent API the Agent CLI uses, as a connector grant's agent
  # connection (header `Harklight-Connector-Grant`). The router answers it.
  def call(%Plug.Conn{path_info: ["v2" | _]} = conn, opts),
    do: ClientAPI.Router.call(conn, opts.client_api)

  def call(conn, opts) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case {conn.method, conn.request_path, conn.path_info} do
      {"PUT", _, ["organizations", ref, "members"]} ->
        with_request(conn, &replace_organization(&1, &2, opts, ref))

      {"DELETE", _, ["organizations", ref]} ->
        organization_response(conn, Relay.delete_hosted_organization(opts.relay, ref))

      {"DELETE", _, ["persons", person]} ->
        delete_person(conn, opts.relay, person)

      {"PUT", _, ["organizations", business, "groups", group]} when opts.groups ->
        with_request(conn, &replace_group(&1, &2, opts.relay, {business, group}))

      {"DELETE", _, ["organizations", business, "groups", group]} when opts.groups ->
        group_response(conn, Relay.delete_hosted_group(opts.relay, {business, group}))

      {_, _, ["organizations", _, "groups" | _]} ->
        send_resp(conn, 404, "")

      {"GET", _, ["admin", "agent-logs", kind]} when kind in ["feedback", "intent"] ->
        case Relay.agent_logs(opts.relay, String.to_existing_atom(kind)) do
          {:ok, entries} -> conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(%{"entries" => entries}))
          _ -> send_resp(conn, 503, "")
        end

      {"POST", "/admin/first-messages", _} ->
        first_messages_request(conn, opts.relay)

      {"POST", "/accounts", _} -> with_request(conn, &create_account(&1, &2, opts))

      {"POST", _, ["agent-connect", operation]} when operation in ["inspect", "approve", "decline"] ->
        with_request(conn, &agent_connect(&1, opts.relay, String.to_existing_atom(operation), &2))

      {"POST", "/connector-grants", _} ->
        with_request(conn, &connector(&1, opts.relay, :provision, nil, &2))

      {"POST", _, ["connector-grants", id, operation]}
      when is_map_key(@connector_operations, operation) ->
        with_request(conn, &connector(&1, opts.relay, Map.fetch!(@connector_operations, operation), id, &2))

      {"DELETE", _, ["connector-grants", id]} ->
        connector(conn, opts.relay, :revoke, id, nil)

      {"POST", "/algorithm", _} -> with_request(conn, &set_algorithm(&1, &2, opts))
      {"POST", "/sign-in-links", _} -> with_request(conn, &create_sign_in_link(&1, &2, opts))
      {"POST", "/delivery-state", _} -> with_request(conn, &set_delivery_state(&1, &2, opts))
      {"POST", "/person-locks", _} -> with_request(conn, &set_person_lock(&1, &2, opts))
      {"GET", _, ["persons", person, "locks"]} -> person_locks(conn, opts.relay, person)
      {"POST", "/importance-feedback", _} -> with_request(conn, &set_importance_feedback(&1, &2, opts))
      {"POST", "/test-reset", _} -> with_request(conn, &test_reset(&1, &2, opts))
      {"GET", _, ["persons", person, "agent-connected"]} ->
        agent_connected(conn, opts.relay, person)

      {"GET", _, ["persons", person, "connections"]} ->
        connections(conn, opts.relay, person)

      {"DELETE", _, ["persons", person, "connections", id]} ->
        remove_connection(conn, opts.relay, person, id)

      {"PUT", _, ["persons", person, "connections", id, "name"]} ->
        with_request(conn, &rename_connection(&1, &2, opts.relay, person, id))

      {"POST", _, ["persons", person, "notices"]} ->
        with_request(conn, &create_notice(&1, &2, opts.relay, person))

      {"POST", "/session-link-tokens", _} ->
        with_request(conn, &create_session_link_token(&1, &2, opts.relay))

      {"POST", "/session-grants", _} ->
        with_request(conn, &create_session_grant(&1, &2, opts))

      {"POST", "/session-grants/redeem", _} ->
        with_request(conn, &redeem_session_grant(&1, &2, opts))

      {"POST", _, _} -> send_resp(conn, 404, "")
      _ -> send_resp(conn, 405, "")
    end
  rescue
    error ->
      Diagnostics.failure(:hosted_http, :request_dispatch, error, :outcome_unknown)
      reraise error, __STACKTRACE__
  end

  # This read accepts the supplied roster without the small write-body limit.
  defp first_messages_request(conn, relay, chunks \\ []) do
    case read_body(conn) do
      {:more, chunk, conn} -> first_messages_request(conn, relay, [chunk | chunks])
      {:ok, chunk, conn} ->
        body = IO.iodata_to_binary(Enum.reverse([chunk | chunks]))
        with {:ok, %{"person_ids" => people}} <- JSON.decode_line(body <> "\n", byte_size(body) + 1),
             true <- is_list(people) and Enum.all?(people, &is_binary/1) do
          case Relay.hosted_first_messages(relay, people) do
            {:ok, counts} -> json(conn, 200, counts)
            {:error, _} -> json(conn, 503, %{"error" => "storage_unavailable"})
          end
        else
          _ -> json(conn, 400, %{"error" => "invalid_request"})
        end
      {:error, _} -> send_resp(conn, 400, "")
    end
  end

  defp agent_connect(conn, relay, operation, body) do
    case Relay.hosted_agent_connect(relay, operation, body) do
      {:ok, value} ->
        json(conn, 200, value)

      {:error, reason} ->
        token = Atom.to_string(reason)
        json(conn, ClientAPI.Errors.status(token), %{"error" => token})
    end
  end

  defp connector(conn, relay, operation, id, body) do
    case relay |> Relay.connector_grant(operation, id, body) |> ConnectorGrants.response() do
      :ok -> send_resp(conn, 204, "")
      {:ok, value} -> json(conn, 200, value)
      {:error, :invalid_message, field} ->
        response = %{"error" => "invalid_message"}
        json(conn, 400, if(is_binary(field), do: Map.put(response, "field", field), else: response))

      {:error, reason} -> json(conn, connector_status(reason), %{"error" => Atom.to_string(reason)})
    end
  end

  defp connector_status(:invalid_request), do: 400
  defp connector_status(:account_paused), do: 403
  defp connector_status(:not_found), do: 404
  defp connector_status(:grant_revoked), do: 410
  defp connector_status(:storage_unavailable), do: 503
  defp connector_status(_conflict), do: 409

  defp delete_person(conn, relay, person) do
    case Relay.delete_hosted_person(relay, person) do
      {:ok, status} -> json(conn, 200, %{"status" => Atom.to_string(status)})
      {:error, :unsupported} -> json(conn, 400, %{"error" => "unsupported"})
      {:error, :storage_unavailable} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp agent_connected(conn, relay, person) do
    case Relay.hosted_agent_connected(relay, person) do
      {:ok, value} -> json(conn, 200, %{"agent_connected" => value})
      {:error, :unknown_person} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, :storage_unavailable} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp connections(conn, relay, person) do
    case Relay.hosted_connections(relay, person) do
      {:ok, list} -> json(conn, 200, list)
      {:error, :unknown_person} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, _} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp remove_connection(conn, relay, person, id) do
    case Relay.hosted_connection_remove(relay, person, id) do
      :ok -> send_resp(conn, 204, "")
      {:error, :not_found} -> json(conn, 404, %{"error" => "not_found"})
      {:error, _} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp rename_connection(conn, %{"name" => name}, relay, person, id) do
    case Relay.hosted_connection_rename(relay, person, id, name) do
      {:ok, stored} -> json(conn, 200, %{"id" => id, "name" => stored})
      {:error, :invalid_name} -> json(conn, 400, %{"error" => "invalid_name"})
      {:error, :not_found} -> json(conn, 404, %{"error" => "not_found"})
      {:error, _} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp rename_connection(conn, _request, _relay, _person, _id),
    do: json(conn, 400, %{"error" => "invalid_name"})

  defp create_notice(conn, request, relay, person) do
    case Relay.hosted_notice(relay, person, request) do
      {:ok, %{item_id: item_id, created: created}} ->
        json(conn, 200, %{"item_id" => item_id, "created" => created})

      {:error, :invalid_notice} ->
        json(conn, 400, %{"error" => "invalid_notice"})

      {:error, :unknown_person} ->
        json(conn, 404, %{"error" => "unknown_person"})

      {:error, :key_conflict} ->
        json(conn, 409, %{"error" => "key_conflict"})

      {:error, :storage_unavailable} ->
        json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp replace_organization(conn, %{"person_ids" => people} = request, opts, ref)
       when map_size(request) == 1 do
    organization_response(conn, Relay.replace_hosted_organization(opts.relay, ref, people))
  end

  defp replace_organization(conn, _request, _opts, _ref),
    do: json(conn, 400, %{"error" => "invalid_members"})

  defp organization_response(conn, :ok), do: send_resp(conn, 204, "")

  defp organization_response(conn, {:error, reason})
       when reason in [:invalid_organization, :invalid_members],
       do: json(conn, 400, %{"error" => to_string(reason)})

  defp organization_response(conn, {:error, :storage_unavailable}),
    do: json(conn, 503, %{"error" => "storage_unavailable"})

  defp replace_group(conn, %{"name" => name, "person_ids" => people, "version" => version} = body, relay, ref)
       when map_size(body) == 3 do
    group_response(conn, Relay.replace_hosted_group(relay, ref, name, people, version))
  end

  defp replace_group(conn, _body, _relay, _ref),
    do: group_response(conn, {:error, :invalid_group})

  defp group_response(conn, {:ok, %{group_id: id, rev: rev}}),
    do: json(conn, 200, %{"group_id" => id, "rev" => rev})

  defp group_response(conn, :ok), do: send_resp(conn, 204, "")
  defp group_response(conn, {:error, :not_found}), do: send_resp(conn, 404, "")

  defp group_response(conn, {:error, reason}) do
    status =
      case reason do
        :group_deleted -> 410
        :not_affiliated -> 422
        error when error in [:stale_version, :version_conflict] -> 409
        :storage_unavailable -> 503
        _ -> 400
      end

    json(conn, status, %{"error" => to_string(reason)})
  end

  defp create_account(conn, request, opts) do
    case Relay.hosted_account_create(opts.relay, Map.get(request, "account_ref")) do
      {:ok, person} -> json(conn, 200, %{"person_id" => person})
      {:error, :invalid_account_ref} -> json(conn, 400, %{"error" => "invalid_account_ref"})
      {:error, :storage_unavailable} -> json(conn, 503, %{"error" => "storage_unavailable"})
      {:error, reason} -> json(conn, 500, %{"error" => to_string(reason)})
    end
  end

  defp create_session_link_token(conn, request, relay) do
    case Relay.issue_hosted_phone_link(relay, request) do
      {:ok, token} -> json(conn, 200, %{"token" => token})
      {:error, :disabled} -> json(conn, 404, %{"error" => "not_found"})
      {:error, :not_hosted} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, :locked} -> json(conn, 403, %{"error" => "locked"})
      {:error, :invalid_request} -> json(conn, 400, %{"error" => "invalid_request"})
      _ -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp create_session_grant(
         conn,
         %{"purpose" => "browser", "person_id" => person, "transaction" => transaction, "method" => method} =
           request,
         opts
       ) do
    case Relay.hosted_browser_grant(opts.relay, person, transaction, method, request["signed_in_as"]) do
      {:ok, grant} -> json(conn, 200, %{"grant" => grant})
      {:error, :invalid_request} -> json(conn, 400, %{"error" => "invalid_request"})
      {:error, :invalid_sign_in} -> json(conn, 401, %{"error" => "unauthorized"})
      {:error, :locked} -> json(conn, 403, %{"error" => "locked"})
      {:error, :not_hosted} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, :disabled} -> send_resp(conn, 404, "")
      _ -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp create_session_grant(
         conn,
         %{"purpose" => "app", "person_id" => person, "transaction" => transaction, "method" => method},
         opts
       ) do
    case Relay.authorize_hosted_native_transaction(opts.relay, person, transaction, method) do
      {:ok, reference} -> json(conn, 200, %{"transaction" => reference})
      {:error, :invalid_request} -> json(conn, 400, %{"error" => "invalid_request"})
      {:error, :invalid_sign_in} -> json(conn, 401, %{"error" => "unauthorized"})
      {:error, :locked} -> json(conn, 403, %{"error" => "locked"})
      {:error, :not_hosted} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, :disabled} -> send_resp(conn, 404, "")
      _ -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp create_session_grant(conn, _, _opts), do: json(conn, 400, %{"error" => "invalid_request"})

  defp redeem_session_grant(conn, %{"grant" => grant, "transaction" => transaction}, opts) do
    case Relay.redeem_hosted_browser_grant(opts.relay, grant, transaction) do
      {:ok, %{cookie: cookie, method: method}} ->
        conn |> BrowserAuth.put_cookie(cookie, true) |> json(200, %{"method" => method})

      {:error, :invalid_sign_in} ->
        json(conn, 401, %{"error" => "unauthorized"})

      {:error, :disabled} ->
        send_resp(conn, 404, "")

      _ ->
        json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp redeem_session_grant(conn, _, _opts), do: json(conn, 400, %{"error" => "invalid_request"})

  defp create_sign_in_link(conn, request, opts) do
    person = Map.get(request, "person_id")
    label = Map.get(request, "label")

    case Relay.hosted_sign_in_create(opts.relay, person, label) do
      {:ok, url} -> json(conn, 200, %{"sign_in_url" => url})
      {:error, :not_hosted} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, :locked} -> json(conn, 403, %{"error" => "locked"})
      {:error, :invalid_label} -> json(conn, 400, %{"error" => "invalid_label"})
      {:error, :no_public_origin} -> json(conn, 503, %{"error" => "no_public_origin"})
      {:error, :storage_unavailable} -> json(conn, 503, %{"error" => "storage_unavailable"})
      {:error, reason} -> json(conn, 500, %{"error" => to_string(reason)})
    end
  end

  defp set_algorithm(conn, request, opts) do
    person = Map.get(request, "person_id")
    algorithm = Map.get(request, "algorithm_id")

    case Relay.hosted_set_algorithm(opts.relay, person, algorithm) do
      {:ok, result} ->
        body = %{
          "person_id" => result.person_id,
          "algorithm_id" => result.algorithm_id
        }

        body =
          if Map.has_key?(result, :status), do: Map.put(body, "status", result.status), else: body

        json(conn, 200, body)

      {:error, :unknown_algorithm} ->
        json(conn, 400, %{"error" => "unknown_algorithm"})

      {:error, :algorithm_managed_by_server} ->
        json(conn, 409, %{"error" => "algorithm_managed_by_server"})

      {:error, :not_hosted} ->
        json(conn, 404, %{"error" => "unknown_person"})

      {:error, :storage_unavailable} ->
        json(conn, 503, %{"error" => "storage_unavailable"})

      {:error, _reason} ->
        json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp set_delivery_state(conn, request, opts) do
    person = Map.get(request, "person_id")
    target_state = Map.get(request, "state")

    case Relay.hosted_delivery_state(opts.relay, person, target_state) do
      {:ok, result} ->
        json(conn, 200, %{"person_id" => result.person_id, "state" => result.state})

      {:error, :invalid_state} ->
        json(conn, 400, %{"error" => "invalid_state"})

      {:error, :unknown_person} ->
        json(conn, 404, %{"error" => "unknown_person"})

      {:error, :storage_unavailable} ->
        json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp set_person_lock(conn, request, opts) do
    person = Map.get(request, "person_id")
    source = Map.get(request, "source")
    locked? = Map.get(request, "locked")

    with true <-
           is_binary(person) and source in ["company", "administrator"] and is_boolean(locked?),
         {:ok, contact} <-
           if(source == "company",
             do: AttentionServer.CompanySignInContact.projection(request),
             else: {:ok, :unchanged}
           ),
         {:ok, result} <- Relay.hosted_lock(opts.relay, person, source, locked?, contact) do
      body = %{
        "person_id" => result.person_id,
        "source" => result.source,
        "locked" => result.locked,
        "sources" => result.sources,
        "billing_stopped" => result.billing_stopped,
        "restricted" => result.restricted
      }

      body =
        if source == "company" do
          # The response describes only the exact person's accepted display projection.
          Map.put(body, "company_sign_in_contact", result.company_sign_in_contact || %{})
        else
          body
        end

      json(conn, 200, body)
    else
      false -> json(conn, 400, %{"error" => "invalid_request"})
      {:error, :invalid_request} -> json(conn, 400, %{"error" => "invalid_request"})
      {:error, :unknown_person} -> json(conn, 404, %{"error" => "unknown_person"})
      {:error, _} -> json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp person_locks(conn, relay, person) do
    case Relay.hosted_lock_state(relay, person) do
      {:ok, state} ->
        json(conn, 200, %{
          "person_id" => person,
          "sources" => state.locks,
          "billing_stopped" => state.billing_stopped
        })

      {:error, :unknown_person} ->
        json(conn, 404, %{"error" => "unknown_person"})
    end
  end

  defp set_importance_feedback(conn, request, opts) do
    person = Map.get(request, "person_id")

    case Relay.hosted_importance_feedback(opts.relay, person, Map.get(request, "enabled")) do
      {:ok, result} ->
        json(conn, 200, %{"person_id" => result.person_id, "enabled" => result.enabled})

      {:error, :invalid_state} ->
        json(conn, 400, %{"error" => "invalid_state"})

      {:error, :unknown_person} ->
        json(conn, 404, %{"error" => "unknown_person"})

      {:error, :storage_unavailable} ->
        json(conn, 503, %{"error" => "storage_unavailable"})
    end
  end

  defp test_reset(conn, request, opts) do
    case Relay.hosted_test_reset(opts.relay, Map.get(request, "state")) do
      {:ok, result} ->
        body = %{"state" => result.state, "person_id" => result.person_id}
        body = if Map.has_key?(result, :code), do: Map.put(body, "code", result.code), else: body
        json(conn, 200, body)

      {:error, :unknown_state} ->
        json(conn, 400, %{"error" => "unknown_state"})

      {:error, reason} when reason in [:not_designated, :not_created, :not_test_account] ->
        json(conn, 404, %{"error" => to_string(reason)})

      {:error, :not_resettable} ->
        json(conn, 409, %{"error" => "not_resettable"})

      {:error, reason} when reason in [:storage_unavailable, :join_unavailable] ->
        json(conn, 503, %{"error" => to_string(reason)})

      {:error, reason} ->
        json(conn, 500, %{"error" => to_string(reason)})
    end
  end

  defp with_request(conn, handler) do
    case read_body(conn, length: @max_body, read_length: @max_body) do
      {:ok, body, conn} ->
        case JSON.decode_line(body <> "\n", @max_body + 1) do
          {:ok, request} when is_map(request) -> handler.(conn, request)
          _ -> json(conn, 400, %{"error" => "invalid_json"})
        end

      {:more, _, conn} ->
        json(conn, 413, %{"error" => "too_large"})

      {:error, _} ->
        send_resp(conn, 400, "")
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
