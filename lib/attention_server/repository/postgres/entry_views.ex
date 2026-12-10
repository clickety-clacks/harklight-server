defmodule AttentionServer.Repository.Postgres.EntryViews do
  @moduledoc false

  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Via
  alias AttentionServer.Repository.Postgres.{Attributes, Items, Repo, Transaction}
  alias AttentionServer.Repository.Postgres.Via, as: PostgresVia

  @rows "ordinary_entry_views"
  @state "ordinary_entry_view_state"
  @feed "ordinary_entry_feed_views"
  @max_position 9_223_372_036_854_775_807

  def families, do: [@rows, @state]
  def feed_family, do: @feed

  # Every retained conversation fact has either a public entry pointer or an
  # explicit hidden marker. Receipt and delivery facts share the entry they
  # annotate without duplicating its body.
  def feed_facts(person, item, events, entries) do
    pointers =
      for {%{"position" => position}, sources} <- entries, source <- sources, into: %{} do
        {source, {item, position}}
      end

    for {source, _} <- events do
      {@feed, Attributes.key({person, source}), Attributes.encode(Map.get(pointers, source, :hidden))}
    end
  end

  def feed_change(person, source, rev) do
    with {:ok, pointer} <- view_fact(@feed, Attributes.key({person, source})) do
      case pointer do
        :hidden ->
          :skip

        {item, position} when is_binary(item) and position in 1..@max_position ->
          with {:ok, _head, origin} <- visible_head(person, item),
               {:ok, %{"rev" => newest} = entry} when is_integer(newest) <-
                 view_fact(@rows, address(person, item, position)),
               {:ok, via} <- PostgresVia.origin(origin) do
            if newest > rev,
              do: :skip,
              else: {:ok, entry |> Via.put_entry(via) |> Resources.stamp(rev)}
          else
            {:error, :not_found} -> :skip
            _ -> {:error, :storage_unavailable}
          end

        _ ->
          {:error, :storage_unavailable}
      end
    end
  end

  defp view_fact(family, address) do
    with {:ok, %{rows: [[body]]}} <- Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [family, address]),
         {:ok, fact} <- Attributes.decode(body) do
      {:ok, fact}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  def facts(person, item, entries) do
    ready = {@state, Attributes.key({person, item}), Attributes.encode(true)}

    Enum.map(entries, fn %{"position" => position} = entry ->
      {@rows, address(person, item, position), Attributes.encode(entry)}
    end) ++ [ready]
  end

  def refresh_reply_priority(person, item, position, priority, rev) do
    address = address(person, item, position)

    with {:ok, %{"kind" => "reply", "author" => "origin"} = entry} <-
           view_fact(@rows, address),
         body = entry |> Map.put("priority", priority) |> Resources.stamp(rev),
         {:ok, %{num_rows: 1}} <-
           Transaction.query(
             "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2",
             [@rows, address, Attributes.encode(body)]
           ) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  # Check visibility before surfacing the parsed limit, as FORMAT32 does for
  # missing or hidden items. Authorization, the head and page share a snapshot.
  def page(person, item, before, limit_result) do
    if Repo.in_transaction?() do
      with {:ok, head, origin} <- visible_head(person, item),
           {:ok, limit} when limit in 1..200 <- limit_result,
           :ok <- ready(person, item),
           {:ok, upper} <- upper(person, item, before),
           {:ok, %{rows: rows}} <- Transaction.query(
             """
             SELECT body FROM harklight.compatibility_facts
             WHERE family=$1 AND address>$2 AND address<$3
             ORDER BY address DESC LIMIT $4
             """, [@rows, prefix(person, item) <> <<0>>, upper, limit + 1]),
           {page, extra} = Enum.split(rows, limit),
           {:ok, visible} <- decode(page),
           {:ok, via} <- PostgresVia.origin(origin) do
        visible = Enum.map(visible, &Via.put_entry(&1, via))
        {:ok, %{"rev" => head, "entries" => visible, "older" => extra != []}}
      else
        {:ok, _} -> {:error, {:invalid_field, "limit"}}
        error -> error
      end
    else
      {:error, :transaction_required}
    end
  end

  defp visible_head(person, item) do
    case Transaction.query(
           """
           SELECT recipient.attributes, coalesce(stream.head, 0), message.origin_key
           FROM harklight.message_recipients recipient
           JOIN harklight.messages message ON message.id=recipient.message_id
             AND message.person_id=recipient.person_id AND message.kind='ordinary'
           LEFT JOIN harklight.stream_heads stream
             ON stream.person_id=recipient.person_id AND stream.origin_key=''
           WHERE recipient.person_id=$1 AND recipient.item_id=$2
           """, [person, item]) do
      {:ok, %{rows: [[body, head, origin]]}} ->
        with {:ok, _} <- Items.recipient_attributes(body), do: {:ok, head, origin}

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  def ready(person, item) do
    with {:ok, %{rows: [[body]]}} <- Transaction.query(
           "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [@state, Attributes.key({person, item})]),
         {:ok, true} <- Attributes.decode(body) do
      :ok
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp upper(person, item, nil), do: {:ok, prefix(person, item) <> <<1>>}

  defp upper(person, item, before) do
    with {:ok, position} when position in 1..@max_position <- Resources.entry_seq(before),
         ^before <- Resources.entry_id(position) do
      visible_anchor(address(person, item, position))
    else
      _ -> {:error, {:invalid_field, "before"}}
    end
  end

  defp visible_anchor(anchor) do
    case Transaction.query(
           "SELECT 1 FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
           [@rows, anchor]) do
      {:ok, %{rows: [[1]]}} -> {:ok, anchor}
      {:ok, %{rows: []}} -> {:error, {:invalid_field, "before"}}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  # Rows arrive newest first. Reverse them while decoding so the response is
  # oldest first, matching the FORMAT32 page even when there is a lookahead.
  defp decode(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn [body], {:ok, entries} ->
      case Attributes.decode(body) do
        {:ok, %{"entry_id" => _, "position" => _} = entry} -> {:cont, {:ok, [entry | entries]}}
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end

  defp address(person, item, position), do: prefix(person, item) <> <<0, position::64>>

  defp prefix(person, item) do
    <<byte_size(person)::32, person::binary, byte_size(item)::32, item::binary>>
  end
end
