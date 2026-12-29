defmodule AttentionServer.SharedAnswers do
  @moduledoc false

  alias AttentionServer.{ChoiceGroups, Engine, Message}
  alias AttentionServer.ClientAPI.PeopleProfiles

  def answer(engine, record, recipient, person, revision, value, at, files \\ []) do
    with :ok <- answer_precondition(engine, record, recipient, person, revision),
         {:ok, raw, outcome} <- format_answer(record.message, value) do
      id = answer_id(record.id, person, revision)
      answer =
        %{
          "answer_author" => "person",
          id: id, shared_id: record.id, person: person, request_revision: revision,
          at_ms: at, speaker: PeopleProfiles.speaker(engine, person), raw: raw, outcome: outcome
        }
        |> AttentionServer.ConversationFiles.put_entry(files)
        |> put_selections(value)
        |> AttentionServer.AnswerInput.put(AttentionServer.AnswerInput.from_value(value))

      {:ok, put_answer(engine, record, recipient, answer), id}
    end
  end

  defp put_answer(engine, record, recipient, answer) do
    next = Engine.put_row(engine, :shared_answers, answer.id, answer)

    if record.answer_policy == :everyone do
      Engine.put_row(next, :shared_recipients, {record.id, answer.person}, Map.put(recipient, :answer_id, answer.id))
    else
      Engine.put_row(next, :shared_messages, record.id, Map.put(record, :answer_id, answer.id))
    end
  end

  def next_default(engine, groups? \\ false) do
    engine
    |> pending_defaults(groups?)
    |> Enum.map(fn {_, _, _, default} -> default.at end)
    |> Enum.min(fn -> nil end)
  end

  def apply_defaults(engine, now, groups? \\ false) do
    engine
    |> pending_defaults(groups?)
    |> Enum.filter(fn {_, _, _, default} -> default.at <= now end)
    |> Enum.reduce({engine, []}, fn {record, recipient, person, default}, {next, ids} ->
      id = answer_id(record.id, person, record.revision)
      outcome = %{"kind" => "default", "value" => default.value}
      outcome = if is_binary(default.text), do: Map.put(outcome, "text", default.text), else: outcome
      answer = %{
        id: id, shared_id: record.id, person: person, request_revision: record.revision,
        at_ms: now, speaker: %{"kind" => "server", "id" => engine.relay_instance_id, "display_name" => "Harklight Server"},
        raw: {:stored, default.value}, outcome: outcome
      }

      {put_answer(next, record, recipient, answer), [id | ids]}
    end)
  end

  defp pending_defaults(engine, groups?) do
    for {{message_id, person}, recipient} <- engine.shared_recipients,
        not Map.has_key?(recipient, :frozen),
        %{answer_policy: :everyone} = record <- [engine.shared_messages[message_id]],
        groups? or not Map.has_key?(record, :group_id),
        available?(engine, record, recipient, person),
        accepted = Map.get(record, :revision_accepted_at_ms, record["created_at_ms"]),
        %{at: _} = default <- [Message.default_answer(record.message, accepted)],
        do: {record, recipient, person, default}
  end

  defp answer_precondition(engine, record, recipient, person, revision) do
    cond do
      record.revision != revision -> {:error, :stale_request}
      not eligible?(record.answer_policy, person) -> {:error, :forbidden}
      answer = resolved_answer(engine, record, recipient) ->
        {:answer_conflict, person_terminal(answer, person)}

      Map.has_key?(record, :terminal) -> {:error, :already_closed}
      true -> :ok
    end
  end

  def available?(engine, record, recipient, person) do
    eligible?(record.answer_policy, person) and not Map.has_key?(record, :terminal) and
      is_nil(resolved_answer(engine, record, recipient))
  end

  defp eligible?(nil, _person), do: false
  defp eligible?({:named, people}, person), do: person in people
  defp eligible?(_policy, _person), do: true

  defp resolved_answer(engine, record, recipient) do
    id = if record.answer_policy == :everyone, do: Map.get(recipient, :answer_id), else: Map.get(record, :answer_id)
    engine.shared_answers[id]
  end

  def person_projection(engine, record, recipient, person) do
    case Map.get(recipient, :frozen) do
      %{answers: answers, effective_answer_id: id} ->
        %{terminal: terminal_for_person(record, engine.shared_answers[id], person),
          answers: projected_answers(engine, answers, {:person, person})}

      _ ->
        answer = resolved_answer(engine, record, recipient)
        terminal = terminal_for_person(record, answer, person)
        %{terminal: terminal, answers: projected_answers(engine, answer_ids(engine, record), {:person, person})}
    end
  end

  def sender_projection(engine, record) do
    {answer_id, ids} =
      if Map.has_key?(record, :sender_frozen_revision) do
        {Map.get(record, :sender_frozen_answer_id), Map.get(record, :sender_frozen_answers, [])}
      else
        {Map.get(record, :answer_id), answer_ids(engine, record)}
      end

    terminal =
      cond do
        get_in(record, [:terminal, "state"]) == "retracted" -> record.terminal
        answer = engine.shared_answers[answer_id] -> sender_terminal(answer)
        true -> Map.get(record, :terminal)
      end

    %{terminal: terminal, answers: projected_answers(engine, ids, :sender)}
  end

  def freeze_person(engine, record, recipient) do
    answer = resolved_answer(engine, record, recipient)
    %{answers: answer_ids(engine, record), effective_answer_id: answer && answer.id}
  end

  def answer_ids(engine, %{answer_policy: :everyone, id: id}) do
    ids =
      for {{^id, person}, %{answer_id: answer_id}} <- engine.shared_recipients,
          do: {person, answer_id}

    Enum.sort(ids)
  end

  def answer_ids(_engine, _record), do: []

  defp projected_answers(engine, ids, direction) do
    for {person, id} <- ids, answer = engine.shared_answers[id] do
      terminal =
        case direction do
          :sender -> sender_terminal(answer)
          {:person, viewer} -> person_terminal(answer, viewer)
        end

      %{"person_id" => person, "terminal" => terminal}
    end
  end

  defp terminal_for_person(%{terminal: %{"state" => "retracted"} = terminal}, _answer, _person),
    do: terminal

  defp terminal_for_person(_record, %{} = answer, person), do: person_terminal(answer, person)

  defp terminal_for_person(%{terminal: %{"state" => "cleared"} = terminal}, nil, _person),
    do: Map.put(terminal, "by_this_person", false)

  defp terminal_for_person(record, nil, _person), do: Map.get(record, :terminal)

  def person_terminal(answer, viewer) do
    %{
      "state" => "answered", "at_ms" => answer.at_ms, "answer_id" => answer.id,
      "speaker" => answer.speaker, "answer" => wire_outcome(answer.outcome),
      "by_this_person" => answer.speaker["kind"] == "person" and answer.person == viewer
    }
    |> Map.put("answer_author", Map.get(answer, "answer_author", "unknown"))
    |> AttentionServer.AnswerInput.put(Map.get(answer, "answer_input"))
    |> with_selections(answer)
    |> with_files(answer)
  end

  # UI/1 selections (features.ui1_selections), under a string key so an older
  # Server can still read the stored answer.
  defp put_selections(answer, {:result, _value, selections}),
    do: Map.put(answer, "selections", selections)

  defp put_selections(answer, _value), do: answer

  defp with_files(terminal, answer), do: AttentionServer.ConversationFiles.put_entry(terminal,
    AttentionServer.ClientAPI.SharedAttachments.wire(Map.get(answer, "files", [])))

  defp with_selections(terminal, %{"selections" => selections}),
    do: Map.put(terminal, "selections", selections)

  defp with_selections(terminal, _answer), do: terminal

  def sender_terminal(answer) do
    delivery = Map.merge(%{"delivered" => Map.get(answer, :served, false)}, Map.get(answer, :handoff, %{}))
    result = %{
      "state" => "answered", "at_ms" => answer.at_ms, "answer_id" => answer.id,
      "speaker" => answer.speaker, "outcome" => wire_outcome(answer.outcome), "delivery" => delivery
    }
    |> Map.put("answer_author", Map.get(answer, "answer_author", "unknown"))
    |> AttentionServer.AnswerInput.put(Map.get(answer, "answer_input"))
    |> with_selections(answer)
    |> with_files(answer)

    case answer.raw do
      :absent -> result
      {:stored, value} -> Map.put(result, "answer", value)
    end
  end

  # The Seen action's outcome is stored as kind "seen", as Servers before the
  # rename stored it, and is sent as "acknowledged".
  defp wire_outcome(%{"kind" => "seen"} = outcome), do: %{outcome | "kind" => "acknowledged"}
  defp wire_outcome(outcome), do: outcome

  def event(answer, record \\ %{}) do
    %{
      "item_id" => answer.shared_id, "answer_id" => answer.id, "person_id" => answer.person,
      "request_revision" => answer.request_revision, "terminal" => sender_terminal(answer)
    }
    |> then(&AttentionServer.Mementos.agent_entry(record, &1))
  end

  def mark_served(engine, ids) do
    Enum.reduce(ids, engine, fn id, next ->
      case next.shared_answers[id] do
        %{} = answer -> Engine.put_row(next, :shared_answers, id, Map.put(answer, :served, true))
        nil -> next
      end
    end)
  end

  def receipt(engine, %{served: true} = answer, handoff) do
    prior = Map.get(answer, :handoff)

    {status, effective} =
      cond do
        is_nil(prior) -> {"recorded", handoff}
        prior == handoff -> {"already_recorded", prior}
        prior["outcome"] == "handed" -> {"superseded", prior}
        handoff["outcome"] == "handed" -> {"recorded", handoff}
        true -> {"superseded", prior}
      end

    next = Engine.put_row(engine, :shared_answers, answer.id, Map.put(answer, :handoff, effective))
    {:ok, next, %{"status" => status, "stage_outcome" => effective["outcome"]}}
  end

  def receipt(_engine, _answer, _handoff), do: {:error, :not_answered}

  def valid?(%Engine{} = engine, id, %{
        id: id, shared_id: shared_id, person: person, request_revision: revision,
        at_ms: at, speaker: speaker, outcome: outcome, raw: raw
      }) do
    case engine.shared_messages[shared_id] do
      %{revision: current} ->
        is_binary(id) and revision in 1..current and is_integer(at) and
          is_map(outcome) and (raw == :absent or match?({:stored, _}, raw)) and
          valid_speaker?(speaker, person) and Map.has_key?(engine.shared_recipients, {shared_id, person})
      nil -> false
    end
  end

  def valid?(_, _, _), do: false

  defp valid_speaker?(%{"kind" => "person", "id" => person}, person), do: true
  defp valid_speaker?(%{"kind" => "server"}, _person), do: true
  defp valid_speaker?(_, _), do: false

  def answer_id(shared_id, person, revision) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({shared_id, person, revision}))
    "answer_" <> Base.url_encode64(hash, padding: false)
  end

  defp format_answer(_message, :no_comment), do: {:ok, :absent, %{"kind" => "no_comment"}}
  defp format_answer(_message, {:comment, text}), do: {:ok, {:stored, text}, %{"kind" => "reply", "text" => text}}

  defp format_answer(%{"answer_ui" => %{"schema" => "attention-client.ui/1"}}, {:result, value}),
    do: {:ok, {:stored, value}, %{"kind" => "result", "value" => value}}

  defp format_answer(message, {:result, value, _selections}), do: format_answer(message, {:result, value})

  defp format_answer(%{"answer_ui" => %{"actions" => actions}}, {:choice, id}) when is_list(actions) do
    case Enum.find(actions, &match?(%{"id" => ^id, "kind" => "value", "value" => _}, &1)) do
      %{"value" => value} when id == "seen" -> {:ok, {:stored, value}, %{"kind" => "seen"}}
      %{"value" => value} = action ->
        {:ok, {:stored, value}, Map.merge(%{"kind" => "choice", "id" => id}, Map.take(action, ["label"]))}
      _ -> {:error, :invalid_field, "choice"}
    end
  end

  # A note goes with a listed choice only; the stored value stays the choice's
  # value and the note is part of that person's answer outcome.
  defp format_answer(message, {:choice, id, note}) do
    with {:ok, raw, outcome} <- format_answer(message, {:choice, id}) do
      if Message.note_choice?(message, id),
        do: {:ok, raw, Map.put(outcome, "note", note)},
        else: {:error, :invalid_field, "comment"}
    end
  end

  defp format_answer(message, {:groups, _} = value) do
    with {:ok, raw, outcomes} <- ChoiceGroups.answer(message, value),
         do: {:ok, {:stored, raw}, ChoiceGroups.outcome(outcomes)}
  end

  defp format_answer(_message, {:choice, _}), do: {:error, :invalid_field, "choice"}
  defp format_answer(_message, {:result, _}), do: {:error, :invalid_field, "result"}
end
