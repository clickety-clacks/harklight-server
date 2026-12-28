defmodule AttentionServer.ConnectorGrants do
  @moduledoc false

  alias AttentionServer.{Engine, Message}
  alias AttentionServer.ClientAPI.Resources

  @origin_prefix "hosted-connector:"
  @message_fields ~w(mementos title created_at body alarm message_type answer_ui callback open progress
                     urgency kind thread ask default expires_at display_name)
  @default_limit 50
  @max_limit 100

  def valid_record?(
        engine,
        id,
        %{account_ref: account, person: person, revoked: revoked} = record
      ) do
    label = Map.get(record, :label)

    map_size(Map.delete(record, :label)) == 3 and
      (is_nil(label) or (is_binary(label) and label != "")) and
      Message.uuid_v4?(id) and is_binary(account) and
      is_boolean(revoked) and is_binary(person) and
      match?(%{person: ^person}, Map.get(engine.hosted_accounts, account)) and
      Map.has_key?(engine.persons, person)
  end

  def valid_record?(_, _, _), do: false

  def historical_origin?(engine, person, @origin_prefix <> id) do
    match?(%{person: ^person}, Map.get(engine.connector_grants, id))
  end

  def historical_origin?(_, _, _), do: false

  def historical_item?(engine, person, @origin_prefix <> id = origin, sender) do
    historical_origin?(engine, person, origin) and sender == sender_id(id)
  end

  def historical_item?(_, _, _, _), do: false

  defp origin(id), do: @origin_prefix <> id

  @connection_marker "connector_grant"
  @agent_marker "agent_connection"
  @unnamed_connection "Connector"

  @doc """
  The device key of a grant's agent connection. It is derived from the grant
  id, so no certificate can present it on the device listener; only the Hosted
  loopback listener reaches it, through `Harklight-Connector-Grant`.
  """
  def connection_key(id),
    do: Base.encode16(:crypto.hash(:sha256, "harklight-connector-connection/" <> id), case: :lower)

  @doc "The grant id a device row's connection serves, or nil."
  def connection_grant(%{@connection_marker => id}) when is_binary(id), do: id
  def connection_grant(_device), do: nil

  @doc """
  Creates or renames the grant's agent connection. The markers are string keys
  so the stored device term holds no atom an older Server lacks.
  """
  def ensure_connection(engine, id, now) do
    %{person: person} = grant = Map.fetch!(engine.connector_grants, id)
    key = connection_key(id)
    label = Map.get(grant, :label) || @unnamed_connection

    case Map.get(engine.devices, key) do
      nil ->
        with {:ok, engine} <- Engine.setup_device(engine, person, key) do
          device =
            engine.devices
            |> Map.fetch!(key)
            |> Map.merge(%{:label => label, :enrolled_at => now, @agent_marker => true, @connection_marker => id})

          {:ok, Engine.put_row(engine, :devices, key, device)}
        end

      %{person: ^person, revoked: false, label: ^label} ->
        {:ok, engine}

      %{person: ^person, revoked: false} = device ->
        {:ok, Engine.put_row(engine, :devices, key, %{device | label: label})}

      %{revoked: true} ->
        {:error, :grant_revoked}

      _ ->
        {:error, :grant_conflict}
    end
  end

  defp sender_id(id) do
    "app:harklight/connector/" <> Base.url_encode64(:crypto.hash(:sha256, id), padding: false)
  end

  # Label is the connector's friendly name, shown as its `via` label. It never
  # takes part in the binding comparison; a replay with another label updates it.
  def transition(
        engine,
        :provision,
        nil,
        %{"account_ref" => account, "grant_id" => id} = body,
        now
      )
      when map_size(body) in [2, 3] and is_binary(account) do
    with true <- (map_size(body) == 2 or is_binary(body["label"])) || {:error, :invalid_request},
         true <- Message.uuid_v4?(id) || {:error, :invalid_request},
         %{person: person} <- Map.get(engine.hosted_accounts, account) do
      result = {:ok, %{"grant_id" => id}}
      label = AttentionServer.Via.normalize_label(body["label"])

      # A refused connection leaves the grant untouched too.
      provisioned = fn next ->
        case ensure_connection(next, id, now) do
          {:ok, next} -> {next, result}
          {:error, _} = error -> {engine, error}
        end
      end

      case Map.get(engine.connector_grants, id) do
        nil ->
          grant = put_label(%{account_ref: account, person: person, revoked: false}, label)
          provisioned.(Engine.put_row(engine, :connector_grants, id, grant))

        %{account_ref: ^account, person: ^person, revoked: false} = grant ->
          updated = put_label(grant, label)

          if updated == grant,
            do: provisioned.(engine),
            else: provisioned.(Engine.put_row(engine, :connector_grants, id, updated))

        %{account_ref: ^account, revoked: true} ->
          {engine, {:error, :grant_revoked}}

        _ ->
          {engine, {:error, :grant_conflict}}
      end
    else
      nil -> {engine, {:error, :not_found}}
      error -> {engine, error}
    end
  end

  def transition(engine, :provision, _, _, _), do: {engine, {:error, :invalid_request}}

  def transition(engine, operation, id, body, now) do
    with true <- Message.uuid_v4?(id) || {:error, :invalid_request} do
      grant = Map.get(engine.connector_grants, id)

      case {operation, grant} do
        {:revoke, %{revoked: false}} ->
          {Engine.put_row(engine, :connector_grants, id, %{grant | revoked: true}), :ok}

        {:revoke, %{revoked: true}} ->
          {engine, :ok}

        {_, %{revoked: false, person: person}} ->
          if valid_record?(engine, id, grant) do
            operate(engine, operation, {person, origin(id), sender_id(id)}, body, now)
          else
            {engine, {:error, :not_found}}
          end

        _ ->
          {engine, {:error, :not_found}}
      end
    else
      error -> {engine, error}
    end
  end

  defp put_label(grant, nil), do: Map.delete(grant, :label)
  defp put_label(grant, label), do: Map.put(grant, :label, label)

  defp operate(
         engine,
         :send,
         {person, origin, sender} = scope,
         %{"op_id" => op, "message" => message} = body,
         now
       )
       when map_size(body) == 2 and is_map(message) and not is_struct(message) do
    if Message.uuid?(op) and Enum.all?(Map.keys(message), &(&1 in @message_fields)) and
         (not Map.has_key?(message, "alarm") or is_boolean(message["alarm"])) do
      conversation = conversation_id(origin, op)
      message = Map.merge(message, %{"sender_id" => sender, "message_id" => conversation})

      frame = %{
        "type" => "forward",
        "op_id" => op,
        "message" => message,
        "session_handle" => conversation
      }

      case Map.get(engine.messages, {person, sender, conversation}) do
        %{origin: other} when other != origin ->
          {engine, {:error, :operation_conflict}}

        _ ->
          case Engine.request_connector_command(engine, scope, frame, now) do
            {next, {:ok, _}} ->
              record = Map.fetch!(next.messages, {person, sender, conversation})

              {next,
               {:ok, %{"conversation" => conversation, "item_id" => Resources.item_id(record)}}}

            {next, error} ->
              {next, command_error(error)}
          end
      end
    else
      {engine, {:error, :invalid_request}}
    end
  end

  defp operate(engine, :updates, {person, _, _} = scope, %{"conversation" => conversation} = body, _now) do
    limit = Map.get(body, "limit", @default_limit)

    with true <- Enum.all?(Map.keys(body), &(&1 in ~w(conversation after limit))),
         true <- is_integer(limit) and limit > 0 and limit <= @max_limit,
         {:ok, record} <- owned_item(engine, scope, conversation),
         feed = item_feed(engine, scope, conversation),
         {:ok, after_seq} <- position(feed, scope, conversation, Map.fetch(body, "after")),
         true <- not Engine.delivery_stopped?(engine, person) || {:error, :account_paused} do
      {engine, {:page, feed, scope, conversation, Resources.item_id(record), after_seq, limit}}
    else
      false -> {engine, {:error, :invalid_request}}
      error -> {engine, error}
    end
  end

  defp operate(
         engine,
         :reply,
         {_person, _origin, sender} = scope,
         %{
           "conversation" => conversation,
           "item_id" => item_id,
           "in_reply_to" => target,
           "text" => text,
           "op_id" => op
         } = body,
         now
       )
       when map_size(body) == 5 and is_binary(text) do
    with true <- (Message.uuid?(op) and String.trim(text) != "") || {:error, :invalid_request},
         {:ok, record} <- owned_item(engine, scope, conversation),
         true <- Resources.item_id(record) == item_id || {:error, :not_found},
         feed = item_feed(engine, scope, conversation),
         {:ok, seq} <- position(feed, scope, conversation, {:ok, target}),
         %{"kind" => "discussion", "author" => "person", "request_revision" => revision} <-
           Map.get(feed.entries, seq) do
      frame = %{
        "type" => "conversation_reply",
        "sender_id" => sender,
        "message_id" => conversation,
        "request_revision" => revision,
        "op_id" => op,
        "text" => text,
        "in_reply_to" => seq
      }

      case Engine.request_connector_command(engine, scope, frame, now) do
        {next, {:ok, %{"event_id" => event_id}}} ->
          {next, {:ok, %{"entry_id" => cursor(conversation, event_id)}}}

        {next, error} ->
          {next, command_error(error)}
      end
    else
      {:error, _} = error -> {engine, error}
      _ -> {engine, {:error, :not_found}}
    end
  end

  defp operate(engine, _, _, _, _), do: {engine, {:error, :invalid_request}}

  defp owned_item(engine, {person, origin, sender}, conversation) do
    case Map.get(engine.messages, {person, sender, conversation}) do
      %{origin: ^origin, session_handle: ^conversation} = record -> {:ok, record}
      _ -> {:error, :not_found}
    end
  end

  defp origin_scope({person, origin, _sender}), do: {person, origin}

  # The agent's feed with this conversation's entries in it, also when they
  # are parked (AttentionServer.ParkedFeeds).
  defp item_feed(engine, {person, _origin, sender} = scope, conversation),
    do: AttentionServer.ParkedFeeds.feed(engine, origin_scope(scope), {person, sender, conversation})

  defp position(_feed, _scope, _conversation, :error), do: {:ok, 0}

  defp position(feed, scope, conversation, {:ok, value}) when is_binary(value) do
    with [^conversation, digits] <- String.split(value, ".", parts: 2),
         {seq, ""} when seq > 0 <- Integer.parse(digits),
         true <- cursor(conversation, seq) == value,
         entry when is_map(entry) <- Map.get(feed.entries, seq),
         true <- visible_event?(entry, scope, conversation) do
      {:ok, seq}
    else
      _ -> {:error, :not_found}
    end
  end

  defp position(_, _, _, _), do: {:error, :invalid_request}

  # The request process pages an immutable feed after Relay authorizes this
  # exact grant, conversation and cursor. It may finish after revocation.
  def response({:page, feed, scope, conversation, item_id, after_seq, limit}) do
    entries =
      feed.entry_seqs_by_handle
      |> Map.fetch!(conversation)
      |> Enum.filter(&(&1 > after_seq))
      |> Enum.sort()
      |> Stream.map(&Map.fetch!(feed.entries, &1))
      |> Stream.filter(&visible_event?(&1, scope, conversation))
      |> Enum.take(limit + 1)

    {page, remainder} = Enum.split(entries, limit)
    events = Enum.map(page, &event(&1, conversation, item_id))

    next_cursor =
      case List.last(events) do
        %{"event_id" => id} -> id
        nil when after_seq == 0 -> nil
        nil -> cursor(conversation, after_seq)
      end

    {:ok, %{"events" => events, "next_cursor" => next_cursor, "has_more" => remainder != []}}
  end

  def response(other), do: other

  defp visible_event?(
         %{"session_handle" => conversation, "message_id" => conversation, "sender_id" => sender} =
           entry,
         {_, _, sender},
         conversation
       ) do
    match?(%{"kind" => "discussion", "author" => "person"}, entry) or
      match?(%{"kind" => "terminal", "terminal_state" => "answered", "has_answer" => true}, entry)
  end

  defp visible_event?(_, _, _), do: false

  defp event(%{"kind" => "discussion", "event_id" => id, "text" => text}, conversation, item) do
    id = cursor(conversation, id)
    %{"kind" => "chat", "event_id" => id, "entry_id" => id, "item_id" => item, "text" => text}
  end

  defp event(%{"kind" => "terminal", "event_id" => id, "answer" => answer}, conversation, item) do
    %{
      "kind" => "answer",
      "event_id" => cursor(conversation, id),
      "item_id" => item,
      "answer" => answer
    }
  end

  defp cursor(conversation, seq), do: conversation <> "." <> to_string(seq)

  # Preserve the normal command receipt's semantic input across send retries.
  defp conversation_id(origin, op) do
    <<a::48, b::12, c::62, _::134>> = :crypto.hash(:sha256, [origin, "/", op])
    encoded = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = encoded
    Enum.join([a, b, c, d, e], "-")
  end

  defp command_error({:error, "operation_conflict", _, _}), do: {:error, :operation_conflict}
  defp command_error({:error, "request_conflict", _, _}), do: {:error, :operation_conflict}
  defp command_error({:error, "inactive_account", _, _}), do: {:error, :account_paused}
  defp command_error({:error, "closed", _, _}), do: {:error, :already_closed}
  defp command_error({:error, "chat_closed", _, _}), do: {:error, :already_closed}
  defp command_error({:error, "stale_revision", _, _}), do: {:error, :stale_request}
  defp command_error({:error, "not_found", _, _}), do: {:error, :not_found}
  defp command_error({:error, _, field, _}), do: {:error, :invalid_message, field}
end
