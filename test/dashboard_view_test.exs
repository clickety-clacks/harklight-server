defmodule AttentionServer.DashboardViewTest do
  use ExUnit.Case, async: true

  alias AttentionServer.DashboardView

  test "removed connections are not listed; pending requests are, with untrusted labels escaped" do
    html =
      DashboardView.devices(
        "Mike",
        [%{label: "Old <phone>", person_name: "Mike", revoked: true}],
        [%{label: "New <phone>", person_name: "Mike", code: "K7PQ3MZ2DW", can_review: true}]
      )

    refute html =~ "Old &lt;phone&gt;"
    refute html =~ ~s(<h2 id="list-heading">)
    assert html =~ "<b>New &lt;phone&gt;</b>"
    assert html =~ "Waiting for your approval"
    assert html =~ ~s(Code on the device <span class="mono">K7PQ3MZ2DW</span>)
    assert html =~ ~s(<a class="btn btn-primary btn-sm" href="/devices/waiting/K7PQ3MZ2DW">Review and approve</a>)
    refute html =~ "<phone>"
  end
end
