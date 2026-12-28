defmodule AttentionServer.AgentChangeLog do
  @moduledoc """
  The per-agent change log behind the agent API. Its scope is the enrolled
  key within the person's account. Session filters select rows while keeping
  the same cursor.
  """

  import AttentionServer.ChangeLog.SQLite, only: [all: 3, one: 3, run: 3]

  alias AttentionServer.{ChangeLog, Engine, ImportanceFeedback, RouteBIndex, Store}
  alias AttentionServer.AgentAPI.Advisories
  alias Exqlite.Sqlite3

  @schema """
  CREATE TABLE IF NOT EXISTS agent_change_log_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    store_version INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS agent_change_log_meta (
    person_id TEXT NOT NULL,
    agent_key TEXT NOT NULL,
    head INTEGER NOT NULL,
    floor INTEGER NOT NULL,
    seed_rev INTEGER NOT NULL,
    PRIMARY KEY (person_id, agent_key)
  ) WITHOUT ROWID;
  CREATE TABLE IF NOT EXISTS agent_changes (
    person_id TEXT NOT NULL,
    agent_key TEXT NOT NULL,
    resource_id TEXT NOT NULL,
    rev INTEGER NOT NULL,
    session TEXT,
    at_ms INTEGER,
    PRIMARY KEY (person_id, agent_key, resource_id)
  ) WITHOUT ROWID;
  CREATE INDEX IF NOT EXISTS agent_changes_by_rev
    ON agent_changes (person_id, agent_key, rev) WHERE at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS agent_changes_by_session
    ON agent_changes (person_id, agent_key, session, rev) WHERE at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS agent_changes_by_age
    ON agent_changes (at_ms) WHERE at_ms IS NOT NULL;
  -- The old FORMAT29 reader can page the original table without decoding
  -- these resources, and shares the same monotonic position allocator.
  CREATE TABLE IF NOT EXISTS agent_item_advisory_changes (
    person_id TEXT NOT NULL,
    agent_key TEXT NOT NULL,
    resource_id TEXT NOT NULL,
    rev INTEGER NOT NULL,
    session TEXT,
    at_ms INTEGER,
    PRIMARY KEY (person_id, agent_key, resource_id)
  ) WITHOUT ROWID;
  CREATE INDEX IF NOT EXISTS agent_item_advisory_changes_by_rev
    ON agent_item_advisory_changes (person_id, agent_key, rev) WHERE at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS agent_item_advisory_changes_by_session
    ON agent_item_advisory_changes (person_id, agent_key, session, rev) WHERE at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS agent_item_advisory_changes_by_age
    ON agent_item_advisory_changes (at_ms) WHERE at_ms IS NOT NULL;
  -- The account log: every agent row of the person's connections, in one
  -- account-wide order, for readers that declare the owners they answer for.
  -- The account log's own witness of the store version it has followed. A
  -- Server without the account log keeps the connection logs current but not
  -- this one; a mismatch on start invalidates account cursors.
  CREATE TABLE IF NOT EXISTS agent_account_log_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    store_version INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS agent_account_log_meta (
    person_id TEXT NOT NULL PRIMARY KEY,
    head INTEGER NOT NULL,
    floor INTEGER NOT NULL
  ) WITHOUT ROWID;
  CREATE TABLE IF NOT EXISTS agent_account_changes (
    person_id TEXT NOT NULL,
    resource_id TEXT NOT NULL,
    rev INTEGER NOT NULL,
    agent_key TEXT NOT NULL,
    session TEXT,
    at_ms INTEGER,
    PRIMARY KEY (person_id, resource_id)
  ) WITHOUT ROWID;
  CREATE INDEX IF NOT EXISTS agent_account_changes_by_rev
    ON agent_account_changes (person_id, rev) WHERE at_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS agent_account_changes_by_age
    ON agent_account_changes (at_ms) WHERE at_ms IS NOT NULL;
  """

  @doc """
  Finds the agent resources changed by one engine transition. Store appends
  these rows in the same transaction as the engine and the person's log.
  """
  def changes(%Engine{} = old, %Engine{} = next, changed),
    do: log_rows(old, next, changed, changed_sessions(old, next), advisory_changes(old, next))

  @doc false
  # `changes/3` from a keyed commit's touched addresses, carried in `changed`
  # by `ChangeLog.changed_resources_touched/4`: ended or resumed sessions from
  # the touched origin session rows, advisories from the touched advisory
  # entries and receipts. The result equals `changes/3` for every complete
  # touched set.
  def changes_touched(%Engine{} = old, %Engine{} = next, %{touched: grouped} = changed) do
    sessions = touched_sessions(old, next, Map.get(grouped, {:row, :origin_sessions}, []))
    log_rows(old, next, changed, sessions, touched_advisories(old, next, grouped))
  end

  defp log_rows(old, next, changed, sessions, advisories) do
    changed = without_importance_marks(old, next, changed)

    entries =
      for {_, seq} = event <- changed.entries,
          %{key: key, payload: payload} <- [AttentionServer.ParkedChats.event!(next, event)],
          not listener_confirmation_only?(old, event, payload),
          do: {seq, key, payload}

    advisories = advisories ++ item_advisory_rows(old, next, changed, entries)

    messages =
      [
        changed.messages,
        changed.bounce,
        changed.opened,
        sessions,
        Enum.map(advisories, &elem(&1, 0)),
        for({_, key, payload} <- entries, answer_receipt?(next, key, payload), do: key)
      ]
      |> Enum.concat()
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.flat_map(fn key ->
        item_row(next, key, :message, fn -> ChangeLog.item_resource(key) end)
      end)

    entries =
      entries
      |> Enum.flat_map(fn {seq, key, payload} ->
        case entry_position(next, key, seq, payload) do
          nil -> []
          position -> item_row(next, key, :entry, fn -> ChangeLog.entry_resource(position) end)
        end
      end)
      |> Enum.uniq()

    advisory_rows =
      Enum.map(advisories, &elem(&1, 1))
      |> Enum.uniq()
      |> Enum.sort()

    (messages ++ entries ++ advisory_rows)
    |> Enum.group_by(fn {agent, _row} -> agent end, fn {_agent, row} -> row end)
  end

  # A person's Not pressing or Buried mark, and the return timing it holds, is
  # never an agent's news (docs/client-api-v2.md, "Importance feedback").
  defp without_importance_marks(old, next, changed) do
    marked? = fn key ->
      ImportanceFeedback.marked?(old.messages[key]) or ImportanceFeedback.marked?(next.messages[key])
    end

    %{
      changed
      | messages:
          Enum.reject(changed.messages, fn key ->
            marked?.(key) and unmarked(old.messages[key]) === unmarked(next.messages[key])
          end),
        bounce:
          Enum.reject(changed.bounce, fn key ->
            marked?.(key) and
              without_timing(old.bounce_revisions[key]) === without_timing(next.bounce_revisions[key])
          end)
    }
  end

  defp unmarked(record), do: is_map(record) and Map.drop(record, ImportanceFeedback.record_fields())

  defp without_timing(%{current_substantive_revision: sub, revisions: revisions} = state) do
    case revisions[sub] do
      %{selection: %{"decision" => decision}} = revision when decision in ["pending", "disabled"] ->
        %{state | revisions: Map.put(revisions, sub, %{revision | selection: :undecided})}

      _ ->
        state
    end
  end

  defp without_timing(state), do: state

  defp item_advisory_rows(old, next, changed, entries) do
    keys =
      (changed.messages ++ changed.bounce ++ Enum.map(entries, &elem(&1, 1)))
      |> Enum.uniq()
      |> Enum.sort()

    for {person, _, _} = key <- keys,
        %{origin: origin} = record <- [next.messages[key]],
        scope = {person, origin},
        session = Map.get(record, :session_handle),
        before = Map.new(Advisories.for_message(old, scope, key), &{&1["advisory_id"], &1}),
        notice <- Advisories.for_message(next, scope, key),
        id = notice["advisory_id"],
        Map.get(before, id) != notice,
        reduce: [] do
      results ->
        if is_map_key(Map.get(record, "item_advisories", %{}), id) do
          [
            {key, {scope, {:advisory, resource_id({:item_advisory, {key, id}}), session}}}
            | results
          ]
        else
          # The original feed already logs creation and acknowledgment. A
          # terminal or later revision must also publish a same-ID update.
          if before[id] && before[id]["moot"] != notice["moot"],
            do: [
              {key, {scope, {:advisory, resource_id({:advisory, id}), session}}} | results
            ],
            else: results
        end
    end
  end

  # This evidence is person-facing. The agent's Delivered record already exists.
  defp listener_confirmation_only?(old, event, %{"listener_received" => true} = payload) do
    case AttentionServer.ParkedChats.event(old, event) do
      %{payload: prior} -> prior == Map.delete(payload, "listener_received")
      _ -> false
    end
  end

  defp listener_confirmation_only?(_old, _event, _payload), do: false

  defp item_row(engine, {person, _, _} = key, kind, resource) do
    case Map.get(engine.messages, key) do
      %{origin: origin} = record when is_binary(origin) ->
        [{{person, origin}, {kind, resource.(), Map.get(record, :session_handle)}}]

      _ ->
        []
    end
  end

  defp entry_position(_engine, _key, seq, %{"kind" => kind})
       when kind in ~w(discussion reply revision availability retraction result),
       do: seq

  defp entry_position(engine, key, _seq, %{"kind" => kind, "event_id" => id})
       when kind in ~w(receipt delivery_ack acted file_transfer file_use),
       do: RouteBIndex.entry_position(AttentionServer.ParkedChats.index(engine, key), key, id)

  defp entry_position(_engine, _key, _seq, _payload), do: nil

  defp answer_receipt?(engine, {person, _, _} = key, %{"kind" => kind, "event_id" => id})
       when kind in ~w(receipt delivery_ack acted) and is_binary(id) do
    with %{terminal: %{seq: seq, state: "answered"}} <- Map.get(engine.messages, key),
         %{payload: %{"event_id" => ^id}} <- Map.get(engine.events, {person, seq}) do
      true
    else
      _ -> false
    end
  end

  defp answer_receipt?(_engine, _key, _payload), do: false

  defp changed_sessions(old, next) do
    old.origin_sessions
    |> changed_keys(next.origin_sessions)
    |> session_messages(old, next)
  end

  # Like `changed_keys/2`, only sessions present in `next` count.
  defp touched_sessions(old, next, scopes) do
    scopes
    |> Enum.filter(fn scope ->
      case Map.fetch(next.origin_sessions, scope) do
        {:ok, _} = current -> Map.fetch(old.origin_sessions, scope) !== current
        :error -> false
      end
    end)
    |> session_messages(old, next)
  end

  # A session that ends or resumes changes the availability of its messages.
  defp session_messages(scopes, old, next) do
    Enum.flat_map(scopes, fn scope ->
      was_gone = get_in(old.origin_sessions, [scope, :gone]) == true
      gone = get_in(next.origin_sessions, [scope, :gone]) == true

      if was_gone != gone do
        RouteBIndex.session_messages(next.route_b_index, scope)
      else
        []
      end
    end)
  end

  defp advisory_changes(old, next) do
    old.advisory_feeds
    |> changed_keys(next.advisory_feeds)
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      case Map.get(next.advisory_feeds, key) do
        %{high: high, entries: entries, receipts: receipts} ->
          previous = Map.get(old.advisory_feeds, key, %{high: 0, receipts: MapSet.new()})

          created =
            for seq <- (previous.high + 1)..high//1,
                %{"advisory_id" => id} <- [Map.get(entries, seq)],
                do: id

          acknowledged = receipts |> MapSet.difference(previous.receipts) |> Enum.sort()

          advisory_rows(next, key, entries, created ++ acknowledged)

        nil ->
          []
      end
    end)
  end

  # Advisory scopes in key order, as `advisory_changes/2`. An advisory is
  # created by a touched entry past the previous high and acknowledged by a
  # touched receipt that is new; every changed entry and receipt is touched,
  # which untouched_change/3 checks in the tests.
  defp touched_advisories(old, next, grouped) do
    for({{:advisory, scope}, parts} <- grouped, do: {scope, parts})
    |> Enum.sort()
    |> Enum.flat_map(fn {key, parts} ->
      case Map.get(next.advisory_feeds, key) do
        %{high: high, entries: entries, receipts: receipts} ->
          previous = Map.get(old.advisory_feeds, key, %{receipts: MapSet.new()})
          # A repair's old state can hold a feed without its high.
          previous_high = Map.get(previous, :high, 0)

          created =
            for {:entry, seq} <- Enum.sort(parts),
                is_integer(seq) and seq > previous_high and seq <= high,
                %{"advisory_id" => id} <- [Map.get(entries, seq)],
                do: id

          acknowledged =
            for {:receipt, id} <- parts,
                MapSet.member?(receipts, id),
                not MapSet.member?(previous.receipts, id),
                do: id

          advisory_rows(next, key, entries, created ++ Enum.sort(acknowledged))

        nil ->
          []
      end
    end)
  end

  defp advisory_rows(next, {person, agent, session} = key, entries, ids) do
    for id <- Enum.uniq(ids),
        seq = Map.fetch!(next.advisory_id_index, {key, id}),
        %{"sender_id" => sender, "message_id" => message_id} <- [Map.fetch!(entries, seq)],
        do:
          {{person, sender, message_id},
           {{person, agent}, {:advisory, resource_id({:advisory, id}), session}}}
  end

  defp changed_keys(old, next) when old === next, do: []

  defp changed_keys(old, next) do
    for {key, value} <- next, Map.fetch(old, key) !== {:ok, value}, do: key
  end

  @doc "Enables the log at startup, seeding only agents with retained messages."
  def enable(db, engine, version) do
    with :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE"),
         :ok <- enable_in_transaction(db, engine, version),
         :ok <- Sqlite3.execute(db, "COMMIT") do
      :ok
    else
      error ->
        _ = Sqlite3.execute(db, "ROLLBACK")
        error
    end
  end

  @doc false
  def enable_in_transaction(db, engine, version) do
    with :ok <- Sqlite3.execute(db, @schema),
         :ok <- reconcile(db, engine, version),
         :ok <- reconcile_account(db, version) do
      # An account log starts after the connections' logs it joins. Its first
      # position is 1, so a baseline taken before any new change has a
      # position to stamp on what it serves.
      run(
        db,
        """
        INSERT OR IGNORE INTO agent_account_log_meta
        SELECT DISTINCT person_id, 1, 1 FROM agent_change_log_meta
        """,
        []
      )
    end
  end

  defp reconcile(db, engine, version) do
    case one(db, "SELECT store_version FROM agent_change_log_state WHERE id = 1", []) do
      {:ok, [^version]} ->
        :ok

      {:ok, nil} ->
        with :ok <- seed(db, engine) do
          run(db, "INSERT INTO agent_change_log_state VALUES (1, ?)", [version])
        end

      {:ok, [_stale]} ->
        # Commits made while the log was off (before Server 0.2.0) did not
        # append rows. Invalidate existing cursors and give agents first seen
        # meanwhile a baseline.
        with :ok <-
               run(
                 db,
                 "UPDATE agent_change_log_meta SET head = head + 1, floor = head + 1, seed_rev = head + 1",
                 []
               ),
             :ok <- run(db, "DELETE FROM agent_changes", []),
             :ok <- run(db, "DELETE FROM agent_item_advisory_changes", []),
             :ok <-
               run(db, "UPDATE agent_account_log_meta SET head = head + 1, floor = head + 1", []),
             :ok <- run(db, "DELETE FROM agent_account_changes", []),
             :ok <- seed(db, engine) do
          run(db, "UPDATE agent_change_log_state SET store_version = ? WHERE id = 1", [version])
        end

      error ->
        error
    end
  end

  # Commits made by a Server without the account log (a rollback) are missing
  # from it. Advance every account position past them so declared readers
  # take a new baseline instead of resuming over the gap.
  defp reconcile_account(db, version) do
    case one(db, "SELECT store_version FROM agent_account_log_state WHERE id = 1", []) do
      {:ok, [^version]} ->
        :ok

      {:ok, nil} ->
        run(db, "INSERT INTO agent_account_log_state VALUES (1, ?)", [version])

      {:ok, [_stale]} ->
        with :ok <-
               run(db, "UPDATE agent_account_log_meta SET head = head + 1, floor = head + 1", []),
             :ok <- run(db, "DELETE FROM agent_account_changes", []) do
          run(db, "UPDATE agent_account_log_state SET store_version = ? WHERE id = 1", [version])
        end

      error ->
        error
    end
  end

  defp seed(db, engine) do
    engine.messages
    |> Enum.reduce(MapSet.new(), fn
      {{person, _, _}, %{origin: agent}}, agents when is_binary(agent) ->
        MapSet.put(agents, {person, agent})

      _, agents ->
        agents
    end)
    |> Enum.reduce_while(:ok, fn {person, agent}, :ok ->
      case run(db, "INSERT OR IGNORE INTO agent_change_log_meta VALUES (?, ?, 1, 1, 1)", [
             person,
             agent
           ]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  def append_shared_message(log, {person, key}, id, session) do
    row = {:shared_message, resource_id({:shared_message, id}), session}
    update_in(log.agent_pending, &Map.update(&1, {person, key}, [row], fn rows -> rows ++ [row] end))
  end

  @doc false
  def append_shared_entry(log, {person, key}, entry_id, session) do
    row = {:shared_entry, resource_id({:shared_entry, entry_id}), session}
    update_in(log.agent_pending, &Map.update(&1, {person, key}, [row], fn rows -> rows ++ [row] end))
  end

  @doc false
  def append_shared_seen(log, scope, id, session) do
    row = {:shared_seen, resource_id({:shared_seen, id}), session}
    update_in(log.agent_pending, &Map.update(&1, scope, [row], fn rows -> rows ++ [row] end))
  end

  @doc false
  def append_shared_answer(log, scope, id, session) do
    row = {:shared_answer, resource_id({:shared_answer, id}), session}
    update_in(log.agent_pending, &Map.update(&1, scope, [row], fn rows -> rows ++ [row] end))
  end

  @doc false
  def append_shared_advisory(log, scope, message_id, advisory_id, session) do
    row = {:shared_advisory, resource_id({:shared_advisory, {message_id, advisory_id}}), session}
    update_in(log.agent_pending, &Map.update(&1, scope, [row], fn rows -> rows ++ [row] end))
  end

  @doc "Appends the pending changes inside the store's snapshot transaction."
  def append(db, pending, version) do
    now = AttentionServer.Clock.now_ms()

    result =
      Enum.reduce_while(pending, {:ok, %{}}, fn {{person, agent} = scope, rows}, {:ok, heads} ->
        case append_agent(db, scope, rows, now) do
          {:ok, head} -> {:cont, {:ok, Map.put(heads, {:agent, person, agent}, head)}}
          error -> {:halt, error}
        end
      end)

    with {:ok, heads} <- result,
         {:ok, heads} <- append_accounts(db, pending, heads, now),
         :ok <-
           run(db, "UPDATE agent_account_log_state SET store_version = ? WHERE id = 1", [version]),
         :ok <-
           run(db, "UPDATE agent_change_log_state SET store_version = ? WHERE id = 1", [version]),
         {:ok, 1} <- Sqlite3.changes(db) do
      {:ok, heads}
    else
      {:ok, 0} -> {:error, :change_log_unavailable}
      error -> error
    end
  end

  defp append_agent(db, {person, agent} = scope, rows, now) do
    with {:ok, {head, _, _}} <- meta(db, scope),
         {:ok, head} <- write_rows(db, scope, rows, head, now),
         :ok <-
           run(
             db,
             """
             INSERT INTO agent_change_log_meta VALUES (?, ?, ?, 0, 0)
             ON CONFLICT (person_id, agent_key) DO UPDATE SET head = excluded.head
             """,
             [person, agent, head]
           ) do
      {:ok, head}
    end
  end

  defp write_rows(db, {person, agent}, rows, head, now) do
    Enum.reduce_while(rows, {:ok, head}, fn {_kind, resource_id, session}, {:ok, previous} ->
      rev = previous + 1

      table =
        if String.starts_with?(resource_id, "item-advisory:"),
          do: "agent_item_advisory_changes",
          else: "agent_changes"

      case run(
             db,
             """
             INSERT INTO #{table} VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT (person_id, agent_key, resource_id) DO UPDATE SET
               rev = excluded.rev, session = excluded.session, at_ms = excluded.at_ms
             """,
             [person, agent, resource_id, rev, session, now]
           ) do
        :ok -> {:cont, {:ok, rev}}
        error -> {:halt, error}
      end
    end)
  end

  defp append_accounts(db, pending, heads, now) do
    pending
    |> Enum.flat_map(fn {{person, agent}, rows} ->
      for {_kind, "" <> resource_id, session} <- rows,
          do: {person, agent, resource_id, session}
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, heads}, fn {person, rows}, {:ok, heads} ->
      with {:ok, {head, _floor}} <- account_meta(db, person),
           {:ok, head} <- write_account_rows(db, rows, head, now),
           :ok <-
             run(
               db,
               """
               INSERT INTO agent_account_log_meta VALUES (?, ?, 0)
               ON CONFLICT (person_id) DO UPDATE SET head = excluded.head
               """,
               [person, head]
             ) do
        {:cont, {:ok, Map.put(heads, {:agent_account, person}, head)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp write_account_rows(db, rows, head, now) do
    Enum.reduce_while(rows, {:ok, head}, fn {person, agent, resource_id, session}, {:ok, previous} ->
      rev = previous + 1

      case run(
             db,
             """
             INSERT INTO agent_account_changes VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT (person_id, resource_id) DO UPDATE SET
               rev = excluded.rev, agent_key = excluded.agent_key,
               session = excluded.session, at_ms = excluded.at_ms
             """,
             [person, resource_id, rev, agent, session, now]
           ) do
        :ok -> {:cont, {:ok, rev}}
        error -> {:halt, error}
      end
    end)
  end

  defp account_meta(db, person) do
    case one(db, "SELECT head, floor FROM agent_account_log_meta WHERE person_id = ?", [person]) do
      {:ok, [head, floor]} -> {:ok, {head, floor}}
      {:ok, nil} -> {:ok, {0, 0}}
      error -> error
    end
  end

  @doc "Account positions of the person's shared resources, by resource id."
  def account_shared_revs(%Store{change_log: true, db: db}, person) do
    with {:ok, rows} <-
           all(
             db,
             "SELECT resource_id, rev FROM agent_account_changes WHERE person_id = ? AND resource_id LIKE 'shared-%'",
             [person]
           ) do
      {:ok, Map.new(rows, fn [id, rev] -> {id, rev} end)}
    end
  end

  def account_shared_revs(%Store{}, _person), do: {:error, :disabled}

  @doc false
  def shared_resource_id(resource), do: resource_id(resource)

  @doc "The account-wide position across every connection of the person."
  def account_head(%Store{change_log: true, db: db}, person) do
    with {:ok, {head, _}} <- account_meta(db, person), do: {:ok, head}
  end

  def account_head(%Store{}, _person), do: {:error, :disabled}

  @doc """
  Reads one page of the account log. `keep` selects rows; the scan moves past
  rows it does not keep, so a filtered page can end later than its last row.
  Each row carries its connection (`agent`) and that connection's own `rev`
  for the resource (`agent_rev`), which the resource projections use.
  """
  def read_account(%Store{change_log: true, db: db}, person, after_rev, limit, session, keep) do
    with {:ok, {head, floor}} <- account_meta(db, person),
         true <- after_rev >= floor and after_rev <= head do
      scan_account(db, person, after_rev, limit, session, keep, head, [])
    else
      false -> {:error, :cursor_expired}
      error -> error
    end
  end

  def read_account(%Store{}, _person, _after, _limit, _session, _keep), do: {:error, :disabled}

  defp scan_account(db, person, after_rev, limit, session, keep, head, kept) do
    with {:ok, rows} <- account_page(db, person, after_rev, limit, session) do
      rows =
        Enum.map(rows, fn [rev, id, agent, row_session, agent_rev] ->
          {kind, _} = resource = decode_resource(person, id)

          %{rev: agent_rev, account_rev: rev, kind: kind, resource: resource,
            session: row_session, agent: agent}
        end)

      kept = kept ++ Enum.filter(rows, keep)

      cond do
        length(kept) >= limit ->
          {page, rest} = Enum.split(kept, limit)
          more = rest != [] or List.last(page).account_rev < head
          {:ok, page, more, if(more, do: List.last(page).account_rev, else: head)}

        length(rows) < limit ->
          {:ok, kept, false, head}

        true ->
          scan_account(db, person, List.last(rows).account_rev, limit, session, keep, head, kept)
      end
    end
  end

  defp account_page(db, person, after_rev, limit, session) do
    {session_filter, params} =
      case session do
        nil -> {"", [person, after_rev]}
        _ -> {"AND a.session = ?", [person, after_rev, session]}
      end

    all(
      db,
      """
      SELECT a.rev, a.resource_id, a.agent_key, a.session, COALESCE(c.rev, i.rev)
      FROM agent_account_changes a
      LEFT JOIN agent_changes c
        ON c.person_id = a.person_id AND c.agent_key = a.agent_key AND c.resource_id = a.resource_id
      LEFT JOIN agent_item_advisory_changes i
        ON i.person_id = a.person_id AND i.agent_key = a.agent_key AND i.resource_id = a.resource_id
      WHERE a.person_id = ? AND a.rev > ? AND a.at_ms IS NOT NULL #{session_filter}
      ORDER BY a.rev LIMIT ?
      """,
      params ++ [limit]
    )
  end

  defp meta(db, {person, agent}) do
    case one(
           db,
           "SELECT head, floor, seed_rev FROM agent_change_log_meta WHERE person_id = ? AND agent_key = ?",
           [person, agent]
         ) do
      {:ok, [head, floor, seed_rev]} -> {:ok, {head, floor, seed_rev}}
      {:ok, nil} -> {:ok, {0, 0, 0}}
      error -> error
    end
  end

  @doc "The agent-wide position, independent of the person's position."
  def head(%Store{change_log: true, db: db}, scope) do
    with {:ok, {head, _, _}} <- meta(db, scope), do: {:ok, head}
  end

  def head(%Store{}, _scope), do: {:error, :disabled}

  @doc "The current rev of a resource already authorized by the caller."
  def rev(%Store{change_log: true, db: db}, {person, agent} = scope, resource) do
    case one(
           db,
           "SELECT rev FROM agent_changes WHERE person_id = ? AND agent_key = ? AND resource_id = ?",
           [person, agent, resource_id(resource)]
         ) do
      {:ok, [rev]} ->
        {:ok, rev}

      {:ok, nil} ->
        case meta(db, scope) do
          {:ok, {_, _, seed_rev}} when seed_rev > 0 -> {:ok, seed_rev}
          {:ok, _} -> {:error, :not_found}
          error -> error
        end

      error ->
        error
    end
  end

  def rev(%Store{}, _scope, _resource), do: {:error, :disabled}

  @doc "Reads one bounded page, advancing across sessions even when no row matches."
  def read(store, scope, after_rev, limit, session, shared? \\ false)

  def read(%Store{change_log: true, db: db}, {person, agent} = scope, after_rev, limit, session, shared?) do
    with {:ok, {head, floor, _}} <- meta(db, scope),
         true <- after_rev >= floor and after_rev <= head,
         {:ok, rows} <- page(db, person, agent, after_rev, limit + 1, session, shared?) do
      {page, rest} = Enum.split(rows, limit)

      changes =
        Enum.map(page, fn [rev, id, row_session] ->
          {kind, _} = resource = decode_resource(person, id)
          %{rev: rev, kind: kind, resource: resource, session: row_session}
        end)

      more = rest != []
      position = if more, do: List.last(changes).rev, else: head
      {:ok, changes, more, position}
    else
      false -> {:error, :cursor_expired}
      error -> error
    end
  end

  def read(%Store{}, _scope, _after, _limit, _session, _shared?), do: {:error, :disabled}

  defp page(db, person, agent, after_rev, limit, session, shared?) do
    {session_filter, params} =
      case session do
        nil -> {"", [person, agent, after_rev]}
        _ -> {"AND session = ?", [person, agent, after_rev, session]}
      end

    feature_filter = if shared?, do: "", else: "AND resource_id NOT LIKE 'shared-%'"

    all(
      db,
      """
      SELECT rev, resource_id, session FROM agent_changes
      WHERE person_id = ? AND agent_key = ? AND rev > ? AND at_ms IS NOT NULL #{session_filter} #{feature_filter}
      UNION ALL
      SELECT rev, resource_id, session FROM agent_item_advisory_changes
      WHERE person_id = ? AND agent_key = ? AND rev > ? AND at_ms IS NOT NULL #{session_filter}
      ORDER BY rev LIMIT ?
      """,
      params ++ params ++ [limit]
    )
  end

  defp resource_id({:shared_answer, id}), do: "shared-answer:" <> id
  defp resource_id({:shared_advisory, {id, advisory}}), do: "shared-advisory:" <> id <> ":" <> advisory
  defp resource_id({:shared_seen, id}), do: "shared-seen:" <> id
  defp resource_id({:shared_entry, id}), do: "shared-entry:" <> id
  defp resource_id({:shared_message, id}), do: "shared-message:" <> id
  defp resource_id({:message, key}), do: ChangeLog.item_resource(key)
  defp resource_id({:entry, seq}), do: ChangeLog.entry_resource(seq)
  defp resource_id({:advisory, id}), do: "advisory:" <> id

  defp resource_id({:item_advisory, {key, id}}),
    do: item_advisory_resource(key, id)

  @doc false
  def item_advisory_resource(key, id),
    do: "item-advisory:" <> id <> ":" <> ChangeLog.item_resource(key)

  defp decode_resource(_person, "shared-answer:" <> id), do: {:shared_answer, id}
  defp decode_resource(_person, "shared-advisory:" <> encoded) do
    case String.split(encoded, ":", parts: 2) do
      [id, advisory] -> {:shared_advisory, {id, advisory}}
      _ -> :invalid
    end
  end

  defp decode_resource(_person, "shared-seen:" <> id), do: {:shared_seen, id}
  defp decode_resource(_person, "shared-entry:" <> id), do: {:shared_entry, id}
  defp decode_resource(_person, "shared-message:" <> id), do: {:shared_message, id}

  defp decode_resource(_person, "advisory:" <> id), do: {:advisory, id}

  defp decode_resource(person, "item-advisory:" <> encoded) do
    [id, item] = String.split(encoded, ":", parts: 2)
    {:message, key} = decode_resource(person, item)
    {:advisory, {key, id}}
  end

  defp decode_resource(person, resource_id) do
    case ChangeLog.decode_resource(resource_id) do
      {:item, {sender, id}} -> {:message, {person, sender, id}}
      {:entry, seq} -> {:entry, seq}
    end
  end

  @doc """
  Advances each affected agent's floor inside the change log's prune
  transaction. Retired rows retain just their resource revision, which reads
  still need in order to stamp snapshots.
  """
  def prune(db, before_ms) do
    with :ok <- prune_table(db, "agent_changes", before_ms),
         :ok <- prune_table(db, "agent_item_advisory_changes", before_ms) do
      prune_account(db, before_ms)
    end
  end

  defp prune_account(db, before_ms) do
    with {:ok, floors} <-
           all(
             db,
             "SELECT person_id, MAX(rev) FROM agent_account_changes WHERE at_ms < ? GROUP BY person_id",
             [before_ms]
           ),
         :ok <-
           Enum.reduce_while(floors, :ok, fn [person, rev], :ok ->
             case run(db, "UPDATE agent_account_log_meta SET floor = MAX(floor, ?) WHERE person_id = ?", [rev, person]) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end) do
      run(db, "UPDATE agent_account_changes SET at_ms = NULL, session = NULL WHERE at_ms < ?", [before_ms])
    end
  end

  defp prune_table(db, table, before_ms) do
    with {:ok, floors} <-
           all(
             db,
             """
             SELECT person_id, agent_key, MAX(rev) FROM #{table}
             WHERE at_ms < ? GROUP BY person_id, agent_key
             """,
             [before_ms]
           ),
         :ok <- raise_floors(db, floors) do
      run(db, "UPDATE #{table} SET at_ms = NULL, session = NULL WHERE at_ms < ?", [before_ms])
    end
  end

  defp raise_floors(db, floors) do
    Enum.reduce_while(floors, :ok, fn [person, agent, rev], :ok ->
      case run(
             db,
             "UPDATE agent_change_log_meta SET floor = MAX(floor, ?) WHERE person_id = ? AND agent_key = ?",
             [rev, person, agent]
           ) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
