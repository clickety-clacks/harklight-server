defmodule AttentionServer.ChoicesOtherTest do
  # Choices plus automatic Other, and a note on every choice
  # (docs/client-api-v2.md §5 "Choices and Other", features.choice_notes).
  use ExUnit.Case, async: false

  alias AttentionServer.{
    Engine,
    JSON,
    Message,
    Relay,
    RelayReaders,
    SharedAnswers,
    SharedMessages
  }

  alias AttentionServer.ClientAPI.{Reads, Resources, Writes}

  @handle "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @other %{"id" => "harklight:other", "label" => "Other", "kind" => "text"}
  @yes %{"id" => "yes", "label" => "Yes", "kind" => "value", "value" => %{"pick" => "yes"}}
  @no %{"id" => "no", "label" => "No", "kind" => "value", "value" => "no"}
  @reply %{"id" => "reply", "label" => "Reply", "kind" => "text"}

  defp descriptor(actions), do: %{"schema" => "attention-client.actions/1", "actions" => actions}

  defp request_message(actions, extra \\ %{}) do
    Map.merge(
      %{
        "sender_id" => "app:test",
        "message_id" => "m",
        "created_at" => 1,
        "title" => "Q",
        "message_type" => "request",
        "answer_ui" => descriptor(actions)
      },
      extra
    )
  end

  defp admitted_actions(message) do
    {admitted, []} = Message.admit_answer_ui(message, [])
    get_in(admitted, ["answer_ui", "actions"])
  end

  describe "admission adds Other" do
    test "a request with choices and no text action gets the reserved Other last" do
      assert admitted_actions(request_message([@yes, @no])) == [@yes, @no, @other]
    end

    test "a request's single text action is its Other, keeping its id and position" do
      assert admitted_actions(request_message([@reply, @yes])) == [
               %{@reply | "label" => "Other"},
               @yes
             ]

      # Sending Harklight's own Other back is unchanged.
      assert admitted_actions(request_message([@yes, @other])) == [@yes, @other]
    end

    test "an open question, an FYI, an untyped message and a UI/1 screen are unchanged" do
      open = request_message([@reply])
      assert admitted_actions(open) == [@reply]

      fyi = %{
        request_message([])
        | "message_type" => "fyi",
          "answer_ui" => Message.seen_descriptor()
      }

      assert Message.admit_answer_ui(fyi, []) == {fyi, []}

      untyped = Map.delete(request_message([@yes]), "message_type")
      assert Message.admit_answer_ui(untyped, []) == {untyped, []}

      # A UI/1 screen that cannot be shown degrades to the plain Reply, never
      # to the Other of a choices request.
      screen = request_message([]) |> Map.put("answer_ui", %{"schema" => "attention-client.ui/1"})
      {degraded, [_warning]} = Message.admit_answer_ui(screen, [])
      refute JSON.encode!(degraded) =~ "harklight:other"
    end
  end

  describe "validation" do
    test "more than one text action alongside choices is refused with a typed reason" do
      second = %{"id" => "why", "label" => "Why", "kind" => "text"}

      assert {:error, {:typed_message, "request_multiple_text_actions", reason}} =
               Message.validate_typed_message(request_message([@yes, @reply, second]))

      assert reason =~ "Other"

      # Without choices, today's descriptors stay valid.
      assert :ok = Message.validate_typed_message(request_message([@reply, second]))
      assert :ok = Message.validate_typed_message(request_message([@yes, @reply]))
    end

    test "the harklight: id prefix is reserved for the exact Other action" do
      assert :ok = Message.validate_typed_message(request_message([@yes, @other]))

      for action <- [
            %{@yes | "id" => "harklight:yes"},
            %{@other | "label" => "Something else"},
            %{"id" => "harklight:other", "label" => "Other", "kind" => "value", "value" => 1}
          ] do
        assert {:error, {:typed_message, "request_answer_ui_invalid", reason}} =
                 Message.validate_typed_message(request_message([@no, action]))

        assert reason =~ "reserved id prefix"
      end
    end
  end

  describe "requests and answers on a relay" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "harklight-choices-other-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      assert {:ok, relay} =
               Relay.start_link(
                 store_path: Path.join(dir, "state.sqlite3"),
                 agent_fixture_mode: true
               )

      assert :ok = Relay.setup_person(relay, "A")
      assert :ok = Relay.setup_device(relay, "A", "origin")
      assert :ok = Relay.setup_device(relay, "A", "reader")
      assert :ok = Relay.setup_sender(relay, "origin", "app:test")
      on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)
      %{relay: relay}
    end

    test "a send and every revision get Other; a revision with two text actions is refused",
         %{relay: relay} do
      forward(relay, "pick", 1, %{"message_type" => "request", "answer_ui" => descriptor([@yes])})
      assert stored_actions(relay, "pick") == [@yes, @other]

      # A revision that replaces the choices gets Other again.
      assert %{"type" => "ok", "revision" => 2} =
               revise(relay, "pick", 2, 1, %{"answer_ui" => descriptor([@no])})

      assert stored_actions(relay, "pick") == [@no, @other]

      # A revision that keeps the stored screen keeps exactly one Other.
      assert %{"type" => "ok", "revision" => 3} = revise(relay, "pick", 3, 2, %{"body" => "More"})
      assert stored_actions(relay, "pick") == [@no, @other]

      second = %{"id" => "why", "label" => "Why", "kind" => "text"}

      assert %{"type" => "error", "code" => "request_multiple_text_actions"} =
               revise(relay, "pick", 4, 3, %{"answer_ui" => descriptor([@no, @reply, second])})

      assert stored_actions(relay, "pick") == [@no, @other]
    end

    test "a choice's note is stored beside its raw value and served to the origin and the person",
         %{relay: relay} do
      forward(relay, "pick", 1, %{
        "message_type" => "request",
        "answer_ui" => descriptor([@yes, @no])
      })

      item = item_id(relay, "pick")
      {:ok, [_delivery], cursor} = RelayReaders.events(relay, "origin", 0)

      assert {:ok, 200, %{"item" => answered}, false} =
               Writes.answer(relay, "reader", item, 1, {:choice, "yes", "After lunch"}, key())

      assert answered["terminal"]["answer"] ==
               %{"kind" => "choice", "id" => "yes", "label" => "Yes", "note" => "After lunch"}

      assert %{answer: %{"pick" => "yes"}, answer_path: "choice", answer_note: "After lunch"} =
               stored_terminal(relay, "pick")

      # Today's frame: only the origin gets the raw answer, and its note beside it.
      {:ok, origin_events, _} = RelayReaders.events(relay, "origin", cursor)

      origin =
        Enum.find(origin_events, &(&1["message_id"] == "pick" and &1["type"] == "lifecycle"))

      assert origin["answer"] == %{"pick" => "yes"}
      assert origin["answer_note"] == "After lunch"

      {:ok, reader_events, _} = RelayReaders.events(relay, "reader", 0)

      reader =
        Enum.find(reader_events, &(&1["message_id"] == "pick" and &1["type"] == "lifecycle"))

      refute Map.has_key?(reader, "answer")
      refute Map.has_key?(reader, "answer_note")

      # The first answer settles the request; a later choice and note is refused.
      assert {:error, "already_answered", nil, false} =
               Writes.answer(relay, "reader", item, 1, {:choice, "no", "Changed"}, key())
    end

    test "a request stored with choices and Reply before this change still answers either way",
         %{relay: relay} do
      # An untyped message is stored exactly as sent, as an earlier Server
      # stored every request: choices plus a Reply labelled Reply.
      for {id, n} <- [{"old", 1}, {"old-text", 2}],
          do: forward(relay, id, n, %{"answer_ui" => descriptor([@yes, @reply])})

      assert stored_actions(relay, "old") == [@yes, @reply]

      assert {:ok, 200, %{"item" => noted}, false} =
               Writes.answer(
                 relay,
                 "reader",
                 item_id(relay, "old"),
                 1,
                 {:choice, "yes", "Sure"},
                 key()
               )

      assert %{"kind" => "choice", "id" => "yes", "note" => "Sure"} = noted["terminal"]["answer"]

      assert {:ok, 200, %{"item" => written}, false} =
               Writes.answer(
                 relay,
                 "reader",
                 item_id(relay, "old-text"),
                 1,
                 {:comment, "Later"},
                 key()
               )

      assert written["terminal"]["answer"] == %{"kind" => "reply", "text" => "Later"}
      refute Map.has_key?(stored_terminal(relay, "old-text"), :answer_note)
    end

    test "an answer stored before notes keeps its outcome", %{relay: relay} do
      forward(relay, "pick", 1, %{"message_type" => "request", "answer_ui" => descriptor([@yes])})

      assert {:ok, 200, _, false} =
               Writes.answer(relay, "reader", item_id(relay, "pick"), 1, {:choice, "yes"}, key())

      record = :sys.get_state(relay).store.engine.messages[{"A", "app:test", "pick"}]
      refute Map.has_key?(record.terminal, :answer_note)

      assert Resources.answer_outcome(record, record.terminal) ==
               %{"kind" => "choice", "id" => "yes", "label" => "Yes"}
    end

    test "/v2/me advertises choice_notes", %{relay: relay} do
      assert {:ok, %{"features" => %{"choice_notes" => true}}} = Reads.me(relay, "reader")
    end
  end

  describe "shared messages" do
    @sender "10000000-0000-4000-8000-000000000001"
    @first "10000000-0000-4000-8000-000000000002"
    @second "10000000-0000-4000-8000-000000000003"
    @organization "20000000-0000-4000-8000-000000000001"

    test "each recipient's choice carries its own note, and the sender reads every one" do
      engine = shared_people(Engine.new())

      assert {:ok, engine} =
               Engine.replace_hosted_organization(
                 engine,
                 "org",
                 [@sender, @first, @second],
                 @organization
               )

      message = %{
        "title" => "Launch",
        "message_type" => "request",
        "answer_ui" => descriptor([@yes, @no])
      }

      {message, []} = Message.admit_answer_ui(message, [])
      assert get_in(message, ["answer_ui", "actions"]) == [@yes, @no, @other]

      attrs = %{
        :id => "shared-a",
        :sender_person => @sender,
        :sender_key => "sender-key",
        :sender_id => "app:test",
        :message => message,
        :answer_policy => :everyone,
        "created_at_ms" => 1
      }

      assert {:ok, engine, record, _} =
               SharedMessages.create(engine, attrs, [@first, @second], nil)

      first = engine.shared_recipients[{record.id, @first}]

      assert {:ok, engine, first_id} =
               SharedAnswers.answer(
                 engine,
                 record,
                 first,
                 @first,
                 1,
                 {:choice, "yes", "With a caveat"},
                 10
               )

      record = engine.shared_messages[record.id]
      second = engine.shared_recipients[{record.id, @second}]

      assert {:ok, engine, _} =
               SharedAnswers.answer(engine, record, second, @second, 1, {:comment, "Neither"}, 11)

      assert %{"kind" => "choice", "id" => "yes", "note" => "With a caveat"} =
               engine.shared_answers[first_id].outcome

      assert engine.shared_answers[first_id].raw == {:stored, %{"pick" => "yes"}}

      %{answers: answers} =
        SharedAnswers.sender_projection(engine, engine.shared_messages[record.id])

      by_person = Map.new(answers, &{&1["person_id"], &1["terminal"]})

      assert %{"answer" => %{"pick" => "yes"}, "outcome" => %{"note" => "With a caveat"}} =
               by_person[@first]

      assert %{"answer" => "Neither", "outcome" => %{"kind" => "reply", "text" => "Neither"}} =
               by_person[@second]
    end

    test "a UI/1 answer's selections show on every answer terminal" do
      engine = shared_people(Engine.new())

      assert {:ok, engine} =
               Engine.replace_hosted_organization(engine, "org", [@sender, @first, @second], @organization)

      attrs = %{
        :id => "shared-ui1",
        :sender_person => @sender,
        :sender_key => "sender-key",
        :sender_id => "app:test",
        :message => %{
          "title" => "Pick a cover",
          "message_type" => "request",
          "answer_ui" => %{"schema" => "attention-client.ui/1"}
        },
        :answer_policy => :everyone,
        "created_at_ms" => 1
      }

      assert {:ok, engine, record, _} = SharedMessages.create(engine, attrs, [@first, @second], nil)
      first = engine.shared_recipients[{record.id, @first}]
      selections = [%{"input" => "cover", "action" => "blue"}]

      assert {:ok, engine, id} =
               SharedAnswers.answer(engine, record, first, @first, 1, {:result, %{"c" => "blue"}, selections}, 10)

      assert engine.shared_answers[id]["selections"] == selections
      record = engine.shared_messages[record.id]

      %{answers: [sent]} = SharedAnswers.sender_projection(engine, record)
      assert %{"selections" => ^selections, "answer" => %{"c" => "blue"}} = sent["terminal"]

      second = engine.shared_recipients[{record.id, @second}]
      %{answers: [seen]} = SharedAnswers.person_projection(engine, record, second, @second)
      assert %{"selections" => ^selections} = seen["terminal"]
    end

    test "a note on Seen or an unknown choice is refused" do
      message = %{"answer_ui" => descriptor([@yes, @other])}
      assert Message.note_choice?(message, "yes")
      refute Message.note_choice?(message, "harklight:other")
      refute Message.note_choice?(message, "missing")
      refute Message.note_choice?(%{"answer_ui" => Message.seen_descriptor()}, "seen")
      refute Message.note_choice?(%{"answer_ui" => %{"schema" => "attention-client.ui/1"}}, "yes")
    end
  end

  defp shared_people(engine) do
    Enum.zip([@sender, @first, @second], ["a", "b", "c"])
    |> Enum.reduce(engine, fn {person, letter}, acc ->
      assert {:ok, next, _} =
               Engine.hosted_account_create(
                 acc,
                 "account-" <> letter,
                 false,
                 person,
                 String.duplicate(letter, 64)
               )

      next
    end)
  end

  defp op(n), do: "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp key do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)
    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  defp request(relay, device, frame) do
    assert {:ok, line} =
             Relay.request_line(relay, device, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")

    assert {:ok, response} = JSON.decode_line(line)
    response
  end

  defp forward(relay, id, n, message) do
    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(n),
               "session_handle" => @handle,
               "message" =>
                 Map.merge(
                   %{
                     "sender_id" => "app:test",
                     "message_id" => id,
                     "created_at" => n,
                     "title" => "Q"
                   },
                   message
                 )
             })
  end

  defp revise(relay, id, n, base, changes) do
    request(relay, "origin", %{
      "type" => "conversation_revise",
      "op_id" => op(100 + n),
      "sender_id" => "app:test",
      "message_id" => id,
      "base_revision" => base,
      "message" =>
        Map.merge(
          %{
            "sender_id" => "app:test",
            "message_id" => id,
            "created_at" => n,
            "title" => "Q #{n}"
          },
          changes
        )
    })
  end

  defp record(relay, id), do: :sys.get_state(relay).store.engine.messages[{"A", "app:test", id}]
  defp stored_actions(relay, id), do: get_in(record(relay, id).message, ["answer_ui", "actions"])
  defp stored_terminal(relay, id), do: record(relay, id).terminal

  defp item_id(relay, message_id) do
    {:ok, %{"items" => items}} = Reads.inbox(relay, "reader")
    Enum.find_value(items, &(&1["message"]["message_id"] == message_id && &1["item_id"]))
  end
end
