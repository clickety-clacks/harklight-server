defmodule AttentionServer.DiagnosticsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AttentionServer.Diagnostics

  test "keeps the operation identity and omits private failure details" do
    operation_id = "00000000-0000-4000-8000-000000000001"
    secret_reason = "bad certificate for PRIVATE-KEY-MATERIAL"

    log =
      capture_log(fn ->
        Diagnostics.failure(
          :origin_https,
          :response_write,
          {:tls_alert, {:unknown_ca, secret_reason}},
          :outcome_unknown,
          operation_id
        )
      end)

    assert log =~ "operation_id=#{operation_id}"
    refute log =~ secret_reason
    refute log =~ "PRIVATE-KEY-MATERIAL"
  end

  test "unknown causes remain unknown and invalid request identities are omitted" do
    log =
      capture_log(fn ->
        Diagnostics.failure(
          :client_api,
          :request_dispatch,
          {:arbitrary, "private text"},
          :failed,
          "not-an-op-id"
        )
      end)

    assert log =~ "cause=unknown"
    refute log =~ "private text"
    refute log =~ "operation_id="
  end
end
