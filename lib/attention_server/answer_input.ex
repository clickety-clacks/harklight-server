defmodule AttentionServer.AnswerInput do
  @moduledoc """
  How an answer was given: `"selection"` (the person picked: a choice, with or
  without a note, or a UI/1 selection control) or `"written"` (free text,
  including text that happens to equal a choice's value). Recorded when the
  answer commits, from what the client submitted, and never guessed later.

  A grouped answer is `selection` when every group picked a choice and `written`
  when every group was answered with typed Other text; a UI/1 result is
  `selection` when only selection controls were answered and `written` when
  only text inputs were. Mixed answers, and answers that cannot be told, have
  no `answer_input`.
  """

  @doc "The input for an answer frame as the writes layer built it; nil when unknown."
  def from_frame(%{"answer_path" => "comment"}), do: "written"
  def from_frame(%{"answer_path" => "choice"}), do: "selection"

  def from_frame(%{"answer_path" => "groups", "answer_groups" => groups}) when is_list(groups) do
    groups
    |> Enum.map(fn
      %{"answer" => %{"kind" => "choice"}} -> :selection
      %{"answer" => %{"kind" => "reply"}} -> :written
      _ -> :unknown
    end)
    |> uniform()
  end

  def from_frame(%{"answer_path" => "result", "answer_selections" => selections}),
    do: from_selections(selections)

  def from_frame(_frame), do: nil

  @doc "The input for an answer value as the writes layer parses it."
  def from_value({:comment, _text}), do: "written"
  def from_value({:choice, _id}), do: "selection"
  def from_value({:choice, _id, _note}), do: "selection"

  def from_value({:groups, answers}) when is_list(answers) do
    answers
    |> Enum.map(fn
      {_id, {:comment, _}} -> :written
      {_id, {:choice, _}} -> :selection
      {_id, {:choice, _, _}} -> :selection
      _ -> :unknown
    end)
    |> uniform()
  end

  def from_value({:result, _result, selections}), do: from_selections(selections)
  def from_value(_value), do: nil

  @doc "Add `answer_input` to a stored answer map when the input is known."
  def put(map, nil), do: map
  def put(map, input), do: Map.put(map, "answer_input", input)

  # What the client says it answered on a UI/1 screen: a chosen action or a
  # point is a selection; an entry carrying text is written, even when it names a
  # text-kind action.
  defp from_selections(selections) when is_list(selections) do
    selections
    |> Enum.map(fn
      %{"text" => _} -> :written
      %{"action" => _} -> :selection
      %{"point" => _} -> :selection
      _ -> :unknown
    end)
    |> uniform()
  end

  defp from_selections(_selections), do: nil

  defp uniform([kind | rest]) when kind in [:selection, :written] do
    if Enum.all?(rest, &(&1 == kind)), do: Atom.to_string(kind), else: nil
  end

  defp uniform(_kinds), do: nil
end
