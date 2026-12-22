defmodule AttentionServer.Repository.Postgres.GroupDelivery do
  @moduledoc false

  alias AttentionServer.{AgentChangeLog, ChangeLog, Engine, Groups, SharedAnswers, SharedMessages}

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    Certificates,
    Operations,
    Profiles,
    Settings,
    SharedAccess,
    SharedCounts,
    SharedSummary,
    Transaction,
    Via,
    Wake
  }

  def send(actor, capability, flags, key, digest, attrs, selector, at) do
    execute(actor, actor.key, capability, flags, key, digest, at, fn ->
      with {:ok, engine, group, people} <- group(actor.person, selector),
           attrs = Map.merge(attrs, %{group_id: group.id, group_name: group.name}),
           {:ok, next, record, _outcomes} <-
             SharedMessages.create(engine, attrs, people, group.organization_id),
           :ok <- persist_message(record, next.shared_recipients),
           {:ok, heads} <-
             append(record, next, nil, nil, at),
           {:ok, via} <- Via.origin(record.sender_key),
           :ok <- publish(heads) do
        rev = Map.fetch!(heads, {record.sender_person, record.sender_key})
        message = SharedMessages.sender_message(next, record, rev) |> AttentionServer.Via.put(via)
        recipients = %{"kind" => "group", "group_id" => group.id}

        {:ok, 200,
         receipt(%{"rev" => rev, "message" => message, "recipients" => recipients}, heads)}
      else
        {:error, reason, _outcomes} -> {:error, reason}
        error -> error
      end
    end)
  end

  def answer(actor, capability, flags, key, digest, item, revision, value, at) do
    execute(actor, "", capability, flags, key, digest, at, fn ->
      with {:ok, record, recipient, profile} <- answer_target(actor.person, item),
           {:ok, recipients} <- SharedSummary.recipients(record.id, record.revision),
           {:ok, answers} <- SharedSummary.answers(record.id),
           old = %Engine{
             shared_recipients: recipients,
             shared_messages: %{record.id => record},
             shared_answers: answers,
             people_profiles: %{actor.person => profile}
           },
           {:ok, next, id} <-
             SharedAnswers.answer(old, record, recipient, actor.person, revision, value, at),
           :ok <- persist_answer(record, next.shared_messages[record.id], next.shared_answers[id]),
           {:ok, heads} <- append(next.shared_messages[record.id], next, record, id, at),
           {:ok, body} <- SharedSummary.read(actor.person, item),
           :ok <- publish(heads) do
        {:ok, 200, receipt(body, heads)}
      else
        {:answer_conflict, terminal} -> {:error, {:already_answered, terminal}}
        error -> error
      end
    end)
  end

  defp execute(actor, origin, capability, flags, key, digest, at, write) do
    Transaction.run([], fn _ ->
      with :ok <- Certificates.lock_device(actor, :self_hosted),
           :ok <- Settings.lock_active(actor.person),
           :ok <- SharedAccess.check(actor.person, capability, flags) do
        # Shared operations retain the original wire response, including its
        # revision, as in the existing SQLite shared send and answer paths.
        Operations.execute_client({actor.person, origin, key}, digest, at, write, &{:ok, &1})
      end
    end)
    |> case do
      {:ok, {status, stored, replay?}} ->
        {feeds, response} = Map.pop(stored, "_notify", [])

        unless replay? do
          ChangeLog.notify(
            Map.new(feeds, fn [person, origin, head] -> {notify_scope(person, origin), head} end)
          )
        end

        {:ok, status, response, replay?}

      error ->
        error
    end
  end

  defp notify_scope(person, origin), do: Wake.scope(person, origin)

  defp publish(heads),
    do: Wake.publish(Map.new(heads, fn {{person, origin}, head} -> {notify_scope(person, origin), head} end))

  defp receipt(body, heads) do
    Map.put(
      body,
      "_notify",
      Enum.map(heads, fn {{person, origin}, head} -> [person, origin, head] end)
    )
  end

  defp group(sender, selector) do
    with {:ok, %{rows: [[organization]]}} <-
           Transaction.query(
             """
             SELECT identity.instance_id FROM harklight.server_identity AS identity
             JOIN harklight.organization_members AS member ON member.organization_id=identity.instance_id
             WHERE member.person_id=$1 FOR SHARE OF member
             """,
             [sender]
           ),
         {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT id,name FROM harklight.groups
             WHERE organization_id=$1 AND hosted_ref IS NULL AND ($2::text IS NULL OR id=$2)
             """,
             [organization, selector["group_id"]]
           ),
         groups =
           Map.new(rows, fn [id, name] ->
             {id, %{id: id, name: name, organization_id: organization, hosted_ref: nil}}
           end),
         engine = %Engine{
           groups: groups,
           relay_instance_id: organization,
           local_organizations: %{default: MapSet.new([sender])}
         },
         {:ok, group} <- Groups.posting_group(engine, sender, :self_hosted, selector),
         {:ok, %{rows: members}} <-
           Transaction.query(
             """
             SELECT person.id, person.delivery_state,
                    EXISTS (SELECT 1 FROM harklight.organization_members WHERE organization_id=$2 AND person_id=person.id)
             FROM harklight.group_members AS member
             JOIN harklight.people AS person ON person.id=member.person_id
             WHERE member.group_id=$1 ORDER BY person.id FOR SHARE OF member, person
             """,
             [group.id, organization]
           ) do
      local =
        Enum.reduce(members, MapSet.new([sender]), fn
          [person, _, true], set -> MapSet.put(set, person)
          _, set -> set
        end)

      states = Map.new(members, fn [person, state, _] -> {person, state} end)

      {:ok, %{engine | local_organizations: %{default: local}, delivery_states: states}, group,
       Enum.map(members, &hd/1)}
    else
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
      {:error, _, _} = error -> error
    end
  end

  defp persist_message(record, recipients) do
    with :ok <-
           write(
             """
             INSERT INTO harklight.messages
               (id,kind,person_id,origin_key,sender_id,message_id,group_id,revision,accepted_at_ms,attributes)
             VALUES ($1,'shared',$2,$3,$4,$1,$5,1,$6,$7)
             """,
             [
               record.id,
               record.sender_person,
               record.sender_key,
               record.sender_id,
               record.group_id,
               record["created_at_ms"],
               Attributes.encode(record)
             ]
           ),
         :ok <-
           write(
             "INSERT INTO harklight.message_revisions VALUES ($1,1,$2,$3)",
             [record.id, record["created_at_ms"], Attributes.encode(record.message)]
           ),
         :ok <-
           write(
             "INSERT INTO harklight.conversations (id,message_id,attributes) VALUES ($1,$1,$2)",
             [record.id, Attributes.encode(%{shared_id: record.id})]
           ),
         :ok <- fact("shared_revision_files", {record.id, 1}, []) do
      Enum.reduce_while(recipients, :ok, fn {{id, person}, recipient}, :ok ->
        with :ok <-
               write(
                 """
                 INSERT INTO harklight.message_recipients (message_id,person_id,item_id,attributes)
                 VALUES ($1,$2,$3,$4)
                 """,
                 [id, person, recipient.item_id, Attributes.encode(recipient)]
               ),
             :ok <-
               fact("shared_revision_scope", {person, recipient.item_id}, %{
                 group?: true,
                 frozen_revision: nil
               }) do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  defp fact(family, address, body) do
    write(
      "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
      [family, Attributes.key(address), Attributes.encode(body)]
    )
  end

  defp answer_target(person, item) do
    case Transaction.query(
           """
           SELECT message.attributes, recipient.attributes, person.profile
           FROM harklight.message_recipients AS recipient
           JOIN harklight.messages AS message ON message.id=recipient.message_id AND message.kind='shared'
           JOIN harklight.people AS person ON person.id=recipient.person_id
           JOIN harklight.groups AS grp ON grp.id=message.group_id
           JOIN harklight.organization_members AS member
             ON member.organization_id=grp.organization_id AND member.person_id=recipient.person_id
           WHERE recipient.person_id=$1 AND recipient.item_id=$2
           FOR UPDATE OF message FOR SHARE OF member
           """,
           [person, item]
         ) do
      {:ok, %{rows: [[message, attrs, profile]]}} ->
        with {:ok, %{answer_policy: :first} = record} <- Attributes.decode(message),
             {:ok, %{} = recipient} <- Attributes.decode(attrs),
             false <- Map.has_key?(recipient, :frozen),
             {:ok, profile} <- Profiles.decode(profile, nil) do
          {:ok, record, recipient, profile}
        else
          {:ok, %{} = _unsupported} -> {:error, :unsupported}
          true -> {:error, :not_found}
          _ -> {:error, :storage_unavailable}
        end

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, _} = error ->
        error
    end
  end

  defp persist_answer(record, next, answer) do
    # The target row is locked through the terminal check and this update.
    # Different recipients therefore contend on the same item even though
    # their operation receipts and answer IDs are different.
    with :ok <-
           write(
             "UPDATE harklight.messages SET attributes=$2 WHERE id=$1 AND attributes=$3",
             [record.id, Attributes.encode(next), Attributes.encode(record)]
           ) do
      write(
        "INSERT INTO harklight.answers (id,message_id,person_id,request_revision,body) VALUES ($1,$2,$3,$4,$5)",
        [
          answer.id,
          answer.shared_id,
          answer.person,
          answer.request_revision,
          Attributes.encode(answer)
        ]
      )
    end
  end

  defp append(record, engine, prior, answer, at) do
    agent = {record.sender_person, record.sender_key}
    people = SharedMessages.live_recipients(engine, record.id)

    agent_rows = [
      change(
        "shared_message",
        AgentChangeLog.shared_resource_id({:shared_message, record.id}),
        record["session"],
        at
      )
    ]

    agent_rows =
      if answer,
        do:
          agent_rows ++
            [
              change(
                "shared_answer",
                AgentChangeLog.shared_resource_id({:shared_answer, answer}),
                record["session"],
                at
              )
            ],
        else: agent_rows

    rows = [
      change("item", ChangeLog.shared_item_resource(record.id), nil, at),
      change("counts", "group-counts", nil, at)
    ]

    changes = Map.new(people, &{{&1, ""}, rows}) |> Map.put(agent, agent_rows)

    with {:ok, seeds} <- seeds(people, agent),
         {:ok, heads} <- Transaction.lock_streams(seeds) do
      Enum.reduce_while(changes, {:ok, %{}}, fn {scope, rows}, {:ok, result} ->
        case append_changes(heads, scope, rows, record, prior, engine.shared_recipients) do
          {:ok, head} -> {:cont, {:ok, Map.put(result, scope, head)}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp append_changes(heads, {person, ""} = scope, rows, record, prior, recipients) do
    recipient = Map.fetch!(recipients, {record.id, person})
    delta = SharedCounts.contribution(record, recipient, person) - SharedCounts.contribution(prior, recipient, person)
    SharedCounts.append(heads, scope, rows, "group-counts", {{record.organization_id, true}, delta})
  end

  defp append_changes(heads, scope, rows, _record, _prior, _recipients),
    do: Transaction.append(heads, scope, rows)

  defp seeds(people, agent) do
    Enum.reduce_while(people, {:ok, %{agent => 0}}, fn person, {:ok, seeds} ->
      case Settings.for_person(person) do
        {:ok, %{seed: seed}} -> {:cont, {:ok, Map.put(seeds, {person, ""}, seed)}}
        error -> {:halt, error}
      end
    end)
  end

  defp change(kind, resource_id, session_handle, at) do
    %{
      kind: kind,
      resource_id: resource_id,
      session_handle: session_handle,
      created_at_ms: at,
      first_seen_at_ms: nil
    }
  end

  defp write(sql, args) do
    case Transaction.query(sql, args) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, _} -> {:error, :storage_unavailable}
      {:error, _} = error -> error
    end
  end
end
