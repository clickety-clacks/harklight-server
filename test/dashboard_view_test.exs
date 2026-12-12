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

  test "Hosted Connections describes browser connect; self-hosted keeps the invitation steps" do
    hosted = DashboardView.devices("Mike", [], [], nil, hosted: true, agent_enrollment_only: true)

    assert hosted =~ "Paste the agent instructions into your agent, then approve the connection in your browser."
    assert hosted =~ ~s(<a href="/account/setup#agent">Setup page</a>)
    assert hosted =~ "<strong>For Tightbeam:</strong>"
    assert hosted =~ ~s(type="submit">Create Agent invitation</button>)
    refute hosted =~ "Create an invitation"

    self_hosted = DashboardView.devices("Mike", [], [], nil, agent_enrollment_only: true)

    assert self_hosted =~ "Create an invitation for the agent, then approve it here."
    assert self_hosted =~ ~s(Follow <a href="/components">Agent Install</a>)
    assert self_hosted =~ "Create an invitation, copy it into your agent"
    refute self_hosted =~ "/account/setup"
  end
end
