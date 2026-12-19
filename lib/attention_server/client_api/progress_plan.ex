defmodule AttentionServer.ClientAPI.ProgressPlan do
  @moduledoc false

  alias AttentionServer.Message

  def apply(message, previous, body) do
    edits = Map.get(body, "progress_plan", %{})
    stored_plan = plan(previous)

    cond do
      not Map.has_key?(body, "progress_plan") and map_size(stored_plan) == 0 ->
        {:ok, message}

      not valid_edits?(edits) ->
        {:error, "invalid_field", "progress_plan"}

      writable_progress?(message, previous) ->
        current_plan = Map.merge(stored_plan, edits)
        current_plan = Map.reject(current_plan, fn {_key, value} -> is_nil(value) end)

        progress =
          if map_size(current_plan) == 0,
            do: Map.delete(message["progress"], "plan"),
            else: Map.put(message["progress"], "plan", current_plan)

        {:ok, Map.put(message, "progress", progress)}

      Map.has_key?(body, "progress_plan") ->
        {:error, "invalid_field", "progress_plan"}

      true ->
        {:ok, message}
    end
  end

  defp plan(%{"progress" => %{"plan" => plan}}) when is_map(plan), do: plan
  defp plan(_), do: %{}

  defp valid_edits?(edits) when is_map(edits) do
    Enum.all?(edits, fn
      {"steps", nil} -> true
      {"steps", steps} when is_list(steps) -> Enum.all?(steps, &is_binary/1)
      {"current_step", step} -> is_nil(step) or is_binary(step)
      {"done_steps", nil} -> true
      {"done_steps", steps} when is_list(steps) -> Enum.all?(steps, &is_binary/1)
      _ -> false
    end)
  end

  defp valid_edits?(_), do: false

  defp writable_progress?(%{"progress" => progress} = message, previous) when is_map(progress) do
    message = Message.type_seen_only(message)
    message = Map.put_new(message, "message_type", previous["message_type"])
    Message.progress_message?(message)
  end

  defp writable_progress?(_, _), do: false
end
