defmodule AttentionServer.Repository.Postgres.AgentMessage do
  @moduledoc false

  alias AttentionServer.{ChangeLog, Conversation, Engine}
  alias AttentionServer.ClientAPI.{AgentResources, Resources}
  alias AttentionServer.Repository.AgentItems
  alias AttentionServer.Repository.Postgres.{
    Attributes,
    BounceContext,
    EntryViews,
    Items,
    LegacyAdvisories,
    Transaction
  }
  alias AttentionServer.Repository.Postgres.Via, as: PostgresVia
  alias AttentionServer.Store.AuthSchema

  @max_position 9_223_372_036_854_775_807

  def read({person, origin} = scope, item, mode) do
    with {:ok, key, record} <- AgentItems.owned_item(:postgres, scope, item),
         {:ok, head, revision, seen} <- position(scope, item, key),
         {:ok, files} <- Items.file_metadata("ordinary_revision_files", person, item, record.revision),
         {:ok, engine} <- facts(scope, key, record),
         {:ok, reach} <- reach(person, origin, mode),
         {:ok, via} <- PostgresVia.origin(record.origin) do
      current = %{"message" => Map.drop(record.message, ["sender_id", "message_id"]), "files" => files}

      # The facts engine has no devices, so via comes from the principal row.
      message =
        engine
        |> AgentResources.project_message(scope, key, record, revision, current, seen)
        |> AttentionServer.Via.put(via)

      message = if reach, do: Map.put(message, "recipient_reach", reach), else: message
      {:ok, %{"rev" => head, "message" => message}}
    else
      {:error, reason} when reason in [:not_found, :unsupported] -> {:error, reason}
      _ -> {:error, :storage_unavailable}
    end
  end

  def handoff_entry({person, origin} = scope, item, position)
      when position in 1..@max_position do
    with {:ok, key, record} <- AgentItems.owned_item(:postgres, scope, item),
         {:ok, head, rev, at, event} <- entry_fact(person, origin, item, position, key),
         :ok <- supported_reply(event.payload),
         {:ok, facts} <- answer_feed(scope, key, event),
         events = Map.put(Map.get(facts, :conversation_events, %{}), {person, position}, event),
         engine = struct!(Engine, Map.put(facts, :conversation_events, events)),
         %{} = raw <- Resources.agent_entry(engine, key, record, position) do
      {:ok, %{"rev" => head, "entry" => AgentResources.project_entry(raw, engine, scope, rev, at, record)}}
    else
      {:error, :not_found} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  def handoff_entry(_scope, _item, _position), do: {:error, :not_found}

  defp entry_fact(person, origin, item, position, key) do
    resource = ChangeLog.entry_resource(position)

    with {:ok, %{rows: [[head, rev, at, body]]}} <-
           Transaction.query(
             """
             SELECT stream.head, coalesce(stamp.revision, nullif(stream.seed_revision, 0)),
                    first_seen.first_seen_at_ms, entry.body
             FROM harklight.message_recipients AS recipient
             JOIN harklight.messages AS message ON message.id=recipient.message_id
               AND message.person_id=$1 AND message.origin_key=$2 AND message.kind='ordinary'
             JOIN harklight.conversations AS convo ON convo.message_id=message.id
             JOIN harklight.conversation_entries AS entry ON entry.conversation_id=convo.id AND entry.position=$4
             JOIN harklight.stream_heads AS stream ON stream.person_id=$1 AND stream.origin_key=$2
             LEFT JOIN harklight.stream_resource_revisions AS stamp ON stamp.person_id=$1 AND stamp.origin_key=$2
               AND stamp.resource_kind='entry' AND stamp.resource_id=$5
             LEFT JOIN harklight.stream_resource_revisions AS first_seen ON first_seen.person_id=$1 AND first_seen.origin_key=''
               AND first_seen.resource_kind='entry' AND first_seen.resource_id=$5
             WHERE recipient.person_id=$1 AND recipient.item_id=$3
             """,
             [person, origin, item, position, resource]
           ),
         true <- is_integer(rev) and rev > 0 and rev <= head,
         {:ok, %{key: ^key, payload: %{"kind" => "discussion", "event_id" => event_id}} = event}
         when is_binary(event_id) <- Attributes.decode(body) do
      {:ok, head, rev, at, event}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  # Correlated replies and upload metadata need their own bounded lookup.
  defp supported_reply(payload) do
    if is_nil(payload["in_reply_to"]) and Map.get(payload, "files", []) == [],
      do: :ok,
      else: {:error, :storage_unavailable}
  end

  defp position({person, origin}, item, key) do
    with {:ok, %{rows: [[head, revision, seen, attrs]]}} <-
           Transaction.query(
             """
             SELECT stream.head, coalesce(resource.revision, nullif(stream.seed_revision, 0)),
                    recipient.seen_revision, recipient.attributes
             FROM harklight.message_recipients AS recipient
             JOIN harklight.stream_heads AS stream ON stream.person_id = recipient.person_id
               AND stream.origin_key = $2
             LEFT JOIN harklight.stream_resource_revisions AS resource ON resource.person_id = stream.person_id
               AND resource.origin_key = stream.origin_key AND resource.resource_kind = 'message'
               AND resource.resource_id = $4
             WHERE recipient.person_id = $1 AND recipient.item_id = $3
             """,
             [person, origin, item, ChangeLog.item_resource(key)]
           ),
         true <- is_integer(revision) and revision > 0 and revision <= head,
         {:ok, %{substantive_revision: substantive}} when is_integer(substantive) and substantive > 0 <-
           Attributes.decode(attrs),
         true <- is_nil(seen) or seen == substantive do
      {:ok, head, revision, seen == substantive}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp facts({person, origin} = scope, key, record) do
    session = {person, origin, record.session_handle}

    with {:ok, advisories} <- advisory_facts(scope, key, record),
         {:ok, availability} <- fact(:origin_sessions, session),
         {:ok, terminal} <- terminal_delivery(scope, key, record) do
      facts =
        advisories
        |> Map.merge(terminal)
        |> Map.merge(%{
          messages: %{key => record},
          origin_sessions: %{session => availability}
        })

      {:ok, struct!(Engine, facts)}
    end
  end

  def advisory_facts({person, origin}, {person, _, _} = key, record) do
    with {:ok, legacy} <- LegacyAdvisories.facts({person, origin, record.session_handle}, key),
         {:ok, context} <- advisory_context(key, record, legacy) do
      {:ok, Map.merge(legacy, context)}
    end
  end

  defp advisory_context(key, %{terminal: nil} = record, legacy) do
    item_notices = Map.get(record, "item_advisories", %{})

    if map_size(legacy) > 0 or map_size(item_notices) > 0,
      do: pending_advisory_context(key, record),
      else: {:ok, %{}}
  end

  defp advisory_context(_key, _record, _legacy), do: {:ok, %{}}

  defp pending_advisory_context({person, _, _} = key, record) do
    with :ok <- EntryViews.ready(person, Resources.item_id(record)),
         {:ok, %{current_substantive_revision: current} = state} when is_integer(current) <-
           fact(:bounce_revisions, key),
         {:ok, discussed?} <- BounceContext.discussed(key) do
      {:ok, %{
        bounce_revisions: %{key => state},
        bounce_discussed_messages: if(discussed?, do: MapSet.new([key]), else: MapSet.new())
      }}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp terminal_delivery({person, _} = scope, key, %{terminal: %{state: "answered", seq: position} = terminal} = record) do
    if Conversation.terminal_author(record, terminal) == "person" do
      with {:ok, event} <- fact(:events, {person, position}),
           {:ok, feed} <- answer_feed(scope, key, event) do
        {:ok, Map.put(feed, :events, %{{person, position} => event})}
      end
    else
      {:ok, %{}}
    end
  end

  defp terminal_delivery(_scope, _key, _record), do: {:ok, %{}}

  defp answer_feed({person, origin} = scope, key, %{payload: %{"event_id" => event}}) when is_binary(event) do
    case Integer.parse(event) do
      {seq, ""} ->
        address = {person, origin, seq}

        with {:ok, entry} <- stored_fact("origin_feeds", {:origin_feed, scope, {:entry, seq}}),
             {:ok, stages} <- stored_fact("origin_feeds", {:origin_feed, scope, {:delivery_ack, seq}}),
             {:ok, acks} <- ack_events(person, key, stages || %{}),
             {:ok, receipt} <- fact(:origin_receipts, address),
             {:ok, action} <- fact(:origin_actions, address) do
          {:ok,
           %{
             origin_feeds: %{scope => %{entries: %{seq => entry}, delivery_acks: %{seq => stages || %{}}}},
             conversation_events: acks,
             origin_receipts: %{address => receipt || %{}},
             origin_actions: if(is_nil(action), do: %{}, else: %{address => action})
           }}
        end

      _ ->
        {:ok, %{}}
    end
  end

  defp answer_feed(_scope, _key, _event), do: {:ok, %{}}

  defp ack_events(person, key, stages) do
    Enum.reduce_while(stages, {:ok, %{}}, fn {_stage, position}, {:ok, acc} ->
      case fact(:conversation_events, {person, position}) do
        {:ok, %{key: ^key, payload: %{}} = event} -> {:cont, {:ok, Map.put(acc, {person, position}, event)}}
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end

  defp reach(person, origin, mode) do
    generation = AuthSchema.supported_generation()

    case stored_fact("harklight_auth_schema", 1) do
      {:ok, nil} -> {:ok, nil}
      {:ok, [1, ^generation, disabled]} when disabled in [0, 1] ->
        with {:ok, reachable?} <- session_reach(person, origin),
             :ok <- check_roster(mode, disabled, reachable?) do
          {:ok, if(reachable?, do: "reachable", else: "none")}
        end

      _ -> {:error, :storage_unavailable}
    end
  end

  defp session_reach(person, origin) do
    case Transaction.query(
           """
           SELECT EXISTS (
             SELECT 1 FROM harklight.auth_sessions AS session
             JOIN harklight.principals AS principal ON principal.person_id = session.person_id
               AND principal.key = session.principal_key AND NOT principal.revoked
             WHERE session.person_id = $1 AND (
               (session.kind = 'native' AND principal.kind = 'device' AND principal.key <> $2)
               OR (session.kind = 'browser' AND principal.kind = 'owner'
                   AND principal.revision = session.principal_revision)
             )
           )
           """,
           [person, origin]
         ) do
      {:ok, %{rows: [[reachable?]]}} -> {:ok, reachable?}
      _ -> {:error, :storage_unavailable}
    end
  end

  # Legacy certificate overlap also contributes to reach. Until the roster
  # has a person index, only a conclusive session hit or an empty roster
  # can answer this case without an unbounded scan.
  defp check_roster(:self_hosted, 0, false) do
    case Transaction.query("SELECT 1 FROM harklight.compatibility_facts WHERE family = 'harklight_migration_roster' LIMIT 1", []) do
      {:ok, %{rows: []}} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  defp check_roster(_mode, _disabled, _reachable?), do: :ok

  defp fact(family, key), do: stored_fact(Atom.to_string(family), {:row, family, key})

  defp stored_fact(family, address) do
    case Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
           [family, Attributes.key(address)]
         ) do
      {:ok, %{rows: [[body]]}} -> Attributes.decode(body)
      {:ok, %{rows: []}} -> {:ok, nil}
      _ -> {:error, :storage_unavailable}
    end
  end
end
