defmodule AttentionServer.ApiVersions.UrlShow do
  @behaviour AttentionServer.ApiVersions.Change

  @impl true
  def version, do: "2026-12-13"

  @impl true
  def summary, do: "Focus shows can open a URL on the addressed client when the Server's Focus URL flag is enabled."

  @impl true
  def older(:event, %{"event" => "show", "data" => %{"target" => "url"}}), do: nil

  def older(:focus_result, %{"show" => %{"target" => "url"}} = result),
    do: Map.delete(result, "show")

  def older(_kind, resource), do: resource
end
