defmodule AttentionServer.ClientAPI.ProgressPlan do
  @moduledoc false

  alias AttentionServer.Message

  def apply(message, previous, body, revision \\ 1) do
    edits = Map.get(body, "progress_plan", %{})
    stored_plan = plan(previous)

    result =
      cond do
        not Map.has_key?(body, "progress_plan") and map_size(stored_plan) == 0 ->
          {:ok, message}

        not valid_edits?(edits) ->
          {:error, "invalid_field", "progress_plan"}

        writable_progress?(message, previous) ->
          current_plan = Map.merge(stored_plan, sync_current(edits))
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

    with {:ok, merged} <- result do
      {:ok, snapshot(merged, previous, revision)}
    end
  end

  # Released Agents compare send acknowledgments with their submitted progress.
  # Keep added read fields in storage and reads, but echo their input shape here.
  def send_acknowledgment(%{"message" => %{"message" => %{"progress" => %{"segments" => segments}}}} = response,
        %{"message" => %{"progress" => %{"segments" => incoming}}})
      when is_list(segments) and is_list(incoming) do
    segments = segments |> Enum.with_index() |> Enum.map(fn {segment, index} ->
      original = Enum.at(incoming, index, %{})
      if is_map(segment) and is_map(original) do
        Map.drop(segment, ["step", "plan_revision"] -- Map.keys(original))
      else
        segment
      end
    end)
    put_in(response, ["message", "message", "progress", "segments"], segments)
  end

  def send_acknowledgment(response, _body), do: response

  # Only a linked append is a new report. Carried widths may be recalculated
  # by clients, so use the report identity rather than the rendered width.
  defp snapshot(%{"progress" => %{"segments" => segments}} = message, previous, revision)
       when is_list(segments) do
    if writable_progress?(message, previous) do
      stored = case get_in(previous, ["progress", "segments"]) do
        value when is_list(value) -> value
        _ -> []
      end
      carried = Enum.zip(Enum.take(segments, length(stored)), stored)
      appended? = length(segments) == length(stored) + 1 and
        Enum.all?(carried, fn {incoming, old} -> same_report?(incoming, old) end)

      segments = segments |> Enum.with_index() |> Enum.map(fn {segment, index} ->
        old = Enum.at(stored, index)
        cond do
          is_map(old) and same_report?(segment, old) ->
            Map.merge(segment, Map.take(old, ["step", "plan_revision"]))

          appended? and is_map(segment) and index == length(stored) and is_binary(plan(message)["current_step"]) ->
            Map.merge(segment, %{"step" => plan(message)["current_step"], "plan_revision" => revision})

          true -> segment
        end
      end)

      put_in(message, ["progress", "segments"], segments)
    else
      message
    end
  end

  defp snapshot(message, _previous, _revision), do: message

  defp same_report?(incoming, old) when is_map(incoming) and is_map(old) do
    if Map.has_key?(old, "visit_at") and Map.has_key?(old, "reported_percent") do
      Map.take(incoming, ["visit_at", "reported_percent"]) ==
        Map.take(old, ["visit_at", "reported_percent"])
    else
      Map.drop(incoming, ["step", "plan_revision"]) == Map.drop(old, ["step", "plan_revision"])
    end
  end

  defp same_report?(_, _), do: false

  defp plan(%{"progress" => %{"plan" => plan}}) when is_map(plan), do: plan
  defp plan(_), do: %{}

  # current_step and current_steps never drift apart. current_steps wins when
  # both are sent and current_step becomes its first entry. A lone current_step
  # drops any stored current_steps (absent reads as [current_step]); a null
  # current_steps clears both unless current_step is also sent.
  defp sync_current(%{"current_steps" => steps} = edits) when is_list(steps),
    do: Map.put(edits, "current_step", List.first(steps))

  defp sync_current(%{"current_steps" => nil} = edits),
    do: Map.put_new(edits, "current_step", nil)

  defp sync_current(%{"current_step" => _} = edits), do: Map.put(edits, "current_steps", nil)
  defp sync_current(edits), do: edits

  # Every plan member must be listed here: current_steps accepts nil or a list
  # of strings, like done_steps. Unknown members are refused.
  defp valid_edits?(edits) when is_map(edits) do
    Enum.all?(edits, fn
      {"steps", nil} -> true
      {"steps", steps} when is_list(steps) -> Enum.all?(steps, &is_binary/1)
      {"current_step", step} -> is_nil(step) or is_binary(step)
      {"current_steps", nil} -> true
      {"current_steps", steps} when is_list(steps) -> Enum.all?(steps, &is_binary/1)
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
