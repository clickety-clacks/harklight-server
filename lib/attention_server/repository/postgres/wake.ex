defmodule AttentionServer.Repository.Postgres.Wake do
  @moduledoc """
  Carries committed feed wakes to every Server that shares the database.

  A writer calls `publish/1` inside the transaction that appends the feed
  rows. PostgreSQL delivers a `NOTIFY` only when that transaction commits, so
  another Server never wakes for a change that rolled back. Each Server's
  `AttentionServer.Repository.Postgres.WakeListener` forwards the wakes into
  its local `AttentionServer.ChangeLog.Registry` exactly as a local wake. The
  writing Server still wakes its own streams with `ChangeLog.notify/1` after
  commit and skips its own notifications.

  A wake carries only feed scopes and heads. A stream that misses one, for
  example while its Server's listener reconnects, still finds the change on its
  heartbeat recheck of the durable cursor.
  """

  alias AttentionServer.Repository.Postgres.Transaction

  @channel "harklight_feed_wake"
  # PostgreSQL refuses a payload of 8000 bytes or more.
  @max_payload 7_000

  def channel, do: @channel

  @doc "The token that identifies this Server's own notifications."
  def origin, do: :persistent_term.get({__MODULE__, :origin}, "")

  @doc false
  def put_origin(origin) when is_binary(origin),
    do: :persistent_term.put({__MODULE__, :origin}, origin)

  @doc """
  Queues the wake for `heads` (the map `ChangeLog.notify/1` takes) in the
  current transaction, marked as sent by `sender` (this Server by default).
  """
  def publish(heads, sender \\ origin())
  def publish(heads, _sender) when heads == %{}, do: :ok

  def publish(heads, sender) when is_map(heads) and is_binary(sender) do
    payloads = heads |> Enum.map(&entry/1) |> chunk(sender)

    case Transaction.query(
           "SELECT pg_notify($1, payload) FROM unnest($2::text[]) AS payload",
           [@channel, payloads]
         ) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  The heads in a notification, or `:own` for this Server's own, or `:error`
  for a payload it cannot read.
  """
  def decode(payload) do
    own = origin()

    case :json.decode(payload) do
      %{"o" => ^own} ->
        :own

      %{"h" => entries} when is_list(entries) ->
        Enum.reduce_while(entries, {:ok, %{}}, fn
          [person, origin, head], {:ok, heads}
          when is_binary(person) and is_binary(origin) and is_integer(head) ->
            {:cont, {:ok, Map.put(heads, scope(person, origin), head)}}

          _, _ ->
            {:halt, :error}
        end)

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  @doc "The ChangeLog scope for a stream `{person, origin}`."
  def scope(person, ""), do: person
  def scope(person, origin), do: {:agent, person, origin}

  defp entry({person, head}) when is_binary(person), do: [person, "", head]
  defp entry({{:agent, person, origin}, head}), do: [person, origin, head]

  defp chunk(entries, origin) do
    entries
    |> Enum.chunk_while(
      [],
      fn entry, acc ->
        next = [entry | acc]

        if acc != [] and byte_size(encode(next, origin)) > @max_payload,
          do: {:cont, encode(acc, origin), [entry]},
          else: {:cont, next}
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, encode(acc, origin), []}
      end
    )
  end

  defp encode(entries, origin),
    do: IO.iodata_to_binary(:json.encode(%{"o" => origin, "h" => Enum.reverse(entries)}))
end
