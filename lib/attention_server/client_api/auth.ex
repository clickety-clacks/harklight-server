defmodule AttentionServer.ClientAPI.Principal do
  @moduledoc """
  Who a client API request is from: one person and one client.

  - `kind: :device` — an enrolled device authenticated by certificate or
    native bearer. For a bearer, `session_id` is the lowercase hexadecimal
    session hash, and `pending` records whether certificate migration is
    awaiting activation.
  - `kind: :browser` — a signed-in browser session on the web origin. `key` is
    the owner key the session was issued for, `session_id` the session's id
    (the raw session hash, as the Relay and the change log's closing notices
    name it; never sent to a client) and `owner_revision` the owner revision the
    session is pinned to.

  Authorization is by principal, with the same rules as the same operation
  today.
  """

  @enforce_keys [:person, :kind, :key]
  defstruct [:person, :kind, :key, :session_id, :owner_revision, :request_id, pending: false]

  @type t :: %__MODULE__{
          person: String.t(),
          kind: :device | :browser,
          key: String.t(),
          session_id: binary() | nil,
          owner_revision: term(),
          pending: boolean()
        }
end

defmodule AttentionServer.ClientAPI.Auth do
  @moduledoc """
  The two client API authenticators. Both resolve to a `ClientAPI.Principal`.

  - **Device listener**: enrolled device certificates. Each request checks
    enrollment again.
  - **Browser**: the existing sign-in cookie session on the web origin. A
    missing, ended or expired session is refused. A request can name its
    account (`BrowserAuth.account/1`); it is answered only with that person's
    session. Writes also require the exact
    web origin, as the existing browser routes do.
  """

  require Logger

  alias AttentionServer.{BrowserAuth, BrowserOrigin, DeviceIdentity, Relay}

  alias AttentionServer.ClientAPI.{Errors, Principal}
  alias AttentionServer.Repository.Postgres.NativeSessions

  @write_methods ~w(POST PUT PATCH DELETE)

  @doc "The enrolled principal for a request on the device listener."
  @spec device(Plug.Conn.t(), GenServer.server() | {:postgres, :self_hosted | :saas}) ::
          {:ok, Principal.t()} | {:error, :unauthorized | :unavailable}
  def device(conn, relay) do
    case Plug.Conn.get_peer_data(conn) do
      %{ssl_cert: der} when is_binary(der) ->
        case DeviceIdentity.from_certificate(der) do
          {:ok, key} ->
            case enrolled_principal(relay, key) do
              {:error, :unauthorized} -> refused(conn, :not_enrolled_or_revoked, key)
              {:error, :certificate_disabled_by_migration} ->
                refused(conn, :certificate_disabled_by_migration, key)
              result -> result
            end

          _ ->
            refused(conn, :not_device_identity)
        end

      _ ->
        refused(conn, :no_certificate)
    end
  end

  defp enrolled_principal({:postgres, mode}, key) do
    case AttentionServer.Repository.Postgres.Certificates.resolve(key, mode, true) do
      {:ok, person, kind} -> {:ok, %Principal{person: person, kind: kind, key: key}}
      {:error, :storage_unavailable} -> {:error, :unavailable}
      {:error, :unauthorized} -> {:error, :unauthorized}
      {:error, :certificate_disabled_by_migration} = error -> error
    end
  end

  defp enrolled_principal(relay, key) do
    case Relay.certificate_device_auth(relay, key) do
      {:ok, person} when is_binary(person) ->
        {:ok, %Principal{person: person, kind: :device, key: key}}

      {:error, :certificate_disabled_by_migration} = error ->
        error

      _ ->
        {:error, :unauthorized}
    end
  end

  @doc """
  The agent connection of a Hosted connector grant, named by the
  `Harklight-Connector-Grant` header. Only the Hosted loopback listener
  authenticates this way; it carries the grant id Hosted provisioned.
  """
  @spec connector(Plug.Conn.t(), GenServer.server()) ::
          {:ok, Principal.t()} | {:error, :unauthorized | :unavailable | :grant_revoked}
  def connector(conn, relay) do
    with [grant] <- Plug.Conn.get_req_header(conn, "harklight-connector-grant"),
         {:ok, person, key} <- Relay.connector_principal(relay, grant) do
      {:ok, %Principal{person: person, kind: :device, key: key}}
    else
      {:error, reason} when reason in [:grant_revoked, :storage_unavailable] ->
        if reason == :grant_revoked, do: {:error, :grant_revoked}, else: {:error, :unavailable}

      _ ->
        {:error, :unauthorized}
    end
  end

  @doc """
  The browser principal for a request on the web origin.

  `backend` is the web origin's dashboard backend (`{module, context}` or a
  module), which resolves the sign-in cookie.
  """
  @spec browser(Plug.Conn.t(), term()) :: {:ok, Principal.t()} | {:error, :unauthorized | :unavailable}
  def browser(conn, backend) do
    with {:ok, _cookie, %{person: person, key: key, browser_session_id: session, revision: revision}}
         when is_binary(person) and is_binary(key) and is_binary(session) <-
           browser_session(conn, backend) do
      {:ok,
       %Principal{
         person: person,
         kind: :browser,
         key: key,
         session_id: session,
         owner_revision: revision
       }}
    else
      {:error, :storage_unavailable} -> {:error, :unavailable}
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  end

  # The first cookie with a live session, of the named account if one is named.
  defp browser_session(conn, backend) do
    account = BrowserAuth.account(conn)

    Enum.reduce_while(BrowserAuth.cookies(conn), {:error, :unauthorized}, fn cookie, refused ->
      case backend_call(backend, :browser_context, cookie) do
        {:ok, %{person: person} = context} when is_nil(account) or person == account ->
          {:halt, {:ok, cookie, context}}

        {:error, :storage_unavailable} = error ->
          {:halt, error}

        _ ->
          {:cont, refused}
      end
    end)
  end

  def web(conn, backend, relay) do
    case web_credential(conn) do
      :browser ->
        browser(conn, backend)

      {:native, secret} ->
        with {:ok, %{device_id: device, person_id: person, hash: hash, pending: pending}} <-
               native_session(relay, secret) do
          {:ok, %Principal{kind: :device, key: device, person: person, session_id: hash, pending: pending}}
        else
          {:error, :storage_unavailable} -> {:error, :unavailable}
          _ -> refused(conn, :native_session_invalid)
        end

      :missing ->
        missing_web_credential(conn)
    end
  end

  @doc false
  def missing_web_credential(conn) do
    if Enum.any?(Plug.Conn.get_req_header(conn, "authorization"), &String.starts_with?(&1, "Bearer ")) do
      refused(conn, :native_session_invalid)
    else
      {:error, :unauthorized}
    end
  end

  @doc false
  def refused(conn, cause, key \\ nil) do
    fingerprint = if is_binary(key), do: " device_key_fingerprint=#{String.slice(key, 0, 12)}", else: ""
    request = if id = Errors.request_id(conn), do: " request_id=#{id}", else: ""

    Logger.warning(
      "event=harklight_failure operation=client_api_auth phase=device_auth cause=#{cause} outcome=unauthorized" <>
        fingerprint <> request
    )

    {:error, :unauthorized}
  end

  @doc false
  def web_credential(conn) do
    case {BrowserAuth.cookies(conn), Plug.Conn.get_req_header(conn, "authorization")} do
      {[_ | _], []} -> :browser
      {[], ["Bearer " <> secret]} -> {:native, secret}
      _ -> :missing
    end
  end

  @doc "The cookie whose session answers this request, for a read that rechecks it."
  def browser_cookie(conn, backend) do
    case {BrowserAuth.account(conn), BrowserAuth.cookies(conn)} do
      {nil, [cookie]} ->
        {:ok, cookie}

      _ ->
        case browser_session(conn, backend) do
          {:ok, cookie, _context} -> {:ok, cookie}
          {:error, :storage_unavailable} -> {:error, :retry_later}
          _ -> {:error, :unauthorized}
        end
    end
  end

  @doc """
  Whether a browser request may proceed past the origin check. Reads pass.
  Writes need the exact web origin (`expected_origin`, or the request's own
  host and port when none is configured).
  """
  @spec browser_origin_ok?(Plug.Conn.t(), String.t() | nil) :: boolean()
  def browser_origin_ok?(%Plug.Conn{method: method} = conn, expected_origin)
      when method in @write_methods,
      do: BrowserOrigin.exact?(conn, %{expected_origin: expected_origin})

  def browser_origin_ok?(_conn, _expected_origin), do: true

  defp native_session(:postgres, secret), do: NativeSessions.resolve(secret)
  defp native_session(relay, secret), do: Relay.native_session(relay, secret)

  defp backend_call({module, context}, operation, value),
    do: apply(module, operation, [context, value])

  defp backend_call(module, operation, value) when is_atom(module),
    do: apply(module, operation, [value])
end
