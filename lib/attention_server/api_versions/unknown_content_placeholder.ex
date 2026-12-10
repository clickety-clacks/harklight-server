defmodule AttentionServer.ApiVersions.UnknownContentPlaceholder do
  @moduledoc """
  Clients at or after this version show a placeholder ("Can't show this
  message. Please update Harklight.") for a message type, answer format or
  entry kind they do not recognise, instead of guessing.

  Nothing on the wire changes, so there are no translations. The version
  records what such clients tolerate: from here on, a new message type or
  answer format is not a breaking change for clients at or after it. For
  clients before it, the change that adds a new kind decides, in its own
  change module, whether to translate it down or to have the Server refuse the
  send.
  """

  @behaviour AttentionServer.ApiVersions.Change

  @impl true
  def version, do: "2026-12-10"

  @impl true
  def summary,
    do:
      "Unknown content is shown as a placeholder: clients at or after this version show an unrecognised message type, answer format or entry kind as \"Can't show this message. Please update Harklight.\" Nothing on the wire changes."
end
