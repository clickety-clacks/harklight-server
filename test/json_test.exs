defmodule AttentionServer.JSONTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{JSON, Message, UI1}
  alias AttentionServer.JSON.DecimalToken

  test "large integers, precise decimals, unknown values and array order survive JSON roundtrip" do
    raw =
      ~s|{"future":{"n":9007199254740993,"d":0.123456789012345678901234567890,"array":[null,false,"é",17]},"created_at":-1}| <>
        "\n"

    assert {:ok, value} = JSON.decode_line(raw)
    assert value["future"]["n"] == 9_007_199_254_740_993
    assert value["future"]["d"] == %DecimalToken{raw: "0.123456789012345678901234567890"}
    assert value["future"]["array"] == [nil, false, "é", 17]

    assert {:ok, ^value} = JSON.decode_line(JSON.encode!(value) <> "\n")
    assert String.contains?(JSON.encode!(value), "0.123456789012345678901234567890")
  end

  test "streamed JSON maps flatten nested members and report their encoded size" do
    value = %{
      "future" => %{
        "items" => ["plain", 7, %{"decimal" => %DecimalToken{raw: "1.2345"}}],
        "ok" => true
      },
      "message" => %{"title" => "Question", "body" => "Reply"}
    }

    expected = JSON.encode!(value)
    streamed = value |> JSON.encode_stream() |> Enum.join()

    assert streamed == expected
    assert JSON.encoded_size(value) == byte_size(expected)
  end

  test "malformed, duplicate-key, trailing, non-newline and over-bound frames fail closed" do
    assert {:error, :bad_frame} = JSON.decode_line("{oops}\n")
    assert {:error, :bad_frame} = JSON.decode_line("{\"a\":1,\"a\":2}\n")
    assert {:error, :bad_frame} = JSON.decode_line("{\"nested\":{\"a\":1,\"a\":2}}\n")
    assert {:error, :bad_frame} = JSON.decode_line("{} true\n")
    assert {:error, :bad_frame} = JSON.decode_line("{}")
    assert {:error, :bad_frame} = JSON.decode_line("{}\n" <> :binary.copy("x", 2_097_152))
    assert {:error, :bad_frame} = JSON.decode_line(<<0xFF, ?\n>>)
    assert_raise ArgumentError, fn -> JSON.encode!(%DecimalToken{raw: "1,\"unsafe\":2"}) end
  end

  test "only duplicate members inside a UI/1 send document reach actionable admission" do
    raw =
      ~s|{"v":1,"type":"send","op_id":"00000000-0000-4000-8000-000000000001","message":{"sender_id":"app:test","message_id":"duplicate-ui1","created_at":1,"title":"Choose","message_type":"request","answer_ui":{"schema":"attention-client.ui/1","schema":"attention-client.ui/1"}}}| <>
        "\n"

    assert {:error, :bad_frame} = JSON.decode_line(raw)
    assert {:ok, frame} = JSON.decode_line_for_ui1_admission(raw)
    assert JSON.ui1_duplicate_request?(frame)

    assert {:error, "schema", reason} =
             UI1.validate(frame["message"]["answer_ui"], [])

    assert reason =~ "member names must be unique"

    duplicate_envelope =
      String.replace(raw, "\"type\":\"send\"", "\"type\":\"send\",\"type\":\"send\"")

    assert {:error, :bad_frame} = JSON.decode_line_for_ui1_admission(duplicate_envelope)
  end

  test "a wrapped local-size message fits while the input bound is explicit" do
    value = %{"v" => 1, "type" => "forward", "message" => %{"body" => :binary.copy("x", 65_536)}}
    assert {:ok, ^value} = JSON.decode_line(JSON.encode!(value) <> "\n")
  end

  test "file-backed decoding streams large message bodies and threshold-overflow file data" do
    body = String.duplicate("x", 2_097_153)
    file_bytes = :binary.copy(<<0, 255, 42>>, 87_382)
    file_data = Base.encode64(file_bytes)
    assert byte_size(file_data) < 2_097_152

    value = %{
      "type" => "forward",
      "message" => %{"body" => body},
      "files" => [%{"name" => "overflow.bin", "data_base64" => file_data}]
    }

    path =
      Path.join(
        System.tmp_dir!(),
        "attention-json-large-data-#{System.unique_integer([:positive, :monotonic])}.json"
      )

    on_exit(fn -> File.rm(path) end)
    File.write!(path, JSON.encode!(value) <> "\n")

    assert {:ok, decoded} = JSON.decode_line_file(path)

    try do
      assert %AttentionServer.LargeData.Ref{} = body_ref = get_in(decoded, ["message", "body"])
      assert body_ref.size == byte_size(body)
      assert AttentionServer.LargeData.read!(body_ref) == body

      assert %AttentionServer.LargeData.Ref{} =
               file_ref = get_in(decoded, ["files", Access.at(0), "data_base64"])

      assert file_ref.size == byte_size(file_bytes)
      assert AttentionServer.LargeData.read!(file_ref) == file_bytes
    after
      AttentionServer.LargeData.cleanup_transient_refs(decoded)
    end
  end

  test "sender labels and message schema retain valid unknown fields but reject unusable labels" do
    assert Message.sender_id?("agentd://Host/app")
    assert Message.sender_id?("Agentd://host/app")
    assert Message.sender_id?("app:test wrong")
    assert Message.sender_id?("app:")
    refute Message.sender_id?("app:test\nwrong")
    refute Message.sender_id?(" ")

    message = %{
      "sender_id" => "app:MixedCase",
      "message_id" => "m",
      "created_at" => 1,
      "title" => "T",
      "open" => %{"argv" => ["never-run"], "terminal" => false, "future" => 1},
      "callback" => %{"anything" => [nil, %DecimalToken{raw: "1.234567890123456789"}]},
      "future" => true
    }

    assert :ok = Message.validate(message)
    assert {:error, "created_at"} = Message.validate(%{message | "created_at" => true})

    assert {:error, "open"} =
             Message.validate(%{message | "open" => %{"argv" => [], "terminal" => false}})

    assert {:error, "callback"} =
             Message.validate(%{message | "callback" => %DecimalToken{raw: "1.5"}})

    assert {:error, "answer_ui"} =
             Message.validate(Map.put(message, "answer_ui", %DecimalToken{raw: "1.5"}))

    assert {:error, "message"} = Message.validate(nil)
  end

  test "computed score floats round-trip without reducing precision" do
    for score <- [0.0, 1.0, 0.1, 1 / 3, 0.12345678901234567] do
      assert {:ok, %{"score" => %DecimalToken{raw: raw}}} =
               JSON.decode_line(JSON.encode!(%{"score" => score}) <> "\n")

      assert {^score, ""} = Float.parse(raw)
    end
  end
end
