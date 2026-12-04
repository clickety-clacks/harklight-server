defmodule AttentionServer.Repository.Postgres.LegacyAdvisoryEntry do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.Attributes

  @max_position 9_223_372_036_854_775_807

  def prefix(scope, sender, message),
    do: :crypto.hash(:sha256, Attributes.key({scope, sender, message}))

  def locator(
        {_, _, handle} = scope,
        position,
        %{
          "kind" => "advisory",
          "session_handle" => handle,
          "advisory_seq" => position,
          "sender_id" => sender,
          "message_id" => message,
          "advisory_id" => id,
          "request_revision" => revision
        }
      )
      when position in 1..@max_position and is_binary(sender) and is_binary(message) and
             is_binary(id) and is_integer(revision) and revision > 0 do
    prefix = prefix(scope, sender, message)
    {:ok, <<prefix::binary, position::64>>, Attributes.encode({scope, sender, message, position})}
  end

  def locator(_, _, _), do: {:error, :advisory_position_fact_mismatch}
end
