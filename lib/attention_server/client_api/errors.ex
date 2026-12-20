defmodule AttentionServer.ClientAPI.Errors do
  @moduledoc """
  The client API v2 error envelope and its closed token table.

  An error body is `{error, field?, retryable, request_id}` (docs/client-api-v2.md
  §7). Tokens, statuses and `retryable` come only from the table below. Bodies
  never carry message content or credentials. A refusal may add a specific
  `reason` with a fixed plain `message`; a sender-not-granted refusal also
  names the sender tried and the connection's own grants. Every `503` carries
  `Retry-After`.

  Handlers answer errors with `send_error/3` and successes with `send_json/3`.
  `token_for_reason/1` maps today's engine reasons to tokens.
  """

  import Plug.Conn

  alias AttentionServer.JSON
  alias AttentionServer.ClientAPI.Projection
  alias AttentionServer.Repository.Postgres.LargeText

  # token => {status, retryable}
  @tokens %{
    "invalid_field" => {400, false},
    "unsupported" => {400, false},
    "unauthorized" => {401, false},
    "already_migrated" => {401, false},
    "link_expired" => {401, false},
    "link_invalid" => {401, false},
    "link_used" => {409, false},
    "forbidden" => {403, false},
    "recipient_refused" => {403, false},
    "account_paused" => {403, false},
    "not_found" => {404, false},
    "stale_request" => {409, false},
    "already_answered" => {409, false},
    "already_retracted" => {409, false},
    "already_closed" => {409, false},
    "not_answered" => {409, false},
    "idempotency_conflict" => {409, false},
    "conflict" => {409, false},
    "storage_quota_exceeded" => {409, true},
    "organization_required" => {409, false},
    "group_name_conflict" => {409, false},
    "already_member" => {409, false},
    "cursor_expired" => {410, false},
    "grant_revoked" => {410, false},
    "precondition_failed" => {412, false},
    "payload_too_large" => {413, false},
    "app_update_required" => {426, false},
    "no_recipients" => {422, false},
    "decider_unreachable" => {422, false},
    "internal_error" => {500, false},
    "retry_later" => {503, true},
    "storage_unavailable" => {503, true}
  }

  # Today's engine reasons, as listed in docs/client-api-v2.md §7.
  @reasons %{
    invalid_field: "invalid_field",
    bad_frame: "invalid_field",
    forbidden: "forbidden",
    not_person: "forbidden",
    not_origin: "forbidden",
    unknown_message: "not_found",
    not_found: "not_found",
    stale_revision: "stale_request",
    closed: "already_answered",
    chat_closed: "already_closed",
    retracted: "already_retracted",
    operation_conflict: "idempotency_conflict",
    stale_push_binding: "precondition_failed",
    inactive_account: "account_paused",
    too_large: "payload_too_large",
    upload_cap_exceeded: "payload_too_large",
    storage_unavailable: "storage_unavailable"
  }

  @default_retry_after_s 1

  @type token :: String.t()

  @doc "Every token in the closed list."
  @spec tokens() :: [token()]
  def tokens, do: Map.keys(@tokens)

  @doc "The HTTP status for a token."
  @spec status(token()) :: pos_integer()
  def status(token), do: @tokens |> Map.fetch!(token) |> elem(0)

  @doc "Whether a token is retryable (spec §6.1)."
  @spec retryable?(token()) :: boolean()
  def retryable?(token), do: @tokens |> Map.fetch!(token) |> elem(1)

  @doc """
  The token for one of today's engine reasons, or `:error` when the reason has
  no client-facing token. Callers decide what an unmapped reason means.
  """
  @spec token_for_reason(atom()) :: {:ok, token()} | :error
  def token_for_reason(reason), do: Map.fetch(@reasons, reason)

  @doc """
  Send the error envelope for `token`.

  Options: `field` (the offending member name, a string or an atom) and `retry_after` (seconds, used
  only on `503`; defaults to #{@default_retry_after_s}).
  """
  @spec send_error(Plug.Conn.t(), token(), keyword()) :: Plug.Conn.t()
  def send_error(conn, token, opts \\ []) do
    {status, body} = error_response(conn, token, opts)

    conn =
      if status == 503 do
        retry_after = Keyword.get(opts, :retry_after, @default_retry_after_s)
        put_resp_header(conn, "retry-after", Integer.to_string(retry_after))
      else
        conn
      end

    conn
    |> assign(:client_api_error, token)
    |> send_encoded_json(status, JSON.encode!(AttentionServer.ApiVersions.reply(conn, body)))
  end

  @doc false
  def error_response(conn, token, opts \\ []) do
    {status, retryable} = Map.fetch!(@tokens, token)

    body =
      %{"error" => token, "retryable" => retryable, "request_id" => request_id(conn)}
      |> maybe_put("field", Keyword.get(opts, :field))
      |> Map.merge(
        Map.take(
          Keyword.get(opts, :details, %{}),
          ~w(organization_ids recipients terminal reason message sender_id granted_senders min_ios_app_build allowance_bytes used_bytes reserved_bytes billing_url)
        )
      )
      |> with_account_paused_message(token)

    {status, body}
  end

  @doc false
  def with_account_paused_message(body, "account_paused") do
    maybe_put(body, "message", Application.get_env(:attention_server, :account_paused_message))
  end

  def with_account_paused_message(body, _token), do: body

  @doc "Send a JSON body with `status`."
  @spec send_json(Plug.Conn.t(), pos_integer(), map()) :: Plug.Conn.t()
  def send_json(conn, status, body) when is_map(body),
    do: send_replied_json(conn, status, AttentionServer.ApiVersions.reply(conn, body))

  @doc false
  # Send a body that has already been through `ApiVersions.reply/2`, for a
  # caller that needed the client's shape first (an ETag over the sent bytes).
  def send_replied_json(conn, status, body) when is_map(body) do
    encoded = Projection.run(Projection.response_key(body), fn -> JSON.encode!(body) end)
    send_encoded_json(conn, status, encoded)
  end

  @doc false
  # Called with an authorized projection after its read transaction returns.
  # Verify the complete JSON before sending headers so a missing or damaged
  # chunk follows the normal projection error path.
  def send_streamed_json(conn, status, body, prepare \\ fn conn, _digest -> {:send, conn} end)
      when is_map(body) do
    with_streamed_json(conn, body, fn path, digest ->
      case prepare.(conn, digest) do
        {:send, conn} ->
          send_json_file(conn, status, path)

        {:not_modified, conn} ->
          send_resp(conn, 304, "")
      end
    end)
  end

  @doc false
  # A stored reply to a repeated write. It is replayed byte for byte unless
  # `ApiVersions.reply/2` (the request's version or the Progress projector)
  # changes it; bytes that are not a JSON object are sent as stored.
  def send_stored_json(conn, status, encoded) when is_binary(encoded) do
    case replied(conn, encoded) do
      {:changed, body} -> send_replied_json(conn, status, body)
      :unchanged -> send_encoded_json(conn, status, encoded)
    end
  end

  @doc false
  # The same for a stored reply kept as large text. It is read as the original
  # sender reads it, so a fault in the stored text is a projection fault.
  def send_stored_json_ref(conn, status, ref) do
    encoded =
      Projection.run(:response, fn ->
        ref |> LargeText.raw_stream() |> Enum.to_list() |> IO.iodata_to_binary()
      end)

    case replied(conn, encoded) do
      {:changed, body} -> send_streamed_json(conn, status, body)
      :unchanged -> send_encoded_json_ref(conn, status, ref)
    end
  end

  # A stored reply is sent as its stored bytes unless the request's version or
  # the Progress projector changes it.
  defp replied(conn, encoded) do
    with {:ok, body} when is_map(body) and not is_struct(body) <- JSON.decode_line(encoded <> "\n"),
         replied when replied != body <- AttentionServer.ApiVersions.reply(conn, body) do
      {:changed, replied}
    else
      _ -> :unchanged
    end
  end

  @doc false
  def send_encoded_json_ref(conn, status, ref) do
    write = fn file ->
      ref
      |> LargeText.raw_stream()
      |> Enum.each(fn chunk -> :ok = IO.binwrite(file, chunk) end)
    end

    with_json_file(:response, write, fn path, :ok -> send_json_file(conn, status, path) end)
  end

  @doc false
  # Offer verified wire bytes without sending a response. The private file
  # exists only while the caller's callback runs.
  def with_streamed_json(conn, body, use_file)
      when is_map(body) and is_function(use_file, 2) do
    body = AttentionServer.ApiVersions.reply(conn, body)
    key = Projection.response_key(body)

    write = fn file ->
      body
      |> JSON.encode_stream()
      |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, hash ->
        :ok = IO.binwrite(file, chunk)
        :crypto.hash_update(hash, chunk)
      end)
      |> :crypto.hash_final()
    end

    with_json_file(key, write, use_file)
  end

  defp with_json_file(key, write, use_file) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    directory = Path.join(System.tmp_dir!(), "harklight-json-response-" <> suffix)
    path = Path.join(directory, "response.json")
    Projection.run(key, fn -> File.mkdir!(directory) end)

    try do
      result = Projection.run(key, fn ->
        File.chmod!(directory, 0o700)
        File.open!(path, [:write, :binary, :exclusive], write)
      end)

      use_file.(path, result)
    after
      _ = File.rm(path)
      _ = File.rmdir(directory)
    end
  end

  defp send_json_file(conn, status, path) do
    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> send_file(status, path)
  end

  @doc false
  def send_encoded_json(conn, status, encoded) do
    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> send_resp(status, encoded)
  end

  def projection_error(conn, %Projection{} = fault) do
    conn |> Projection.log(fault) |> send_error("internal_error")
  end

  @doc "The request's `Request-Id`, set by the router before any handler runs."
  @spec request_id(Plug.Conn.t()) :: String.t() | nil
  def request_id(conn), do: conn.assigns[:client_api_request_id]

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value) when is_binary(value), do: Map.put(map, key, value)

  defp maybe_put(map, key, value) when is_atom(value),
    do: Map.put(map, key, Atom.to_string(value))
end
