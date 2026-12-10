defmodule AttentionServer.ChoiceGroups do
  @moduledoc """
  Grouped choices (docs/grouped-choices.md): one request asking several
  questions, each a group with its own question, choices and Other, under the
  `attention-client.choice-groups/1` answer screen. Each group follows the
  single-question Choices and Other rules of `attention-client.actions/1`.
  """

  alias AttentionServer.Message

  @schema "attention-client.choice-groups/1"
  @actions_schema "attention-client.actions/1"

  def schema, do: @schema

  @doc "Whether the message carries the grouped answer screen."
  def grouped?(%{"answer_ui" => %{"schema" => @schema}}), do: true
  def grouped?(_message), do: false

  @doc """
  Validates a grouped answer screen at send and revision. Each group's actions
  are checked with the single-question rules, so refusals carry today's tokens.
  """
  def validate(answer_ui) do
    groups = Map.get(answer_ui, "groups")

    cond do
      not exact_members?(answer_ui, ["schema", "groups"]) ->
        invalid(~s|answer_ui (#{@schema}) must contain exactly "schema" and "groups"|)

      not is_list(groups) or groups == [] ->
        invalid(~s|answer_ui (#{@schema}) member "groups" must be a non-empty array of {"id", "question", "actions"}|)

      true ->
        groups
        |> Enum.with_index(1)
        |> Enum.reduce_while(MapSet.new(), fn {group, index}, ids ->
          case validate_group(group, index, ids) do
            {:ok, id} -> {:cont, MapSet.put(ids, id)}
            error -> {:halt, error}
          end
        end)
        |> case do
          %MapSet{} -> :ok
          error -> error
        end
    end
  end

  defp validate_group(group, index, ids) when is_map(group) and not is_struct(group) do
    id = Map.get(group, "id")
    label = group_label(index, id)

    cond do
      not exact_members?(group, ["id", "question", "actions"]) ->
        invalid(~s|answer_ui (#{@schema}) #{label} must contain exactly "id", "question" and "actions"|)

      not Message.nonempty?(id) ->
        invalid(~s|answer_ui (#{@schema}) #{label} needs a non-empty string "id"; give every group a unique id|)

      MapSet.member?(ids, id) ->
        invalid(~s|answer_ui (#{@schema}) #{label} repeats "id"; give every group a unique id|)

      not Message.nonempty?(Map.get(group, "question")) ->
        invalid(~s|answer_ui (#{@schema}) #{label} needs a non-empty string "question"|)

      true ->
        descriptor = %{"schema" => @actions_schema, "actions" => group["actions"]}

        case Message.validate_request_descriptor(descriptor) do
          :ok -> {:ok, id}
          {:error, {:typed_message, code, reason}} -> {:error, {:typed_message, code, "#{label}: #{reason}"}}
        end
    end
  end

  defp validate_group(_group, index, _ids),
    do: invalid(~s|answer_ui (#{@schema}) group #{index} must be an object with "id", "question" and "actions"|)

  @doc "Adds Other to each group with choices, exactly as a single question gets it."
  def with_others(%{"answer_ui" => %{"groups" => groups} = answer_ui} = message) when is_list(groups) do
    groups =
      Enum.map(groups, fn
        %{"actions" => actions} = group when is_list(actions) ->
          Map.put(group, "actions", Message.actions_with_other(actions))

        group ->
          group
      end)

    Map.put(message, "answer_ui", Map.put(answer_ui, "groups", groups))
  end

  def with_others(message), do: message

  @doc """
  Parses a `groups` answer body member into `[{group_id, choice | nil, comment | nil}]`.
  The shape is checked here; whether it fits the item is checked by `answer/2`.
  """
  def parse(groups) when is_list(groups) and groups != [] do
    Enum.reduce_while(groups, {:ok, []}, fn
      %{"id" => id} = element, {:ok, acc} when is_binary(id) ->
        case element_value(element) do
          {:ok, value} -> {:cont, {:ok, [{id, value} | acc]}}
          error -> {:halt, error}
        end

      _, _ ->
        {:halt, {:error, "invalid_field", "groups"}}
    end)
    |> case do
      {:ok, parsed} -> {:ok, {:groups, Enum.reverse(parsed)}}
      error -> error
    end
  end

  def parse(_groups), do: {:error, "invalid_field", "groups"}

  defp element_value(element) do
    case Map.drop(element, ["id"]) |> Map.to_list() |> Enum.sort() do
      [{"choice", id}, {"comment", ""}] when is_binary(id) and id != "" -> {:ok, {:choice, id}}
      [{"choice", id}, {"comment", note}] when is_binary(id) and id != "" and is_binary(note) -> {:ok, {:choice, id, note}}
      [{"choice", id}] when is_binary(id) and id != "" -> {:ok, {:choice, id}}
      [{"comment", text}] when is_binary(text) -> {:ok, {:comment, text}}
      [{"choice", _} | _] -> {:error, "invalid_field", "choice"}
      _ -> {:error, "invalid_field", "groups"}
    end
  end

  @doc """
  The stored answer for a grouped item: the raw answer keyed by group id (each
  group's choice value or Other text) and the per-group outcomes in the item's
  group order. Refuses an answer that does not name every group exactly once.
  """
  def answer(%{"answer_ui" => %{"schema" => @schema, "groups" => groups}}, {:groups, answers})
      when is_list(groups) do
    ids = Enum.map(groups, & &1["id"])
    answered = Enum.map(answers, &elem(&1, 0))

    if Enum.sort(answered) != Enum.sort(ids) or length(Enum.uniq(answered)) != length(answered) do
      {:error, :invalid_field, "groups"}
    else
      by_id = Map.new(answers)

      Enum.reduce_while(groups, {:ok, %{}, []}, fn group, {:ok, raw, outcomes} ->
        case group_answer(group, Map.fetch!(by_id, group["id"])) do
          {:ok, value, outcome} ->
            {:cont, {:ok, Map.put(raw, group["id"], value), [%{"id" => group["id"], "answer" => outcome} | outcomes]}}

          error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, raw, outcomes} -> {:ok, raw, Enum.reverse(outcomes)}
        error -> error
      end
    end
  end

  def answer(_message, _value), do: {:error, :invalid_field, "groups"}

  defp group_answer(_group, {:comment, text}), do: {:ok, text, %{"kind" => "reply", "text" => text}}

  defp group_answer(group, {:choice, id}) do
    case Enum.find(group["actions"], &(is_map(&1) and &1["id"] == id and Message.choice_action?(&1))) do
      %{"value" => value} = action -> {:ok, value, %{"kind" => "choice", "id" => id, "label" => action["label"]}}
      nil -> {:error, :invalid_field, "choice"}
    end
  end

  defp group_answer(group, {:choice, id, note}) do
    with {:ok, value, outcome} <- group_answer(group, {:choice, id}),
         do: {:ok, value, Map.put(outcome, "note", note)}
  end

  @doc "The answer outcome of a grouped answer."
  def outcome(groups) when is_list(groups), do: %{"kind" => "groups", "groups" => groups}

  defp exact_members?(value, expected) when is_map(value),
    do: Map.keys(value) |> MapSet.new() == MapSet.new(expected)

  defp group_label(index, id) when is_binary(id), do: "group #{index} (#{AttentionServer.JSON.encode!(id)})"
  defp group_label(index, _id), do: "group #{index}"

  defp invalid(reason), do: {:error, {:typed_message, "request_answer_ui_invalid", reason}}
end
