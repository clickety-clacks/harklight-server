defmodule AttentionServer.FreeOrder do
  @moduledoc false

  alias AttentionServer.{BounceDecision, ParkedChats, Placement, RouteBIndex}

  # Sort units, then flatten: reply rows never split a parent thread.
  def list_items(engine, person, replies, summaries) do
    parents =
      engine
      |> RouteBIndex.visible_messages(person)
      |> Enum.group_by(fn {{_, sender, id}, record} ->
        thread =
          if BounceDecision.inbox_open?(record),
            do: Placement.person_thread(engine, {person, sender, id}, record)

        if is_binary(thread), do: {:thread, sender, thread}, else: {:message, sender, id}
      end)
      |> Enum.map(fn {_, members} ->
        members = Enum.sort_by(members, &parent_order/1)
        [{{_, sender, id}, anchor} | _] = members
        state = if BounceDecision.inbox_open?(anchor), do: "active", else: "history"
        common = Map.get(anchor, :free_order)
        group = if common, do: "common", else: "earlier_messages"

        rows =
          Enum.map(members, fn {{_, s, i}, _} ->
            %{"kind" => "message", "sender_id" => s, "message_id" => i}
          end)

        unit(state, group, common || anchor.accepted_seq, 0, sender, id, rows)
      end)

    chats =
      Enum.map(replies, fn {{sender, id} = identity, row} ->
        seq = summaries[identity].newest
        event = newest_reply(engine, {person, sender, id}, seq)
        common = Map.get(event, :free_order)

        verified =
          is_integer(seq) and seq > 0 and
            match?(
              %{
                key: {^person, ^sender, ^id},
                payload: %{"kind" => "reply", "author" => "origin"}
              },
              event
            )

        group =
          cond do
            common -> "common"
            verified -> "earlier_chat_replies"
            true -> "earlier_chat_replies_unknown"
          end

        state = if row["unseen_count"] > 0, do: "active", else: "history"
        unit(state, group, common || if(verified, do: seq, else: 0), 1, sender, id, [row])
      end)

    (parents ++ chats)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(&elem(&1, 1))
  end

  # A parked chat's newest reply is known without reading the chat.
  defp newest_reply(engine, {person, _, _} = key, seq) do
    case ParkedChats.chats(engine) do
      %{^key => %{newest_reply: ^seq, reply_order: order}} when is_integer(seq) ->
        event = %{key: key, payload: %{"kind" => "reply", "author" => "origin"}}
        if order, do: Map.put(event, :free_order, order), else: event

      _ ->
        (is_integer(seq) && ParkedChats.event(engine, {person, seq})) || %{}
    end
  end

  defp parent_order({{_, sender, id}, record}) do
    case Map.get(record, :free_order) do
      nil -> {1, -record.accepted_seq, sender, id}
      order -> {0, -order, sender, id}
    end
  end

  defp unit(state, group, order, kind, sender, id, rows) do
    section = %{"state" => state, "group" => group}

    group_rank =
      Enum.find_index(
        ~w(common earlier_messages earlier_chat_replies earlier_chat_replies_unknown),
        &(&1 == group)
      )

    {{if(state == "active", do: 0, else: 1), group_rank, -order, kind, sender, id},
     Enum.map(rows, &Map.put(&1, "free_section", section))}
  end
end
