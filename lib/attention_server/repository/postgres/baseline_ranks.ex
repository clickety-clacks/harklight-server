defmodule AttentionServer.Repository.Postgres.BaselineRanks do
  @moduledoc false

  alias AttentionServer.{Engine, JSON, Placement}
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Repository.Postgres.{Attributes, InboxRanks, Repo, Settings, Transaction}

  @page_size 256
  @message_fields ~w(message_type progress urgency by_when alarm thread)
  @item_page """
  SELECT recipient.item_id, message.sender_id, message.message_id, message.accepted_position,
         message.free_order, message.revision, message.terminal, message.attributes,
         current_revision.body, original.body, read_position.position
  FROM harklight.message_recipients AS recipient
  JOIN harklight.messages AS message
    ON message.id = recipient.message_id AND message.person_id = recipient.person_id
  LEFT JOIN harklight.message_revisions AS current_revision
    ON current_revision.message_id = message.id AND current_revision.revision = message.revision
  LEFT JOIN harklight.message_revisions AS original
    ON original.message_id = message.id AND original.revision = 1
  LEFT JOIN harklight.conversations AS conversation ON conversation.message_id = message.id
  LEFT JOIN harklight.read_positions AS read_position
    ON read_position.conversation_id = conversation.id AND read_position.person_id = recipient.person_id
  WHERE recipient.person_id = $1 AND message.kind = 'ordinary' AND recipient.item_id > $2
  ORDER BY recipient.item_id LIMIT $3
  """

  @reply_page """
  SELECT entry.position, message.sender_id, message.message_id, entry.body
  FROM harklight.messages AS message
  JOIN harklight.conversations AS conversation ON conversation.message_id = message.id
  JOIN harklight.conversation_entries AS entry ON entry.conversation_id = conversation.id
  WHERE message.person_id = $1 AND message.kind = 'ordinary'
    AND entry.kind = 'reply' AND entry.position > $2
  ORDER BY entry.position LIMIT $3
  """

  # The explicit basis is supplied by a caller that knows the source view.
  # Stored rank order alone cannot establish a fallback or a selected Jev view.
  def refresh(row, terminal, _entry, at, basis \\ :baseline),
    do: reproject(row, {:answered, terminal}, basis, at)

  def refresh_verified(%{key: {person, _, _}} = row, terminal, entry, at) do
    with {:ok, basis} <- InboxRanks.verified_basis(person),
         do: refresh(row, terminal, entry, at, basis)
  end

  def remove(row, at), do: reproject(row, :bounced, :baseline, at)

  defp reproject(%{key: {person, _, _} = key, epoch: epoch}, transition, basis, at) do
    scope = {person, ""}

    with true <- Repo.in_transaction?(),
         {:ok, %{attributes: settings}} <- Settings.for_person(person),
         {:ok, view} <- known_view(basis, Map.get(settings, :algorithm_choices, "baseline")),
         {:ok, head} <- Transaction.lock_stream(scope, epoch),
         :ok <- InboxRanks.source_ready(person),
         :ok <- InboxRanks.require_order(person),
         {:ok, items} <- pages(@item_page, person, "", &decode_item(person, &1)),
         {:ok, replies} <- pages(@reply_page, person, 0, &decode_reply(person, &1)),
         {:ok, next} <- engine(person, items, replies),
         {:ok, prior_record} <- before_record(next.messages[key], transition),
         {:ok, prior, keys} <- prior_ranks(person, items),
         previous = Engine.put_message(next, key, prior_record),
         :ok <- check_prior(prior, rank(previous, person, keys, view)),
         ^keys <- Resources.rank_unit_keys(prior),
         ranks = rank(next, person, keys, view),
         :ok <- InboxRanks.replace(person, next, prior, ranks, head, at) do
      :ok
    else
      false -> {:error, :transaction_required}
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp known_view(:baseline, "baseline"), do: {:ok, &Placement.baseline_view/1}
  defp known_view(:jev_fallback, "jev-set"), do: {:ok, &Placement.fallback_view/1}
  defp known_view(_basis, _choice), do: {:error, :rank_projection_unavailable}

  defp before_record(%{terminal: terminal} = record, {:answered, terminal}),
    do: {:ok, %{record | terminal: nil}}

  defp before_record(%{"full_bounced_at_ms" => _} = record, :bounced),
    do: {:ok, Map.delete(record, "full_bounced_at_ms")}

  defp before_record(_, _), do: {:error, :rank_projection_unavailable}

  defp rank(engine, person, previous, build_view) do
    {items, replies} = Placement.ranking_projection(engine, person)
    view = build_view.(items)
    {shown, _} = Placement.client_view(engine, person, view, view.entries, replies)
    Resources.ranks(engine, person, shown, previous)
  end

  defp check_prior(stored, reconstructed) do
    encoded = fn ranks -> Map.new(ranks, fn {item, rank} -> {item, JSON.encode!(rank)} end) end

    if encoded.(stored) == encoded.(reconstructed),
      do: :ok,
      else: {:error, :rank_projection_unavailable}
  end

  defp pages(sql, person, initial, decode), do: pages(sql, person, initial, decode, [])

  defp pages(sql, person, after_key, decode, acc) do
    with {:ok, %{rows: rows}} <- Transaction.query(sql, [person, after_key, @page_size]),
         {:ok, acc} <- collect(rows, acc, decode) do
      case rows do
        _ when length(rows) < @page_size -> {:ok, acc}
        _ -> pages(sql, person, hd(List.last(rows)), decode, acc)
      end
    end
  end

  defp collect(rows, acc, decode) do
    Enum.reduce_while(rows, {:ok, acc}, fn row, {:ok, values} ->
      case decode.(row) do
        {:ok, value} -> {:cont, {:ok, [value | values]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp decode_item(person, [
         item,
         sender,
         external,
         seq,
         order,
         revision,
         terminal,
         attrs,
         body,
         original,
         read
       ])
       when is_integer(seq) and seq > 0 do
    with {:ok, message} when is_map(message) <- Attributes.decode(body),
         {:ok, first} when is_map(first) <- Attributes.decode(original),
         {:ok, facts} when is_map(facts) <- Attributes.decode(attrs),
         {:ok, terminal} <- optional(terminal) do
      record =
        facts
        |> Map.take([
          :placement_origin_target,
          :placement_seq,
          :group_thread,
          "full_bounced_at_ms"
        ])
        |> Map.merge(%{
          accepted_seq: seq,
          free_order: order,
          revision: revision,
          terminal: terminal,
          message: Map.take(message, @message_fields),
          revisions: %{1 => Map.take(first, ["thread"])}
        })

      if Resources.item_id(record) == item,
        do: {:ok, {item, {person, sender, external}, record, read}},
        else: {:error, :rank_projection_unavailable}
    else
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp decode_item(_, _), do: {:error, :rank_projection_unavailable}

  defp decode_reply(person, [position, sender, external, body]) do
    key = {person, sender, external}

    case Attributes.decode(body) do
      {:ok, %{key: ^key, payload: %{"kind" => "reply", "author" => author} = payload} = event}
      when author in ["origin", "person"] ->
        reply = %{key: key, payload: Map.delete(payload, "text"), free_order: event[:free_order]}
        {:ok, {{person, position}, reply}}

      _ ->
        {:error, :rank_projection_unavailable}
    end
  end

  defp engine(person, items, replies) do
    messages = Map.new(items, fn {_id, key, record, _read} -> {key, record} end)
    positions = Map.new(items, fn {_id, key, _record, read} -> {key, read || 0} end)

    events =
      Map.new(items, fn {_id, key, record, _read} ->
        {{person, record.accepted_seq}, %{kind: :delivery, key: key}}
      end)

    high =
      items
      |> Enum.map(fn {_id, _, record, _} -> record.accepted_seq end)
      |> Enum.max(fn -> 0 end)

    with {:ok, history} <- reply_history(Enum.map(items, fn {_id, key, _, _} -> key end)) do
      {:ok,
       Engine.rebuild_route_b_index(%Engine{
         persons: %{person => high},
         messages: messages,
         events: events,
         conversation_events: Map.new(replies),
         chat_read_positions: positions,
         reply_group_history: history
       })}
    end
  end

  defp prior_ranks(person, items) do
    ids = Enum.map(items, &elem(&1, 0))
    units = Enum.flat_map(ids, &[&1, "r" <> &1])

    with {:ok, ranks} <-
           read_facts(
             "client_ranks",
             ids,
             &Attributes.key({person, &1}),
             &decode_rank(person, &1, &2)
           ),
         {:ok, keys} <-
           read_facts(
             "client_rank_keys",
             units,
             &Attributes.key({person, &1}),
             &decode_key(person, &1, &2)
           ) do
      {:ok, ranks, keys}
    end
  end

  defp decode_rank(person, id, [person, id, key, json]) when is_binary(json) do
    case JSON.decode_line(json <> "\n") do
      {:ok, %{"key" => ^key} = rank} -> {:ok, rank}
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp decode_rank(_, _, _), do: {:error, :rank_projection_unavailable}

  defp decode_key(person, id, [person, id, key]) when is_binary(key), do: {:ok, key}
  defp decode_key(_, _, _), do: {:error, :rank_projection_unavailable}

  defp reply_history(keys) do
    read_facts(
      "reply_group_history",
      keys,
      &Attributes.key({:row, :reply_group_history, &1}),
      fn _key, value ->
        case value do
          %{scores: scores} when is_map(scores) and map_size(scores) == 0 -> {:ok, value}
          _ -> {:error, :rank_projection_unavailable}
        end
      end
    )
  end

  defp read_facts(family, keys, address, decode) do
    keys
    |> Enum.chunk_every(@page_size)
    |> Enum.reduce_while({:ok, %{}}, fn page, {:ok, acc} ->
      addresses = Map.new(page, &{address.(&1), &1})

      result =
        with {:ok, %{rows: rows}} <-
               Transaction.query(
                 "SELECT address, body FROM harklight.compatibility_facts WHERE family = $1 AND address = ANY($2)",
                 [family, Map.keys(addresses)]
               ) do
          collect(rows, [], fn [stored, body] ->
            key = Map.fetch!(addresses, stored)

            with {:ok, value} <- Attributes.decode(body),
                 {:ok, value} <- decode.(key, value) do
              {:ok, {key, value}}
            end
          end)
        end

      case result do
        {:ok, facts} -> {:cont, {:ok, Enum.into(facts, acc)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp optional(nil), do: {:ok, nil}
  defp optional(value), do: Attributes.decode(value)
end
