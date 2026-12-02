defmodule AttentionServer.MessageFieldsRelayTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{AgentAPIInProcess, JSON, Placement, Relay, RelayReaders}
  alias AttentionServer.ClientAPI.AgentReads

  @handle "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "harklight-message-fields-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "relay.sqlite3")}
  end

  defp op(n), do: "00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp start_relay(path, opts \\ []) do
    assert {:ok, relay} = Relay.start_link(Keyword.merge([store_path: path], opts))
    Process.unlink(relay)
    on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)
    relay
  end

  defp request(relay, key, frame) do
    assert {:ok, line} =
             Relay.request_line(relay, key, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")

    assert {:ok, reply} = JSON.decode_line(line)
    reply
  end

  defp setup_devices(relay) do
    assert :ok = Relay.setup_person(relay, "person-a")
    assert :ok = Relay.setup_device(relay, "person-a", "origin")
    assert :ok = Relay.setup_device(relay, "person-a", "reader")
    assert :ok = Relay.setup_sender(relay, "origin", "app:test")
  end

  # What the origin reads of its own message: GET /v2/agent/messages/{id}.
  # The v2 message carries its current revision's content without the
  # sender and message identifiers, which it names outside the content.
  defp origin_message(relay, message_id) do
    item = AgentAPIInProcess.item_id(relay, "person-a", "app:test", message_id)

    assert {:ok, %{"message" => message}} =
             AgentAPIInProcess.message(relay, "person-a", "origin", item)

    message
  end

  defp origin_content(relay, message_id), do: origin_message(relay, message_id)["message"]

  # The origin's messages, newest first: GET /v2/agent/messages.
  defp origin_messages(relay) do
    principal = %{kind: :device, person: "person-a", key: "origin"}

    assert {:ok, %{"messages" => messages}} =
             GenServer.call(
               relay,
               {:client_api, AgentReads, {principal, {:messages, %{}}}},
               :infinity
             )

    messages
  end

  defp without_ids(message), do: Map.drop(message, ~w(sender_id message_id))

  defp await_terminal(relay, message_id, remaining \\ 100)

  defp await_terminal(_relay, _message_id, 0), do: flunk("default terminal did not arrive")

  defp await_terminal(relay, message_id, remaining) do
    case origin_message(relay, message_id) do
      %{"terminal" => terminal} when is_map(terminal) ->
        terminal

      _ ->
        Process.sleep(50)
        await_terminal(relay, message_id, remaining - 1)
    end
  end

  test "raw sends keep invalid optional bytes while the style hold strips only styles", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    original = %{
      "sender_id" => "app:test",
      "message_id" => "raw-fields",
      "created_at" => 1,
      "title" => "A request",
      "urgency" => "urgent",
      "by_when" => "tomorrow",
      "thread" => "",
      "choice_styles" => nil,
      "stake" => 7,
      "future_member" => %{"kept" => true}
    }

    assert %{
             "type" => "ok",
             "field_warnings" => [
               %{"field" => "urgency", "reason" => "invalid"},
               %{"field" => "by_when", "reason" => "invalid"},
               %{"field" => "thread", "reason" => "invalid"},
               %{"field" => "choice_styles", "reason" => "held"},
               %{"field" => "stake", "reason" => "invalid"}
             ]
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(1),
               "message" => original
             })

    assert {:ok, [delivery], 1} = RelayReaders.events(relay, "reader", 0)
    assert delivery["type"] == "delivery"
    assert delivery["message"] == Map.delete(original, "choice_styles")
    GenServer.stop(relay)
  end

  test "typed sends are stored and delivered, with coded refusals and raw kind warnings", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    answer_ui = %{
      "schema" => "attention-client.actions/1",
      "actions" => [
        %{"id" => "hold", "label" => "Hold", "kind" => "value", "value" => "hold"},
        %{"id" => "reply", "label" => "Reply", "kind" => "text"}
      ]
    }

    typed = %{
      "sender_id" => "app:test",
      "message_id" => "typed-request",
      "created_at" => 1,
      "title" => "Choose",
      "answer_ui" => answer_ui,
      "message_type" => "request",
      "message_kind" => "blocker"
    }

    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(20),
               "session_handle" => @handle,
               "message" => typed
             })

    # The request's single text action is its Other (features.choice_notes).
    admitted =
      update_in(typed, ["answer_ui", "actions"], fn actions ->
        Enum.map(actions, fn
          %{"kind" => "text"} = action -> %{action | "label" => "Other"}
          action -> action
        end)
      end)

    assert {:ok, [delivery], 1} = RelayReaders.events(relay, "reader", 0)
    assert delivery["message"] == admitted

    assert %{"revision" => 1, "message" => content} = origin_message(relay, "typed-request")
    assert content == without_ids(admitted)

    invalid_type = Map.put(%{typed | "message_id" => "bad-type"}, "message_type", "notice")

    assert %{
             "type" => "error",
             "code" => "message_type_invalid",
             "reason" => ~s(message_type must be "fyi", "request" or "progress"; got "notice")
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(21),
               "message" => invalid_type
             })

    invalid_controls =
      typed
      |> Map.put("message_id", "bad-controls")
      |> Map.put("message_type", "fyi")

    assert %{
             "type" => "error",
             "code" => "fyi_has_answer_controls",
             "reason" => reason
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(22),
               "message" => invalid_controls
             })

    assert reason =~ "Seen descriptor"

    invalid_kind =
      typed
      |> Map.put("message_id", "bad-kind")
      |> Map.put("message_kind", "update")

    assert %{
             "type" => "ok",
             "field_warnings" => [%{"field" => "message_kind", "reason" => "invalid"}]
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(23),
               "session_handle" => @handle,
               "message" => invalid_kind
             })

    assert {:ok, events, 2} = RelayReaders.events(relay, "reader", 1)
    dropped_kind_delivery = Enum.find(events, &(&1["message"]["message_id"] == "bad-kind"))
    refute Map.has_key?(dropped_kind_delivery["message"], "message_kind")

    # Only the two accepted sends are stored for the origin.
    assert Enum.map(origin_messages(relay), & &1["legacy_message_id"]) == [
             "bad-kind",
             "typed-request"
           ]

    GenServer.stop(relay)
  end

  test "UI/1 image files are checked by delivered name at send admission", %{path: path} do
    relay = start_relay(path)
    setup_devices(relay)

    image_document = fn file_name ->
      %{
        "schema" => "attention-client.ui/1",
        "requires" => ["scene/1", "result/1", "illustration/1", "response/1", "image/1"],
        "illustrations" => [
          %{
            "id" => "cover",
            "label" => "Cover",
            "width" => 100,
            "height" => 100,
            "primitives" => [
              %{
                "kind" => "image",
                "x" => 0,
                "y" => 0,
                "width" => 100,
                "height" => 100,
                "file" => file_name
              }
            ]
          }
        ],
        "inputs" => [
          %{
            "kind" => "response",
            "id" => "cover-choice",
            "label" => "Choose a cover",
            "actions" => [
              %{
                "id" => "blue",
                "label" => "Blue cover",
                "kind" => "value",
                "value" => "blue",
                "illustration" => "cover"
              }
            ]
          }
        ],
        "open" => %{"kind" => "input", "id" => "cover-choice", "layout" => "cards"},
        "resolved" => %{"kind" => "text", "text" => "Recorded", "style" => "body"},
        "submission" => %{
          "label" => "Send answer",
          "result" => %{"kind" => "input", "id" => "cover-choice"}
        }
      }
    end

    attached_file = %{"name" => "cover.png", "data_base64" => Base.encode64("not image bytes")}

    invalid_message = %{
      "sender_id" => "app:test",
      "message_id" => "image-choice",
      "created_at" => 1,
      "title" => "Choose a cover",
      "message_type" => "request",
      "answer_ui" => image_document.("missing.png")
    }

    # A screen naming a file that was not delivered cannot be shown: the message
    # is still accepted and delivered with the plain Reply.
    assert %{
             "type" => "ok",
             "field_warnings" => [
               %{"field" => "answer_ui", "reason" => "unavailable", "detail" => detail}
             ]
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(30),
               "session_handle" => @handle,
               "message" => invalid_message,
               "files" => [attached_file]
             })

    assert detail =~ "illustrations[0].primitives[0].file"
    assert detail =~ "missing.png"
    assert detail =~ "cover.png"
    assert {:ok, [degraded], 1} = RelayReaders.events(relay, "reader", 0)

    assert degraded["message"]["answer_ui"] == %{
             "schema" => "attention-client.actions/1",
             "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
           }

    assert degraded["message"]["answer_ui_unavailable"] == detail
    assert degraded["message"]["title"] == "Choose a cover"

    wrapped_message =
      invalid_message
      |> Map.put("message_id", "image-choice-wrapped")
      |> Map.put("answer_ui", %{
        "schema" => "attention-client.ui/1",
        "document" => image_document.("cover.png")
      })

    assert %{
             "type" => "ok",
             "field_warnings" => [%{"field" => "answer_ui", "detail" => wrapped_detail}]
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(29),
               "session_handle" => @handle,
               "message" => wrapped_message,
               "files" => [attached_file]
             })

    assert wrapped_detail =~ "answer_ui (attention-client.ui/1) at "

    valid_message =
      invalid_message
      |> Map.put("message_id", "image-choice-valid")
      |> Map.put("answer_ui", image_document.("cover.png"))

    assert %{"type" => "ok"} =
             reply =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(28),
               "session_handle" => @handle,
               "message" => valid_message,
               "files" => [attached_file]
             })

    refute Map.has_key?(reply, "field_warnings")
    assert {:ok, [_, _, delivery], 3} = RelayReaders.events(relay, "reader", 0)
    assert delivery["message"] == valid_message
    GenServer.stop(relay)
  end

  # Protocol 0.1's origin send admitted duplicate members inside a UI/1
  # document and degraded the screen. The v2 agent send body has no "type"
  # member, so AgentWrites.json_body (JSON.decode_line_for_ui1_admission)
  # refuses it as invalid JSON (400 invalid_field) and nothing is sent.
  test "duplicate UI/1 members in a v2 agent send body are refused, not admitted" do
    raw =
      ~s|{"sender":"app:test","message":{"created_at":1,"title":"Choose","message_type":"request","answer_ui":{"schema":"attention-client.ui/1","schema":"attention-client.ui/1"}}}| <>
        "\n"

    assert {:error, :bad_frame} = JSON.decode_line(raw)
    assert {:error, :bad_frame} = JSON.decode_line_for_ui1_admission(raw)
  end

  test "untyped UI/1 send checks the server-reencoded document at the size boundary", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    document = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1", "result/1", "illustration/1"],
      "illustrations" => [
        %{
          "id" => "poster",
          "label" => "Poster",
          "width" => 100,
          "height" => 100,
          "primitives" => [
            %{
              "kind" => "rect",
              "x" => 0,
              "y" => 0,
              "width" => 100,
              "height" => 100,
              "fill" => "#FFFFFF"
            }
          ]
        }
      ],
      "inputs" => [],
      "open" => %{"kind" => "illustration", "id" => "poster"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{
        "label" => "Send",
        "result" => %{"kind" => "literal", "value" => true}
      }
    }

    base_size = byte_size(JSON.encode!(document))
    padding = 65_536 - base_size
    document = put_in(document, ["resolved", "text"], String.duplicate("x", 4 + padding))
    delivered_json = JSON.encode!(document)
    sent_json = String.replace(delivered_json, "\"x\":0", "\"x\":-0", global: false)

    assert byte_size(delivered_json) == 65_536
    assert byte_size(sent_json) == 65_537

    raw =
      ~s|{"v":1,"type":"forward","op_id":"#{op(35)}","message":{"sender_id":"app:test","message_id":"minus-zero-boundary","created_at":1,"title":"Poster","answer_ui":| <>
        sent_json <>
        "}}\n"

    assert {:ok, response} = Relay.request_line(relay, "origin", raw)
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(response)
    assert {:ok, [delivery], 1} = RelayReaders.events(relay, "reader", 0)
    delivered_document = delivery["message"]["answer_ui"]
    assert byte_size(JSON.encode!(delivered_document)) == 65_536
    assert :ok = AttentionServer.UI1.validate(delivered_document, [])
    GenServer.stop(relay)
  end

  test "UI/1 request without inputs and invalid replacements degrade to the plain reply", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    no_inputs = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1", "result/1"],
      "illustrations" => [],
      "inputs" => [],
      "open" => %{"kind" => "text", "text" => "Open", "style" => "body"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{"label" => "Send", "result" => %{"kind" => "literal", "value" => true}}
    }

    no_input_message = %{
      "sender_id" => "app:test",
      "message_id" => "ui1-no-inputs",
      "created_at" => 1,
      "title" => "No inputs",
      "message_type" => "request",
      "answer_ui" => no_inputs
    }

    assert %{
             "type" => "ok",
             "field_warnings" => [%{"field" => "answer_ui", "detail" => detail}]
           } =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(32),
               "session_handle" => @handle,
               "message" => no_input_message
             })

    assert detail =~ "at least one input"
    assert {:ok, [no_input_delivery], 1} = RelayReaders.events(relay, "reader", 0)
    assert no_input_delivery["message"]["answer_ui"]["schema"] == "attention-client.actions/1"
    assert no_input_delivery["message"]["answer_ui_unavailable"] == detail

    valid_document = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1", "result/1", "text/1"],
      "illustrations" => [],
      "inputs" => [%{"kind" => "text", "id" => "reply", "label" => "Reply"}],
      "open" => %{"kind" => "input", "id" => "reply", "layout" => "editor"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{
        "label" => "Send",
        "result" => %{"kind" => "input", "id" => "reply"}
      }
    }

    valid_message = %{
      "sender_id" => "app:test",
      "message_id" => "ui1-invalid-revision",
      "created_at" => 2,
      "title" => "Valid UI/1",
      "message_type" => "request",
      "answer_ui" => valid_document
    }

    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(33),
               "session_handle" => @handle,
               "message" => valid_message
             })

    invalid_replacement =
      put_in(valid_message, ["answer_ui", "requires"], ["scene/1"])

    assert %{
             "type" => "ok",
             "revision" => 2,
             "field_warnings" => [%{"field" => "answer_ui", "detail" => detail}]
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(34),
               "sender_id" => "app:test",
               "message_id" => "ui1-invalid-revision",
               "base_revision" => 1,
               "message" => invalid_replacement
             })

    assert detail =~ "requires"

    revised = origin_content(relay, "ui1-invalid-revision")
    assert revised["title"] == "Valid UI/1"
    assert revised["answer_ui"]["schema"] == "attention-client.actions/1"
    assert revised["answer_ui_unavailable"] == detail

    GenServer.stop(relay)
  end

  test "typed revision carries omitted type and controls and refuses an invalid replacement atomically",
       %{
         path: path
       } do
    relay = start_relay(path)
    setup_devices(relay)

    answer_ui = %{
      "schema" => "attention-client.actions/1",
      "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
    }

    original = %{
      "sender_id" => "app:test",
      "message_id" => "typed-revision",
      "created_at" => 1,
      "title" => "Original request",
      "answer_ui" => answer_ui,
      "message_type" => "request"
    }

    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(24),
               "session_handle" => @handle,
               "message" => original
             })

    revision = %{
      "sender_id" => "app:test",
      "message_id" => "typed-revision",
      "created_at" => 2,
      "title" => "Revised request"
    }

    assert %{"type" => "ok", "revision" => 2} =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(25),
               "sender_id" => "app:test",
               "message_id" => "typed-revision",
               "base_revision" => 1,
               "message" => revision
             })

    assert %{
             "type" => "error",
             "code" => "fyi_has_answer_controls",
             "reason" => reason
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(26),
               "sender_id" => "app:test",
               "message_id" => "typed-revision",
               "base_revision" => 2,
               "message" =>
                 revision
                 |> Map.put("created_at", 3)
                 |> Map.put("title", "Invalid FYI")
                 |> Map.put("message_type", "fyi")
                 |> Map.put("answer_ui", answer_ui)
             })

    assert reason =~ "Seen descriptor"

    assert %{
             "type" => "error",
             "code" => "message_type_invalid",
             "reason" => ~s(message_type must be "fyi", "request" or "progress"; got "notice")
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(27),
               "sender_id" => "app:test",
               "message_id" => "typed-revision",
               "base_revision" => 2,
               "message" => revision |> Map.put("message_type", "notice")
             })

    assert %{"revision" => 2, "message" => current} = origin_message(relay, "typed-revision")
    assert current["message_type"] == "request"
    assert current["answer_ui"] == answer_ui
    assert current["title"] == "Revised request"

    GenServer.stop(relay)
  end

  test "a plain text answer settles a message that carries a custom answer screen", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    screen = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1", "result/1", "response/1"],
      "illustrations" => [],
      "inputs" => [
        %{
          "kind" => "response",
          "id" => "pick",
          "label" => "Pick",
          "actions" => [%{"id" => "a", "label" => "A", "kind" => "value", "value" => "a"}]
        }
      ],
      "open" => %{"kind" => "input", "id" => "pick", "layout" => "cards"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{"label" => "Send", "result" => %{"kind" => "input", "id" => "pick"}}
    }

    message = %{
      "sender_id" => "app:test",
      "message_id" => "screen-plain-answer",
      "created_at" => 1,
      "title" => "Pick one",
      "message_type" => "request",
      "answer_ui" => screen
    }

    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(40),
               "session_handle" => @handle,
               "message" => message
             })

    assert %{"type" => "ok", "seq" => _} =
             request(relay, "reader", %{
               "type" => "answer",
               "op_id" => op(41),
               "sender_id" => "app:test",
               "message_id" => "screen-plain-answer",
               "answer" => "None of these; do something else"
             })

    assert {:ok, [_, terminal], 2} = RelayReaders.events(relay, "origin", 0)
    assert terminal["answer"] == "None of these; do something else"
    GenServer.stop(relay)
  end

  test "a revise adding request type degrades a stored UI/1 document that has no input", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    document = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1", "result/1"],
      "illustrations" => [],
      "inputs" => [],
      "open" => %{"kind" => "text", "text" => "Open", "style" => "body"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{
        "label" => "Send",
        "result" => %{"kind" => "literal", "value" => true}
      }
    }

    original = %{
      "sender_id" => "app:test",
      "message_id" => "ui1-controls-on-revise",
      "created_at" => 1,
      "title" => "Untyped UI/1",
      "answer_ui" => document
    }

    assert %{"type" => "ok", "seq" => 1} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(35),
               "session_handle" => @handle,
               "message" => original
             })

    assert %{
             "type" => "ok",
             "revision" => 2,
             "field_warnings" => [%{"field" => "answer_ui", "detail" => detail}]
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(36),
               "sender_id" => "app:test",
               "message_id" => "ui1-controls-on-revise",
               "base_revision" => 1,
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "ui1-controls-on-revise",
                 "created_at" => 2,
                 "title" => "Typed request without controls",
                 "message_type" => "request"
               }
             })

    assert detail =~ "attention-client.ui/1"
    assert detail =~ "at least one input"

    revised = origin_content(relay, "ui1-controls-on-revise")
    assert revised["message_type"] == "request"
    assert revised["answer_ui"]["schema"] == "attention-client.actions/1"
    assert revised["answer_ui_unavailable"] == detail

    GenServer.stop(relay)
  end

  test "an invalid type on a revise leaves a stored untyped message unchanged", %{path: path} do
    relay = start_relay(path)
    setup_devices(relay)

    original = %{
      "sender_id" => "app:test",
      "message_id" => "untyped-revision",
      "created_at" => 1,
      "title" => "Legacy request",
      "answer_ui" => %{"kind" => "choice", "items" => ["yes", "no"]}
    }

    assert %{"type" => "ok", "seq" => 1} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(28),
               "session_handle" => @handle,
               "message" => original
             })

    assert %{
             "type" => "error",
             "code" => "message_type_invalid",
             "reason" => ~s(message_type must be "fyi", "request" or "progress"; got "notice")
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(29),
               "sender_id" => "app:test",
               "message_id" => "untyped-revision",
               "base_revision" => 1,
               "message" => Map.put(original, "message_type", "notice")
             })

    assert %{"revision" => 1, "message" => content} = origin_message(relay, "untyped-revision")
    assert content == without_ids(original)
    refute Map.has_key?(content, "message_type")

    assert {:ok, [delivery], 1} = RelayReaders.events(relay, "reader", 0)
    assert delivery["message"] == original

    GenServer.stop(relay)
  end

  test "a typed revision can change the effective message type with matching controls", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    seen = %{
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

    original = %{
      "sender_id" => "app:test",
      "message_id" => "typed-type-change",
      "created_at" => 1,
      "title" => "Notice",
      "answer_ui" => seen,
      "message_type" => "fyi"
    }

    assert %{"type" => "ok", "seq" => 1} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(30),
               "session_handle" => @handle,
               "message" => original
             })

    revised =
      original
      |> Map.put("created_at", 2)
      |> Map.put("title", "Question")
      |> Map.put("message_type", "request")
      |> Map.put("answer_ui", %{
        "schema" => "attention-client.actions/1",
        "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
      })

    assert %{"type" => "ok", "revision" => 2} =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(31),
               "sender_id" => "app:test",
               "message_id" => "typed-type-change",
               "base_revision" => 1,
               "message" => revised
             })

    assert %{"revision" => 2, "message" => current} = origin_message(relay, "typed-type-change")
    assert current["message_type"] == "request"
    assert current["answer_ui"] == revised["answer_ui"]

    GenServer.stop(relay)
  end

  test "revisions tolerate invalid optional fields and keep the original message group", %{
    path: path
  } do
    relay = start_relay(path)
    setup_devices(relay)

    assert %{"type" => "ok"} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(4),
               "session_handle" => @handle,
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "revised-fields",
                 "created_at" => 1,
                 "title" => "Original",
                 "thread" => "original-thread",
                 "urgency" => "low"
               }
             })

    revised_message = %{
      "sender_id" => "app:test",
      "message_id" => "revised-fields",
      "created_at" => 2,
      "title" => "Revised",
      "urgency" => "urgent",
      "by_when" => "tomorrow",
      "thread" => "new-thread",
      "choice_styles" => %{"unknown-action" => "primary"},
      "stake" => 7,
      "message_kind" => "update",
      "future_member" => %{"kept" => true}
    }

    assert %{
             "type" => "ok",
             "revision" => 2,
             "field_warnings" => [
               %{"field" => "urgency", "reason" => "invalid"},
               %{"field" => "by_when", "reason" => "invalid"},
               %{"field" => "choice_styles", "reason" => "held"},
               %{"field" => "stake", "reason" => "invalid"},
               %{"field" => "message_kind", "reason" => "invalid"}
             ]
           } =
             request(relay, "origin", %{
               "type" => "conversation_revise",
               "op_id" => op(5),
               "sender_id" => "app:test",
               "message_id" => "revised-fields",
               "base_revision" => 1,
               "message" => revised_message
             })

    assert %{"revision" => 2, "message" => current} = origin_message(relay, "revised-fields")

    assert current ==
             revised_message
             |> Map.delete("choice_styles")
             |> Map.delete("message_kind")
             |> without_ids()

    [view_entry] =
      relay
      |> :sys.get_state()
      |> then(&Placement.baseline(&1.store.engine, "person-a"))

    assert view_entry["thread"] == "original-thread"
    refute Map.has_key?(view_entry, "priority")
    refute Map.has_key?(view_entry, "score")
    refute Map.has_key?(view_entry, "due_at")

    GenServer.stop(relay)
  end

  test "a due default wins on restart and follows the normal terminal and receipt paths", %{
    path: path
  } do
    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    on_exit(fn -> if Process.alive?(clock), do: Agent.stop(clock) end)
    now_ms = fn -> Agent.get(clock, & &1) end

    relay = start_relay(path, clock: now_ms)
    setup_devices(relay)

    default_at = 2_000

    assert %{"type" => "ok", "seq" => 1} =
             request(relay, "origin", %{
               "type" => "forward",
               "op_id" => op(2),
               "session_handle" => @handle,
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "defaulted",
                 "created_at" => 1,
                 "title" => "Choose",
                 "default" => %{"value" => "ship", "at" => default_at},
                 "answer_ui" => %{
                   "schema" => "attention-client.actions/1",
                   "actions" => [
                     %{"id" => "hold", "label" => "Later", "kind" => "value", "value" => "hold"},
                     %{"id" => "ship", "label" => "Later", "kind" => "value", "value" => "ship"},
                     %{"id" => "reply", "label" => "Reply", "kind" => "text"}
                   ]
                 }
               }
             })

    GenServer.stop(relay)
    Agent.update(clock, fn _ -> 3_000 end)

    restarted = start_relay(path, clock: now_ms)

    assert %{"type" => "ok"} =
             request(restarted, "origin", %{
               "type" => "forward",
               "op_id" => op(3),
               "message" => %{
                 "sender_id" => "app:test",
                 "message_id" => "unrelated",
                 "created_at" => 2,
                 "title" => "Still available"
               }
             })

    # The origin reads the default answer as a default outcome. A server
    # terminal carries no delivery, which only a person's answer has.
    terminal = await_terminal(restarted, "defaulted")
    assert terminal["state"] == "answered"
    assert terminal["outcome"] == %{"kind" => "default", "value" => "ship", "text" => "Later"}
    assert terminal["answer"] == "ship"
    assert terminal["at_ms"] >= default_at
    refute Map.has_key?(terminal, "delivery")

    terminal_seq =
      :sys.get_state(restarted).store.engine.messages[{"person-a", "app:test", "defaulted"}].terminal.seq

    assert {:ok, events, 3} = RelayReaders.events(restarted, "reader", 1)
    assert length(events) == 2
    unrelated_delivery = Enum.find(events, &(&1["type"] == "delivery"))
    lifecycle = Enum.find(events, &(&1["type"] == "lifecycle"))
    assert unrelated_delivery["type"] == "delivery"
    assert unrelated_delivery["message"]["message_id"] == "unrelated"
    assert lifecycle["type"] == "lifecycle"
    assert lifecycle["author"] == "server"
    assert lifecycle["state"] == "answered"
    assert lifecycle["by"] == "default"

    assert lifecycle["answer_outcome"] == %{
             "kind" => "default",
             "value" => "ship",
             "text" => "Later"
           }

    assert %{"type" => "error", "reason" => "unknown_type"} =
             request(restarted, "origin", %{
               "type" => "answer_receipt",
               "receipt_version" => 1,
               "sender_id" => "app:test",
               "message_id" => "defaulted",
               "terminal_seq" => terminal_seq
             })

    GenServer.stop(restarted)

    second_restart = start_relay(path)
    assert {:ok, [], 3} = RelayReaders.events(second_restart, "reader", 3)
    GenServer.stop(second_restart)
  end
end
