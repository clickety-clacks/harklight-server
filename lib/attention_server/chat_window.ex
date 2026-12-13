defmodule AttentionServer.ChatWindow do
  @moduledoc """
  Chat on an item stays open for a window after the item closes (reaches a
  terminal state: answered, Seen on an FYI, Progress done or retracted), then
  closes. The window is 10 minutes unless the start-up setting
  `ATTENTION_SERVER_CHAT_WINDOW_MS` (config `:chat_window_ms`) sets it. The deadline is derived from the terminal time; nothing is stored.
  No change is emitted when it passes: clients switch on their own clock at
  `closes_at_ms`, and writes after it are refused with `already_closed`.
  """

  @default_window_ms 600_000

  @doc "The window length in milliseconds."
  def window_ms, do: Application.get_env(:attention_server, :chat_window_ms, @default_window_ms)

  @doc "The current time in milliseconds."
  def now, do: AttentionServer.Clock.now_ms()

  @doc "When Chat closes for a terminal time, or nil while the item is open."
  def closes_at(at) when is_integer(at), do: at + window_ms()
  def closes_at(_at), do: nil

  @doc false
  def exit_retracted?(%{terminal: %{"retraction_cause" => "asking_agent_exited"}}), do: true
  def exit_retracted?(_record), do: false

  @doc false
  def check_exit(record) do
    if exit_retracted?(record), do: {:error, :asking_agent_exited}, else: :ok
  end

  @doc "The deadline of an ordinary item record, from its terminal."
  def record_closes_at(%{terminal: %{"retraction_cause" => "asking_agent_exited", at: at}}), do: at
  def record_closes_at(%{terminal: %{at: at}}), do: closes_at(at)
  def record_closes_at(_record), do: nil

  @doc "Whether the window has passed at `now`."
  def passed?(closes_at, now) when is_integer(closes_at) and is_integer(now), do: now >= closes_at
  def passed?(_closes_at, _now), do: false

  @doc "Whether an ordinary item's Chat is closed at `now`."
  def record_closed?(record, now), do: passed?(record_closes_at(record), now)

  @doc """
  Adds `closes_at_ms` and `closed` to an `Item.chat` map. `closed` is true once
  the deadline has passed or Chat was closed explicitly.
  """
  def put_chat(chat, closes_at, explicitly_closed?, now) when is_map(chat) do
    chat = if is_integer(closes_at), do: Map.put(chat, "closes_at_ms", closes_at), else: chat

    if explicitly_closed? or passed?(closes_at, now),
      do: Map.put(chat, "closed", true),
      else: chat
  end

  def put_chat(chat, _closes_at, _explicitly_closed?, _now), do: chat

  @doc """
  The `chat` an agent sees on its sent message: `closes_at_ms` once the message
  is terminal, and `closed`, true once the deadline has passed or Chat was
  closed explicitly.
  """
  def sent_chat(closes_at, explicitly_closed?, now) do
    chat = put_chat(%{}, closes_at, explicitly_closed?, now)
    Map.put_new(chat, "closed", false)
  end

  @doc """
  The `chat_window` an agent sees on a person Chat entry written after the item
  closed: its deadline and the whole minutes from the entry's own time to it,
  rounded up and at least 0, so every delivery and replay is identical. Nil for
  an entry written while the item was open.
  """
  def entry_window(terminal_at, entry_at)
      when is_integer(terminal_at) and is_integer(entry_at) and entry_at >= terminal_at do
    closes_at = closes_at(terminal_at)
    left = max(closes_at - entry_at, 0)
    %{"closes_at_ms" => closes_at, "minutes_left" => div(left + 59_999, 60_000)}
  end

  def entry_window(_terminal_at, _entry_at), do: nil
end
