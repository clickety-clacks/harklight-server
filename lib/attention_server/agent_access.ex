defmodule AttentionServer.AgentAccess do
  @moduledoc """
  Validation of the stored (now unused) registered-agent grant patterns, the
  notice check, and the state and content matching helpers shared by client
  API v2 agent search. A registered agent's access comes from its
  registration, not from sender-name patterns.
  """

  alias AttentionServer.{JSON, LargeData, Message}

  @hosted_notice_sender Message.hosted_notice_sender()

  def valid_patterns?(patterns) do
    is_list(patterns) and length(patterns) <= 100 and
      length(Enum.uniq(patterns)) == length(patterns) and
      Enum.all?(patterns, fn pattern ->
        Message.sender_id?(pattern)
      end)
  end

  @doc """
  Whether a principal may see a legacy item record. A registered agent never
  sees Harklight's own notices. That is decided by the record's origin, not
  its sender label, which any connection may pick.
  """
  def visible_record?(%{kind: :agent}, record), do: not notice?(record)
  def visible_record?(_principal, _record), do: true

  @doc "Whether a legacy item record is one of Harklight's own notices."
  def notice?(%{origin: @hosted_notice_sender}), do: true
  def notice?(_record), do: false

  @doc false
  def state_matches?(_, nil), do: true
  def state_matches?(%{terminal: nil}, "open"), do: true
  def state_matches?(%{terminal: %{state: state}}, state), do: true
  def state_matches?(_, _), do: false

  @doc false
  def contains?(_value, nil), do: true
  def contains?(value, needle) when is_binary(value), do: String.contains?(value, needle)
  def contains?(%LargeData.Ref{} = ref, needle), do: LargeData.contains?(ref, needle)
  def contains?(%JSON.DecimalToken{}, _needle), do: false

  def contains?(value, needle) when is_map(value),
    do: Enum.any?(value, fn {_, v} -> contains?(v, needle) end)

  def contains?(value, needle) when is_list(value), do: Enum.any?(value, &contains?(&1, needle))
  def contains?(_, _), do: false
end
