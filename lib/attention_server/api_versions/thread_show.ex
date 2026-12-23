defmodule AttentionServer.ApiVersions.ThreadShow do
  @behaviour AttentionServer.ApiVersions.Change

  @impl true
  def version, do: "2026-12-23"

  @impl true
  def summary, do: "Focus shows can open the thread that contains an item."

  # Earlier clients open the item itself.
  @impl true
  def older(:event, %{"event" => "show", "data" => %{"target" => "thread"} = data} = event),
    do: %{event | "data" => %{data | "target" => "message"}}

  def older(:focus_result, %{"show" => %{"target" => "thread"} = show} = result),
    do: %{result | "show" => %{show | "target" => "message"}}

  def older(_kind, resource), do: resource
end
