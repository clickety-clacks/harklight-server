defmodule AttentionServer.PushDispatcher do
  @moduledoc false

  use GenServer

  alias AttentionServer.{APNS, Diagnostics}

  @initial_retry_interval 250
  @maximum_retry_interval 30_000
  @maximum_backoff_exponent 7
  @stable_interval 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def apple_config(dispatcher), do: GenServer.call(dispatcher, :apple_config)

  def apple_token(dispatcher, profile_id, rejected_token) do
    rejected_fingerprint = rejected_token && :crypto.hash(:sha256, rejected_token)
    GenServer.call(dispatcher, {:apple_token, profile_id, rejected_fingerprint})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      opts: opts,
      prepared_apns: nil,
      provider_tokens: %{},
      child: nil,
      retry_attempt: 0,
      stable_timer: nil
    }

    {:ok, start_dispatcher(state)}
  end

  @impl true
  def handle_call(:apple_config, _from, state), do: {:reply, state.prepared_apns, state}

  def handle_call({:apple_token, profile_id, rejected_fingerprint}, _from, state) do
    %{prepared_apns: %{profiles: profiles}, provider_tokens: tokens} = state
    cached = Map.get(tokens, profile_id)

    # Only provider authorization is shared. The outbound Apple request is
    # made in the caller, independently of the direct push worker.
    rejected_token =
      if cached && rejected_fingerprint &&
           rejected_fingerprint == :crypto.hash(:sha256, cached.token),
         do: cached.token

    {token, cached} =
      APNS.provider_authorization(Map.fetch!(profiles, profile_id), cached, rejected_token)

    {:reply, token, %{state | provider_tokens: Map.put(tokens, profile_id, cached)}}
  end

  @impl true
  def format_status(status) do
    Map.update!(status, :state, &Map.drop(&1, [:prepared_apns, :provider_tokens]))
  end

  @impl true
  def handle_info(:start_dispatcher, %{child: nil} = state) do
    {:noreply, start_dispatcher(state)}
  end

  def handle_info({:EXIT, child, reason}, %{child: child} = state) do
    cancel_timer(state.stable_timer)

    state = %{state | child: nil, stable_timer: nil}
    {:noreply, schedule_retry(state, {:worker_exit, reason})}
  end

  def handle_info({:reset_retry_attempt, child}, %{child: child} = state) do
    {:noreply, %{state | retry_attempt: 0, stable_timer: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{child: child}) when is_pid(child) do
    if Process.alive?(child), do: Process.exit(child, :shutdown)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp start_dispatcher(state) do
    case safe_start_worker(state.opts) do
      {:ok, child, apns} when is_pid(child) ->
        stable_timer = Process.send_after(self(), {:reset_retry_attempt, child}, @stable_interval)

        %{
          state
          | child: child,
            stable_timer: stable_timer,
            prepared_apns: apns,
            provider_tokens: %{}
        }

      {:error, reason} ->
        schedule_retry(state, reason)

      :ignore ->
        schedule_retry(state, :ignored)

      other ->
        schedule_retry(state, {:invalid_start_result, other})
    end
  end

  defp safe_start_worker(opts) do
    apns =
      case Keyword.fetch(opts, :apns) do
        {:ok, config} -> APNS.prepare!(config)
        :error -> nil
      end

    opts = Keyword.put(opts, :prepared_apns, apns)

    case AttentionServer.PushDispatcher.Worker.start_link(opts) do
      {:ok, worker} -> {:ok, worker, apns}
      other -> other
    end
  rescue
    error ->
      {:error, error}
  catch
    kind, reason ->
      {:error, {kind, reason}}
  end

  defp schedule_retry(state, reason) do
    operation = if state.opts[:push_relay_url], do: :push_relay, else: :apns_dispatch
    Diagnostics.failure(operation, :configuration, reason, :retry)
    delay = retry_interval(state.retry_attempt)
    Process.send_after(self(), :start_dispatcher, delay)

    %{
      state
      | retry_attempt: state.retry_attempt + 1,
        stable_timer: nil
    }
  end

  defp retry_interval(attempt) do
    exponent = min(attempt, @maximum_backoff_exponent)
    min(@initial_retry_interval * Integer.pow(2, exponent), @maximum_retry_interval)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)
end

defmodule AttentionServer.PushDispatcher.Worker do
  @moduledoc false

  use GenServer

  require Logger

  alias AttentionServer.{APNS, Diagnostics, PushRelayClient, Relay}

  @idle_interval 1_000
  # Provisional until the bounded path records real provider attempt durations.
  @default_attempt_timeout_ms 20_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    relay = Keyword.fetch!(opts, :relay)
    {transport, send_push, operation, attempt_timeout_ms} = transport(opts, relay)
    :ok = Relay.enable_push(relay)

    state = %{
      relay: relay,
      apns: transport,
      apns_send: send_push,
      operation: operation,
      attempt_timeout_ms: attempt_timeout_ms,
      cached_token: nil
    }

    if operation == :push_relay do
      {:ok, state, {:continue, :register}}
    else
      send(self(), :dispatch)
      {:ok, state}
    end
  rescue
    error ->
      operation = if opts[:push_relay_url], do: :push_relay, else: :apns_dispatch
      Diagnostics.failure(operation, :configuration, error, :unavailable)

      reason =
        if operation == :apns_dispatch,
          do: :invalid_apns_configuration,
          else: :invalid_push_relay_configuration

      {:stop, reason}
  end

  defp transport(opts, relay) do
    case Keyword.fetch(opts, :apns) do
      {:ok, apns_opts} ->
        apns = Keyword.get_lazy(opts, :prepared_apns, fn -> APNS.prepare!(apns_opts) end)

        {apns, Keyword.get(opts, :apns_send, &APNS.send/3), :apns_dispatch,
         Keyword.get(apns_opts, :attempt_timeout_ms, @default_attempt_timeout_ms)}

      :error ->
        url = Keyword.fetch!(opts, :push_relay_url)

        config =
          PushRelayClient.prepare!(url, Relay.push_server_id(relay), opts[:push_relay_cacerts])

        {config, &PushRelayClient.send/3, :push_relay, @default_attempt_timeout_ms}
    end
  end

  @impl true
  def handle_continue(:register, state) do
    cached_token =
      case PushRelayClient.register(state.apns) do
        {:ok, key} ->
          key

        {:error, cause, _delay} ->
          Diagnostics.failure(:push_relay, :configuration, cause, :retry)
          nil
      end

    send(self(), :dispatch)
    {:noreply, %{state | cached_token: cached_token}}
  end

  @impl true
  def handle_info(:dispatch, state) do
    now_ms = AttentionServer.Clock.now_ms()

    case relay_call(state.operation, :push_claim, nil, fn ->
           Relay.claim_push(state.relay, now_ms)
         end) do
      {:ok, nil} ->
        schedule(@idle_interval, state)

      {:ok, claim} ->
        {outcome, cached_token} = deliver_claim(state, claim)

        case relay_call(state.operation, :push_finish, claim.claim_id, fn ->
               Relay.finish_push(state.relay, claim, outcome, AttentionServer.Clock.now_ms())
             end) do
          :ok ->
            :ok

          {:error, reason} ->
            Diagnostics.failure(
              state.operation,
              :push_finish,
              reason,
              :retry,
              claim.claim_id
            )

          other ->
            Diagnostics.failure(
              state.operation,
              :push_finish,
              other,
              :retry,
              claim.claim_id
            )
        end

        send(self(), :dispatch)
        {:noreply, %{state | cached_token: cached_token}}

      {:error, reason} ->
        Diagnostics.failure(state.operation, :push_claim, reason, :retry)
        schedule(@idle_interval, state)

      other ->
        Diagnostics.failure(state.operation, :push_claim, other, :retry)
        schedule(@idle_interval, state)
    end
  end

  @impl true
  def format_status(status) do
    Map.update!(status, :state, &Map.drop(&1, [:cached_token, :apns]))
  end

  defp deliver_claim(state, %{revalidate_shared?: true} = claim) do
    case Relay.refresh_push_claim(state.relay, claim) do
      {:ok, current} -> send_attempt(state, current)
      :skip -> {%{state: "suppressed"}, state.cached_token}
      {:error, _} -> {%{state: "retry"}, state.cached_token}
    end
  end

  defp deliver_claim(state, claim), do: send_attempt(state, claim)

  defp send_attempt(state, claim) do
    case shape(claim) do
      {:send, push} -> send_push(state, claim, push)
      :unchanged -> {%{state: "suppressed"}, state.cached_token}
    end
  end

  @doc """
  Shapes a claim for the API version its binding declared. A badge-only claim
  whose badge, so shaped, is the one from before the Seen that queued it is
  `:unchanged`: it is not sent, and finishing it as suppressed settles its
  work.
  """
  def shape(claim) do
    version = Map.get(claim, :api_version)
    push = AttentionServer.ApiVersions.push(version, claim)

    case Map.get(claim, :badge_before) do
      nil ->
        {:send, push}

      before ->
        if AttentionServer.ApiVersions.push(version, Map.merge(claim, before)).badge == push.badge,
          do: :unchanged,
          else: {:send, push}
    end
  end

  defp send_push(state, claim, push) do
    # The linked task owns the passive Mint connection. Stop it before handing
    # the serial dispatch lane to the next claim.
    started_at = System.monotonic_time(:millisecond)
    task = Task.async(fn -> state.apns_send.(state.apns, push, state.cached_token) end)

    {result, outcome} =
      case Task.yield(task, state.attempt_timeout_ms) do
        {:ok, {%{state: outcome}, _cached_token} = result} ->
          {result, outcome}

        nil ->
          _ = Task.shutdown(task, :brutal_kill)
          Diagnostics.failure(state.operation, :push_request, :timeout, :retry, claim.claim_id)
          {{%{state: "retry"}, state.cached_token}, "timeout"}
      end

    duration_ms = System.monotonic_time(:millisecond) - started_at
    event = if state.operation == :push_relay, do: "push_relay_attempt", else: "apns_attempt"
    Logger.info("event=harklight_#{event} duration_ms=#{duration_ms} outcome=#{outcome}")
    result
  end

  defp schedule(delay, state) do
    Process.send_after(self(), :dispatch, delay)
    {:noreply, state}
  end

  defp relay_call(operation, phase, operation_id, fun) do
    fun.()
  rescue
    error ->
      Diagnostics.failure(operation, phase, error, :outcome_unknown, operation_id)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      Diagnostics.failure(operation, phase, reason, :outcome_unknown, operation_id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end
end
