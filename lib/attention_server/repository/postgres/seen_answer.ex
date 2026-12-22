defmodule AttentionServer.Repository.Postgres.SeenAnswer do
  @moduledoc false

  alias AttentionServer.{AgentChangeLog, BounceDecision, ChangeLog, Conversation, Engine, JSON, Message}
  alias AttentionServer.ClientAPI.{BulkSeen, Idempotency, Writes}
  alias AttentionServer.Migration.ImportAnswers
  alias AttentionServer.Repository.RecipientItems

  alias AttentionServer.Repository.Postgres.{
    AgentMessage,
    Attributes,
    BaselineRanks,
    Certificates,
    InboxCounts,
    Operations,
    OrdinarySeen,
    Repo,
    SeenMarker,
    Settings,
    Transaction,
    Wake
  }

  # OrdinarySeen has locked the item and checked eligibility. The transaction
  # also owns the derived projections; propagate any projection error so that
  # allocation, terminal state, and receipts are rolled back with them.
  def persist(
        %{key: {_, sender, message_id}, record: record} = row,
        %{kind: :device} = actor,
        op,
        at,
        project
      ) do
    with {:ok, frame} <-
           Writes.recipient_answer_frame(
             record,
             op,
             sender,
             message_id,
             record.revision,
             {:choice, "seen"}
           ),
         {:ok, _seq} <- persist_frame(row, actor, frame, at, project) do
      {:ok, :marked}
    end
  end

  def lock_certificate_target(actor, mode, item) do
    with {:ok, person, lane} <- lock_certificate_account(actor, mode, item),
         {:ok, row} <- lock_visible_target(person, item) do
      {:ok, row, lane}
    end
  end

  # Hold certificate authority and the account write lock across receipt
  # lookup and any subsequent target write.
  defp lock_certificate_account(%{kind: :device, person: person, key: key} = actor, mode, item)
      when mode in [:self_hosted, :saas] and is_binary(person) and is_binary(key) and
             is_binary(item) do
    with true <- Repo.in_transaction?() || {:error, :transaction_required},
         {:ok, receipt_lane} <- Certificates.lock_recipient_device(actor, mode),
         :ok <- Settings.lock_client_write(person) do
      {:ok, person, receipt_lane}
    end
  end

  defp lock_certificate_account(_, _, _), do: {:error, :unauthorized}

  defp lock_visible_target(person, item) do
    with true <- not String.contains?(item, <<0>>) || {:error, :not_found},
         {:ok, row} <- OrdinarySeen.lock_target(person, item),
         :ok <- visible(row.record) do
      {:ok, row}
    end
  end

  # A retained certificate may replay an existing no-comment receipt without
  # admitting a fresh Answer. The caller owns the transaction.
  def lookup_retained_certificate_no_comment(actor, mode, item, revision, key, at)
      when is_integer(revision) and revision > 0 and is_integer(at) do
    with true <- Idempotency.valid_key?(key) || {:error, :invalid_operation},
         {:ok, person, :retained} <- lock_certificate_account(actor, mode, item) do
      Operations.lookup_person_client(
        person, key, no_comment_digest(item, revision), at, &project_answer_receipt(actor, item, &1)
      )
    else
      {:ok, _person, :recent} -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  def lookup_retained_certificate_no_comment(_, _, _, _, _, _), do: {:error, :unsupported}

  # Stage the ordinary certificate comment writer. Resolve an existing
  # person-wide receipt before locking a target for a fresh command.
  def apply_certificate_comment(actor, mode, item, revision, comment, key, at, terminal_error \\ :unsupported)

  def apply_certificate_comment(actor, mode, item, revision, comment, key, at, terminal_error)
      when is_binary(comment) and is_integer(revision) and revision > 0 and is_integer(at) do
    with true <- Idempotency.valid_key?(key) || {:error, :invalid_operation},
         {:ok, person, :recent} <- lock_certificate_account(actor, mode, item) do
      digest =
        Idempotency.digest("POST", ["items", item, "answer"], %{
          "request_revision" => revision,
          "comment" => comment
        })
        |> Base.decode16!(case: :lower)

      project = &project_answer_receipt(actor, item, &1)

      with {:ok, nil} <- Operations.lookup_person_client(person, key, digest, at, project),
           {:ok, %{key: {^person, sender, external}} = row} <- lock_visible_target(person, item),
           :ok <- if(is_nil(row.record.terminal), do: :ok, else: {:error, terminal_error}),
           {:ok, command} <-
             Writes.recipient_answer_frame(
               row.record, key, sender, external, revision, {:comment, comment}
             ) do
        if Engine.due_default?(row.record, at) do
          sweep_explicit_default(row, actor, command, at)
        else
          Operations.execute_client(
            {person, "", key},
            digest,
            at,
            fn ->
              with {:ok, _seq} <- persist_explicit(row, actor, command, at) do
                {:ok, 200, %{"item_id" => item}}
              end
            end,
            project
          )
        end
      end
    else
      {:ok, _person, :retained} -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  def apply_certificate_comment(_, _, _, _, _, _, _, _), do: {:error, :unsupported}

  def serve_certificate_comment(%{person: person} = actor, mode, item, revision, comment, key, at) do
    result =
      Transaction.run([], fn _ ->
        with {:ok, outcome} <- apply_certificate_comment(actor, mode, item, revision, comment, key, at, :closed),
             {:ok, heads} <- comment_heads(person, item, outcome),
             :ok <- Wake.publish(heads) do
          {:ok, {outcome, heads}}
        end
      end)

    case result do
      {:ok, {outcome, heads}} ->
        :ok = ChangeLog.notify(heads)
        {:ok, outcome}

      error ->
        error
    end
  end

  defp comment_heads(_person, _item, {_status, _body, true}), do: {:ok, %{}}

  defp comment_heads(person, item, _outcome) do
    with {:ok, %{rows: rows}} <-
           Transaction.query(
             """
             SELECT stream.origin_key, stream.head
             FROM harklight.message_recipients AS recipient
             JOIN harklight.messages AS message ON message.id=recipient.message_id
             JOIN harklight.stream_heads AS stream ON stream.person_id=recipient.person_id
               AND stream.origin_key IN ('', message.origin_key)
             WHERE recipient.person_id=$1 AND recipient.item_id=$2
             """,
             [person, item]
           ) do
      {:ok, Map.new(rows, fn
        ["", head] -> {person, head}
        [origin, head] -> {{:agent, person, origin}, head}
      end)}
    end
  end

  # Stage the recent certificate lane for a single raw, visible no-comment
  # target. Resolve retries before the planner's revision fence or a sweep.
  def apply_certificate_no_comment(actor, mode, item, revision, key, at)
      when is_integer(revision) and revision > 0 and is_integer(at) do
    with true <- Idempotency.valid_key?(key) || {:error, :invalid_operation},
         {:ok, person, :recent} <- lock_certificate_account(actor, mode, item) do
      digest = no_comment_digest(item, revision)
      project = &project_answer_receipt(actor, item, &1)

      with {:ok, nil} <- Operations.lookup_person_client(person, key, digest, at, project),
           {:ok, %{key: {^person, sender, external}} = row} <- lock_visible_target(person, item),
           {:ok, command} <-
             Writes.recipient_answer_frame(row.record, key, sender, external, revision, :no_comment),
           {:ok, row} <- OrdinarySeen.lock_sole_no_comment_target(person, item, external) do
        apply_fresh_certificate_no_comment(row, actor, item, command, key, digest, at, project)
      end
    else
      {:ok, _person, :retained} -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  def apply_certificate_no_comment(_, _, _, _, _, _), do: {:error, :unsupported}

  defp no_comment_digest(item, revision) do
    Idempotency.digest("POST", ["items", item, "answer"], %{"request_revision" => revision})
    |> Base.decode16!(case: :lower)
  end

  defp project_answer_receipt(actor, item, %{"item_id" => item}),
    do: RecipientItems.item(:postgres, actor, item)

  defp project_answer_receipt(_, _, _), do: {:error, :receipt_unavailable}

  defp apply_fresh_certificate_no_comment(
         %{key: {person, _, _}, record: record} = row,
         actor,
         item,
         %{"type" => "answer_no_comment", "request_revision" => revision},
         key,
         digest,
         at,
         project
       ) do
    if Engine.due_default?(record, at) do
      persist_closed_default(row, actor, at)
    else
      Operations.execute_client(
        {person, "", key},
        digest,
        at,
        fn ->
          with {:ok, _reply} <- persist_no_comment_row(row, actor, revision, at),
               do: {:ok, 200, %{"item_id" => item}}
        end,
        project
      )
    end
  end

  # The planner emits a qualified answer for an already answered item. Older
  # engine receipts are outside this staged path.
  defp apply_fresh_certificate_no_comment(
         %{key: {person, _, _}, record: %{terminal: %{state: "answered"}} = record} = row,
         actor,
         _item,
         %{"type" => "answer"},
         key,
         _digest,
         _at,
         _project
       ) do
    address = Attributes.key({:row, :receipts, {person, actor.key, key}})

    case Transaction.query(
           "SELECT 1 FROM harklight.compatibility_facts WHERE family = 'receipts' AND address = $1",
           [address]
         ) do
      {:ok, %{rows: []}} -> {:ok, {:closed, Engine.project_terminal(record, row.key, actor.key)}}
      {:ok, _} -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  defp apply_fresh_certificate_no_comment(_, _, _, _, _, _, _, _), do: {:error, :unsupported}

  # Staged explicit typed answers. The caller owns the authorized, locked item
  # and the client operation reservation. No-comment and a due-default command
  # sweep have distinct receipt semantics and are not admitted through this path.
  def persist_explicit(row, actor, frame, at) do
    with :ok <- explicit_answer_scope(row, actor, frame),
         false <- Engine.due_default?(row.record, at) do
      actor = Map.put_new(actor, :id, actor.key)
      persist_frame(row, actor, frame, at, &BaselineRanks.refresh_current/4)
    else
      true -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  # The caller selects this path for a fresh typed request before reserving a
  # success receipt. A closed response still commits the server-authored default.
  def sweep_explicit_default(row, actor, frame, at) do
    with :ok <- explicit_answer_scope(row, actor, frame),
         true <- Engine.due_default?(row.record, at) do
      persist_closed_default(row, actor, at)
    else
      false -> {:ok, :not_due}
      {:error, _} = error -> error
    end
  end

  # This staged sweep covers a well-formed unqualified request bound to a
  # single visible item. FORMAT32 settles the due default before checking the
  # request revision, and the closed response carries no success receipt.
  def sweep_no_comment_default(item, actor, frame, at) do
    with {:ok, {person, request_id, _revision}} <- no_comment_request(actor, frame),
         {:ok, row} <- OrdinarySeen.lock_sole_no_comment_target(person, item, request_id),
         :ok <- visible(row.record),
         true <- Engine.due_default?(row.record, at) do
      persist_closed_default(row, actor, at)
    else
      false -> {:ok, :not_due}
      {:error, _} = error -> error
    end
  end

  defp persist_closed_default(row, actor, at) do
    persist_default(row, at, fn row, terminal ->
      record = %{row.record | terminal: terminal}
      {:ok, {:closed, Engine.project_terminal(record, row.key, actor.key)}}
    end)
  end

  # The client receipt wraps this operation. The engine frame carries no
  # operation ID and creates no separate engine success receipt.
  def persist_no_comment(item, actor, frame, at) do
    with {:ok, {person, request_id, revision}} <- no_comment_request(actor, frame),
         {:ok, row} <- OrdinarySeen.lock_no_comment_target(person, item, request_id),
         false <- Engine.due_default?(row.record, at) do
      persist_no_comment_row(row, actor, revision, at)
    else
      true -> {:error, :unsupported}
      {:error, _} = error -> error
    end
  end

  defp persist_no_comment_row(row, actor, revision, at) do
    case Engine.no_comment_decision(row.record, row.key, actor, revision) do
      :commit ->
        build = &Engine.no_comment_terminal(actor, nil, &1, at)
        follow = fn _row, terminal ->
          {:ok, %{"seq" => terminal.seq, "terminal_kind" => "no_comment"}}
        end

        commit(row, build, follow, at, &BaselineRanks.refresh_current/4)

      {:duplicate, reply} -> {:ok, reply}
      {:error, reason, field, terminal} -> {:error, {reason, field, terminal}}
    end
  end

  defp no_comment_request(
         %{person: person, kind: kind, key: key},
         %{"type" => "answer_no_comment", "request_id" => request_id, "request_revision" => revision} = frame
       )
       when kind in [:device, :browser] and is_binary(key) and is_binary(request_id) and
              request_id != "" and is_integer(revision) and revision > 0 and map_size(frame) == 3,
       do: {:ok, {person, request_id, revision}}

  defp no_comment_request(_, _), do: {:error, :unsupported}

  defp visible(record) do
    if BounceDecision.person_visible?(record), do: :ok, else: {:error, :not_found}
  end

  defp explicit_answer_scope(
         %{key: {person, sender, message}, record: %{terminal: nil, revision: revision} = record},
         %{person: person, kind: kind, key: key},
         %{"type" => "answer", "sender_id" => sender, "message_id" => message,
           "request_revision" => revision, "op_id" => op, "answer" => _, "answer_path" => path}
       )
       when is_binary(key) and kind in [:device, :browser] and path in ["choice", "comment", "result"] do
    if Message.uuid?(op), do: visible(record), else: {:error, :invalid_operation}
  end

  defp explicit_answer_scope(_, _, _), do: {:error, :unsupported}

  defp persist_frame(
         %{key: {person, _, _}} = row,
         %{key: actor_key} = actor,
         %{"type" => "answer", "op_id" => op} = frame,
         at,
         project
       ) do
    build = &Engine.terminal_record(frame, true, actor, op, &1, at)

    follow = fn _row, terminal ->
      with :ok <-
             insert_fact(:receipts, {person, actor_key, op}, %{
               semantic: JSON.canonical(Engine.terminal_semantic(frame, true)),
               reply: %{"seq" => terminal.seq}
             }),
           do: {:ok, terminal.seq}
    end

    commit(row, build, follow, at, project)
  end

  # FORMAT32 sweeps the default after eligibility but before the admitted
  # operation. A typed answer is then closed, while an open marker can
  # proceed. Both use the terminal transaction's single resource update.
  def settle_default(%{record: record} = row, actor, op, at) do
    follow =
      case BulkSeen.operation(record) do
        :answer ->
          fn _row, _terminal -> {:ok, :ineligible} end

        :seen ->
          fn row, terminal ->
            SeenMarker.persist_after_default(put_in(row.record.terminal, terminal), actor, op, at)
          end
      end

    persist_default(row, at, follow)
  end

  defp persist_default(%{record: record} = row, at, follow) do
    build = &Engine.default_terminal_record(record, &1, at)
    commit(row, build, follow, at, &BaselineRanks.refresh_current/4)
  end

  defp commit(%{key: {person, _, _} = key, record: record} = row, build, follow, at, project) do
    with true <- Repo.in_transaction?(),
         {:ok, heads} <- OrdinarySeen.lock_streams(row),
         {:ok, advisory_context} <- advisory_context(row),
         {:ok, seq} <- next_accepted(person),
         terminal = build.(seq),
         notices = advisory_changes(advisory_context, key, record, terminal, at),
         {:ok, entry} <- origin_entry(person, record, key, terminal),
         :ok <- put_terminal(row, terminal),
         :ok <- insert_fact(:events, {person, seq}, lifecycle(key, entry)),
         {:ok, outcome} <- follow.(row, terminal),
         :ok <- InboxCounts.decrement(person),
         {:ok, settings_changed?} <- queue_push_hints(person, seq, at),
         :ok <- append_changes(row, heads, settings_changed?, notices, at),
         :ok <- project.(row, terminal, entry, at) do
      {:ok, outcome}
    else
      false -> {:error, :transaction_required}
      {:error, _} = error -> error
    end
  end

  defp advisory_context(%{key: {person, _, _} = key, record: record, sub: sub}) do
    with notices when is_map(notices) <- Map.get(record, "item_advisories", %{}),
         true <- Enum.all?(notices, fn {_, notice} ->
           match?(%{"request_revision" => revision} when is_integer(revision) and revision > 0, notice)
         end),
         {:ok, facts} <- AgentMessage.advisory_facts({person, record.origin}, key, record),
         true <- map_size(facts) == 0 or current_revision?(facts, key, record.revision, sub) do
      {:ok, struct!(Engine, Map.put(facts, :messages, %{key => record}))}
    else
      _ -> {:error, :advisory_projection_unavailable}
    end
  end

  defp current_revision?(facts, key, raw, sub) do
    match?(
      %{current_substantive_revision: ^sub, raw_to_substantive: %{^raw => ^sub}},
      get_in(facts, [:bounce_revisions, key])
    )
  end

  defp advisory_changes(engine, {person, _, _} = key, record, terminal, at) do
    next = put_in(engine.messages[key], %{record | terminal: terminal})
    changed = %{messages: [key], entries: [], bounce: [], opened: []}

    for {:advisory, resource, session} <-
          Map.get(AgentChangeLog.changes(engine, next, changed), {person, record.origin}, []),
        do: change("advisory", resource, session, at)
  end

  defp next_accepted(person) do
    with {:ok, %{rows: [[seq]]}} <-
           Transaction.query(
             """
             UPDATE harklight.allocation_highs SET high = high + 1
             WHERE person_id = $1 AND origin_key = '' AND session_handle = '' AND kind = 'accepted'
             RETURNING high
             """,
             [person]
           ),
         :ok <- put_high("persons", {:row, :persons, person}, seq) do
      {:ok, seq}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp origin_entry(person, record, key, terminal) do
    case Conversation.terminal_fact(record, key, terminal) do
      nil ->
        {:ok, nil}

      fact ->
        scope = {person, record.origin}

        with {:ok, position} <- next_origin(scope),
             entry = Conversation.stamp_entry(fact, position),
             :ok <-
               write_one(
                 """
                 INSERT INTO harklight.origin_feed_entries
                   (person_id, origin_key, session_handle, position, body)
                 VALUES ($1, $2, $3, $4, $5)
                 """,
                 [
                   person,
                   record.origin,
                   record.session_handle,
                   position,
                   Attributes.encode(entry)
                 ]
               ),
             :ok <- insert("origin_feeds", {:origin_feed, scope, {:entry, position}}, entry) do
          {:ok, entry}
        end
    end
  end

  defp next_origin({person, origin} = scope) do
    with {:ok, %{rows: [[position]]}} <-
           Transaction.query(
             """
             INSERT INTO harklight.allocation_highs AS allocation
               (person_id, origin_key, session_handle, kind, high)
             VALUES ($1, $2, '', 'origin_feed', 1)
             ON CONFLICT (person_id, origin_key, session_handle, kind)
             DO UPDATE SET high = allocation.high + 1
             RETURNING high
             """,
             [person, origin]
           ),
         :ok <- put_high("origin_feeds", {:origin_feed, scope, :high}, position) do
      {:ok, position}
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  defp put_terminal(%{id: id, item: item, key: {person, _, _}, record: record}, terminal) do
    with :ok <-
           write_one(
             "UPDATE harklight.messages SET terminal = $2 WHERE id = $1 AND terminal IS NULL",
             [id, Attributes.encode(terminal)]
           ) do
      write_one(
        """
        INSERT INTO harklight.answers (id, message_id, person_id, request_revision, body)
        VALUES ($1, $2, $3, $4, $5)
        """,
        [
          ImportAnswers.id(id, record.revision),
          id,
          person,
          record.revision,
          Attributes.encode(%{terminal: terminal, item_id: item})
        ]
      )
    end
  end

  defp lifecycle(key, nil), do: %{kind: :lifecycle, key: key}

  defp lifecycle(key, entry) do
    %{kind: :lifecycle, key: key, payload: Map.take(entry, ["event_id", "request_revision"])}
  end

  defp queue_push_hints(person, seq, at) do
    with {:ok, %{rows: devices}} <-
           Transaction.query(
             "SELECT key FROM harklight.principals WHERE person_id = $1 AND kind = 'device' ORDER BY key",
             [person]
           ) do
      Enum.reduce_while(devices, {:ok, false}, fn [device], {:ok, changed?} ->
        case queue_push_hint({person, device}, seq, at) do
          {:ok, queued?} -> {:cont, {:ok, changed? or queued?}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp queue_push_hint(key, seq, at) do
    address = Attributes.key({:row, :push_bindings, key})
    cursor = Attributes.key({:row, :cursors, key})

    case Transaction.query(
           """
           SELECT binding.body, cursor.body FROM harklight.compatibility_facts AS binding
           LEFT JOIN harklight.compatibility_facts AS cursor
             ON cursor.family = 'cursors' AND cursor.address = $2
           WHERE binding.family = 'push_bindings' AND binding.address = $1
           FOR UPDATE OF binding
           """,
           [address, cursor]
         ) do
      {:ok, %{rows: []}} ->
        {:ok, false}

      {:ok, %{rows: [[body, cursor_body]]}} ->
        with {:ok, %{active: active?} = binding} <- Attributes.decode(body),
             {:ok, high} when is_integer(high) and high >= 0 <- decode_cursor(cursor_body) do
          next =
            if active? and seq > high,
              do: Engine.queue_push_binding(binding, seq, at, false),
              else: binding

          if next == binding do
            {:ok, false}
          else
            with :ok <- update("push_bindings", address, next), do: {:ok, true}
          end
        else
          _ -> {:error, :storage_unavailable}
        end

      {:error, _} = error ->
        error
    end
  end

  defp decode_cursor(nil), do: {:ok, 0}
  defp decode_cursor(body), do: Attributes.decode(body)

  defp append_changes(%{key: {person, _, _} = key, record: record}, heads, settings?, notices, at) do
    resource = ChangeLog.item_resource(key)
    changes = [change("item", resource, nil, at), change("counts", "counts", nil, at)]

    changes =
      if settings?, do: changes ++ [change("settings", "settings", nil, at)], else: changes

    person_scope = {person, ""}
    agent_scope = {person, record.origin}
    message = change("message", resource, record.session_handle, at)

    with {:ok, _} <- Transaction.append(%{person_scope => heads.person}, person_scope, changes),
         {:ok, _} <- Transaction.append(%{agent_scope => heads.agent}, agent_scope, [message | notices]) do
      :ok
    end
  end

  defp change(kind, resource, session, at) do
    %{
      kind: kind,
      resource_id: resource,
      session_handle: session,
      created_at_ms: at,
      first_seen_at_ms: nil
    }
  end

  defp insert_fact(family, key, value),
    do: insert(Atom.to_string(family), {:row, family, key}, value)

  defp insert(family, address, value) do
    write_one(
      "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)",
      [family, Attributes.key(address), Attributes.encode(value)]
    )
  end

  defp put_high(family, address, high) do
    write_one(
      """
      INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)
      ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
      """,
      [family, Attributes.key(address), Attributes.encode(high)]
    )
  end

  defp update(family, address, value) do
    write_one(
      "UPDATE harklight.compatibility_facts SET body = $3 WHERE family = $1 AND address = $2",
      [family, address, Attributes.encode(value)]
    )
  end

  defp write_one(sql, params) do
    case Transaction.query(sql, params) do
      {:ok, %{num_rows: 1}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end
end
