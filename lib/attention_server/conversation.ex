defmodule AttentionServer.Conversation do
  @moduledoc """
  Durable origin feed for request-bound conversations. Turn data is immutable.
  Delivery facts and private baseline service metadata do not change the turn.
  """

  alias AttentionServer.{ConnectorGrants, ConversationFiles, Engine, Message}

  def valid_session?(handle, vendor_id) do
    Message.uuid_v4?(handle) and
      (is_nil(vendor_id) or
         (is_binary(vendor_id) and vendor_id != "" and String.valid?(vendor_id)))
  end

  @support_fields ~w(route cli_version unsupported_reason ack2 advisory_v1 origin_listener)

  def support_from_frame(frame) do
    if Enum.any?(@support_fields, &Map.has_key?(frame, &1)) do
      route = frame["route"]
      version = frame["cli_version"]
      reason = frame["unsupported_reason"]

      if route in ~w(claude-code codex other) and is_binary(version) and version != "" and
           String.valid?(version) and Map.has_key?(frame, "unsupported_reason") and
           (is_nil(reason) or (is_binary(reason) and reason != "" and String.valid?(reason))) and
           (not Map.has_key?(frame, "ack2") or is_boolean(frame["ack2"])) and
           (not Map.has_key?(frame, "advisory_v1") or is_boolean(frame["advisory_v1"])) and
           (not Map.has_key?(frame, "origin_listener") or is_boolean(frame["origin_listener"])) and
           (frame["origin_listener"] != true or route == "other") do
        {:ok, Map.take(frame, @support_fields)}
      else
        {:error, "listening_support"}
      end
    else
      {:ok, nil}
    end
  end

  def valid_support_record?(nil), do: true

  def valid_support_record?(%{"origin" => origin, "reported_at" => at} = record) do
    is_binary(origin) and origin != "" and is_integer(at) and at > 0 and
      Map.keys(Map.drop(record, ["ack2", "advisory_v1", "origin_listener"])) |> Enum.sort() ==
        ~w(cli_version origin reported_at route unsupported_reason) and
      match?({:ok, _}, support_from_frame(record))
  end

  def valid_support_record?(_), do: false

  def on_send(engine, person, origin, record, {_, sender, message_id}) do
    handle = record.session_handle
    session_key = {person, origin, handle}

    engine =
      if Map.get(record, :agent_api_v2),
        do: reopen(engine, session_key, :accepted_send),
        else: engine

    session =
      Map.get(engine.origin_sessions, session_key, %{
        vendor_session_id: record.vendor_session_id,
        gone: false,
        last_detached_at: nil
      })

    session =
      case Map.get(record, :support) do
        nil ->
          session

        declared ->
          Map.put(
            session,
            :support,
            declared
            |> Map.put("origin", origin)
            |> Map.put("reported_at", AttentionServer.Clock.now_ms())
          )
      end

    entry =
      %{
        "kind" => "revision",
        "author" => "origin",
        "sender_id" => sender,
        "message_id" => message_id,
        "session_handle" => handle,
        "request_revision" => 1,
        "op_id" => Map.get(record, :send_op_id),
        "message" => record.message
      }
      |> ConversationFiles.put_entry(Map.get(record, :files_by_revision, %{}) |> Map.get(1, []))

    engine
    |> Engine.put_row(:origin_sessions, session_key, session)
    |> append_entry(person, origin, entry)
  end

  def retracted_by(person, %{state: "retracted", actor: actor, actor_kind: kind})
      when is_binary(actor) and byte_size(actor) == 64 and kind in [:agent, :device] do
    :crypto.hash(:sha256, :erlang.term_to_binary({person, kind, actor}))
    |> Base.url_encode64(padding: false)
  end

  def retracted_by(_person, _terminal), do: nil

  def terminal_author(record, terminal) do
    cond do
      terminal.state == "retracted" -> "origin"
      terminal.actor_kind == :server -> "server"
      terminal.actor_kind == :agent -> "agent"
      terminal.state == "superseded" -> "server"
      terminal.actor == record.origin -> "origin"
      terminal.state == "expired" -> "server"
      true -> "person"
    end
  end

  # The first answer settles a request, but the conversation about it stays open
  # after every terminal outcome: the person can keep writing and the agent can
  # keep replying. Chat has no open/closed state of its own.

  # Request and lifecycle facts stay on the reply channel; chat contains only side-conversation turns.
  defp channel(%{"kind" => "discussion"}), do: "chat"
  defp channel(%{"kind" => "reply", "author" => "origin"}), do: "chat"
  defp channel(_), do: "reply"

  def on_terminal(engine, person, record, key, terminal) do
    case terminal_fact(record, key, terminal) do
      nil -> {engine, nil}
      entry -> append_entry(engine, person, record.origin, entry)
    end
  end

  @doc false
  def terminal_fact(%{session_handle: handle} = record, {_, sender, message_id}, terminal)
      when not is_nil(handle) do
    entry = %{
      "kind" => "terminal",
      "author" => terminal_author(record, terminal),
      "sender_id" => sender,
      "message_id" => message_id,
      "session_handle" => handle,
      "request_revision" => Map.get(record, :revision, 1),
      "terminal_state" => terminal.state,
      "terminal_seq" => terminal.seq,
      "has_answer" => terminal.answer_present
    }

    entry = ConversationFiles.put_entry(entry, Map.get(terminal, "files", []))
    entry = if Map.has_key?(entry, "files"), do: Map.put(entry, "op_id", terminal.op_id), else: entry
    entry = if terminal.by == "default", do: Map.put(entry, "by", "default"), else: entry

    entry =
      if terminal.state == "retracted",
        do: Map.put(entry, "retracted_at", terminal.at),
        else: entry

    entry =
      if Map.get(terminal, :kind) == "no_comment",
        do: Map.put(entry, "terminal_kind", "no_comment"),
        else: entry

    if terminal.answer_present, do: Map.put(entry, "answer", terminal.answer), else: entry
  end

  def terminal_fact(_record, _key, _terminal), do: nil

  @doc false
  def file_report(engine, person, origin, feed_seq, name, report) do
    key = {person, origin, feed_seq}
    entry = AttentionServer.ParkedFeeds.entry(engine, {person, origin}, feed_seq)

    with %{} = entry <- entry,
         true <- Enum.any?(Map.get(entry, "files", []), &(&1["name"] == name)),
         %{} = receipt <-
           Map.get(engine.origin_receipts, key) ||
             receipt_from_delivery(engine, person, origin, entry),
         {:ok, next} <- record_file_report(receipt, name, report) do
      reply =
        %{"event_id" => entry["event_id"], "file" => name}
        |> Map.merge(Map.new(report, fn {dimension, value} -> {dimension, value["status"]} end))

      if next == receipt do
        {:ok, engine, Map.put(reply, "duplicate", true)}
      else
        {:ok, Engine.put_row(engine, :origin_receipts, key, next), reply}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp record_file_report(receipt, name, report) do
    Enum.reduce_while(report, {:ok, receipt}, fn {dimension, value}, {:ok, next} ->
      field = if dimension == "transfer", do: :transfers, else: :uses
      current = Map.get(next, field, %{})

      case Map.get(current, name) do
        nil -> {:cont, {:ok, Map.put(next, field, Map.put(current, name, value))}}
        ^value -> {:cont, {:ok, next}}
        _ -> {:halt, {:error, :file_use_conflict}}
      end
    end)
  end

  defp receipt_from_delivery(engine, person, origin, %{"author" => "person"} = entry) do
    case AttentionServer.Engine.delivery_ack_fact(engine, person, origin, entry, :ack1) do
      %{"at_ms" => at} ->
        %{delivered_at: at, transfers: %{}, uses: %{}, implicit_ack: true}

      _ ->
        nil
    end
  end

  defp receipt_from_delivery(_engine, _person, _origin, _entry), do: nil

  def actionable?(%{"kind" => kind, "author" => author}),
    do: kind in ["discussion", "terminal"] and author != "origin"

  def actionable?(_), do: false

  def person_entry(engine, person, origin, seq, {_, sender, message_id}) do
    with %{"sender_id" => ^sender, "message_id" => ^message_id} = entry <-
           AttentionServer.ParkedFeeds.entry(engine, {person, origin}, seq),
         true <- actionable?(entry) do
      record = Map.fetch!(engine.messages, {person, sender, message_id})
      {:ok, Map.update(entry, "request_revision", nil, &AttentionServer.Mementos.person_revision(record, &1))}
    else
      _ -> {:error, :not_found}
    end
  end

  def act(engine, person, origin, seq, op_id) do
    key = {person, origin, seq}

    if Map.has_key?(engine.origin_actions, key) do
      {:error, :already_acted}
    else
      action = %{op_id: op_id, at: AttentionServer.Clock.now_ms()}
      {:ok, Engine.put_row(engine, :origin_actions, key, action)}
    end
  end

  # Rebuild on open so older snapshots and a rollback that appended without the
  # index are both safe. Subsequent appends keep this per-handle lookup current.
  def index_origin_feeds(engine) do
    feeds =
      Map.new(engine.origin_feeds, fn {key, feed} ->
        by_handle =
          Enum.reduce(feed.entries, %{}, fn {seq, entry}, index ->
            Map.update(index, entry["session_handle"], MapSet.new([seq]), &MapSet.put(&1, seq))
          end)

        {key, Map.put(feed, :entry_seqs_by_handle, by_handle)}
      end)

    %{engine | origin_feeds: feeds}
  end

  def status(engine, person, origin, handle, listening?) do
    case Map.get(engine.origin_sessions, {person, origin, handle}) do
      nil ->
        {:error, :not_found}

      session ->
        feed = Map.get(engine.origin_feeds, {person, origin}, %{high: 0, entries: %{}})

        entries =
          feed
          |> Map.get(:entry_seqs_by_handle, %{})
          |> Map.get(handle, MapSet.new())
          |> Stream.map(fn seq -> {seq, Map.fetch!(feed.entries, seq)} end)

        open_requests =
          entries
          |> Enum.reduce(MapSet.new(), fn {_seq, entry}, requests ->
            request_key = {person, entry["sender_id"], entry["message_id"]}
            record = Map.get(engine.messages, request_key)

            if ((entry["session_handle"] == handle and record) && record.origin == origin) and
                 is_nil(record.terminal) do
              MapSet.put(requests, request_key)
            else
              requests
            end
          end)
          |> MapSet.size()

        # A request keeps its chat open while it is unresolved or while a person
        # chat turn on it still waits for the agent to act on it.
        open_chats =
          entries
          |> Enum.reduce(MapSet.new(), fn {seq, entry}, requests ->
            request_key = {person, entry["sender_id"], entry["message_id"]}
            record = Map.get(engine.messages, request_key)

            if ((entry["session_handle"] == handle and record) && record.origin == origin) and
                 (is_nil(record.terminal) or
                    (actionable?(entry) and needs_action?(engine, person, entry) and
                       not Map.has_key?(engine.origin_actions, {person, origin, seq}))) do
              MapSet.put(requests, request_key)
            else
              requests
            end
          end)
          |> MapSet.size()

        {undelivered, delivered_unacted} =
          Enum.reduce(entries, {0, 0}, fn {seq, entry}, {queued, waiting} ->
            if entry["session_handle"] == handle and actionable?(entry) do
              key = {person, origin, seq}
              delivered? = Map.has_key?(engine.origin_receipts, key)
              acted? = Map.has_key?(engine.origin_actions, key)

              if not delivered? do
                {queued + 1, waiting}
              else
                if not acted? and needs_action?(engine, person, entry),
                  do: {queued, waiting + 1},
                  else: {queued, waiting}
              end
            else
              {queued, waiting}
            end
          end)

        availability =
          cond do
            is_nil(Map.get(session, :support)) or
                not is_nil(session.support["unsupported_reason"]) ->
              "unsupported"

            session.gone ->
              "gone"

            listening? ->
              "listening"

            true ->
              "not_listening"
          end

        support = Map.get(session, :support)

        reason =
          cond do
            is_nil(support) -> "no listening support recorded"
            availability == "unsupported" -> support["unsupported_reason"]
            true -> nil
          end

        {:ok,
         %{
           "session_handle" => handle,
           "availability" => availability,
           "unsupported_reason" => reason,
           "listening_support" => support,
           "last_detached_at" => session.last_detached_at,
           "open_requests" => open_requests,
           "pending_undelivered" => undelivered,
           "pending_delivered_unacted" => delivered_unacted,
           "open_chats" => open_chats,
           "cursor" => feed.high
         }}
    end
  end

  def reopened?(before, after_engine, scope) do
    match?(%{gone: true}, Map.get(before.origin_sessions, scope)) and
      match?(%{gone: false}, Map.get(after_engine.origin_sessions, scope))
  end

  def reopen_ended(engine) do
    Enum.reduce(engine.origin_sessions, engine, fn
      {scope, %{gone: true}}, current -> reopen(current, scope, :startup)
      _, current -> current
    end)
  end

  def reopen(engine, {person, origin, handle} = scope, act)
      when is_binary(handle) and act in [:accepted_send, :scoped_stream, :startup] do
    with {:ok, ^person} <- Engine.authorized_person(engine, origin),
         %{gone: true} = session <- Map.get(engine.origin_sessions, scope) do
      Engine.put_row(engine, :origin_sessions, scope, %{session | gone: false})
    else
      _ -> engine
    end
  end

  def reopen(engine, _, _), do: engine

  def mark_gone(engine, person, origin, handle) do
    key = {person, origin, handle}

    case Map.get(engine.origin_sessions, key) do
      nil ->
        {:error, :not_found}

      session ->
        {:ok, Engine.put_row(engine, :origin_sessions, key, %{session | gone: true})}
    end
  end

  def mark_detached(engine, person, origin, handle) do
    key = {person, origin, handle}

    case Map.get(engine.origin_sessions, key) do
      nil ->
        {:error, :not_found}

      session ->
        updated = %{session | last_detached_at: AttentionServer.Clock.now_ms()}
        {:ok, Engine.put_row(engine, :origin_sessions, key, updated)}
    end
  end

  defp needs_action?(engine, person, %{"kind" => "discussion"} = entry) do
    case Map.get(engine.messages, {person, entry["sender_id"], entry["message_id"]}) do
      record when is_map(record) -> true
      _ -> false
    end
  end

  defp needs_action?(_engine, _person, %{"kind" => "terminal", "terminal_state" => "answered"}),
    do: true

  defp needs_action?(_, _, _), do: false

  def append_entry(engine, person, origin, entry) do
    key = {person, origin}
    feed = Map.get(engine.origin_feeds, key, %{high: 0, entries: %{}})
    seq = feed.high + 1

    item = stamp_entry(entry, seq)
    record = Map.get(engine.messages, {person, item["sender_id"], item["message_id"]}, %{})
    agent_revision = item["agent_request_revision"] ||
      AttentionServer.Mementos.current_agent_for_person(record, item["request_revision"])
    stored_item = AttentionServer.Mementos.agent_entry(record, item, agent_revision)
    item = if stored_item["request_revision"] != item["request_revision"],
      do: Map.put(item, "agent_request_revision", agent_revision), else: item

    origin_entries =
      if item["kind"] == "revision" and item["author"] == "origin" and
           is_binary(item["session_handle"]) and is_binary(item["sender_id"]) and
           is_binary(item["message_id"]) do
        MapSet.put(
          engine.bounce_origin_entries,
          {person, origin, item["session_handle"], item["sender_id"], item["message_id"]}
        )
      else
        engine.bounce_origin_entries
      end

    engine =
      %{engine | bounce_origin_entries: origin_entries}
      |> Engine.put_feed_fact({:origin_feed, key, :high}, seq)
      |> Engine.put_feed_fact({:origin_feed, key, {:entry, seq}}, stored_item)

    {engine, item}
  end

  @doc false
  def stamp_entry(entry, seq) do
    entry
    |> Map.put("channel", channel(entry))
    |> Map.merge(%{"feed_seq" => seq, "event_id" => Integer.to_string(seq)})
  end

  defp valid_delivery_acks?(engine, person, origin, feed) do
    Enum.all?(Map.get(feed, :delivery_acks, %{}), fn {feed_seq, _stages} ->
      valid_delivery_ack?(engine, {person, origin}, feed_seq)
    end)
  end

  @doc false
  def valid_delivery_ack?(engine, {person, _origin} = scope, feed_seq) do
    feed = Map.fetch!(engine.origin_feeds, scope)
    entry = Map.fetch!(feed.entries, feed_seq)
    stages = Map.fetch!(feed.delivery_acks, feed_seq)

    item = {person, entry["sender_id"], entry["message_id"]}

    # The acknowledgment entries of a parked chat are not in memory to compare.
    acknowledged_entry?(entry, stages) and
      (AttentionServer.ParkedChats.parked?(engine, item) or
         valid_ack_stages?(engine, scope, entry, stages))
  rescue
    _ -> false
  end

  @doc false
  # What is checked of a feed entry's delivery acknowledgments without its chat.
  def acknowledged_entry?(entry, stages) do
    entry["author"] == "person" and entry["kind"] in ~w(discussion terminal) and
      Map.has_key?(stages, :ack1)
  end

  defp valid_ack_stages?(engine, {person, origin}, entry, stages) do
    Enum.all?(stages, fn {stage, seq} ->
      fact = Map.fetch!(engine.conversation_events, {person, seq})
      payload = fact.payload

      stage in [:ack1, :ack2] and
        fact.key == {person, entry["sender_id"], entry["message_id"]} and
        engine.messages[fact.key].origin == origin and
        payload["kind"] == "delivery_ack" and payload["stage"] == Atom.to_string(stage) and
        payload["event_id"] == entry["event_id"] and
        payload["request_revision"] == AttentionServer.Mementos.person_revision(engine.messages[fact.key], entry["request_revision"]) and
        Map.get(payload, "agent_request_revision", payload["request_revision"]) == entry["request_revision"] and
        payload["session_handle"] == entry["session_handle"] and
        (stage == :ack1 or seq > stages.ack1)
    end)
  rescue
    _ -> false
  end

  # Keep non-person answer service on the retained origin-feed record.
  # It does not create an ACK1, a conversation fact or a change-log revision.
  @answer_baseline_attempt "answer_baseline_attempt"

  @doc false
  def answer_baseline_attempt(entry), do: Map.get(entry, @answer_baseline_attempt)

  @doc false
  def record_answer_baseline(engine, scope, %{"feed_seq" => seq} = entry, attempt) do
    case answer_baseline_attempt(entry) do
      nil ->
        updated = Map.put(entry, @answer_baseline_attempt, attempt)
        Engine.put_feed_fact(engine, {:origin_feed, scope, {:entry, seq}}, updated)

      _ ->
        engine
    end
  end

  @doc false
  def answer_baseline_mark?(
        %{"kind" => "terminal", "terminal_state" => "answered", "author" => author} = prior,
        %{@answer_baseline_attempt => attempt} = next
      )
      when author in ["agent", "server"] and
             (attempt == "feed" or (is_binary(attempt) and byte_size(attempt) == 22)) do
    not Map.has_key?(prior, @answer_baseline_attempt) and
      Map.delete(next, @answer_baseline_attempt) === prior
  end

  def answer_baseline_mark?(_, _), do: false

  @doc false
  def valid_origin_entry?(seq, high, entry) when is_map(entry) do
    is_integer(seq) and seq > 0 and is_integer(high) and seq <= high and
      entry["feed_seq"] == seq and entry["event_id"] == Integer.to_string(seq) and
      entry["kind"] in ["revision", "discussion", "reply", "terminal", "result"] and
      entry["author"] in ["origin", "person", "agent", "server"] and
      Message.uuid_v4?(entry["session_handle"])
  end

  def valid_origin_entry?(_, _, _), do: false

  @doc false
  def valid_origin_action?(engine, {person, origin, seq}, action) when is_map(action),
    do: valid_action?(AttentionServer.ParkedFeeds.entry(engine, {person, origin}, seq), action)

  def valid_origin_action?(_, _, _), do: false

  @doc false
  # An action recorded against the feed entry `entry`.
  def valid_action?(entry, action) do
    actionable?(entry) and is_map(action) and Message.uuid?(Map.get(action, :op_id)) and
      is_integer(Map.get(action, :at))
  end

  def valid_state?(engine) do
    Enum.all?(engine.origin_feeds, fn {{person, origin}, feed} ->
      historical_origin?(engine, person, origin) and
        is_integer(feed.high) and feed.high >= 0 and
        map_size(feed.entries) + Map.get(feed, :parked, 0) == feed.high and
        valid_delivery_acks?(engine, person, origin, feed) and
        Enum.all?(feed.entries, fn {seq, entry} -> valid_origin_entry?(seq, feed.high, entry) end)
    end) and
      Enum.all?(engine.origin_sessions, fn {key, session} ->
        valid_origin_session?(engine, key, session)
      end) and
      Enum.all?(engine.origin_receipts, fn {key, receipt} ->
        parked_entry?(engine, key) or valid_origin_receipt?(engine, key, receipt)
      end) and
      Enum.all?(engine.origin_actions, fn {key, action} ->
        parked_entry?(engine, key) or valid_origin_action?(engine, key, action)
      end)
  rescue
    _ -> false
  end

  # A parked feed entry is not in memory to look at. What is recorded against
  # it was checked with it: a write that concerns the entry brings it back
  # first, and a start checks both as it leaves the entry out
  # (Store.ParkedStart).
  defp parked_entry?(engine, {person, origin, seq}),
    do: AttentionServer.ParkedFeeds.parked_at?(engine, {person, origin}, seq)

  @doc false
  def valid_origin_session?(engine, {person, origin, handle}, session) do
    historical_origin?(engine, person, origin) and
      valid_session?(handle, session.vendor_session_id) and
      valid_support_record?(Map.get(session, :support)) and
      (is_nil(Map.get(session, :support)) or session.support["origin"] == origin) and
      is_boolean(session.gone) and
      (is_nil(session.last_detached_at) or
         (is_integer(session.last_detached_at) and session.last_detached_at > 0))
  end

  @doc false
  def historical_origin?(engine, person, origin) do
    get_in(engine.devices, [origin, :person]) == person or
      ConnectorGrants.historical_origin?(engine, person, origin)
  end

  @doc false
  def valid_origin_receipt?(engine, {person, origin, seq}, receipt) do
    entry = AttentionServer.ParkedFeeds.entry(engine, {person, origin}, seq)
    valid_receipt?(entry, receipt, fn -> acknowledged?(engine, person, origin, entry) end)
  end

  @doc false
  # A receipt recorded against the feed entry `entry`. `acknowledged?` says
  # whether the entry's first delivery acknowledgment is recorded, which a
  # receipt made from that acknowledgment needs.
  def valid_receipt?(entry, receipt, acknowledged?) do
    actionable?(entry) and is_integer(receipt.delivered_at) and receipt.delivered_at > 0 and
      valid_receipt_transfers?(entry, receipt, acknowledged?) and
      is_map(Map.get(receipt, :uses, %{})) and
      Enum.all?(Map.get(receipt, :uses, %{}), fn {name, outcome} ->
        Enum.any?(Map.get(entry, "files", []), &(&1["name"] == name)) and
          ConversationFiles.valid_use?(outcome)
      end)
  end

  defp valid_receipt_transfers?(entry, %{implicit_ack: true, transfers: %{}} = receipt, acknowledged?) do
    files = MapSet.new(Map.get(entry, "files", []), & &1["name"])

    acknowledged?.() and
      Enum.all?(receipt.transfers, fn {name, report} ->
        MapSet.member?(files, name) and ConversationFiles.valid_transfer_report?(name, report)
      end)
  end

  defp valid_receipt_transfers?(entry, receipt, _acknowledged?),
    do: ConversationFiles.valid_transfer_state?(entry, Map.get(receipt, :transfers, %{}))

  # Whether the entry's first delivery acknowledgment is recorded. It is an
  # entry of the item's chat, and a parked chat's entries are not in memory to
  # look at (valid_delivery_ack?/3), so for one the feed's own record of it
  # answers. A start checks every record before the saved store can be read.
  defp acknowledged?(engine, person, origin, entry) do
    if AttentionServer.ParkedChats.parked?(engine, {person, entry["sender_id"], entry["message_id"]}) do
      match?(
        %{ack1: seq} when is_integer(seq),
        AttentionServer.ParkedFeeds.ack(engine, {person, origin}, entry["feed_seq"])
      )
    else
      is_map(AttentionServer.Engine.delivery_ack_fact(engine, person, origin, entry, :ack1))
    end
  end
end
