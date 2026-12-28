defmodule AttentionServer.AgentAPI.Owners do
  @moduledoc """
  A reader's owner declaration on the account-wide Agent feed and delivery
  baseline.

  A conversation's owner is the sender of the message that started it. A
  reader declares the owners it answers for (`owner`) and, optionally, the
  owners it wants to hear (`filter_owner`). An entry ending in `*` matches
  owners that start with the rest; any other entry matches exactly. Only rows
  whose owner matches an `owner` entry are acknowledged. Every other row the
  reader receives is an observation and stays pending for its owner.
  """

  import Plug.Conn

  alias AttentionServer.JSON

  defstruct owner: [], filter_owner: []

  @doc "Reads the declaration from a request body: `{owner, filter_owner}`."
  def parse(conn) do
    with {:ok, raw, conn} <- read_all(conn, ""),
         {:ok, body} <- decode(raw),
         body = AttentionServer.ApiVersions.request(conn, body),
         {:ok, owner} <- entries(body, "owner"),
         {:ok, filter} <- entries(body, "filter_owner") do
      {:ok, %__MODULE__{owner: canonical(owner), filter_owner: canonical(filter)},
       assign(conn, :declared_body, body)}
    end
  end

  defp read_all(conn, acc) do
    case read_body(conn) do
      {:ok, chunk, conn} -> {:ok, acc <> chunk, conn}
      {:more, chunk, conn} -> read_all(conn, acc <> chunk)
      {:error, _} -> {:error, "body"}
    end
  end

  defp decode(raw) do
    if String.trim(raw) == "" do
      {:ok, %{}}
    else
      case JSON.decode_line(raw <> "\n") do
        {:ok, body} when is_map(body) -> {:ok, body}
        _ -> {:error, "body"}
      end
    end
  end

  defp entries(body, field) do
    case Map.get(body, field) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        if Enum.all?(list, &(is_binary(&1) and &1 != "")),
          do: {:ok, list},
          else: {:error, field}

      _ ->
        {:error, field}
    end
  end

  defp canonical(list), do: list |> Enum.uniq() |> Enum.sort()

  @doc "Whether `owner` matches any entry of `list`."
  def matches?(_list, nil), do: false

  def matches?(list, owner) when is_binary(owner) do
    Enum.any?(list, fn entry ->
      case String.split_at(entry, -1) do
        {prefix, "*"} -> String.starts_with?(owner, prefix)
        _ -> entry == owner
      end
    end)
  end

  @doc "Whether the reader asked to hear rows of `owner`."
  def heard?(%__MODULE__{filter_owner: []}, _owner), do: true
  def heard?(%__MODULE__{filter_owner: filter}, owner), do: matches?(filter, owner)

  @doc "Whether the reader answers for rows of `owner`."
  def owned?(%__MODULE__{owner: owners}, owner), do: matches?(owners, owner)

  @doc """
  The owner of an Agent change-log resource: the sender of the message that
  started the conversation it belongs to.
  """
  def of(_engine, _person, {:message, {_, sender, _}}, _agent, _session), do: sender
  def of(_engine, _person, {:advisory, {{_, sender, _}, _}}, _agent, _session), do: sender

  def of(engine, person, {:entry, position}, _agent, _session) do
    case AttentionServer.ParkedChats.event(engine, {person, position}) do
      %{key: {_, sender, _}} -> sender
      _ -> nil
    end
  end

  def of(engine, person, {:advisory, id}, agent, session) do
    feed = {person, agent, session}

    with seq when is_integer(seq) <- Map.get(engine.advisory_id_index, {feed, id}),
         %{"sender_id" => sender} <- get_in(engine.advisory_feeds, [feed, :entries, seq]) do
      sender
    else
      _ -> nil
    end
  end

  def of(engine, _person, {kind, id}, _agent, _session)
      when kind in [:shared_message, :shared_entry, :shared_answer, :shared_seen, :shared_advisory],
      do: shared_sender(engine, shared_id(engine, kind, id))

  def of(_engine, _person, _resource, _agent, _session), do: nil

  # A shared or group conversation is started by one sender too.
  defp shared_id(_engine, :shared_message, id), do: id
  defp shared_id(_engine, :shared_advisory, {id, _advisory}), do: id
  defp shared_id(engine, :shared_entry, id), do: get_in(engine.shared_entries, [id, :shared_id])
  defp shared_id(engine, :shared_answer, id), do: get_in(engine.shared_answers, [id, :shared_id])
  defp shared_id(engine, :shared_seen, id), do: get_in(engine.shared_seen, [id, :shared_id])

  @doc false
  def shared_sender(_engine, nil), do: nil

  def shared_sender(engine, id) do
    case Map.get(engine.shared_messages, id) do
      %{sender_id: sender} -> sender
      _ -> nil
    end
  end
end
