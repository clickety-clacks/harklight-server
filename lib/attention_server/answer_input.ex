defmodule AttentionServer.AnswerInput do
  @moduledoc """
  How an answer was given: `"selection"` (a choice, a grouped choice or a UI/1
  result) or `"written"` (typed text). Recorded when the answer commits, from
  the same `answer_path` the answer was stored with, and never guessed later:
  an answer with no recorded path has no `answer_input`.
  """

  @doc "The input for a stored `answer_path`; nil when there is none to read."
  def from_path("comment"), do: "written"
  def from_path(path) when path in ~w(choice groups result), do: "selection"
  def from_path(_path), do: nil

  @doc "The input for an answer value as the writes layer parses it."
  def from_value({:comment, _text}), do: "written"
  def from_value(value) when is_tuple(value), do: "selection"
  def from_value(_value), do: nil

  @doc "Add `answer_input` to a stored answer map when the input is known."
  def put(map, nil), do: map
  def put(map, input), do: Map.put(map, "answer_input", input)
end
