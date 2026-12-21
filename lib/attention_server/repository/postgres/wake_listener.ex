defmodule AttentionServer.Repository.Postgres.WakeListener do
  @moduledoc """
  One dedicated PostgreSQL connection per Server that `LISTEN`s for
  `AttentionServer.Repository.Postgres.Wake` notifications from other Servers
  and forwards them to this Server's streams with `ChangeLog.notify/1`.

  The connection reconnects on its own. After each (re)connect, once `LISTEN`
  is active, it reads the current head of every locally subscribed stream and
  wakes those streams once, so a change committed while it was disconnected is
  delivered without waiting for the heartbeat recheck.
  """

  @behaviour Postgrex.SimpleConnection

  require Logger

  alias AttentionServer.ChangeLog
  alias AttentionServer.Repository.Postgres.{Transaction, Wake}

  @registry AttentionServer.ChangeLog.Registry

  def child_spec(config) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}}
  end

  def start_link(config) do
    opts =
      config
      |> Keyword.drop([:pool_size, :after_connect, :name])
      |> Keyword.merge(auto_reconnect: true, sync_connect: false)

    Postgrex.SimpleConnection.start_link(__MODULE__, [], opts)
  end

  @impl true
  def init(_args) do
    Wake.put_origin(Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false))
    {:ok, %{}}
  end

  @impl true
  def handle_connect(state), do: {:query, ~s(LISTEN "#{Wake.channel()}"), state}

  @impl true
  def handle_disconnect(state), do: {:noreply, state}

  @impl true
  def handle_result(%Postgrex.Error{} = error, state) do
    Logger.warning("event=harklight_postgres_wake_listen_failed reason=#{Exception.message(error)}")
    {:noreply, state}
  end

  def handle_result(_results, state) do
    # LISTEN is active: anything committed from now on arrives as a
    # notification. Cover the gap before it from the durable heads.
    {:ok, _} = Task.start(&recheck/0)
    {:noreply, state}
  end

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def notify(_channel, payload, _state) do
    case Wake.decode(payload) do
      {:ok, heads} -> ChangeLog.notify(heads)
      _ -> :ok
    end
  end

  @doc false
  def recheck do
    scopes =
      @registry
      |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
      |> Enum.flat_map(fn
        person when is_binary(person) -> [{person, ""}]
        {:agent, person, origin} -> [{person, origin}]
        _ -> []
      end)
      |> Enum.uniq()

    if scopes != [] do
      {people, origins} = Enum.unzip(scopes)

      case Transaction.query(
             """
             SELECT stream.person_id, stream.origin_key, stream.head
             FROM harklight.stream_heads AS stream
             JOIN unnest($1::text[], $2::text[]) AS wanted(person_id, origin_key)
               USING (person_id, origin_key)
             """,
             [people, origins]
           ) do
        {:ok, %{rows: rows}} ->
          ChangeLog.notify(Map.new(rows, fn [person, origin, head] -> {Wake.scope(person, origin), head} end))

        _ ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end
end
