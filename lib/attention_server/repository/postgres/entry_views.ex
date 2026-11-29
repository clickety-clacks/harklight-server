defmodule AttentionServer.Repository.Postgres.EntryViews do
  @moduledoc false

  alias AttentionServer.ClientAPI.Resources
  alias AttentionServer.Repository.Postgres.{Attributes, Items, Repo, Transaction}

  @rows "ordinary_entry_views"
  @state "ordinary_entry_view_state"
  @max_position 9_223_372_036_854_775_807

  def families, do: [@rows, @state]

  def facts(person, item, entries) do
    ready = {@state, Attributes.key({person, item}), Attributes.encode(true)}

    Enum.map(entries, fn %{"position" => position} = entry ->
      {@rows, address(person, item, position), Attributes.encode(entry)}
    end) ++ [ready]
  end

  def page(person, item, before, limit) when limit in 1..200 do
    if Repo.in_transaction?() do
      with :ok <- authorize(person, item),
           :ok <- ready(person, item),
           {:ok, upper} <- upper(person, item, before),
           {:ok, %{rows: rows}} <- Transaction.query(
             """
             SELECT body FROM harklight.compatibility_facts
             WHERE family=$1 AND address>$2 AND address<$3
             ORDER BY address DESC LIMIT $4
             """, [@rows, prefix(person, item) <> <<0>>, upper, limit + 1]),
           {page, extra} = Enum.split(rows, limit),
           {:ok, visible} <- decode(page) do
        {:ok, {visible, extra != []}}
      end
    else
      {:error, :transaction_required}
    end
  end

  defp authorize(person, item) do
    case Transaction.query(
           """
           SELECT recipient.attributes FROM harklight.message_recipients recipient
           JOIN harklight.messages message ON message.id=recipient.message_id
             AND message.person_id=recipient.person_id AND message.kind='ordinary'
           WHERE recipient.person_id=$1 AND recipient.item_id=$2
           """, [person, item]) do
      {:ok, %{rows: [[body]]}} ->
        with {:ok, _} <- Items.recipient_attributes(body), do: :ok

      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} -> {:error, :storage_unavailable}
    end
  end

  defp ready(person, item) do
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
