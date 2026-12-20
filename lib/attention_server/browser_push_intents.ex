defmodule AttentionServer.BrowserPush.Intents do
  @moduledoc false
  alias AttentionServer.{
    BrowserAuth,
    BrowserPush,
    BounceDecision,
    Engine,
    Message,
    SharedAnswers,
    SharedMessages,
    SharedPush
  }

  alias AttentionServer.ClientAPI.{Reads, Resources}
  alias AttentionServer.Store.RecordTable

  # Push services accept a 4096-byte request body; aes128gcm adds 103 bytes
  # to the payload.
  @max_payload_bytes 3993

  def initialize(db) do
    Exqlite.Sqlite3.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_browser_push_intents (
      id TEXT PRIMARY KEY NOT NULL, person_id TEXT NOT NULL, item_id TEXT NOT NULL,
      UNIQUE(person_id, item_id)
    );
    CREATE TABLE IF NOT EXISTS harklight_browser_push_deliveries (
      intent_id TEXT NOT NULL, subscription_id TEXT NOT NULL, attempted INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(intent_id, subscription_id)
    );
    """)
  end

  # Called before the existing store transaction; only new recipient items qualify.
  def prepare(%{browser_push: false}, _next, _touched), do: []

  def prepare(store, next, touched) do
    Enum.flat_map(touched, fn
      {:row, :messages, {person, _, _} = key} ->
        if not Map.has_key?(store.engine.messages, key) and
             actionable?(next, person, Resources.item_id(next.messages[key])) and
             Engine.alerts?(next, person, next.messages[key]),
           do: [{person, Resources.item_id(next.messages[key])}],
           else: []

      {:row, :shared_recipients, {id, person} = key} ->
        case {store.engine.shared_recipients[key], next.shared_recipients[key],
              next.shared_messages[id]} do
          {nil, %{item_id: item}, %{message: message}} ->
            if actionable?(next, person, item) and
                 (Engine.alert_choice(next, person) == "all" or
                    Message.request_for_alert?(message) or
                    Message.effective_urgency(message) in ["high", "now"]),
               do: [{person, item}],
               else: []

          _ ->
            []
        end

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  def prepare_snapshot(%{browser_push: false}, _next), do: []

  def prepare_snapshot(store, next) do
    touched =
      MapSet.new(
        Enum.map(Map.keys(next.messages), &{:row, :messages, &1}) ++
          Enum.map(Map.keys(next.shared_recipients), &{:row, :shared_recipients, &1})
      )

    prepare(store, next, touched)
  end

  def write(db, candidates) do
    Enum.reduce_while(candidates, :ok, fn {person, item}, :ok ->
      id = BrowserAuth.new_secret()

      result =
        with :ok <-
               RecordTable.run(
                 db,
                 "INSERT OR IGNORE INTO harklight_browser_push_intents SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM harklight_browser_push_bindings WHERE person_id = ?)",
                 [id, person, item, person]
               ),
             :ok <-
               RecordTable.run(
                 db,
                 "INSERT OR IGNORE INTO harklight_browser_push_deliveries SELECT ?, subscription_id, 0 FROM harklight_browser_push_bindings WHERE person_id = ? AND EXISTS (SELECT 1 FROM harklight_browser_push_intents WHERE id = ?)",
                 [id, person, id]
               ),
             do: :ok

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def actionable?(engine, person, item) do
    not Engine.delivery_stopped?(engine, person) and item_actionable?(engine, person, item)
  end

  defp item_actionable?(engine, person, "shared_" <> _ = item) do
    with {:ok, record, recipient} <- SharedMessages.recipient_message(engine, person, item),
         true <- Message.request_for_alert?(record.message),
         true <- SharedPush.deliverable?(engine, person, %{groups: true}, record.id) do
      not AttentionServer.SharedReminders.bounced?(recipient) and
        SharedAnswers.available?(engine, record, recipient, person)
    else
      _ -> false
    end
  end

  defp item_actionable?(engine, person, item) do
    with {:ok, key} <- Resources.person_item_key(engine, person, item),
         %{terminal: nil, message: message} = record <- engine.messages[key] do
      BounceDecision.person_visible?(record) and not Map.has_key?(record, "full_bounced_at_ms") and
        Message.request_for_alert?(message)
    else
      _ -> false
    end
  end

  def resolve(state, principal, id) do
    with {:ok, [[item]]} <-
           RecordTable.select(
             state.store.db,
             "SELECT item_id FROM harklight_browser_push_intents WHERE id = ? AND person_id = ?",
             [id, principal.person]
           ),
         true <- actionable?(state.store.engine, principal.person, item),
         :ok <- authorize_item(state, principal, item) do
      {:ok, %{"item_id" => item}}
    else
      {:error, :not_found} = error -> error
      {:error, _} -> {:error, :storage_unavailable}
      _ -> {:error, :not_found}
    end
  end

  defp authorize_item(state, principal, "shared_" <> _ = item) do
    capability = %{shared?: true, groups?: state.groups}

    case AttentionServer.ClientAPI.SharedReads.handle_call(
           {principal, :person, :summary, item, capability},
           nil,
           state
         ) do
      {:reply, {:ok, _}, _} ->
        :ok

      {:reply, {:error, reason}, _}
      when reason in [
             :not_found,
             "not_found",
             :unauthorized,
             "unauthorized",
             :forbidden,
             "forbidden",
             :unsupported,
             "unsupported"
           ] ->
        {:error, :not_found}

      {:reply, {:error, _}, _} ->
        {:error, :storage_unavailable}

      _ ->
        {:error, :not_found}
    end
  end

  defp authorize_item(state, principal, item) do
    case Reads.handle_call({:item, principal, item}, nil, state) do
      {:reply, {:ok, _}, _} ->
        :ok

      {:reply, {:error, reason}, _}
      when reason in [
             :not_found,
             "not_found",
             :unauthorized,
             "unauthorized",
             :forbidden,
             "forbidden",
             :unsupported,
             "unsupported"
           ] ->
        {:error, :not_found}

      {:reply, {:error, _}, _} ->
        {:error, :storage_unavailable}

      _ ->
        {:error, :not_found}
    end
  end

  def next(store) do
    with {:ok, rows} <-
           RecordTable.select(store.db, """
           SELECT d.intent_id, b.subscription_id, b.session_hash, b.person_id, b.subscription
           FROM harklight_browser_push_deliveries d
           JOIN harklight_browser_push_bindings b ON b.subscription_id = d.subscription_id
           WHERE d.attempted = 0 LIMIT 1
           """) do
      case rows do
        [[intent, binding, hash, person, subscription]] ->
          {:ok,
           %{
             intent: intent,
             binding: binding,
             session: hash,
             person: person,
             subscription: subscription
           }}

        [] ->
          {:ok, nil}
      end
    end
  end

  # Executed in the Relay immediately before the transport call. Never borrow
  # native device attempt state, focus or coalescing timers.
  def dispatch(state, claim) do
    db = state.store.db
    binding = claim.binding

    with {:ok, [[^binding]]} <-
           RecordTable.select(
             db,
             "SELECT b.subscription_id FROM harklight_browser_push_bindings b JOIN harklight_browser_push_deliveries d ON d.subscription_id = b.subscription_id WHERE b.session_hash = ? AND b.person_id = ? AND b.subscription_id = ? AND d.intent_id = ? AND d.attempted = 0",
             [{:blob, claim.session}, claim.person, claim.binding, claim.intent]
           ),
         {:ok, session} <- BrowserAuth.session(db, claim.session),
         principal = %{
           kind: :browser,
           person: session.person,
           key: session.key,
           owner_revision: session.revision,
           session_id: claim.session
         },
         :ok <- BrowserPush.live_session(state.store, principal),
         {:ok, %{"item_id" => item}} <- resolve(state, principal, claim.intent),
         :ok <- mark_attempt(db, claim),
         {:ok, subscription} <- AttentionServer.JSON.decode_line(claim.subscription <> "\n") do
      {:ok, subscription, payload(state.store.engine, session.person, item, claim.intent)}
    else
      {:error, :storage_unavailable} = error ->
        error

      _ ->
        case mark_attempt(db, claim) do
          :ok -> :skip
          error -> error
        end
    end
  end

  # Without its text, or when the text would not fit, the push still goes,
  # carrying only the intent and the account it is for.
  defp payload(engine, person, item, intent) do
    bare = %{"intent_id" => intent, "person_id" => person}
    full = Map.merge(Engine.notification_text(engine, person, item), bare)

    if byte_size(AttentionServer.JSON.encode!(full)) <= @max_payload_bytes,
      do: full,
      else: bare
  rescue
    _ -> %{"intent_id" => intent, "person_id" => person}
  end

  # An attempted delivery is deleted rather than kept, so next/1 only ever
  # scans deliveries still waiting to be sent.
  defp mark_attempt(db, claim),
    do:
      RecordTable.run(
        db,
        "DELETE FROM harklight_browser_push_deliveries WHERE intent_id = ? AND subscription_id = ?",
        [claim.intent, claim.binding]
      )
end
