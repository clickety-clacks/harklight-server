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
    assert html =~ "New &lt;phone&gt;"
    refute html =~ "<phone>"
  end
end
