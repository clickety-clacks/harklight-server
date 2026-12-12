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

  test "Connections describes browser connect for every agent, with no agent invitation" do
    hosted = DashboardView.devices("Mike", [], [], nil, hosted: true, agent_enrollment_only: true)

    assert hosted =~ "Paste the agent instructions into your agent, then approve the connection in your browser."
    assert hosted =~ ~s(<a href="/account/setup#agent">Setup page</a>)
    assert hosted =~ "Claude Code, Codex or Tightbeam"
    refute hosted =~ "For Tightbeam:"
    refute hosted =~ "Agent invitation"
    refute hosted =~ "Create an invitation"

    self_hosted = DashboardView.devices("Mike", [], [], nil, agent_enrollment_only: true)

    assert self_hosted =~ "Paste the agent instructions into your agent, then approve the connection in your browser."
    assert self_hosted =~ ~s(On <a href="/components">Setup</a>)
    assert self_hosted =~ "Its setup gives you a sign-in link for this Server"
    assert self_hosted =~ "choose <strong>Connect</strong>"
    refute self_hosted =~ "Agent invitation"
    refute self_hosted =~ "Create an invitation"
    refute self_hosted =~ "/account/setup"
  end
end
