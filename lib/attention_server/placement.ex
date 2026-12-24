defmodule AttentionServer.Placement.Algorithm do
  @moduledoc false

  @callback place([map()], [map()], term()) :: [map()]
  @callback reassess([map()], [map()]) :: :none | :whole_set
  @callback compose([map()], map()) :: {:ok, map()} | {:error, atom()}
end

defmodule AttentionServer.Placement do
  @moduledoc false

  alias AttentionServer.{BounceDecision, Engine, ImportanceFeedback, Message, RouteBIndex}
  alias AttentionServer.Placement.{Baseline, JevSet}

  @algorithms %{"baseline" => Baseline, "jev-set" => JevSet}

  def algorithms, do: Map.keys(@algorithms)

  def algorithm(id), do: Map.get(@algorithms, id)

  def place(id, items, previous, result) do
    case algorithm(id) do
      nil -> Baseline.place(items, previous, result)
      implementation -> implementation.place(items, previous, result)
    end
  end

  def baseline_view(items),
    do: %{algorithm: "baseline", basis: "selected", entries: place("baseline", items, [], nil)}

  def fallback_view(items),
    do: %{algorithm: "jev-set", basis: "fallback", entries: place("baseline", items, [], nil)}

  def reassess(%Engine{} = engine, person, previous, selected \\ nil) do
    case algorithm(selected || choice(engine, person)) do
      nil ->
        :none

      implementation ->
        implementation.reassess(ranking_message_items(engine, person), previous || [])
    end
  end

  def compose(id, items, connection) do
    case algorithm(id) do
      nil -> {:error, :not_supported}
      implementation -> implementation.compose(items, connection)
    end
  end

  def entry(%{identity: {sender, id, seq}} = item) do
    entry = %{"sender_id" => sender, "message_id" => id, "conversation_seq" => seq}

    case Map.get(item, :score) do
      score when is_number(score) and score >= 0 and score <= 1 -> Map.put(entry, "score", score)
      _ -> entry
    end
  end

  def entry(%{identity: {sender, id}, message: message} = item) do
    entry = %{
      "sender_id" => sender,
      "message_id" => id
    }

    entry =
      case Map.get(item, :score) do
        score when is_number(score) and score >= 0 and score <= 1 ->
          Map.put(entry, "score", score)

        _ ->
          entry
      end

    entry =
      case Map.get(message, "thread") do
        thread when is_binary(thread) and thread != "" -> Map.put(entry, "thread", thread)
        _ -> entry
      end

    case Message.effective_by_when(message) do
      due_at when is_integer(due_at) -> Map.put(entry, "due_at", due_at)
      _ -> entry
    end
  end

  @doc "Groups the displayed order without changing the engine's order or item priorities."
  def grouped(entries) when is_list(entries) do
    groups =
      Enum.reduce(entries, %{}, fn entry, groups ->
        case group_key(entry) do
          nil -> groups
          key -> Map.update(groups, key, [entry], &[entry | &1])
        end
      end)

    groups = Map.new(groups, fn {key, reversed} -> {key, Enum.reverse(reversed)} end)

    {shown_reversed, _emitted} =
      Enum.reduce(entries, {[], MapSet.new()}, fn entry, {shown, emitted} ->
        case group_key(entry) do
          nil ->
            {[entry | shown], emitted}

          key ->
            if MapSet.member?(emitted, key) do
              {shown, emitted}
            else
              {Enum.reverse(Map.fetch!(groups, key), shown), MapSet.put(emitted, key)}
            end
        end
      end)

    Enum.reverse(shown_reversed)
  end

  def grouped(entries), do: entries

  defp group_key(%{"sender_id" => sender, "thread" => thread})
       when is_binary(sender) and is_binary(thread) and thread != "",
       do: {sender, thread}

  defp group_key(_), do: nil

  def choice(%Engine{} = engine, person),
    do: Map.get(engine.algorithm_choices, person, "baseline")

  def items(%Engine{} = engine, person) do
    engine
    |> RouteBIndex.open_messages(person)
    |> Enum.map(fn {{_, sender, id} = key, record} ->
      message = record.message
      placement_seq = inherited_placement(engine, key, record)

      %{
        identity: {sender, id},
        message:
          case person_thread(engine, key, record) do
            thread when is_binary(thread) -> Map.put(message, "thread", thread)
            _ -> Map.delete(message, "thread")
          end,
        accepted_seq: record.accepted_seq,
        placement_seq: placement_seq,
        revision: record.revision,
        origin_target: Map.get(record, :placement_origin_target)
      }
    end)
  end

  # Ranking and normal rows share one traversal of retained conversation events.
  # The summary is ephemeral; complete history remains in the existing engine.
  def ranking_projection(%Engine{} = engine, person) do
    {replies, groups} = reply_projection(engine, person)
    {ranking_message_items(engine, person) ++ replies, groups}
  end

  def ranking_items(%Engine{} = engine, person),
    do: elem(ranking_projection(engine, person), 0)

  def reply_items(%Engine{} = engine, person),
    do: elem(reply_projection(engine, person), 0)

  defp reply_projection(engine, person) do
    {items, groups} =
      engine
      |> RouteBIndex.origin_reply_events(person)
      |> Stream.reject(fn {_seq, event} ->
        BounceDecision.fully_bounced?(engine.messages[event.key])
      end)
      |> Enum.reduce({[], %{}}, fn
        {{_, seq}, %{key: key, payload: reply}}, {items, groups} ->
          {_, sender, id} = key
          unseen? = seq > Map.get(engine.chat_read_positions, key, 0)
          group_key = {sender, id}

          group =
            Map.get(groups, group_key, %{
              newest: seq,
              unseen_count: 0,
              first_unseen: nil,
              newest_unseen: nil
            })

          group = %{group | newest: max(group.newest, seq)}

          group =
            if unseen? do
              %{
                group
                | unseen_count: group.unseen_count + 1,
                  first_unseen:
                    if(group.first_unseen, do: min(group.first_unseen, seq), else: seq),
                  newest_unseen: max(group.newest_unseen || seq, seq)
              }
            else
              group
            end

          items =
            case Map.get(engine.messages, key) do
              %{message: parent} = record when unseen? ->
                [
                  %{
                    identity: {sender, id, seq},
                    message: Map.put(parent, "body", reply["text"]),
                    accepted_seq: record.accepted_seq,
                    revision: {record.revision, seq},
                    reply: %{conversation_seq: seq, parent_body: parent["body"]}
                  }
                  | items
                ]

              _ ->
                items
            end

          {items, Map.put(groups, group_key, group)}
      end)

    {Enum.sort_by(items, & &1.identity), groups}
  end

  # The engine's mixed order supplies group positions; choose the highest
  # scored unseen member, then collapse the chat and group message threads.
  # Reply references carry no thread, so they cannot split a message block.
  def list_items(engine, person, engine_entries, reply_summary, selected \\ nil) do
    groups = reply_groups(engine, person, engine_entries, reply_summary)

    if (selected || choice(engine, person)) == "baseline" do
      AttentionServer.FreeOrder.list_items(engine, person, groups, reply_summary)
    else
      ranked_list_items(engine, person, engine_entries, groups)
    end
  end

  defp ranked_list_items(engine, person, engine_entries, groups) do
    active = Map.new(Enum.filter(groups, fn {_key, group} -> group["unseen_count"] > 0 end))

    # Index anchors once across the ranked entries, rather than rescanning the
    # entire ranking for each chat. Equal scores keep the first engine position.
    anchors =
      engine_entries
      |> Enum.reduce(%{}, fn
        %{"conversation_seq" => _} = entry, anchors ->
          key = {entry["sender_id"], entry["message_id"]}

          if Map.has_key?(active, key) do
            Map.update(anchors, key, entry, fn previous ->
              if Map.get(entry, "score", -1) > Map.get(previous, "score", -1),
                do: entry,
                else: previous
            end)
          else
            anchors
          end

        _, anchors ->
          anchors
      end)
      |> Map.new(fn {key, entry} -> {key, identity(entry)} end)

    current =
      engine_entries
      |> Enum.flat_map(fn entry ->
        key = {entry["sender_id"], entry["message_id"]}

        if Map.has_key?(entry, "conversation_seq") do
          if Map.get(anchors, key) == identity(entry), do: [Map.fetch!(active, key)], else: []
        else
          [Map.put(entry, "kind", "message")]
        end
      end)
      |> grouped()
      |> Enum.map(fn
        %{"kind" => "message"} = entry -> Map.take(entry, ~w(kind sender_id message_id))
        entry -> entry
      end)

    # Resolved message chronology remains unchanged. Historical chats follow
    # it, newest reply first; read time never participates in this ordering.
    resolved =
      engine
      |> RouteBIndex.visible_messages(person)
      |> Enum.reject(fn {_key, record} -> is_nil(record.terminal) end)
      |> Enum.sort_by(fn {{_, sender, id}, record} -> {-record.accepted_seq, sender, id} end)
      |> Enum.map(fn {{_, sender, id}, _} ->
        %{"kind" => "message", "sender_id" => sender, "message_id" => id}
      end)

    historical =
      groups
      |> Map.values()
      |> Enum.filter(&(&1["unseen_count"] == 0))
      |> Enum.sort_by(&{-&1["conversation_seq"], &1["sender_id"], &1["message_id"]})

    current ++ resolved ++ historical
  end

  defp reply_groups(engine, person, entries, reply_summary) do
    scores =
      Enum.reduce(entries, %{}, fn
        %{"sender_id" => sender, "message_id" => id, "conversation_seq" => _, "score" => score},
        acc
        when is_number(score) and score >= 0 and score <= 1 ->
          Map.update(acc, {sender, id}, score, &max(&1, score))

        _, acc ->
          acc
      end)

    Map.new(reply_summary, fn {{sender, id} = key, group} ->
      active? = group.unseen_count > 0

      score =
        if active? do
          Map.get(scores, key)
        else
          Map.get(Map.get(engine.reply_group_history, {person, sender, id}, %{}), :score)
        end

      row = %{
        "kind" => "reply",
        "sender_id" => sender,
        "message_id" => id,
        "conversation_seq" => if(active?, do: group.newest_unseen, else: group.newest),
        "open_at_conversation_seq" => if(active?, do: group.first_unseen, else: group.newest),
        "unseen_count" => group.unseen_count
      }

      row =
        if is_number(score),
          do:
            Map.merge(row, %{
              "score" => score,
              "score_kind" => if(active?, do: "current", else: "historical")
            }),
          else: row

      {key, row}
    end)
  end

  def baseline(%Engine{} = engine, person),
    do: Baseline.place(ranking_message_items(engine, person), [], nil)

  defp ranking_message_items(engine, person) do
    engine
    |> items(person)
    |> Enum.reject(&Message.progress_message?(&1.message))
  end

  @doc """
  An item's thread, open or closed: the one its sender last gave, else the
  thread of the message it superseded.
  """
  def thread(engine, key, record), do: thread(engine, key, record, MapSet.new())

  @doc """
  The thread people's clients see: the message's thread, except a thread the
  Server assigned to this message while no other message has joined it.
  """
  def person_thread(engine, key, record) do
    thread = thread(engine, key, record)
    if lone_assigned_thread?(key, record, thread), do: nil, else: thread
  end

  @doc "Whether `thread` was assigned to this message and no other message has joined it."
  def lone_assigned_thread?({_, _, _} = key, record, thread) when is_binary(thread) do
    Map.get(record, :group_thread) == thread and not Map.get(record, :thread_joined, false) and
      is_nil(Message.sender_thread(record.message, Map.get(record, :revisions, %{}))) and
      Message.assigned_thread(key, record.accepted_seq) == thread
  end

  def lone_assigned_thread?(_key, _record, _thread), do: false

  defp thread(engine, key, record, seen) do
    Message.sender_thread(record.message, Map.get(record, :revisions, %{})) ||
      with {_, _, _} = target_key <- Map.get(record, :placement_origin_target),
           false <- MapSet.member?(seen, target_key),
           %{accepted_seq: _} = target <- Map.get(engine.messages, target_key) do
        thread(engine, target_key, target, MapSet.put(seen, key))
      else
        _ -> Map.get(record, :group_thread)
      end
  end

  defp inherited_placement(engine, key, record),
    do: inherited_placement(engine, key, record, MapSet.new())

  defp inherited_placement(engine, key, record, seen) do
    if MapSet.member?(seen, key) do
      Map.get(record, :placement_seq, record.accepted_seq)
    else
      case Map.get(record, :placement_origin_target) do
        {_, _, _} = target_key ->
          case Map.get(engine.messages, target_key) do
            %{accepted_seq: _} = target ->
              inherited_placement(engine, target_key, target, MapSet.put(seen, key))

            _ ->
              Map.get(record, :placement_seq, record.accepted_seq)
          end

        _ ->
          Map.get(record, :accepted_seq, 0)
      end
    end
  end

  # Display metadata is added only to public baseline/fallback entries. Internal
  # engine_entries and every score/bounce path remain unscored.
  defp urgency_display_priority(entry, engine, person) do
    message =
      case Map.get(engine.messages, {person, entry["sender_id"], entry["message_id"]}) do
        %{message: message} -> message
        _ -> nil
      end

    urgency = Message.effective_urgency(message)
    mark = entry_mark(engine, person, entry)
    Map.put(entry, "priority", ImportanceFeedback.effective_urgency(mark, urgency))
  end

  # The order and scores the person is served, with their Not pressing and
  # Buried marks applied. The ranker's own entries stay as they were, so Undo
  # puts a message back where the ranker had it.
  defp apply_marks(entries, engine, person, %{algorithm: "jev-set", basis: "selected"}) do
    marked =
      for entry <- entries,
          mark = entry_mark(engine, person, entry),
          do: {entry, mark}

    Enum.reduce(marked, entries, fn {entry, mark}, entries ->
      place = Enum.find_index(entries, &(identity(&1) == identity(entry)))
      {before, [_ | rest]} = Enum.split(entries, place)
      score = ImportanceFeedback.effective_score(mark, sort_score(engine, person, entry))
      entry = Map.put(entry, "score", score)
      below? = &(sort_score(engine, person, &1) < score)

      case mark do
        "not_pressing" ->
          {above, below} = Enum.split_while(rest, &(not below?.(&1)))
          before ++ above ++ [entry | below]

        "buried" ->
          {above, below} = Enum.split_while(before, &(not below?.(&1)))
          above ++ [entry | below ++ rest]
      end
    end)
  end

  defp apply_marks(entries, engine, person, %{basis: "fallback"}) do
    if Enum.any?(entries, &entry_mark(engine, person, &1)) do
      {replies, messages} = Enum.split_with(entries, &Map.has_key?(&1, "conversation_seq"))
      items = engine |> ranking_message_items(person) |> Enum.map(&mark_urgency(&1, engine, person))
      place = for {entry, index} <- Enum.with_index(Baseline.place(items, [], nil)), into: %{}, do: {identity(entry), index}

      Enum.sort_by(messages, &Map.get(place, identity(&1), map_size(place))) ++ replies
    else
      entries
    end
  end

  # The unranked order is by arrival, so a mark changes only the level served.
  defp apply_marks(entries, _engine, _person, _view), do: entries

  defp entry_mark(_engine, _person, %{"conversation_seq" => _}), do: nil

  defp entry_mark(engine, person, %{"sender_id" => sender, "message_id" => id}),
    do: ImportanceFeedback.mark(engine.messages[{person, sender, id}])

  defp mark_urgency(%{identity: {sender, id}, message: message} = item, engine, person) do
    mark = ImportanceFeedback.mark(engine.messages[{person, sender, id}])
    urgency = ImportanceFeedback.effective_urgency(mark, Message.effective_urgency(message))
    %{item | message: Map.put(message, "urgency", urgency)}
  end

  defp sort_score(_engine, _person, %{"score" => score}), do: score

  defp sort_score(engine, person, %{"sender_id" => sender, "message_id" => id}) do
    record = engine.messages[{person, sender, id}] || %{}
    JevSet.urgency_score(Message.effective_urgency(record[:message]))
  end

  @doc false
  def client_view(engine, person, view, engine_entries, reply_summary) do
    engine_entries =
      Enum.reject(engine_entries, fn entry ->
        key = {person, entry["sender_id"], entry["message_id"]}
        BounceDecision.fully_bounced?(engine.messages[key])
      end)

    reply_summary =
      Map.reject(reply_summary, fn {{sender, id}, _} ->
        BounceDecision.fully_bounced?(engine.messages[{person, sender, id}])
      end)

    served_entries = apply_marks(engine_entries, engine, person, view)
    {replies, messages} = Enum.split_with(served_entries, &Map.has_key?(&1, "conversation_seq"))

    shown =
      view
      |> Map.take([:algorithm, :basis, :reason])
      |> Map.put(:entries, grouped(messages))
      |> Map.put(:replies, Enum.sort_by(replies, & &1["conversation_seq"]))
      |> Map.put(
        :list_items,
        list_items(
          engine,
          person,
          served_entries,
          reply_summary,
          view.algorithm
        )
      )

    # Baseline entries follow the list order. Ranks read the entries through
    # message_entries_by_identity, where the first entry for an identity wins.
    shown =
      if view.algorithm == "baseline" do
        entries_by_id = Map.new(messages, &{identity(&1), &1})

        ordered_messages =
          shown.list_items
          |> Enum.filter(&(&1["kind"] == "message"))
          |> Enum.flat_map(fn row ->
            case Map.get(entries_by_id, identity(row)) do
              nil -> []
              entry -> [entry]
            end
          end)

        Map.put(shown, :entries, ordered_messages)
      else
        shown
      end

    shown =
      if view.algorithm == "baseline" or view.basis == "fallback" do
        decorate = fn entries ->
          Enum.map(entries, &urgency_display_priority(&1, engine, person))
        end

        shown |> Map.update!(:entries, decorate) |> Map.update!(:replies, decorate)
      else
        shown
      end

    # The first entry for an identity wins.
    message_entries_by_identity =
      shown.entries |> Enum.reverse() |> Map.new(&{identity(&1), &1})

    {Map.put(shown, :message_entries_by_identity, message_entries_by_identity), engine_entries}
  end

  def identity(%{"sender_id" => sender, "message_id" => id, "conversation_seq" => seq}),
    do: {sender, id, seq}

  def identity(%{"sender_id" => sender, "message_id" => id}), do: {sender, id}
  def identity(%{identity: identity}), do: identity

  def valid_permutation?(items, identities) when is_list(items) and is_list(identities) do
    expected = Enum.map(items, & &1.identity)

    length(expected) == length(identities) and
      length(Enum.uniq(identities)) == length(identities) and
      MapSet.new(expected) == MapSet.new(identities)
  end

  def valid_permutation?(_, _), do: false
end

defmodule AttentionServer.Placement.Baseline do
  @moduledoc false
  @behaviour AttentionServer.Placement.Algorithm

  alias AttentionServer.Message

  @impl true
  def place(items, _previous, _result) do
    items
    |> ordered_items()
    |> Enum.map(&(Map.delete(&1, :score) |> AttentionServer.Placement.entry()))
  end

  def ordered_items(items) when is_list(items) do
    Enum.sort_by(items, fn item ->
      deadline = Message.effective_by_when(item.message)
      urgency = urgency_rank(Message.effective_urgency(item.message))

      {-urgency, not is_integer(deadline), if(is_integer(deadline), do: deadline, else: 0),
       -Map.get(item, :placement_seq, item.accepted_seq), elem(item.identity, 0),
       elem(item.identity, 1)}
    end)
  end

  defp urgency_rank("now"), do: 3
  defp urgency_rank("high"), do: 2
  defp urgency_rank("normal"), do: 1
  defp urgency_rank("low"), do: 0

  @impl true
  def reassess(_items, _previous), do: :none

  @impl true
  def compose(_items, _connection), do: {:error, :not_supported}
end

defmodule AttentionServer.Placement.JevSet do
  @moduledoc false
  @behaviour AttentionServer.Placement.Algorithm

  alias AttentionServer.Message
  alias AttentionServer.Placement
  alias AttentionServer.Placement.Baseline
  alias AttentionServer.JevClient

  def connection_digest(endpoint, model) do
    :crypto.hash(:sha256, :erlang.term_to_binary({endpoint, model}, [:deterministic, {:minor_version, 2}]))
  end

  @impl true
  def place(items, _previous, {:scored, scores}) do
    scored_place(items, scores)
  end

  def place(items, _previous, {:ranked, scores, _overflow}) do
    scored_place(items, scores)
  end

  def place(items, previous, _result), do: retained_place(items, previous)

  defp scored_place(items, scores) do
    items
    |> Baseline.ordered_items()
    |> Enum.with_index()
    |> Enum.map(fn {item, index} ->
      score = Map.get(scores, item.identity)

      sort_score =
        if valid_score?(score),
          do: score,
          else: urgency_score(Message.effective_urgency(item.message))

      {sort_score, index, with_score(item, score)}
    end)
    |> Enum.sort_by(fn {score, index, _entry} -> {-score, index} end)
    |> Enum.map(fn {_, _, entry} -> entry end)
  end

  defp with_score(item, score) do
    item
    |> Map.put(:score, score)
    |> Placement.entry()
  end

  defp retained_place(items, previous) do
    items_by_identity = Map.new(items, &{&1.identity, &1})
    baseline = Placement.place("baseline", items, [], nil)

    replacements_by_target =
      Enum.reduce(items, %{}, fn item, replacements ->
        case Map.get(item, :origin_target) do
          {_, _} = target -> Map.put_new(replacements, target, item)
          _ -> replacements
        end
      end)

    {retained_reversed, placed} =
      Enum.reduce(previous, {[], MapSet.new()}, fn entry, {retained, placed} ->
        identity = Placement.identity(entry)

        cond do
          Map.has_key?(items_by_identity, identity) ->
            item = Map.fetch!(items_by_identity, identity)

            {[with_score(item, entry["score"]) | retained], MapSet.put(placed, item.identity)}

          Map.has_key?(replacements_by_target, identity) ->
            item = Map.fetch!(replacements_by_target, identity)

            {[with_score(item, entry["score"]) | retained], MapSet.put(placed, item.identity)}

          true ->
            {retained, placed}
        end
      end)

    new_entries =
      Enum.filter(baseline, &(not MapSet.member?(placed, Placement.identity(&1))))

    Enum.reverse(retained_reversed, new_entries)
  end

  defp valid_score?(value), do: is_number(value) and value >= 0 and value <= 1

  @doc false
  def urgency_score("low"), do: 0.0
  def urgency_score("normal"), do: 1 / 3
  def urgency_score("high"), do: 2 / 3
  def urgency_score("now"), do: 1.0

  @impl true
  def reassess(_items, _previous), do: :whole_set

  @impl true
  def compose(items, connection),
    do:
      JevClient.compose(
        Baseline.ordered_items(items),
        connection.endpoint,
        connection.model,
        Map.get(connection, :now, AttentionServer.Clock.now_ms())
      )
end
