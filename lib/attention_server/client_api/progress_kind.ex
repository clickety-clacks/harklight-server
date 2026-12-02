defmodule AttentionServer.ClientAPI.ProgressKind do
  @moduledoc false

  alias AttentionServer.Message
  alias AttentionServer.ClientAPI.SharedCapability

  # Transform resource envelopes, never arbitrary answer, UI, callback or body content.
  # Item/AgentMessage, revision, Entry, WriteResult and Change feed envelopes.
  # Message content stops traversal; arbitrary answer and callback JSON is opaque.
  @containers ~w(message messages item items entry entries changes data revisions revision history)

  def render(conn, payload) do
    mode =
      if String.ends_with?(conn.request_path, "/v2/changes") and
           AttentionServer.ClientAPI.Feed.event_stream?(conn),
        do: :person_sse,
        else: :headers

    native? =
      case SharedCapability.parse(conn, mode) do
        {:ok, %{progress_kind?: true}} -> true
        _ -> false
      end

    project(payload, native?)
  end

  def project(%{"message_type" => _, "title" => _} = message, native?) do
    if Message.progress_message?(message),
      do: Map.put(message, "message_type", if(native?, do: "progress", else: "fyi")),
      else: message
  end

  def project(%{} = payload, native?) when not is_struct(payload) do
    Map.new(payload, fn {key, value} ->
      {key, if(key in @containers, do: project(value, native?), else: value)}
    end)
  end

  def project(payload, native?) when is_list(payload),
    do: Enum.map(payload, &project(&1, native?))

  def project(payload, _native?), do: payload
end
