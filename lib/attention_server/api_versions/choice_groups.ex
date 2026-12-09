defmodule AttentionServer.ApiVersions.ChoiceGroups do
  @moduledoc """
  Grouped choices (docs/grouped-choices.md). Before this version a client
  cannot show a grouped request, and `groups` is not an answer outcome kind
  it knows: the outcome is omitted, so the item still reads as answered. The
  raw keyed answer and the message content are unchanged.
  """
  @behaviour AttentionServer.ApiVersions.Change

  @impl true
  def version, do: "2026-12-11"

  @impl true
  def summary,
    do: "Grouped choices: a request can ask several questions, answered with one outcome of kind `groups`."

  @impl true
  def older(:item, item), do: item |> without_groups("answer") |> shared_without_groups("answer")
  def older(:sent_message, message), do: message |> without_groups("outcome") |> shared_without_groups("outcome")

  # A shared answer on the sender's feed: its data is one person's answer, not
  # a walked resource.
  def older(:change, %{"kind" => "answer", "data" => %{} = data} = change),
    do: Map.put(change, "data", without_groups(data, "outcome"))

  # 409 already_answered on a shared item carries the person's terminal.
  def older(:error, error), do: without_groups(error, "answer")

  # The agent's reply when it acts on one person's answer to its shared message
  # (shared_chat.ex result/3 with answer_id) carries that answer's terminal.
  def older(:answer_result, result), do: without_groups(result, "outcome")

  def older(_kind, resource), do: resource

  defp without_groups(%{"terminal" => %{} = terminal} = resource, key),
    do: Map.put(resource, "terminal", drop_groups(terminal, key))

  defp without_groups(resource, _key), do: resource

  defp shared_without_groups(%{"shared" => %{"answers" => answers} = shared} = resource, key)
       when is_list(answers) do
    answers = Enum.map(answers, fn
      %{"terminal" => %{} = terminal} = answer -> Map.put(answer, "terminal", drop_groups(terminal, key))
      answer -> answer
    end)

    Map.put(resource, "shared", Map.put(shared, "answers", answers))
  end

  defp shared_without_groups(resource, _key), do: resource

  defp drop_groups(%{} = terminal, key) do
    case terminal do
      %{^key => %{"kind" => "groups"}} -> Map.delete(terminal, key)
      _ -> terminal
    end
  end
end
