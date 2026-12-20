defmodule AttentionServer.APNS do
  @moduledoc false

  alias AttentionServer.{Diagnostics, JSON}

  @sandbox_host "api.sandbox.push.apple.com"
  @production_host "api.push.apple.com"
  @port 443
  @topic "co.clicketyclacks.Harklight"
  @profile_hosts %{
    "harklight-sandbox" => @sandbox_host,
    "harklight-production" => @production_host
  }
  @safe_reasons ~w(BadDeviceToken ExpiredProviderToken ExpiredToken Unregistered)
  @key_id_pattern ~r/\A[A-Z0-9]{10}\z/
  @team_id_pattern ~r/\A[A-Z0-9]{10}\z/
  @p256_oid {1, 2, 840, 10045, 3, 1, 7}
  @attention %{"v" => 2, "type" => "sync"}
  @alert_payload %{
    "aps" => %{
      "alert" => %{"title" => "Harklight", "body" => "New attention is ready."},
      "content-available" => 1
    },
    "attention" => @attention
  }
  @background_payload %{
    "aps" => %{"content-available" => 1},
    "attention" => @attention
  }
  @max_payload_bytes 4_096
  # Reserve the mandatory persisted 32-hex identity while fitting alert text.
  @server_field_bytes byte_size(~s(,"server":"00000000000000000000000000000000"))
  @neutral_sender_label "Sender"
  @connect_timeout 5_000
  @request_timeout 10_000

  def prepare!(opts) when is_list(opts) do
    team_id = Keyword.fetch!(opts, :team_id)
    topic = Keyword.get(opts, :topic, @topic)

    profiles =
      Keyword.get(opts, :profiles, %{
        "harklight-sandbox" => Keyword.take(opts, [:key_path, :key_id])
      })

    unless is_binary(team_id) and Regex.match?(@team_id_pattern, team_id) and topic == @topic and
             valid_profile_options?(profiles) do
      Diagnostics.failure(:apns_dispatch, :configuration, :invalid_configuration, :unavailable)
      raise ArgumentError, "invalid APNs configuration"
    end

    prepared_profiles =
      Map.new(profiles, fn {profile_id, profile_opts} ->
        {profile_id, prepare_profile!(profile_opts, team_id, topic)}
      end)

    if Map.has_key?(prepared_profiles, "harklight-production") and
         prepared_profiles["harklight-production"].key_id ==
           prepared_profiles["harklight-sandbox"].key_id do
      Diagnostics.failure(:apns_dispatch, :configuration, :invalid_configuration, :unavailable)
      raise ArgumentError, "invalid APNs configuration"
    end

    %{
      profiles: prepared_profiles,
      endpoint: Keyword.get(opts, :endpoint)
    }
  end

  defp valid_profile_options?(profiles) when is_map(profiles) do
    Map.has_key?(profiles, "harklight-sandbox") and
      Enum.all?(profiles, fn
        {profile_id, opts} when profile_id in ["harklight-sandbox", "harklight-production"] ->
          is_list(opts) and Keyword.keyword?(opts) and
            is_binary(Keyword.get(opts, :key_path)) and
            String.starts_with?(Keyword.get(opts, :key_path), "/") and
            is_binary(Keyword.get(opts, :key_id)) and
            Regex.match?(@key_id_pattern, Keyword.get(opts, :key_id))

        _ ->
          false
      end)
  end

  defp valid_profile_options?(_), do: false

  defp prepare_profile!(opts, team_id, topic) do
    %{
      key_id: Keyword.fetch!(opts, :key_id),
      team_id: team_id,
      topic: topic,
      private_key: read_private_key!(Keyword.fetch!(opts, :key_path))
    }
  end

  def profile_id?(profile_id), do: Map.has_key?(@profile_hosts, profile_id)

  def safe_reason?(reason), do: reason in @safe_reasons

  def send(config, claim, cached_tokens) do
    {response, next_tokens} = deliver(config, describe(claim), cached_tokens)

    result =
      case response do
        {:ok, provider, report?} ->
          result = response_outcome(provider, claim)
          if report?, do: report_response(result, claim, :apns_dispatch), else: result

        {:error, :missing_profile} ->
          Diagnostics.failure(
            :apns_dispatch,
            :configuration,
            :invalid_configuration,
            :unavailable,
            claim.claim_id
          )

          outcome("blocked_configuration", nil, nil, nil, 0, nil)

        {:error, reason} ->
          retry(reason, claim, :apns_dispatch)
      end

    {result, next_tokens}
  rescue
    error ->
      Diagnostics.failure(
        :apns_dispatch,
        :push_request,
        error,
        :unavailable,
        Map.get(claim, :claim_id)
      )

      {outcome("blocked_configuration", nil, nil, uuid_v4(), 0, nil), cached_tokens}
  end

  def deliver(%{profiles: profiles} = config, push, cached_tokens) do
    case Map.fetch(profiles, push.profile_id) do
      {:ok, profile} ->
        tokens =
          if is_map(cached_tokens) or is_function(cached_tokens, 2), do: cached_tokens, else: %{}

        deliver_with_profile(config, profile, push, tokens)

      :error ->
        {{:error, :missing_profile}, cached_tokens}
    end
  end

  defp deliver_with_profile(config, profile, push, cached_tokens) do
    profile_id = push.profile_id
    request_config = Map.put(profile, :endpoint, config.endpoint)
    {token, tokens} = authorization(profile, profile_id, cached_tokens, nil)

    {response, report?, tokens} =
      case request(request_config, push, token) do
        {:ok, 403, _headers, body} = response ->
          if apns_reason(body) == "ExpiredProviderToken" do
            {fresh, tokens} = authorization(profile, profile_id, tokens, token)
            {request(request_config, push, fresh), true, tokens}
          else
            {response, false, tokens}
          end

        response ->
          {response, true, tokens}
      end

    response =
      case response do
        {:ok, status, headers, body} ->
          {:ok,
           %{
             status: status,
             reason: apns_reason(body),
             timestamp: response_timestamp(body),
             retry_after_ms: retry_after_ms(headers)
           }, report?}

        {:error, _reason} = error ->
          error
      end

    {response, tokens}
  end

  defp authorization(_profile, profile_id, fetch, rejected_token) when is_function(fetch, 2),
    do: {fetch.(profile_id, rejected_token), fetch}

  defp authorization(profile, profile_id, tokens, rejected_token) do
    {token, cached} = provider_authorization(profile, Map.get(tokens, profile_id), rejected_token)
    {token, Map.put(tokens, profile_id, cached)}
  end

  def provider_authorization(profile, %{token: token}, rejected_token)
      when token == rejected_token and is_binary(token),
      do: provider_authorization(profile, nil, nil)

  def provider_authorization(profile, cached, _rejected_token),
    do: cached_token(profile, cached, System.system_time(:second))

  def report_response(%{state: "provider_accepted"} = result, _claim, _operation), do: result

  def report_response(result, claim, operation) do
    cause = result.reason || Diagnostics.provider_cause(result.http_status)
    outcome = if result.state == "retry", do: :retry, else: :rejected
    Diagnostics.failure(operation, :push_request, cause, outcome, claim.claim_id)
    result
  end

  def retry(reason, claim, operation, retry_after_ms \\ 0) do
    Diagnostics.failure(operation, :push_request, reason, :retry, claim.claim_id)
    outcome("retry", nil, nil, uuid_v4(), retry_after_ms, nil)
  end

  defp cached_token(_config, %{token: token, issued_at: issued_at} = cached, now_s)
       when is_binary(token) and is_integer(issued_at) and now_s >= issued_at and
              now_s - issued_at < 25 * 60,
       do: {token, cached}

  defp cached_token(config, _cached, now_s) do
    token = provider_token(config, now_s)
    {token, %{token: token, issued_at: now_s}}
  end

  defp provider_token(config, issued_at) do
    header = %{"alg" => "ES256", "kid" => config.key_id}
    claims = %{"iss" => config.team_id, "iat" => issued_at}
    unsigned = base64url(JSON.encode!(header)) <> "." <> base64url(JSON.encode!(claims))
    der_signature = :public_key.sign(unsigned, :sha256, config.private_key)
    {r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der_signature) |> signature_pair()
    raw_signature = <<r::unsigned-big-integer-size(256), s::unsigned-big-integer-size(256)>>
    unsigned <> "." <> base64url(raw_signature)
  end

  # One installation can hold several accounts, including on the same Server.
  # Keep the suffix short enough for Apple's 64-byte collapse ID.
  defp collapse_id(collapse_id, server, account_scope) when is_binary(account_scope),
    do: collapse_id <> "-" <> collapse_scope({server, account_scope})

  defp collapse_id(collapse_id, server, nil) when is_binary(server) and server != "",
    do: collapse_id <> "-" <> server

  defp collapse_id(collapse_id, _server, nil), do: collapse_id

  def account_collapse_scope(%{person: person}) when is_binary(person), do: collapse_scope(person)
  def account_collapse_scope(_claim), do: nil

  defp collapse_scope(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value))
    |> binary_part(0, 16)
    |> Base.encode16(case: :lower)
  end

  defp signature_pair({:"ECDSA-Sig-Value", r, s}), do: {r, s}
  defp signature_pair({r, s}), do: {r, s}

  def describe(claim) do
    # Apple ignores the badge on background pushes, so a badge-carrying sync
    # with no alert text goes as a silent alert-type push.
    {push_type, priority, collapse_id} =
      case {claim.presentation, is_integer(Map.get(claim, :badge))} do
        {:alert, _} ->
          collapse =
            if get_in(claim, [:locator, "target"]) == "chat",
              do: "attention-chat-sync",
              else: "attention-sync"

          {"alert", "10", collapse}

        {:background, true} ->
          {"alert", "10", "attention-terminal-sync"}

        {:background, false} ->
          {"background", "5", "attention-terminal-sync"}
      end

    %{
      profile_id: Map.get(claim, :profile_id),
      address: claim.address,
      push_type: push_type,
      priority: priority,
      collapse_id:
        collapse_id(
          collapse_id,
          Map.get(claim, :server),
          Map.get(claim, :account_collapse_scope) || account_collapse_scope(claim)
        ),
      payload:
        if(Map.get(claim, :relayed), do: relay_payload(claim), else: request_payload(claim))
    }
  end

  defp request(config, push, token) do
    endpoint = endpoint(config, push.profile_id)
    request_id = uuid_v4()
    path = "/3/device/" <> push.address

    headers = [
      {"authorization", "bearer " <> token},
      {"content-type", "application/json"},
      {"apns-topic", config.topic},
      {"apns-push-type", push.push_type},
      {"apns-priority", push.priority},
      {"apns-collapse-id", push.collapse_id},
      {"apns-id", request_id}
    ]

    with {:ok, conn} <-
           Mint.HTTP2.connect(:https, endpoint.address, endpoint.port,
             hostname: endpoint.hostname,
             timeout: @connect_timeout,
             mode: :passive,
             transport_opts: [
               supported_groups: AttentionServer.TLS.groups(),
               verify: :verify_peer,
               cacerts: endpoint.cacerts
             ]
           ),
         {:ok, conn, ref} <-
           Mint.HTTP2.request(conn, "POST", path, headers, JSON.encode!(push.payload)),
         {:ok, conn, status, response_headers, body} <-
           AttentionServer.PushHTTP.receive_response(conn, ref, @request_timeout) do
      _ = Mint.HTTP2.close(conn)
      {:ok, status, response_headers, body}
    else
      {:error, conn, reason} ->
        _ = Mint.HTTP2.close(conn)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc false
  def request_payload(claim) do
    unless valid_push_locator?(claim),
      do: raise(ArgumentError, "invalid push locator")

    payload =
      claim
      |> presentation_payload()
      |> put_in(["attention", "server"], Map.fetch!(claim, :server))

    if byte_size(JSON.encode!(payload)) > @max_payload_bytes,
      do: raise(ArgumentError, "APNs payload exceeds the payload limit")

    AttentionServer.APNS.Expansion.add(payload, claim)
  end

  defp relay_payload(claim) do
    aps = %{"content-available" => 1}

    aps =
      if claim.presentation == :alert do
        aps
        |> Map.merge(%{
          "alert" => %{"body" => "New message in Harklight"},
          "mutable-content" => 1
        })
        |> Map.merge(claim.alert_options)
      else
        aps
      end

    put_badge(
      %{"aps" => aps, "attention" => Map.put(@attention, "server", claim.server)},
      Map.get(claim, :badge)
    )
  end

  defp presentation_payload(%{presentation: :background} = claim),
    do: sync_payload(@background_payload, claim)

  defp presentation_payload(
         %{presentation: :alert, locator: %{"target" => "chat"} = locator} = claim
       ) do
    alert = claim.alert

    case fit_alert_payload(
           alert["title"],
           alert["body"],
           Map.get(alert, "body_truncated", false),
           locator,
           alert_aps(claim),
           false,
           false
         ) do
      {:ok, payload} -> payload
      :error -> raise ArgumentError, "APNs chat target could not fit the payload limit"
    end
  end

  defp presentation_payload(
         %{
           presentation: :alert,
           alert: %{"title" => title},
           grouped_alert_names: names
         } = claim
       )
       when is_list(names) do
    locator = claim.locator

    case fit_grouped_alert_payload(title, names, locator, alert_aps(claim)) do
      {:ok, payload} ->
        payload

      :error ->
        raise ArgumentError, "APNs grouped alert could not fit the payload limit"
    end
  end

  defp presentation_payload(%{presentation: :alert, alert: %{"title" => title} = alert} = claim) do
    body = Map.get(alert, "body")
    preview_truncated? = Map.get(alert, "body_truncated", false)
    preserve_title? = Map.get(claim, :preserve_alert_title, false)
    preserve_body? = Map.get(claim, :preserve_alert_body, false)
    locator = claim.locator
    aps = alert_aps(claim)

    case fit_alert_payload(
           title,
           body,
           preview_truncated?,
           locator,
           aps,
           preserve_title?,
           preserve_body?
         ) do
      {:ok, payload} ->
        payload

      :error when preserve_title? ->
        case fit_alert_payload(
               @neutral_sender_label,
               body,
               preview_truncated?,
               locator,
               aps,
               false,
               false
             ) do
          {:ok, payload} ->
            payload

          :error ->
            raise ArgumentError, "APNs alert text could not fit the payload limit"
        end

      :error ->
        raise ArgumentError, "APNs alert text could not fit the payload limit"
    end
  end

  defp presentation_payload(claim) do
    @alert_payload
    |> Map.put("aps", alert_aps(claim))
    |> sync_payload(claim)
  end

  defp alert_aps(claim) do
    %{"aps" => aps} = put_badge(@alert_payload, Map.get(claim, :badge))

    if Map.get(claim, :quiet, false),
      do: Map.put(aps, "interruption-level", "passive"),
      else: Map.put(aps, "sound", "default")
  end

  defp sync_payload(payload, %{locator: nil} = claim),
    do: put_badge(payload, Map.get(claim, :badge))

  defp sync_payload(payload, claim) do
    payload
    |> put_in(["attention", "locator"], claim.locator)
    |> put_badge(Map.get(claim, :badge))
  end

  defp fit_grouped_alert_payload(title, names, locator, aps) do
    case fit_grouped_names(title, names, locator, aps) do
      {:ok, _payload} = fit -> fit
      :error -> fit_grouped_names("Harklight", names, locator, aps)
    end
  end

  defp fit_grouped_names(title, names, locator, aps) do
    total_names = length(names)
    initial_body = grouped_alert_body([], total_names)
    initial_payload = alert_payload(title, initial_body, locator, aps)

    if payload_size(initial_payload) > @max_payload_bytes do
      :error
    else
      {_shown_reversed, payload} =
        Enum.reduce_while(names, {[], initial_payload}, fn name, {shown_reversed, _payload} ->
          shown = Enum.reverse([name | shown_reversed])
          remaining = total_names - length(shown)
          body = grouped_alert_body(shown, remaining)
          candidate = alert_payload(title, body, locator, aps)

          if payload_size(candidate) <= @max_payload_bytes do
            {:cont, {[name | shown_reversed], candidate}}
          else
            {:halt,
             {shown_reversed,
              alert_payload(
                title,
                grouped_alert_body(
                  Enum.reverse(shown_reversed),
                  total_names - length(shown_reversed)
                ),
                locator,
                aps
              )}}
          end
        end)

      {:ok, payload}
    end
  end

  defp grouped_alert_body([], remaining), do: "#{remaining} senders"
  defp grouped_alert_body(names, 0), do: Enum.join(names, ", ")

  defp grouped_alert_body(names, remaining) do
    Enum.join(names, ", ") <> ", and #{remaining} more"
  end

  defp fit_alert_payload(
         title,
         body,
         preview_truncated?,
         locator,
         aps,
         preserve_title?,
         preserve_body?
       ) do
    payload = alert_payload(title, body, locator, aps)

    if payload_size(payload) <= @max_payload_bytes do
      {:ok, payload}
    else
      body_fit =
        if is_binary(body) and not preserve_body?,
          do: fit_body(title, body, preview_truncated?, locator, aps),
          else: :error

      case body_fit do
        {:ok, bounded_body} ->
          {:ok, alert_payload(title, bounded_body, locator, aps)}

        :error ->
          title_fit =
            if preserve_title?, do: :error, else: fit_title(title, body, locator, aps)

          case title_fit do
            {:ok, bounded_title} ->
              {:ok, alert_payload(bounded_title, body, locator, aps)}

            :error ->
              fallback_body =
                if is_binary(body) and not preserve_body?, do: "…", else: body

              fallback_title_fit =
                if preserve_title?,
                  do: :error,
                  else: fit_title(title, fallback_body, locator, aps)

              case fallback_title_fit do
                {:ok, bounded_title} ->
                  payload = alert_payload(bounded_title, fallback_body, locator, aps)
                  if payload_size(payload) <= @max_payload_bytes, do: {:ok, payload}, else: :error

                :error ->
                  :error
              end
          end
      end
    end
  end

  defp alert_payload(title, body, locator, aps) do
    alert = %{"title" => title}
    alert = if is_binary(body), do: Map.put(alert, "body", body), else: alert

    %{"aps" => Map.put(aps, "alert", alert), "attention" => Map.put(@attention, "locator", locator)}
  end

  # The standard APNs badge field carries the recipient's Inbox count. Claims
  # without a count (older callers) leave the badge untouched.
  defp put_badge(payload, badge) when is_integer(badge) and badge >= 0,
    do: put_in(payload, ["aps", "badge"], badge)

  defp put_badge(payload, _badge), do: payload

  defp fit_body(title, body, preview_truncated?, locator, aps) do
    body_graphemes = String.graphemes(body)

    retained_graphemes =
      if preview_truncated? and List.last(body_graphemes) == "…",
        do: Enum.drop(body_graphemes, -1),
        else: body_graphemes

    full_body = if preview_truncated?, do: body, else: nil

    largest_fitting_prefix(length(retained_graphemes), fn count ->
      candidate =
        cond do
          count == length(retained_graphemes) and not is_nil(full_body) -> full_body
          count == length(retained_graphemes) -> body
          true -> (Enum.take(retained_graphemes, count) ++ ["…"]) |> Enum.join()
        end

      if payload_size(alert_payload(title, candidate, locator, aps)) <= @max_payload_bytes,
        do: {:ok, candidate},
        else: :too_large
    end)
  end

  defp fit_title(title, body, locator, aps) do
    title_graphemes = String.graphemes(title)

    case largest_fitting_prefix(length(title_graphemes), fn count ->
           candidate = (Enum.take(title_graphemes, count) ++ ["…"]) |> Enum.join()

           if payload_size(alert_payload(candidate, body, locator, aps)) <= @max_payload_bytes,
             do: {:ok, candidate},
             else: :too_large
         end) do
      {:ok, candidate} -> {:ok, candidate}
      :error -> :error
    end
  end

  defp largest_fitting_prefix(maximum, candidate) do
    case candidate.(0) do
      {:ok, value} -> {:ok, search_prefix(0, maximum, candidate, value)}
      :too_large -> :error
    end
  end

  defp search_prefix(low, high, _candidate, best) when low >= high, do: best

  defp search_prefix(low, high, candidate, best) do
    count = div(low + high + 1, 2)

    case candidate.(count) do
      {:ok, value} -> search_prefix(count, high, candidate, value)
      :too_large -> search_prefix(low, count - 1, candidate, best)
    end
  end

  defp payload_size(payload), do: byte_size(JSON.encode!(payload)) + @server_field_bytes

  defp valid_push_locator?(%{stream: stream, presentation: :background, locator: nil, badge: badge})
       when stream in [:shared, :badge] and is_integer(badge) and badge >= 0,
       do: true

  defp valid_push_locator?(claim), do: valid_locator?(Map.get(claim, :locator))

  defp valid_locator?(
         %{
           "v" => 2,
           "binding_id" => binding_id,
           "person_id" => person_id,
           "device_id" => device_id,
           "item_id" => item_id,
           "rev" => rev
         } = locator
       ) do
    valid_shape? =
      map_size(locator) == 6 or (map_size(locator) == 7 and locator["target"] == "chat")

    valid_shape? and AttentionServer.Message.uuid_v4?(binding_id) and
      Enum.all?([person_id, device_id, item_id], &valid_locator_id?/1) and
      is_integer(rev) and rev > 0
  end

  defp valid_locator?(_), do: false

  defp valid_locator_id?(value),
    do: is_binary(value) and byte_size(value) > 0 and String.valid?(value)

  defp endpoint(%{endpoint: endpoint}, profile_id) when is_map(endpoint) do
    selected =
      if valid_endpoint?(endpoint) do
        endpoint
      else
        Map.get(endpoint, profile_id)
      end

    if valid_endpoint?(selected) do
      selected
    else
      raise ArgumentError, "invalid APNs endpoint for profile"
    end
  end

  defp endpoint(_config, profile_id) do
    case Map.fetch(@profile_hosts, profile_id) do
      {:ok, host} ->
        %{address: host, hostname: host, port: @port, cacerts: :public_key.cacerts_get()}

      :error ->
        raise ArgumentError, "invalid APNs profile"
    end
  end

  defp valid_endpoint?(%{address: _address, hostname: _hostname, port: _port, cacerts: cacerts})
       when is_list(cacerts),
       do: true

  defp valid_endpoint?(_), do: false

  def response_outcome(%{status: 200}, _claim),
    do: outcome("provider_accepted", 200, nil, nil, 0, nil)

  def response_outcome(%{status: 410, reason: reason, timestamp: timestamp}, claim)
      when reason in ["Unregistered", "ExpiredToken"] and
             is_integer(timestamp) and timestamp >= claim.registered_at,
      do: outcome("endpoint_invalid", 410, reason, nil, 0, timestamp)

  def response_outcome(%{status: 400, reason: "BadDeviceToken"}, claim),
    do: outcome("endpoint_invalid", 400, "BadDeviceToken", nil, 0, claim.registered_at)

  def response_outcome(%{status: status, reason: reason, retry_after_ms: retry_after_ms}, _claim)
      when status == 429 or status in 500..599,
      do: outcome("retry", status, reason, nil, retry_after_ms, nil)

  def response_outcome(%{status: status, reason: reason}, _claim),
    do: outcome("blocked_configuration", status, reason, nil, 0, nil)

  defp apns_reason(body) do
    case JSON.decode_line(body <> "\n") do
      {:ok, %{"reason" => reason}} when is_binary(reason) ->
        if safe_reason?(reason), do: reason, else: nil

      _ ->
        nil
    end
  end

  defp response_timestamp(body) do
    case JSON.decode_line(body <> "\n") do
      {:ok, %{"timestamp" => timestamp}} when is_integer(timestamp) and timestamp >= 0 ->
        timestamp

      _ ->
        nil
    end
  end

  def retry_after_ms(headers) do
    case Enum.find_value(headers, fn {key, value} ->
           if String.downcase(key) == "retry-after", do: value
         end) do
      value when is_binary(value) ->
        case Integer.parse(value) do
          {seconds, ""} when seconds >= 0 -> seconds * 1_000
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp outcome(state, http_status, reason, request_id, retry_after_ms, invalidated_at_ms) do
    %{
      state: state,
      http_status: http_status,
      reason: reason,
      request_id: request_id,
      retry_after_ms: retry_after_ms,
      invalidated_at_ms: invalidated_at_ms
    }
  end

  defp read_private_key!(path) do
    with {:ok, stat} <- File.lstat(path),
         true <- stat.type == :regular and Bitwise.band(stat.mode, 0o077) == 0,
         true <- stat.size in 1..8_192,
         {:ok, pem} <- File.read(path),
         [{type, _der, :not_encrypted} = entry] when type in [:PrivateKeyInfo, :ECPrivateKey] <-
           :public_key.pem_decode(pem),
         {:ok, key} <- decode_private_key(type, entry) do
      key
    else
      {:error, reason} ->
        Diagnostics.failure(:apns_dispatch, :configuration, reason, :unavailable)
        raise ArgumentError, "unavailable protected APNs key"

      _ ->
        Diagnostics.failure(
          :apns_dispatch,
          :configuration,
          :invalid_configuration,
          :unavailable
        )

        raise ArgumentError, "unavailable protected APNs key"
    end
  rescue
    error ->
      Diagnostics.failure(:apns_dispatch, :configuration, error, :unavailable)
      raise ArgumentError, "unavailable protected APNs key"
  end

  defp decode_private_key(_type, entry) do
    case :public_key.pem_entry_decode(entry) do
      {:ECPrivateKey, _version, private, {:namedCurve, @p256_oid}, _public, _attributes} = key
      when is_binary(private) and byte_size(private) == 32 ->
        {:ok, key}

      _ ->
        {:error, :invalid_key}
    end
  end

  defp base64url(value), do: Base.url_encode64(value, padding: false)

  defp uuid_v4 do
    <<a::binary-size(6), b::8, c::8, d::8, e::binary-size(7)>> = :crypto.strong_rand_bytes(16)
    b = Bitwise.bor(Bitwise.band(b, 15), 64)
    d = Bitwise.bor(Bitwise.band(d, 63), 128)
    hex = Base.encode16(<<a::binary, b, c, d, e::binary>>, case: :lower)

    Enum.join(
      [
        String.slice(hex, 0, 8),
        String.slice(hex, 8, 4),
        String.slice(hex, 12, 4),
        String.slice(hex, 16, 4),
        String.slice(hex, 20, 12)
      ],
      "-"
    )
  end
end
