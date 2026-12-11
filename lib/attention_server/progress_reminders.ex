defmodule AttentionServer.ProgressReminders do
  @moduledoc """
  Progress due times and update reminders (docs/progress-seen.md, "Progress").

  Behind the temporary `progress_seen` flag. Only agent API sends and revisions
  accepted while the flag is on carry the attributes below, and only a Relay
  with the flag on sweeps them, so a store that never had the flag on is
  unchanged.

  A Progress message record carries, for its current request revision:

  - `"progress_due_at_ms"`: the sender's next update due time, given or
    defaulted to one day after acceptance;
  - `"progress_updated_at_ms"`: when the Server accepted that send or revision;
  - `"progress_reminder_cycle"`: agent-only cycle state, `%{"sent" => n,
    "last_at_ms" => t}`, absent until the first reminder of the cycle.

  A send or Progress update sets the first two afresh and drops the cycle.
  A plan-only revision without a due time preserves the current cycle and its
  starting revision. The reminder itself is an item advisory on the record
  (`"item_advisories"`),
  emitted and acknowledged like a bounce advisory.

  The next reminder time of each record is derived into
  `route_b_index.progress_reminders`, which is rebuilt on load and never
  persisted.
  """

  alias AttentionServer.{Engine, LargeData, Message}

  @advisory_type "progress_update_due"
  @due "progress_due_at_ms"
  @updated "progress_updated_at_ms"
  @cycle "progress_reminder_cycle"
  @cycle_revision "progress_reminder_start_revision"
  @default_due_ms 86_400_000
  @floor_ms 1_800_000
  @spacing_ms 86_400_000

  def advisory_type, do: @advisory_type

  # ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS (config/runtime.exs) replaces these in tests.
  defp floor_ms, do: elem(Application.get_env(:attention_server, :test_progress_reminder_ms, {@floor_ms, @spacing_ms}), 0)
  defp spacing_ms, do: elem(Application.get_env(:attention_server, :test_progress_reminder_ms, {@floor_ms, @spacing_ms}), 1)

  @doc """
  Sets the due time on a send or revision accepted at `accepted_at`. `due` is
  the frame's `:progress_due`: nil when the flag is off or the write is not an
  agent API write, `:keep` for a plan-only revision, `:default`, or the given time.
  """
  def put_update(record, :keep, _accepted_at) do
    if Map.has_key?(record, @due),
      do: Map.put_new(record, @cycle_revision, record.revision - 1),
      else: record
  end

  def put_update(record, due, accepted_at) do
    record = Map.drop(record, [@due, @updated, @cycle, @cycle_revision])

    if not is_nil(due) and Message.progress_message?(record.message) do
      due = if is_integer(due), do: due, else: accepted_at + @default_due_ms
      Map.merge(record, %{@due => due, @updated => accepted_at})
    else
      record
    end
  end

  @doc "Item and SentMessage fields for a Progress record that carries a due time."
  def put_fields(payload, record) do
    with true <- Message.progress_message?(record.message),
         due when is_integer(due) <- Map.get(record, @due),
         updated when is_integer(updated) <- Map.get(record, @updated) do
      Map.merge(payload, %{"next_update_due_at_ms" => due, "progress_updated_at_ms" => updated})
    else
      _ -> payload
    end
  end

  @doc """
  When the record's next reminder is due, or nil: the first at
  `max(due, updated + 30 minutes)`, the second 24 hours after the first was
  sent, then none until the next update. Only open Progress below 100%.
  """
  def next_at(%{message: _} = record) do
    with due when is_integer(due) <- Map.get(record, @due),
         updated when is_integer(updated) <- Map.get(record, @updated),
         true <- remindable?(record) do
      case Map.get(record, @cycle) do
        nil -> max(due, updated + floor_ms())
        %{"sent" => 1, "last_at_ms" => last} -> last + spacing_ms()
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def next_at(_record), do: nil

  @doc "The derived index entry for one record."
  def put_index(index, key, record) do
    reminders = Map.get(index, :progress_reminders, %{})

    reminders =
      case next_at(record) do
        at when is_integer(at) -> Map.put(reminders, key, at)
        nil -> Map.delete(reminders, key)
      end

    Map.put(index, :progress_reminders, reminders)
  end

  @doc "The earliest pending reminder time, or nil."
  def next_deadline(%Engine{} = engine),
    do: engine |> reminders() |> Map.values() |> Enum.min(fn -> nil end)

  @doc """
  Appends every reminder due at `now_ms`. Returns the engine and the keys of
  the messages that gained one.
  """
  def sweep(%Engine{} = engine, now_ms) when is_integer(now_ms) do
    due =
      for {key, at} <- reminders(engine), at <= now_ms, do: key

    {next, changed} =
      due
      |> Enum.sort()
      |> Enum.reduce({engine, []}, fn key, {current, changed} ->
        record = Map.get(current.messages, key)

        case record && next_at(record) do
          at when is_integer(at) and at <= now_ms ->
            {Engine.put_message(current, key, remind(record, now_ms)), [key | changed]}

          _ ->
            {current, changed}
        end
      end)

    {next, Enum.reverse(changed)}
  end

  @doc "A reminder is moot once its cycle is replaced or the item is terminal."
  def moot?(engine, key, advisory) do
    case Map.get(engine.messages, key) do
      %{terminal: nil} = record ->
        current = Map.get(record, :revision, 1)
        start = Map.get(record, @cycle_revision, current)
        advisory["request_revision"] not in start..current

      _ -> true
    end
  end

  defp reminders(engine), do: Map.get(engine.route_b_index, :progress_reminders, %{})

  defp remindable?(record) do
    is_nil(record.terminal) and not Map.has_key?(record, "full_bounced_at_ms") and
      Message.progress_message?(record.message) and not complete?(record.message)
  end

  defp complete?(message) do
    case percent(message) do
      value when is_number(value) -> value >= 100
      %AttentionServer.JSON.DecimalToken{raw: raw} -> decimal(raw) >= 100
      _ -> false
    end
  end

  defp decimal(raw) do
    case Float.parse(raw) do
      {value, _} -> value
      :error -> 0
    end
  end

  defp percent(%{"progress" => %{"percent" => value}}), do: value
  defp percent(_message), do: nil

  defp remind(record, now_ms) do
    sent = get_in(record, [@cycle, "sent"]) || 0
    due = Map.fetch!(record, @due)
    percent = percent(record.message)

    notice =
      %{
        "advisory_id" => uuid_v4(),
        "advisory_type" => @advisory_type,
        "author" => "server",
        "request_revision" => Map.get(record, :revision, 1),
        "reminder" => sent + 1,
        "due_at_ms" => due,
        "updated_at_ms" => Map.fetch!(record, @updated),
        "evaluated_at_ms" => now_ms,
        "text" => text(record.message, percent, due),
        "delivered" => false
      }
      |> then(fn notice -> if is_nil(percent), do: notice, else: Map.put(notice, "percent", percent) end)

    notices = Map.put(Map.get(record, "item_advisories", %{}), notice["advisory_id"], notice)

    record
    |> Map.put("item_advisories", notices)
    |> Map.put(@cycle, %{"sent" => sent + 1, "last_at_ms" => now_ms})
  end

  defp text(message, percent, due) do
    at =
      due
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    progress = if percent_text(percent), do: " is at #{percent_text(percent)}% and", else: ""

    "Your Progress message “#{title(message["title"])}”#{progress} was due for an update at #{at}. " <>
      "Send a progress update, or finish or retract it."
  end

  defp percent_text(value) when is_integer(value), do: Integer.to_string(value)
  defp percent_text(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp percent_text(%AttentionServer.JSON.DecimalToken{raw: raw}), do: raw
  defp percent_text(_value), do: nil

  defp title(title) when is_binary(title), do: title

  defp title(title) do
    if LargeData.ref?(title), do: LargeData.preview(title, 161), else: ""
  end

  defp uuid_v4 do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<a::48, 4::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> ->
      Enum.join([p1, p2, p3, p4, p5], "-")
    end)
  end
end
