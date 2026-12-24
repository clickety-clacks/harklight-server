defmodule AttentionServer.Repository.Postgres.BaselineRanks do
  @moduledoc false

  alias AttentionServer.{Engine, JSON, Message, Placement, RouteBIndex}
  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Repository.Postgres.{
    Attributes,
    InboxRanks,
    ReplyScores,
    Repo,
    SelectedRankView,
    Settings,
    Transaction
  }

  @page_size 256
  @message_fields ~w(message_type progress urgency by_when alarm thread)
  @item_page """
  SELECT recipient.item_id, message.sender_id, message.message_id, message.accepted_position,
         message.free_order, message.revision, message.terminal, message.attributes,
         current_revision.body, original.body, read_position.position,
         message.origin_key, message.session_handle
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

  def refresh_current(row, terminal, _entry, at),
    do: reproject(row, {:answered, terminal}, :current, at)

  def remove(row, at), do: reproject(row, :bounced, :current, at)

  # The caller holds the person feed lock. Build from the current rows
  # before inserting the message so stored ranks still describe that view.
  def insert({person, _, _} = key, record, head, at) do
    with {:ok, %{attributes: settings}} <- Settings.for_person(person),
         {:ok, view} <- current_view(:current, Map.get(settings, :algorithm_choices, "baseline"), person),
         :ok <- InboxRanks.source_ready(person),
         :ok <- InboxRanks.require_order(person),
         {:ok, previous, prior, keys} <-
           rank_snapshot(&Transaction.query/2, person, is_map(view)),
         ^keys <- Resources.rank_unit_keys(prior),
         {:ok, joined} <- join_assigned_thread(previous, key, record),
         next =
           joined
           |> Engine.put_message(key, record)
           |> Engine.put_row(:persons, person, max(previous.persons[person], record.accepted_seq))
           |> Engine.put_row(:events, {person, record.accepted_seq}, %{kind: :delivery, key: key}) do
      replace(key, view, previous, next, prior, keys, head, at)
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  # A message that joins a thread the Server assigned to an earlier message,
  # alone in it until now, marks that message so its rank carries the thread
  # and people's clients receive it as an item change.
  defp join_assigned_thread(engine, {person, sender, _} = key, record) do
    thread = Map.get(record, :group_thread)

    with seq when is_integer(seq) <- Message.assigned_thread_seq(thread),
         {first, earlier} <-
           Enum.find(engine.messages, fn {{p, s, _} = k, r} ->
             p == person and s == sender and k != key and r.accepted_seq == seq
           end),
         true <- Placement.lone_assigned_thread?(first, earlier, thread),
         :ok <- persist_thread_joined(first, earlier) do
      {:ok, Engine.put_message(engine, first, Map.put(earlier, :thread_joined, true))}
    else
      {:error, _} = error -> error
      _ -> {:ok, engine}
    end
  end

  defp persist_thread_joined(key, record) do
    id = AttentionServer.Migration.ImportMessages.id(key, record)

    with {:ok, %{rows: [[body]]}} <-
           Transaction.query("SELECT attributes FROM harklight.messages WHERE id=$1 FOR UPDATE", [id]),
         {:ok, attributes} when is_map(attributes) <- Attributes.decode(body),
         {:ok, %{num_rows: 1}} <-
           Transaction.query("UPDATE harklight.messages SET attributes=$2 WHERE id=$1",
             [id, Attributes.encode(Map.put(attributes, :thread_joined, true))]) do
      :ok
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  def reconfigure(person, old_choice, new_choice, heads, at) do
    with {:ok, state} <- SelectedRankView.state(person),
         {:ok, previous_view} <- current_view(:current, old_choice, person),
         {:ok, next_basis, next_view} <- settings_view(new_choice),
         {:ok, engine, prior, keys} <- rank_snapshot(&Transaction.query/2, person, true),
         :ok <- verify_current_ranks(engine, person, previous_view, prior, keys),
         ^keys <- Resources.rank_unit_keys(prior),
         {:ok, _} <- rebuild(person, state, next_basis, next_view, engine, prior, keys, heads, at) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  # Rebuilding can replace an unverified placement, but still needs the
  # stored rank rows, keys and index to agree before changing them.
  def prepare_import(person, choice, heads, at) do
    with {:ok, state} <- SelectedRankView.state(person),
         {:ok, basis, build_view} <- settings_view(choice),
         :ok <- InboxRanks.source_ready(person),
         {:ok, engine, prior, keys} <- rank_snapshot(&Transaction.query/2, person, true),
         :ok <- InboxRanks.verify_order(&Transaction.query/2, person, prior),
         ^keys <- Resources.rank_unit_keys(prior) do
      case verified_import_view(person, choice, engine, prior, keys) do
        {:ok, _view} ->
          {:ok, %{"outcome" => "verified", "order_changed" => false}}

        {:error, :rank_projection_unavailable} ->
          with {:ok, changed?} <- rebuild(person, state, basis, build_view, engine, prior, keys, heads, at),
            do: {:ok, %{"outcome" => "reconciled", "order_changed" => changed?}}

        {:error, _} = error ->
          error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  # The publication caller checks that this account can use its prepared basis.
  def prepared_fingerprint(person, choice) do
    with {:ok, engine, ranks, keys} <- rank_snapshot(&Transaction.query/2, person, true),
         :ok <- InboxRanks.verify_order(&Transaction.query/2, person, ranks),
         ^keys <- Resources.rank_unit_keys(ranks),
         {:ok, view} <- verified_import_view(person, choice, engine, ranks, keys) do
      basis =
        case {choice, view} do
          {"baseline", _} -> "baseline"
          {"jev-set", %{entries: entries}} -> {"selected", entries}
          {"jev-set", _} -> "jev_fallback"
        end

      ordered = Enum.sort_by(ranks, fn {item, rank} -> {rank["key"], item} end)
      account = {"harklight-prepared-account", 1, choice, basis, ordered, keys, engine.reply_group_history}
      {:ok, :crypto.hash(:sha256, Attributes.key(account))}
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp verified_import_view(person, choice, engine, prior, keys) do
    with {:ok, view} <- current_view(:current, choice, person),
         true <- is_map(view) or Enum.all?(engine.reply_group_history, fn {_, history} -> map_size(history.scores) == 0 end),
         :ok <- verify_current_ranks(engine, person, view, prior, keys) do
      {:ok, view}
    else
      false -> {:error, :rank_projection_unavailable}
      {:error, _} = error -> error
    end
  end

  defp rebuild(person, state, basis, build_view, engine, prior, keys, heads, at) do
    {items, replies} = Placement.ranking_projection(engine, person)
    placement = build_view.(items)
    {scored, changed} = Engine.retain_reply_scores(engine, person, placement.entries)
    ranks = render_ranks(scored, person, keys, placement, replies)

    with {:ok, head} <- ReplyScores.persist_settings(engine, scored, person, changed, heads, at),
         :ok <- InboxRanks.replace(person, scored, prior, ranks, head, at),
         :ok <- SelectedRankView.record_basis(state, basis) do
      {:ok, rank_ids(prior) != rank_ids(ranks)}
    end
  end

  defp rank_ids(ranks) do
    ranks |> Enum.sort_by(fn {_id, rank} -> rank["key"] end) |> Enum.map(&elem(&1, 0))
  end

  defp verify_current_ranks(engine, person, %{entries: entries}, prior, keys) do
    {items, replies} = Placement.ranking_projection(engine, person)
    view = %{algorithm: "jev-set", basis: "selected", entries: entries}

    with true <- exact_selected_entries?(items, entries),
         :ok <- check_prior(prior, render_ranks(engine, person, keys, view, replies)),
         :ok <- InboxRanks.verify_order(&Transaction.query/2, person, prior) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp verify_current_ranks(engine, person, view, prior, keys),
    do: check_prior(prior, rank(engine, person, keys, view))

  defp settings_view("baseline"), do: {:ok, :baseline, &Placement.baseline_view/1}
  defp settings_view("jev-set"), do: {:ok, :jev_fallback, &Placement.fallback_view/1}
  defp settings_view(_), do: {:error, :rank_projection_unavailable}

  def verify_fallback(query, person) do
    with {:ok, %{rows: [[body]]}} <-
           query.("SELECT settings FROM harklight.people WHERE id=$1", [person]),
         {:ok, %{algorithm_choices: "jev-set"}} <- Attributes.decode(body),
         {:ok, engine, prior, keys} <- rank_snapshot(query, person, false),
         :ok <- check_prior(prior, rank(engine, person, keys, &Placement.fallback_view/1)),
         ^keys <- Resources.rank_unit_keys(prior) do
      InboxRanks.verify_order(query, person, prior)
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  # Used by the stopped importer with its checked-out connection. This compares
  # a retained selected order without making it available to Seen writes.
  def verify_selected(query, person, entries) do
    with {:ok, engine, prior, keys} <- rank_snapshot(query, person, true),
         {items, replies} <- Placement.ranking_projection(engine, person),
         true <- exact_selected_entries?(items, entries),
         view = %{algorithm: "jev-set", basis: "selected", entries: entries},
         :ok <- check_prior(prior, render_ranks(engine, person, keys, view, replies)),
         ^keys <- Resources.rank_unit_keys(prior),
         :ok <- InboxRanks.verify_order(query, person, prior) do
      {:ok, %{engine: engine, ranks: prior, keys: keys}}
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp reproject(%{key: {person, _, _} = key, epoch: epoch}, transition, basis, at) do
    scope = {person, ""}

    with true <- Repo.in_transaction?(),
         {:ok, head} <- Transaction.lock_stream(scope, epoch),
         {:ok, %{attributes: settings}} <- Settings.for_person(person),
         {:ok, view} <- current_view(basis, Map.get(settings, :algorithm_choices, "baseline"), person),
         :ok <- InboxRanks.source_ready(person),
         :ok <- InboxRanks.require_order(person),
         {:ok, next, prior, keys} <-
           rank_snapshot(&Transaction.query/2, person, is_map(view)),
         {:ok, prior_record} <- before_record(next.messages[key], transition),
         previous = Engine.put_message(next, key, prior_record),
         ^keys <- Resources.rank_unit_keys(prior),
         :ok <- replace(key, view, previous, next, prior, keys, head, at) do
      :ok
    else
      false -> {:error, :transaction_required}
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp replace({person, _, _} = key, %{entries: entries} = view, previous, next, prior, keys, head, at) do
    {items, replies} = Placement.ranking_projection(next, person)
    selected = %{algorithm: "jev-set", basis: "selected", entries: entries}

    with :ok <- verify_current_ranks(previous, person, view, prior, keys),
         retained = Placement.place("jev-set", items, entries, nil),
         {scored, changed} = Engine.retain_reply_scores(next, person, retained),
         {:ok, head} <- ReplyScores.persist(next, scored, key, changed, head, at),
         ranks = render_ranks(scored, person, keys, %{selected | entries: retained}, replies),
         :ok <- InboxRanks.replace(person, scored, prior, ranks, head, at),
         :ok <- SelectedRankView.replace(view, retained) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp replace({person, _, _}, view, previous, next, prior, keys, head, at) do
    with :ok <- check_prior(prior, rank(previous, person, keys, view)) do
      InboxRanks.replace(person, next, prior, rank(next, person, keys, view), head, at)
    end
  end

  defp current_view(:current, "baseline", _person), do: known_view(:baseline, "baseline")

  defp current_view(:current, "jev-set", person) do
    case SelectedRankView.state(person) do
      {:ok, %{entries: entries} = view} when is_list(entries) -> {:ok, view}
      {:ok, %{entries: :jev_fallback}} -> known_view(:jev_fallback, "jev-set")

      {:ok, %{revision: 0, entries: nil}} ->
        with {:ok, :jev_fallback} <- InboxRanks.verified_basis(person) do
          known_view(:jev_fallback, "jev-set")
        else
          _ -> {:error, :rank_projection_unavailable}
        end

      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp current_view(basis, choice, _person), do: known_view(basis, choice)

  defp rank_snapshot(query, person, selected?) do
    with {:ok, items} <- pages(query, @item_page, person, "", &decode_item(person, &1)),
         {:ok, replies} <- pages(query, @reply_page, person, 0, &decode_reply(person, &1)),
         {:ok, engine} <- engine(query, person, items, replies, selected?),
         {:ok, ranks, keys} <- prior_ranks(query, person, items) do
      {:ok, engine, ranks, keys}
    end
  end

  defp exact_selected_entries?(items, entries) do
    remaining =
      Enum.reduce_while(entries, Map.new(items, &{&1.identity, &1}), fn
        %{"sender_id" => _, "message_id" => _} = entry, pending ->
          case Map.pop(pending, Placement.identity(entry)) do
            {nil, _} ->
              {:halt, :invalid}

            {item, pending} ->
              if Placement.entry(Map.put(item, :score, entry["score"])) === entry,
                do: {:cont, pending},
                else: {:halt, :invalid}
          end

        _, _ ->
          {:halt, :invalid}
      end)

    remaining == %{}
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
    render_ranks(engine, person, previous, build_view.(items), replies)
  end

  defp render_ranks(engine, person, previous, view, replies) do
    {shown, _} = Placement.client_view(engine, person, view, view.entries, replies)
    Resources.ranks(engine, person, shown, previous)
  end

  defp check_prior(stored, reconstructed) do
    encoded = fn ranks -> Map.new(ranks, fn {item, rank} -> {item, JSON.encode!(rank)} end) end

    if encoded.(stored) == encoded.(reconstructed),
      do: :ok,
      else: {:error, :rank_projection_unavailable}
  end

  defp pages(query, sql, person, initial, decode),
    do: pages(query, sql, person, initial, decode, [])

  defp pages(query, sql, person, after_key, decode, acc) do
    with {:ok, %{rows: rows}} <- query.(sql, [person, after_key, @page_size]),
         {:ok, acc} <- collect(rows, acc, decode) do
      case rows do
        _ when length(rows) < @page_size -> {:ok, acc}
        _ -> pages(query, sql, person, hd(List.last(rows)), decode, acc)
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
         read,
         origin,
         session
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
          :thread_joined,
          "full_bounced_at_ms",
          "importance_mark"
        ])
        |> Map.merge(%{
          accepted_seq: seq,
          free_order: order,
          revision: revision,
          terminal: terminal,
          origin: origin,
          session_handle: session,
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

  defp engine(query, person, items, replies, selected?) do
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

    item_keys = Enum.map(items, fn {_id, key, _, _} -> key end)

    with {:ok, history} <- reply_history(query, item_keys, selected?) do
      {:ok,
       Engine.rebuild_route_b_index(%Engine{
         persons: %{person => high},
         messages: messages,
         events: events,
         conversation_events: Map.new(replies),
         chat_read_positions: positions,
         reply_group_history: history,
         route_b_index: %{RouteBIndex.new() | agent_feed?: selected?}
       })}
    end
  end

  defp prior_ranks(query, person, items) do
    ids = Enum.map(items, &elem(&1, 0))
    units = Enum.flat_map(ids, &[&1, "r" <> &1])

    with {:ok, ranks} <-
           read_facts(
             query,
             "client_ranks",
             ids,
             &Attributes.key({person, &1}),
             &decode_rank(person, &1, &2)
           ),
         {:ok, keys} <-
           read_facts(
             query,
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

  defp reply_history(query, keys, selected?) do
    read_facts(
      query,
      "reply_group_history",
      keys,
      &Attributes.key({:row, :reply_group_history, &1}),
      fn _key, value ->
        case value do
          %{scores: scores} when is_map(scores) and (selected? or map_size(scores) == 0) ->
            {:ok, value}

          _ -> {:error, :rank_projection_unavailable}
        end
      end
    )
  end

  defp read_facts(query, family, keys, address, decode) do
    keys
    |> Enum.chunk_every(@page_size)
    |> Enum.reduce_while({:ok, %{}}, fn page, {:ok, acc} ->
      addresses = Map.new(page, &{address.(&1), &1})

      result =
        with {:ok, %{rows: rows}} <-
               query.(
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
