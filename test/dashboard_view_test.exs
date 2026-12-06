defmodule AttentionServer.DashboardViewTest do
  use ExUnit.Case, async: true

  alias AttentionServer.DashboardView

  test "an enrolled device is not presented as online" do
    html =
      DashboardView.devices("Mike", [%{label: "iPad", person_name: "Mike", revoked: false}], [])

    assert html =~ "iPad</td><td>Mike</td><td>Enrolled</td><td>Unknown"
    refute html =~ "Connected now"
    refute html =~ "Last seen"
  end

  test "revoked devices and pending requests stay distinct and untrusted labels are escaped" do
    html =
      DashboardView.devices(
        "Mike",
        [%{label: "Old <phone>", person_name: "Mike", revoked: true}],
        [%{label: "New <phone>", person_name: "Mike", code: "K7PQ3MZ2DW"}]
      )

    assert html =~ "Old &lt;phone&gt;</td><td>Mike</td><td>Revoked</td><td>Unknown"
    assert html =~ "New &lt;phone&gt;"
    assert html =~ "Waiting for approval"
    refute html =~ "<phone>"
  end

  test "only an active device the owner can revoke has a remove action" do
    owned_key = String.duplicate("a", 64)
    other_key = String.duplicate("b", 64)
    revoked_key = String.duplicate("c", 64)

    html =
      DashboardView.devices(
        "Mike",
        [
          %{device_id: owned_key, can_revoke: true, label: "Mike's tablet", person_name: "Mike"},
          %{device_id: other_key, can_revoke: false, label: "Other phone", person_name: "Dana"},
          %{
            device_id: revoked_key,
            can_revoke: false,
            label: "Old phone",
            person_name: "Mike",
            revoked: true
          }
        ],
        []
      )

    assert html =~ ~s(href="/devices/remove/#{owned_key}")
    refute html =~ ~s(href="/devices/remove/#{other_key}")
    refute html =~ ~s(href="/devices/remove/#{revoked_key}")
  end

  test "device removal confirmation names the device, fingerprint and permanent effect" do
    key = String.duplicate("d", 64)

    html =
      DashboardView.remove_device_confirmation("Mike", %{device_id: key, label: "Mike's tablet"})

    assert html =~ "Device: <strong>Mike&#39;s tablet</strong>"
    assert html =~ "Key fingerprint: <code class=\"fingerprint\">#{key}</code>"
    assert html =~ "Removal is permanent."
    assert html =~ "you must enroll it again"
    assert html =~ ~s(<form action="/devices/remove/#{key}" method="post">)
  end

  test "empty device list offers one direct invitation action and links to components" do
    request_id = "123e4567-e89b-42d3-a456-426614174000"
    html = DashboardView.devices("Dana", [], [], request_id)

    assert html =~ "No devices yet"
    assert html =~ "open the original link on the device you’re adding"
    assert html =~ "Match the code shown in the app before approving the connection request."
    assert html =~ "on the new device to confirm it can receive messages."
    assert html =~ ~s(<form action="/devices/invitation/new" method="post">)
    assert html =~ ~s(name="request_id" value="#{request_id}")
    assert html =~ ~s(<button class="button" type="submit">Create a new invitation</button>)
    refute html =~ ~s(<form action="/devices/add" method="post">)
    refute html =~ "Another invitation could leave an earlier link active"
    refute html =~ "Create a person-bound invitation"
    assert html =~ ~s(href="/components")
    assert html =~ ~s(<div class="account">Dana</div>)
  end

  test "Hosted Devices leads with iPhone sign-in and keeps invitations secondary" do
    url = "https://testflight.apple.com/join/example"
    html = DashboardView.devices("Dana", [], [], nil, hosted: true, testflight_url: url)

    assert html =~ "<h2>Add your iPhone</h2>"
    assert html =~ ~s(<a href="#{url}">Install the Harklight iPhone app with TestFlight</a>, then sign in with your Harklight account.)
    assert html =~ ~s(one-tap setup link in <a href="/account/setup#phone">Setup</a>)
    assert html =~ "The iPhone app is optional."
    assert html =~ ~s(Harklight works in <a href="/app/">Harklight Web</a>.)
    assert html =~ "<summary>Add a device without signing in</summary>"
    assert html =~ ~s(<button class="button" type="submit">Create invitation</button>)
    refute html =~ "compatible"
    refute html =~ "<h2>Connect a device</h2>"

    [phone, fallback] = String.split(html, "<summary>Add a device without signing in</summary>")
    assert phone =~ "Add your iPhone"
    assert fallback =~ "Review exact request"
  end

  test "Hosted agent-only Devices still offers iPhone sign-in" do
    html = DashboardView.devices("Dana", [], [], nil, hosted: true, agent_enrollment_only: true)

    assert html =~ "Install the Harklight iPhone app, then sign in with your Harklight account."
    assert html =~ "<h2>Connect an agent</h2>"
    refute html =~ "Add a device without signing in"
  end

  test "self-hosted Devices keeps the invitation path without Hosted links" do
    html = DashboardView.devices("Dana", [], [])

    assert html =~ "<h2>Connect a device</h2>"
    assert html =~ "Your server administrator can tell you where to get it."
    refute html =~ "/account/setup"
    refute html =~ "Add your iPhone"
    refute html =~ "compatible"
  end

  test "sender preview explains prefixes and exact names" do
    assert DashboardView.sender_preview("app:agent/") ==
             "Allows any agent named app:agent/… (for example app:agent/build)."

    assert DashboardView.sender_preview("app:agent/build") ==
             "Allows only app:agent/build. Other agents on this connection will be refused."

    assert DashboardView.sender_preview(" app:tightbeam/, app:x ") ==
             "Allows any agent named app:tightbeam/… (for example app:tightbeam/build), only app:x."

    assert DashboardView.sender_preview("") == "No agent on this connection can send messages."
  end

  test "agent approval is prefilled with the agent prefix and explains the field" do
    request = %{key: String.duplicate("a", 64), label: "Laptop", expires_at: nil}
    html = DashboardView.review_pending("Dana", "ABCD-EFGH", request, agent_enrollment_only: true)

    assert html =~ "Which agents on this connection can send you messages"
    assert html =~ ~s(value="app:agent/")
    assert html =~ "Suggested; you can change it."
    assert html =~ ~s(<p id="sender-preview" role="status" aria-live="polite">Allows any agent named app:agent/)

    retry =
      DashboardView.review_pending("Dana", "ABCD-EFGH", request,
        agent_enrollment_only: true,
        sender_input: "",
        sender_error: "Enter at least one sender ID, such as app:name."
      )

    assert retry =~ ~s(value="")
  end

  test "an owned agent row shows what it can send as and offers Change" do
    key = String.duplicate("b", 64)

    html =
      DashboardView.devices("Dana", [
        %{label: "Laptop", person_name: "Dana", revoked: false, device_id: key, can_revoke: true,
          senders: ["app:agent/", "app:x"]},
        %{label: "Phone", person_name: "Dana", revoked: false, device_id: String.duplicate("c", 64),
          can_revoke: true, senders: []}
      ], [])

    assert html =~ "Laptop<br><small>Can send as: app:agent/…, app:x</small>"
    assert html =~ ~s(href="/devices/senders/#{key}")
    refute html =~ "Phone<br>"
    refute html =~ ~s(href="/devices/senders/#{String.duplicate("c", 64)}")
  end

  test "retained request identity offers recovery through the ordinary Create action" do
    html = DashboardView.devices("Dana", [], [])

    assert html =~ ~s(<form action="/devices/add" method="post">)
    refute html =~ ~s(<form action="/devices/invitation/new" method="post">)
    refute html =~ "If the last response was lost"
  end

  test "the components page shows the packaged skill version and no invented app link" do
    html = DashboardView.components("Dana", {:ok, "0.1.0"}, {:ok, "0.2.0"}, {:ok, "0.3.0"})

    assert html =~ "v0.1.0"
    assert html =~ ~s(<p class="status version">v0.1.0</p>)
    assert html =~ ".status.version{text-transform:none;letter-spacing:normal"

    assert html =~ ~s(href="/agent-skills/SKILL.md")
    assert html =~ ~s(<div class="account">Dana</div>)

    assert html =~ ~s(<h1>Setup</h1>)
    assert html =~ ~s(<h2>Agent Install</h2>)
    assert html =~ ~s(<section><h2>iPhone Setup</h2><p class="status">Not available yet</p></section>)
  end

  test "the components page presents a wrapped, copyable install command" do
    html = DashboardView.components("Dana", {:ok, "0.1.0"}, {:ok, "0.2.0"}, {:ok, "0.3.0"})

    assert html =~
             ~s(<pre id="install-command"><code>brew install <span class="brew-namespace">clickety-clacks</span>/<wbr>tap/<wbr>harklight-agent</code></pre>)

    assert [command_markup] =
             Regex.run(~r{<pre id="install-command"><code>(.*?)</code></pre>}s, html,
               capture: :all_but_first
             )

    assert Regex.replace(~r{<[^>]+>}, command_markup, "") ==
             "brew install clickety-clacks/tap/harklight-agent"

    assert html =~ ".install-command code .brew-namespace{white-space:nowrap}"

    assert html =~
             ~s(<button class="button" id="copy-install-command" type="button" aria-controls="install-command">Copy install command</button>)

    assert html =~ ~s(<script src="/components.js" defer></script>)
  end

  test "the components page links to the published CLI release" do
    html = DashboardView.components("Dana", {:ok, "0.1.0"}, {:ok, "0.2.0"}, {:ok, "0.3.0"})

    assert html =~
             ~s(href="https://github.com/clickety-clacks/harklight-agent/releases/latest")

    refute html =~ "Homebrew formula"
  end

  test "the components page lists the coding-agent skill first with the existing guides below" do
    html = DashboardView.components("Dana", {:ok, "0.1.0"}, {:ok, "0.2.0"}, {:ok, "0.3.0"})

    guides = [
      {"For standalone agents like Claude Code and Codex",
       "Ask people questions, offer choices, and read their replies.", "v0.3.0",
       "/agent-skills/harklight/SKILL.md"},
      {"For agents on self-hosted Harklight",
       "Connect to your own Harklight Server and send and receive messages.", "v0.1.0",
       "/agent-skills/SKILL.md"},
      {"For people connecting an agent to Hosted Harklight",
       "Connect an agent to your Hosted account and send a test question.", "v0.2.0",
       "/agent-skills/harklight-agent-saas/SKILL.md"},
      {"For developers integrating with Harklight",
       "Look up how identities, sender grants, messages, replies, and Chat work.", nil,
       "/agent-skills/core.md"}
    ]

    for {title, description, version, path} <- guides do
      [section] = Regex.run(~r{<section><h2>#{Regex.escape(title)}</h2>.*?</section>}, html)
      assert section =~ "<p>#{description}</p>"
      assert section =~ ~s(href="#{path}")

      if version do
        assert section =~ ~s(<p class="status version">#{version}</p>)
      end
    end

    assert Regex.scan(~r{href="(/agent-skills/[^"]+)"}, html, capture: :all_but_first) ==
             Enum.map(guides, fn {_title, _description, _version, path} -> [path] end)
  end

  test "the components page tolerates independent skill version lookup failures" do
    html = DashboardView.components("Dana", :error, {:ok, "0.2.0"}, :error)

    refute html =~ "v0.1.0"
    assert html =~ "v0.2.0"

    html = DashboardView.components("Dana", {:ok, "0.1.0"}, :error, :error)

    assert html =~ "v0.1.0"
    refute html =~ "v0.2.0"
  end

  test "the components page tolerates all skill version lookups failing" do
    html = DashboardView.components("Dana", :error, :error, :error)

    refute html =~ ~s(class="status version")
  end

  test "a non-expiring invitation is labeled clearly" do
    html =
      DashboardView.invitation(
        "Account",
        %{
          "join_url" => "harklight://join#token",
          "tappable_url" => "harklight://join#token",
          "server_name" => "relay.test",
          "enrollment_url" => "https://relay.test/enroll",
          "expires_at" => nil
        },
        "request-id"
      )

    assert html =~ "No expiry"
    refute html =~ "unknown time"
  end

  test "uncertain invitation failure offers same-request retry without a new invitation action" do
    html = DashboardView.invitation_failure("Dana", "The server could not create an invitation")

    assert html =~ ~s(<form action="/devices/add" method="post">)
    refute html =~ ~s(<form action="/devices/invitation/new" method="post">)
  end
end
