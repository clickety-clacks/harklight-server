defmodule AttentionServer.ClientAPI.Search do
  @moduledoc false

  alias AttentionServer.{BounceDecision, JSON, LargeData, Message}

  @states ~w(open answered cleared expired superseded retracted)
  @max_token_bytes 4_096
  @max_page_bytes 4 * 1024 * 1024

  def query(params) do
    with :ok <- validate(params, "q", &(is_binary(&1) and byte_size(&1) <= 1_024)),
         :ok <- validate(params, "memento", &is_binary/1),
         :ok <- validate(params, "sender", &Message.sender_id?/1),
         :ok <- validate(params, "message_id", &Message.nonempty?/1),
         :ok <- validate(params, "session", &Message.uuid_v4?/1),
         :ok <- validate(params, "state", &(&1 in @states)),
         {:ok, limit} <- limit(params["limit"]) do
      {:ok, Map.take(params, ~w(q sender message_id state session memento)), limit}
    end
  end

  defp validate(params, field, valid?) do
    case Map.fetch(params, field) do
      :error -> :ok
      {:ok, value} -> if valid?.(value), do: :ok, else: {:error, :invalid_field, field}
    end
  end

  defp limit(nil), do: {:ok, 20}

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:ok, min(n, 100)}
      _ -> {:error, :invalid_field, "limit"}
    end
  end

  defp limit(_), do: {:error, :invalid_field, "limit"}

  def position(nil, high, _binding), do: {:ok, high, high + 1}

  def position("s" <> encoded, current_high, binding)
      when byte_size(encoded) < @max_token_bytes do
    with {:ok, <<high::64, before::64, ^binding::binary-size(32)>>} <-
           Base.url_decode64(encoded, padding: false),
         true <- before > 0 and before <= high + 1 and high <= current_high do
      {:ok, high, before}
    else
      _ -> {:error, :invalid_field, "page"}
    end
  end

  def position(_, _high, _binding), do: {:error, :invalid_field, "page"}

  def binding(principal, filters) do
    :crypto.hash(
      :sha256,
      JSON.canonical([principal.person, principal.key, Map.get(principal, :id), filters])
    )
  end

  # Content matching may read LargeData. The request does that work between
  # bounded Relay reads of the same person log position. A q that is an item ID
  # (`i<N>`, either case, surrounding whitespace ignored) also matches that item.
  def matches(filters, before, limit, load),
    do: collect_matches({filters["q"], item_seq(filters["q"])}, before - 1, limit + 1, load, [])

  defp item_seq(nil), do: nil

  defp item_seq(query) do
    with <<i, digits::binary>> when i in [?i, ?I] <- String.trim(query),
         {seq, ""} <- Integer.parse(digits),
         true <- Integer.to_string(seq) == digits do
      seq
    else
      _ -> nil
    end
  end

  defp collect_matches(_query, 0, _needed, _load, reversed),
    do: {:ok, Enum.reverse(reversed)}

  defp collect_matches(query, latest, needed, load, reversed) do
    earliest = max(1, latest - 127)

    with {:ok, candidates} <- load.(latest..earliest//-1) do
      Enum.reduce_while(candidates, {needed, reversed}, fn {seq, key, message}, {left, acc} ->
        case {matches?(seq, message, query), left} do
          {true, 1} -> {:halt, {0, [{seq, key} | acc]}}
          {true, _} -> {:cont, {left - 1, [{seq, key} | acc]}}
          {false, _} -> {:cont, {left, acc}}
        end
      end)
      |> case do
        {0, found} -> {:ok, Enum.reverse(found)}
        {left, found} -> collect_matches(query, earliest - 1, left, load, found)
      end
    end
  end

  def candidates(engine, %{person: person}, sequence, filters) do
    for seq <- sequence,
        %{key: {^person, sender, id} = key} <- [engine.events[{person, seq}]],
        %{accepted_seq: ^seq} = record <- [engine.messages[key]],
        BounceDecision.person_visible?(record),
        is_nil(filters["sender"]) or sender == filters["sender"],
        is_nil(filters["message_id"]) or id == filters["message_id"],
        is_nil(filters["session"]) or Map.get(record, :session_handle) == filters["session"],
        state_matches?(record, filters["state"]),
        is_nil(filters["memento"]) or filters["memento"] in Map.get(record.message, "mementos", []) do
      {seq, key, if(filters["q"], do: Message.for_person(record.message))}
    end
  end

  @doc "The shared item ID a q names, when q is one and no other filter is set."
  def shared_item_id(%{"q" => q} = filters) when map_size(filters) == 1 do
    case String.trim(q) do
      "shared_" <> _ = id -> id
      _ -> nil
    end
  end

  def shared_item_id(_filters), do: nil

  # Size the wire Items off the Relay, including messages stored as LargeData.
  def response(_position, [], %{"sender" => _, "message_id" => _}, %{shared: nil}),
    do: {:error, :not_found}

  def response(position, rendered, _filters, %{limit: limit, high: high, binding: binding} = page) do
    {items, last, more?} = take_page(with_shared(page[:shared], rendered), limit, 0, [], nil)
    body = %{"rev" => position, "items" => items}

    if more? do
      page = "s" <> Base.url_encode64(<<high::64, last::64, binding::binary>>, padding: false)
      {:ok, Map.put(body, "next_page", page)}
    else
      {:ok, body}
    end
  end

  # A shared hit goes first under the same page rules. When the page ends on
  # it, the next page resumes at the first ordinary match.
  defp with_shared(nil, rendered), do: rendered
  defp with_shared(shared, [{seq, _} | _] = rendered), do: [{seq + 1, shared} | rendered]
  defp with_shared(shared, []), do: [{nil, shared}]

  defp take_page([], _left, _size, reversed, last),
    do: {Enum.reverse(reversed), last, false}

  defp take_page(_rows, 0, _size, reversed, last),
    do: {Enum.reverse(reversed), last, true}

  defp take_page([{seq, item} | rest], left, size, reversed, last) do
    next_size = size + JSON.encoded_size(item)

    if reversed != [] and next_size > @max_page_bytes do
      {Enum.reverse(reversed), last, true}
    else
      take_page(rest, left - 1, next_size, [item | reversed], seq)
    end
  end

  defp state_matches?(_, nil), do: true
  defp state_matches?(%{terminal: nil}, "open"), do: true
  defp state_matches?(%{terminal: %{state: state}}, state), do: true
  defp state_matches?(_, _), do: false

  defp matches?(seq, _message, {_text, seq}), do: true
  defp matches?(_seq, message, {text, _item}), do: contains?(message, text)

  defp contains?(_value, nil), do: true
  defp contains?(value, needle) when is_binary(value), do: String.contains?(value, needle)
  defp contains?(%LargeData.Ref{} = ref, needle), do: LargeData.contains?(ref, needle)
  defp contains?(%JSON.DecimalToken{}, _needle), do: false

  defp contains?(value, needle) when is_map(value),
    do: Enum.any?(value, fn {_, v} -> contains?(v, needle) end)

  defp contains?(value, needle) when is_list(value), do: Enum.any?(value, &contains?(&1, needle))
  defp contains?(_, _), do: false
end
