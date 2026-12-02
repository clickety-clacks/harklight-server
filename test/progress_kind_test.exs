defmodule AttentionServer.ProgressKindTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{BounceDecision, BouncePolicy, Message}
  alias AttentionServer.ClientAPI.{BulkSeen, ProgressKind, SharedCapability}

  defp progress(type) do
    %{
      "message_type" => type,
      "title" => "Working",
      "progress" => %{"percent" => 10},
      "answer_ui" => Message.seen_descriptor()
    }
  end

  test "native and legacy progress share semantics and never qualify for bulk Seen" do
    for type <- ["fyi", "progress"], percent <- [10, 100] do
      message = put_in(progress(type), ["progress", "percent"], percent)
      assert Message.progress_message?(message)
      refute Message.fyi?(message)
      assert :ok = Message.validate_typed_message(message)
      assert Message.normalize_kind(message)["message_type"] == "progress"
      assert BulkSeen.eligible(%{message: message, revision: 1}, 1) == :ineligible
    end

    assert BulkSeen.eligible(%{message: Map.delete(progress("fyi"), "progress"), revision: 1}, 1) ==
             :eligible

    assert {:error, _} =
             Message.validate_typed_message(Map.delete(progress("progress"), "progress"))

    assert {:error, _} =
             Message.validate_typed_message(Map.delete(progress("progress"), "answer_ui"))
  end

  test "normalizing an old record changes neither substance nor progress-only update detection" do
    old = progress("fyi")
    native = Message.normalize_kind(old)
    assert BouncePolicy.same_substance?(old, [], native, [])
    refute BounceDecision.progress_changed?(old, native)
    assert BounceDecision.progress_only?(old, [], put_in(native, ["progress", "percent"], 20), [])
  end

  test "wire negotiation composes with shared capabilities and leaves arbitrary content alone" do
    legacy = progress("fyi")
    payload = %{"item" => %{"message" => legacy}, "answer" => %{"message" => legacy}}
    conn = Plug.Test.conn(:get, "/v2/items/i1")
    assert ProgressKind.render(conn, payload) == payload

    native_conn =
      Plug.Conn.put_req_header(conn, "harklight-features", "progress_kind,shared_messages,groups")

    assert {:ok, %{progress_kind?: true, shared?: true, groups?: true}} =
             SharedCapability.parse(native_conn)

    rendered = ProgressKind.render(native_conn, payload)
    assert rendered["item"]["message"]["message_type"] == "progress"
    assert rendered["answer"] == payload["answer"]
    assert ProgressKind.render(conn, rendered) == payload
    sse = Plug.Test.conn(:get, "/v2/changes?features=progress_kind")
      |> Plug.Conn.put_req_header("accept", "text/event-stream")
    assert ProgressKind.render(sse, payload) == rendered
    ordinary_query = Plug.Test.conn(:get, "/v2/items/i1?features=progress_kind")
    assert ProgressKind.render(ordinary_query, payload) == payload
  end
end
