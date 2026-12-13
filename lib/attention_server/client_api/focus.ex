defmodule AttentionServer.ClientAPI.Focus do
  @moduledoc """
  Focus and held shows for the client API v2 (contract rulings round 11 r3;
  focus spec r6 binds unchanged, only the transport changes).

  - `PUT /v2/devices/me/focus` carries today's focus report. Its `ttl_s`
    replaces the session: a report keeps the device connected for `ttl_s`, and
    a lapse with no renewal ends its focus as today's disconnect does. A
    renewal with unchanged fields is liveness only.
  - A held show stays in relay memory, as today, and is never a change-log
    row. It reaches the recipient in the response to its next focus write and,
    if the recipient holds an open feed, as an ephemeral `show` event. Both carry
    the same `show_id`, so the client applies it once.

  Shows carry an item ID for message and chat targets or a URL for a URL
  target. `held_ms` is the show's age when it is written.

  The feed (C5) calls `subscribe_shows/1` for a device or browser principal. An agent's
  show is offered to one subscribed feed as
  `{:client_api_show, recipient_key, show_id, result_ref}`; the feed reads the
  current held show from the relay just before writing the event, when it
  computes the show's age (round 11 r4 §4).
  """

  alias AttentionServer.ClientAPI.{Projection, Reads, Writes}

  @registry AttentionServer.ChangeLog.Registry

  @doc false
  def recipient_key(%{kind: :browser, session_id: id}) when is_binary(id), do: {:browser, id}
  def recipient_key(%{kind: :device, key: key}), do: key
  def recipient_key(key) when is_binary(key), do: key
  def recipient_key(_principal), do: nil

  @doc false
  def device_id({:browser, session_id}),
    do: "browser-" <> Base.url_encode64(:crypto.hash(:sha256, session_id), padding: false)

  def device_id(key) when is_binary(key), do: key

  @doc false
  def valid_device_id?(id) when is_binary(id),
    do: Regex.match?(~r/\A(?:[0-9a-f]{64}|browser-[A-Za-z0-9_-]{43})\z/, id)

  def valid_device_id?(_id), do: false

  @doc "Subscribes the calling feed process to shows held for the recipient."
  def subscribe_shows(key) do
    case Registry.register(@registry, {:client_api_show, key}, nil) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> :ok
    end
  end

  @doc """
  Ends the calling process's show subscription for the recipient, for a feed
  that closes in a process that lives on (HTTP/1.1 connection reuse).
  """
  def unsubscribe_shows(key), do: Registry.unregister(@registry, {:client_api_show, key})

  @doc false
  # Offer the exact held show to one writer. The HTTP request owns the wait.
  def offer_show(recipient_key, show_id, result_ref) do
    case Enum.find(show_writers(recipient_key), fn {pid, _} -> Process.alive?(pid) end) do
      {pid, _} ->
        send(pid, {:client_api_show, recipient_key, show_id, result_ref})
        pid

      nil ->
        nil
    end
  end

  defp show_writers(device_key) do
    if Process.whereis(@registry),
      do: Registry.lookup(@registry, {:client_api_show, device_key}),
      else: []
  end

  @doc "Reads the current held show for an authenticated device with an active focus report."
  def pending_show(relay, principal),
    do: GenServer.call(relay, {:client_api, __MODULE__, {:pending_show, principal}}, :infinity)

  @doc false
  def handle_call({:pending_show, principal}, _from, state) do
    engine = state.store.engine

    data =
      with {:ok, verified} <- Reads.client_principal(engine, principal),
           key when not is_nil(key) <- recipient_key(principal) do
        # Ending focus stops live delivery while leaving the held fallback
        # for the recipient's next accepted focus report.
        with %{client_api_token: _, person: person} when person == verified.person <-
               Map.get(state.focus_clients, key),
             %{} = held <- Map.get(state.held_shows, key) do
          Projection.capture(fn -> show(key, held, state.clock.()) end)
        else
          _ -> nil
        end
      else
        _ -> {:error, :unauthorized}
      end

    {:reply, data, state}
  end

  @doc "The wire form of an accepted show, even if its item has been removed."
  def show(key, %{"target" => "url", "url" => url} = held, now),
    do: Map.put(envelope(key, held, now), "url", url)

  def show(key, %{"item_id" => item_id} = held, now) do
    Projection.run({:item, item_id}, fn ->
      Projection.probe({:show_projection, item_id})
      Map.put(envelope(key, held, now), "item_id", item_id)
    end)
  end

  defp envelope(key, held, now) do
    %{
      "show_id" => Map.fetch!(held, "show_id"),
      "device_id" => device_id(key),
      "target" => held["target"],
      "held_ms" => max(now - Map.fetch!(held, "accepted_at"), 0)
    }
  end

  @doc false
  # Schedules the lapse of a focus report and returns its token: after
  # `ttl_ms` with no newer report, the device's focus ends. The token carries
  # the timer, so a renewal cancels it (cancel_lapse/1) and only one timer per
  # device is live; a stale timer would do nothing anyway (the token differs).
  def schedule_lapse(relay, device_key, ttl_ms) do
    id = make_ref()

    {:ok, timer} =
      :timer.apply_after(ttl_ms, __MODULE__, :lapse, [relay, device_key, {:lapse, id}])

    {:lapse, id, timer}
  end

  @doc false
  def cancel_lapse({:lapse, _id, timer}) do
    _ = :timer.cancel(timer)
    :ok
  end

  def cancel_lapse(_none), do: :ok

  @doc false
  def lapse(relay, device_key, {:lapse, id}) do
    GenServer.call(relay, {:client_api, Writes, {:focus_lapse, device_key, id}}, 30_000)
  catch
    :exit, _ -> :ok
  end
end
