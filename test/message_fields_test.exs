defmodule AttentionServer.MessageFieldsTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{Engine, Message, Placement}

  test "operation ids accept any well-formed UUID, not only version 4" do
    assert Message.uuid?("123e4567-e89b-12d3-a456-426614174000")
    assert Message.uuid?("6ba7b810-9dad-11d1-80b4-00c04fd430c8")
    assert Message.uuid?("0194f3a0-7c11-7d2e-9a3b-5f6e1d2c3b4a")
    refute Message.uuid?("not-a-uuid")
    refute Message.uuid?("123e4567e89b12d3a456426614174000")
    refute Message.uuid?(nil)
  end

  @answer_ui %{
    "schema" => "attention-client.actions/1",
    "actions" => [
      %{"id" => "choice", "label" => "Later", "kind" => "value", "value" => %{"n" => 2}},
      %{
        "id" => "choice-again",
        "label" => "Later too",
        "kind" => "value",
        "value" => %{"n" => 2}
      },
      %{"id" => "reply", "label" => "Reply", "kind" => "text"}
    ]
  }

  @seen_answer_ui %{
    "schema" => "attention-client.actions/1",
    "actions" => [
      %{
        "id" => "seen",
        "label" => "Seen",
        "kind" => "value",
        "value" => %{"acknowledgment" => "seen"}
      }
    ]
  }

  @ui1_answer_ui %{
    "schema" => "attention-client.ui/1",
    "inputs" => [%{"kind" => "text", "id" => "reply", "label" => "Reply"}]
  }

  defp message do
    %{
      "sender_id" => "app:test",
      "message_id" => "message-1",
      "created_at" => 1,
      "title" => "A request",
      "answer_ui" => @answer_ui
    }
  end

  defp typed_error_code(message) do
    assert {:error, {:typed_message, code, _reason}} = Message.validate_typed_message(message)
    code
  end

  test "typed messages require the exact type-specific answer controls" do
    fyi =
      message()
      |> Map.put("message_type", "fyi")
      |> Map.put("answer_ui", @seen_answer_ui)

    request = Map.put(message(), "message_type", "request")

    assert :ok = Message.validate(fyi)
    assert :ok = Message.validate_typed_message(fyi)
    assert :ok = Message.validate(request)
    assert :ok = Message.validate_typed_message(request)

    for invalid_type <- ["notice", nil, "FYI", "", 7, false, []] do
      assert {:error, {:typed_message, "message_type_invalid", _}} =
               Message.validate_present_message_type(
                 Map.put(request, "message_type", invalid_type)
               )
    end

    assert "fyi_has_answer_controls" ==
             typed_error_code(Map.put(fyi, "answer_ui", @answer_ui))

    assert "fyi_has_answer_controls" ==
             typed_error_code(Map.delete(fyi, "answer_ui"))

    no_controls = request |> Map.delete("answer_ui")
    assert "request_needs_answer_controls" == typed_error_code(no_controls)

    unsupported =
      request
      |> Map.put("answer_ui", %{"schema" => "attention-client.forms/2"})

    # A version this Server does not know is not refused; the client shows it
    # or offers the plain reply.
    assert :ok = Message.validate_typed_message(unsupported)

    ui1_request = Map.put(request, "answer_ui", @ui1_answer_ui)
    assert :ok = Message.validate_typed_message(ui1_request)
    assert :ok = Message.validate_ui1_controls(ui1_request)

    ui1_without_inputs =
      Map.put(request, "answer_ui", %{"schema" => "attention-client.ui/1", "inputs" => []})

    assert :ok = Message.validate_typed_message(ui1_without_inputs)

    assert {:error, {:typed_message, "request_needs_answer_controls", _}} =
             Message.validate_ui1_controls(ui1_without_inputs)

    empty =
      Map.put(request, "answer_ui", %{"schema" => "attention-client.actions/1", "actions" => []})

    assert "request_needs_answer_controls" == typed_error_code(empty)

    malformed =
      Map.put(request, "answer_ui", %{
        "schema" => "attention-client.actions/1",
        "actions" => [%{"id" => "reply", "kind" => "text"}]
      })

    assert "request_answer_ui_invalid" == typed_error_code(malformed)

    duplicate_id =
      Map.put(request, "answer_ui", %{
        "schema" => "attention-client.actions/1",
        "actions" => [
          %{"id" => "reply", "label" => "Reply", "kind" => "text"},
          %{"id" => "reply", "label" => "Again", "kind" => "text"}
        ]
      })

    assert "request_answer_ui_invalid" == typed_error_code(duplicate_id)

    extra_member =
      Map.put(request, "answer_ui", %{
        "schema" => "attention-client.actions/1",
        "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text", "extra" => true}]
      })

    assert "request_answer_ui_invalid" == typed_error_code(extra_member)

    for invalid_actions <- [
          "reply",
          [nil],
          [%{"label" => "Reply", "kind" => "text"}],
          [%{"id" => "", "label" => "Reply", "kind" => "text"}],
          [%{"id" => 7, "label" => "Reply", "kind" => "text"}],
          [%{"id" => "reply", "label" => "", "kind" => "text"}],
          [%{"id" => "reply", "label" => 7, "kind" => "text"}],
          [%{"id" => "reply", "label" => "Reply", "kind" => "date"}],
          [%{"id" => "pick", "label" => "Pick", "kind" => "value"}]
        ] do
      answer_ui = %{"schema" => "attention-client.actions/1", "actions" => invalid_actions}
      assert "request_answer_ui_invalid" == typed_error_code(Map.put(request, "answer_ui", answer_ui))
    end

    for invalid <- [Map.delete(@answer_ui, "actions"), Map.put(@answer_ui, "extra", true)] do
      assert "request_answer_ui_invalid" == typed_error_code(Map.put(request, "answer_ui", invalid))
    end

    assert :ok =
             Message.validate_typed_message(
               Map.put(request, "answer_ui", %{
                 "schema" => "attention-client.actions/1",
                 "actions" => [
                   %{"id" => "choice", "label" => "Choice", "kind" => "value", "value" => nil}
                 ]
               })
             )

    seen_only = Map.put(request, "answer_ui", @seen_answer_ui)
    assert "request_needs_answer_controls" == typed_error_code(seen_only)

    seen_with_reply =
      Map.put(request, "answer_ui", %{
        "schema" => "attention-client.actions/1",
        "actions" =>
          @seen_answer_ui["actions"] ++ [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
      })

    assert "request_has_seen" == typed_error_code(seen_with_reply)
  end

  test "null optional members mean absent except that the style hold warns and removes styles" do
    raw =
      message()
      |> Map.merge(%{
        "urgency" => nil,
        "default" => %{"value" => %{"n" => 2}, "at" => 200},
        "by_when" => nil,
        "thread" => nil,
        "choice_styles" => nil,
        "stake" => nil
      })

    assert {normalized, [%{"field" => "choice_styles", "reason" => "held"}]} =
             Message.normalize_optional_fields(raw, 100, true)

    assert normalized == Map.delete(raw, "choice_styles")
    assert Message.effective_urgency(raw) == "normal"
    assert Message.effective_by_when(raw) == nil
    assert Message.valid_thread(raw) == nil
    assert Message.effective_stake(raw) == ""

    assert Message.default_answer(raw, 100) == %{
             value: %{"n" => 2},
             at: 200,
             text: "Later"
           }

    assert Message.default_answer(Map.put(raw, "answer_ui", %{"actions" => []}), 100) == nil

    assert {^raw, []} = Message.normalize_optional_fields(raw, 100, false)
  end

  test "cross-id supersede chains inherit the original sequence and the thread the sender last gave" do
    person = "person-a"
    sender = "app:test"
    source_key = {person, sender, "source"}
    first_key = {person, sender, "replacement-1"}
    second_key = {person, sender, "replacement-2"}
    other_key = {person, sender, "other"}

    source_revision = %{"thread" => "original-thread"}
    source_current = %{"thread" => "revised-thread", "urgency" => "normal"}

    source = %{
      accepted_seq: 2,
      revision: 2,
      revisions: %{1 => source_revision, 2 => source_current},
      message: source_current,
      terminal: %{state: "superseded"}
    }

    first_message = %{"urgency" => "normal"}

    first = %{
      accepted_seq: 3,
      revision: 1,
      revisions: %{1 => first_message},
      message: first_message,
      terminal: %{state: "superseded"},
      placement_seq: 2,
      group_thread: "original-thread",
      placement_origin_target: source_key
    }

    second_message = %{"urgency" => "normal"}

    second = %{
      accepted_seq: 4,
      revision: 1,
      revisions: %{1 => second_message},
      message: second_message,
      terminal: nil,
      placement_seq: 3,
      group_thread: "original-thread",
      placement_origin_target: first_key
    }

    other_message = %{"urgency" => "normal"}

    other = %{
      accepted_seq: 1,
      revision: 1,
      revisions: %{1 => other_message},
      message: other_message,
      terminal: nil
    }

    engine =
      Engine.new()
      |> Map.put(:messages, %{
        source_key => source,
        first_key => first,
        second_key => second,
        other_key => other
      })

    assert [replacement, other_entry] = Placement.baseline(engine, person)
    assert replacement["message_id"] == "replacement-2"
    assert replacement["thread"] == "revised-thread"
    refute Map.has_key?(replacement, "priority")
    refute Map.has_key?(replacement, "score")
    assert other_entry["message_id"] == "other"
    refute Map.has_key?(other_entry, "thread")

    # Closed messages keep it, a later revision without it keeps it, and a
    # replacement's own thread wins.
    assert Placement.thread(engine, first_key, first) == "revised-thread"

    dropped = %{source | revision: 3, message: other_message,
                revisions: Map.put(source.revisions, 3, other_message)}

    assert Placement.thread(engine, source_key, dropped) == "revised-thread"
    own = %{second | message: %{"thread" => "own-thread"}}
    assert Placement.thread(engine, second_key, own) == "own-thread"
  end
end
