defmodule AttentionServer.Mementos do
  @moduledoc false

  alias AttentionServer.BouncePolicy

  def agent_revision(record), do: Map.get(record, "agent_revision", Map.get(record, :revision, 1))

  def only?(old, old_files, message, files) do
    Map.has_key?(message, "mementos") and
      BouncePolicy.same_substance?(old, old_files, message, files)
  end

  # Person revisions continue to name visible content. Once metadata diverges,
  # the agent's independent sequence retains every accepted revision.
  def advance(previous, updated, metadata_only?) do
    if metadata_only? or Map.has_key?(previous, "agent_revision") do
      history = Map.get_lazy(previous, "agent_history", fn -> initial_history(previous) end)
      revision = agent_revision(previous) + 1
      updated
      |> Map.put("agent_revision", revision)
      |> Map.put("agent_history", Map.put(history, revision, snapshot(updated)))
    else
      updated
    end
  end

  def agent_entry(record, entry, explicit \\ nil)
  def agent_entry(_record, nil, _explicit), do: nil
  def agent_entry(record, entry, explicit) do
    case entry["request_revision"] do
      n when is_integer(n) ->
        revision = explicit || Map.get(entry, "agent_request_revision") || agent_for_person(record, n)
        entry |> Map.put("request_revision", revision) |> Map.delete("agent_request_revision")
      _ -> entry
    end
  end

  def agent_for_person(record, person_revision) do
    record
    |> Map.get("agent_history", %{})
    |> Enum.filter(fn {_n, snapshot} -> snapshot["person_revision"] == person_revision end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.min(fn -> person_revision end)
  end

  def current_agent_for_person(record, person_revision) do
    if person_revision == Map.get(record, :revision, 1),
      do: agent_revision(record), else: agent_for_person(record, person_revision)
  end

  # Facts in the person log retain the visible revision, with an explicit
  # agent reference so later projections never translate that number twice.
  def person_event(record, event) do
    agent = event["request_revision"]
    person = person_revision(record, agent)
    event = Map.put(event, "request_revision", person)
    if agent != person, do: Map.put(event, "agent_request_revision", agent), else: event
  end

  def person_revision(record, agent_revision) do
    case agent_snapshot(record, agent_revision) do
      %{"person_revision" => revision} -> revision
      _ -> agent_revision
    end
  end

  def agent_snapshot(record, revision) do
    case Map.get(record, "agent_history") do
      nil -> nil
      history -> Map.get(history, revision)
    end
  end

  def person_record(record) do
    record
    |> Map.drop(["agent_revision", "agent_history"])
    |> Map.update(:message, %{}, &AttentionServer.Message.for_person/1)
    |> Map.update(:revisions, %{}, fn revisions ->
      Map.new(revisions, fn {n, message} -> {n, AttentionServer.Message.for_person(message)} end)
    end)
  end

  defp initial_history(%{revisions: revisions} = record) do
    Map.new(revisions, fn {n, message} ->
      {n, %{"message" => message, "files" => get_in(record, [:files_by_revision, n]) || [], "person_revision" => n}}
    end)
  end

  defp initial_history(record) do
    historical = Map.get(record, :history, %{})
    Map.new(historical, fn {n, past} -> {n, snapshot(Map.put(past, :revision, n))} end)
    |> Map.put(record.revision, snapshot(record))
  end

  defp snapshot(record) do
    %{"message" => record.message, "files" => Map.get(record, :files) ||
      get_in(record, [:files_by_revision, record.revision]) || [], "person_revision" => record.revision}
  end
end
