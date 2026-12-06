defmodule AttentionServer.DashboardViewTest do
  use ExUnit.Case, async: true

  alias AttentionServer.DashboardView

  @hosted [hosted: true, account_url: "/account/", sign_out: true]

  test "every page follows the browser's light or dark setting" do
    html = DashboardView.devices("Mike", [], [])

    assert html =~ ~s(<body class="hk">)
    assert html =~ "color-scheme:dark"
    assert html =~ "@media (prefers-color-scheme: light)"
    assert html =~ ~s(<source srcset="data:image/svg+xml;base64,)
    assert html =~ ~s|media="(prefers-color-scheme: light)"|
    assert html =~ ~s(<script src="/dashboard.js" defer></script>)
  end

  test "an active device shows its kind and status, and is not presented as online" do
    html =
      DashboardView.devices("Mike", [%{label: "iPad", person_name: "Mike", revoked: false}], [])

    assert html =~ ~s(<b>iPad</b><span class="sub2">Device</span>)
    assert html =~ ~s(<span class="pill ok">Active</span>)
    refute html =~ "Unknown"
    refute html =~ "Enrolled"
    refute html =~ "Connected now"
    refute html =~ "Last seen"
  end

  test "agent connections and MCP clients are named by kind with when they were added" do
    added = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    html =
      DashboardView.devices(
        "Mike",
        [
          %{label: "studio-mac", person_name: "Mike", revoked: false, kind: "agent", added_at: added},
          %{label: "Claude", person_name: "Mike", revoked: false, kind: "connector"}
        ],
        []
      )

    assert html =~ ~s(<b>studio-mac</b><span class="sub2">Agent connection · Added today</span>)
    assert html =~ ~s(<b>Claude</b><span class="sub2">MCP client</span>)
    assert html =~ ~s(<use href="#i-term"/>)
    assert html =~ ~s(<use href="#i-plug"/>)
  end

  test "removed connections are not listed; pending requests are, with untrusted labels escaped" do
    html =
      DashboardView.devices(
        "Mike",
        [%{label: "Old <phone>", person_name: "Mike", revoked: true}],
        [%{label: "New <phone>", person_name: "Mike", code: "K7PQ3MZ2DW", can_review: true}]
      )

    refute html =~ "Old &lt;phone&gt;"
    refute html =~ "Devices and connections"
    assert html =~ "<b>New &lt;phone&gt;</b>"
    assert html =~ "Waiting for your approval"
    assert html =~ ~s(Code on the device <span class="mono">K7PQ3MZ2DW</span>)
    assert html =~ ~s(<a class="btn btn-primary btn-sm" href="/devices/waiting/K7PQ3MZ2DW">Review and approve</a>)
    refute html =~ "<phone>"
  end

  test "only an active connection the owner can change has its Actions menu" do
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
    assert html =~ ~s(href="/devices/rename/#{owned_key}")
    assert html =~ ~s(<summary class="btn btn-secondary btn-sm" aria-label="Actions for Mike&#39;s tablet">)
    refute html =~ ~s(href="/devices/remove/#{other_key}")
    refute html =~ revoked_key
    # Another person's device names its person; the signed-in person's do not.
    assert html =~ ~s(<span class="sub2">Device · Dana</span>)
    refute html =~ "Device · Mike"
  end

  test "rename and remove open in the row and post where the page posts" do
    key = String.duplicate("a", 64)
    grant = "3f1c2a4e-9b7d-4c1e-8a2b-1234567890ab"

    html =
      DashboardView.devices(
        "Mike",
        [
          %{device_id: key, can_revoke: true, label: "Mike's tablet", person_name: "Mike"},
          %{device_id: grant, can_revoke: true, label: "Claude", person_name: "Mike", kind: "connector"}
        ],
        []
      )

    assert html =~ ~s(<form method="post" action="/devices/rename/#{key}" class="rename" id="rename-1" hidden>)
    assert html =~ ~s(<label for="rename-1-name">Device name</label>)
    assert html =~ ~s(name="name" value="Mike&#39;s tablet")
    assert html =~ ~s(<form method="post" action="/devices/remove/#{key}" class="confirm" id="remove-1")
    assert html =~ ~s(<input type="hidden" name="confirm" value="remove">)
    assert html =~ ~s(<button type="submit" class="btn btn-danger btn-sm">Remove device</button>)

    assert html =~ ~s(<label for="rename-2-name">Connection name</label>)
    assert html =~ ~s(action="/devices/remove/#{grant}")
    assert html =~ ~s(<button type="submit" class="btn btn-danger btn-sm">Remove connection</button>)
    assert html =~ "Agents using it stop reaching you right away."
  end

  test "a refused rename comes back open with the typed name behind its modal" do
    key = String.duplicate("a", 64)
    refusal = DashboardView.connection_refusal(:invalid_name, "Mike's tablet", :rename)

    html =
      DashboardView.devices(
        "Mike",
        [%{device_id: key, can_revoke: true, label: "Mike's tablet", person_name: "Mike"}],
        [],
        nil,
        [],
        refusal: refusal,
        open_rename: {key, "  "}
      )

    assert html =~ ~s(class="rename" id="rename-1">)
    assert html =~ ~s(value="  " maxlength="200" required autocomplete="off" data-after-refusal>)
    assert html =~ ~s(<div class="scrim" data-refusal>)
    assert html =~ ~s(<h2 id="refusal-title">That name can’t be used</h2>)
    assert html =~ "Mike&#39;s tablet keeps its name for now."
    assert html =~ ~s(<a class="btn btn-secondary" href="/devices" data-modal-close>Close</a>)
  end

  test "a finished change returns with a confirmation" do
    html = DashboardView.devices("Mike", [], [], nil, [], notice: "studio-mac is connected.")

    assert html =~ ~s(<div class="note ok" role="status">)
    assert html =~ "studio-mac is connected."
  end

  test "device removal confirmation names the device and what stops working" do
    key = String.duplicate("d", 64)

    html =
      DashboardView.remove_device_confirmation("Mike", %{device_id: key, label: "Mike's tablet"})

    assert html =~ "<h1>Remove Mike&#39;s tablet?</h1>"
    assert html =~ "It stops getting your Harklight messages right away."
    assert html =~ ~s(<form action="/devices/remove/#{key}" method="post" class="actions">)
    assert html =~ ~s(<button class="btn btn-danger" type="submit">Remove device</button>)

    agent = DashboardView.remove_device_confirmation("Mike", %{device_id: key, label: "box", kind: "agent"})
    assert agent =~ "Remove connection"
  end

  test "the rename page asks for the name only" do
    key = String.duplicate("d", 64)
    html = DashboardView.rename_device("Mike", %{device_id: key, label: "box", kind: "agent"})

    assert html =~ "<h1>Rename box</h1>"
    assert html =~ ~s(<form action="/devices/rename/#{key}" method="post">)
    assert html =~ ~s(<label for="rename-name">Connection name</label>)
  end

  test "approval asks only for the connection name, prefilled from the request" do
    key = String.duplicate("e", 64)

    html =
      DashboardView.review_pending("Mike", "K7PQ3MZ2DW", %{key: key, expires_at: nil, label: "studio-mac"})

    assert html =~ "<h1>Approve this connection?</h1>"
    assert html =~ "<strong>studio-mac</strong> is asking to connect to your Harklight account, Mike."
    assert html =~ ~s(<p class="code">K7PQ3MZ2DW</p>)
    assert html =~ ~s(<label for="label">Connection name</label>)
    assert html =~ ~s(name="label" type="text" autocomplete="off" maxlength="200" value="studio-mac")
    assert html =~ "Several agents can share one connection"
    assert html =~ ~s(<form action="/devices/waiting/K7PQ3MZ2DW/approve" method="post">)
    assert html =~ ~s(<form id="decline-form" action="/devices/waiting/K7PQ3MZ2DW/decline" method="post" hidden>)
    assert html =~ ~s(<button class="btn btn-secondary" type="submit" form="decline-form">Decline</button>)
    refute html =~ "senders"
    refute html =~ "Sender"
    refute html =~ "closes at"
  end

  test "empty device list offers one direct invitation action and links to components" do
    request_id = "123e4567-e89b-42d3-a456-426614174000"
    html = DashboardView.devices("Dana", [], [], request_id)

    assert html =~ "No devices yet"
    assert html =~ "Create an invitation and open its link on that device."
    assert html =~ "Match the code shown in the app, then approve the connection."
    assert html =~ ~s(<form action="/devices/invitation/new" method="post">)
    assert html =~ ~s(name="request_id" value="#{request_id}")
    assert html =~ ~s(<button class="btn btn-secondary" type="submit">Create a new invitation</button>)
    refute html =~ ~s(<form action="/devices/add" method="post">)
    assert html =~ ~s(href="/components")
    assert html =~ "<span>Signed in as Dana</span>"
  end

  test "Hosted Devices leads with iPhone sign-in and keeps invitations secondary" do
    url = "https://testflight.apple.com/join/example"
    html = DashboardView.devices("Dana", [], [], nil, Keyword.put(@hosted, :testflight_url, url))

    assert html =~ ~s(<h2 id="iphone-heading">Add your iPhone</h2>)
    assert html =~ "Install the Harklight iPhone app from TestFlight, then sign in with your Harklight account."
    assert html =~ ~s(<a class="btn btn-primary" href="#{url}">Get the iPhone app)
    assert html =~ ~s(one-tap setup link on <a href="/account/setup#phone">Setup</a>)
    assert html =~ "The iPhone app is optional."
    assert html =~ ~s(Harklight works in the <a href="/app/">web app</a>.)
    # Phones sign in themselves on Hosted; there is no device invitation.
    refute html =~ "Add a device without signing in"
    refute html =~ "/devices/add"
    refute html =~ "/devices/invitation/new"
    refute html =~ "compatible"
    refute html =~ "Connect a device"
  end

  test "a device the Harklight iPhone app enrolled reads iPhone; others read Device" do
    html =
      DashboardView.devices(
        "Mike",
        [
          %{label: "Phone", person_name: "Mike", revoked: false, kind: "device", platform: "ios"},
          %{label: "Tablet", person_name: "Mike", revoked: false, kind: "device"}
        ],
        []
      )

    assert html =~ ~s(<b>Phone</b><span class="sub2">iPhone</span>)
    assert html =~ ~s(<b>Tablet</b><span class="sub2">Device</span>)
  end

  test "Hosted Devices carries Hosted's top bar with Devices current" do
    html = DashboardView.devices("Dana", [], [], nil, @hosted)

    assert html =~ ~s(<a class="hk-brand" href="/account/continue">)

    assert html =~
             ~s(<div class="hk-who"><nav class="hk-nav" aria-label="Account sections"><a class="btn btn-quiet" href="/devices" aria-current="page">Devices</a></nav><span>Signed in as Dana</span><form action="/sign-out" method="post">)

    assert html =~ ~s(<a class="hk-back" href="/account/">)
    assert html =~ "Your account</a>"
    assert html =~ ~s(<button class="btn btn-quiet" type="submit">Sign out</button>)
    assert html =~ "fonts.googleapis.com"
    refute html =~ "/prioritization"
  end

  test "Hosted agent-only Devices still offers iPhone sign-in" do
    html = DashboardView.devices("Dana", [], [], nil, hosted: true, agent_enrollment_only: true)

    assert html =~ "Install the Harklight iPhone app from TestFlight, then sign in with your Harklight account."
    assert html =~ "Connect an agent"
    assert html =~ "Create Agent invitation"
    refute html =~ "Add a device without signing in"
  end

  test "self-hosted Devices keeps the invitation path and its own links, without Hosted's" do
    html = DashboardView.devices("Dana", [], [], nil, prioritization: true)

    assert html =~ ~s(<h2 id="connect-heading">Connect a device</h2>)
    assert html =~ "Your server administrator can tell you where to get it."

    assert html =~
             ~s(<nav class="hk-nav" aria-label="Server pages"><a class="btn btn-quiet" href="/devices" aria-current="page">Devices</a><a class="btn btn-quiet" href="/components">Setup</a><a class="btn btn-quiet" href="/prioritization">Prioritization</a></nav>)

    refute html =~ "/account/setup"
    refute html =~ "Add your iPhone"
    refute html =~ "Sign out"
    refute html =~ ~s(class="hk-back")
    refute html =~ "fonts.googleapis.com"
    refute html =~ "compatible"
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
    assert html =~ "<span>Signed in as Dana</span>"

    assert html =~ ~s(<h1>Setup</h1>)
    assert html =~ ~s(<h2>Agent Install</h2>)
    assert html =~ ~s(<section><h2>iPhone Setup</h2><p>Install Harklight for iPhone from its public TestFlight.</p></section>)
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
       "Look up how identities, connections, messages, replies, and Chat work.", nil,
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

  test "an uncertain invitation failure offers a same-request retry without a new invitation" do
    refusal = DashboardView.invitation_refusal(:unavailable, "123e4567-e89b-42d3-a456-426614174000")
    html = DashboardView.devices("Dana", [], [], nil, [], refusal: refusal)

    [modal] = Regex.run(~r{<div class="scrim" data-refusal>.*</div></div></div>}s, html)
    assert modal =~ "The invitation was not created"
    assert modal =~ ~s(<form method="post" action="/devices/add" class="actions"><input type="hidden" name="confirm" value="invite">)
    refute modal =~ "/devices/invitation/new"
  end

  test "an expired or used invitation offers a new one in its modal" do
    request_id = "123e4567-e89b-42d3-a456-426614174000"

    for {reason, title} <- [expired: "This invitation has expired", used: "This invitation was already used"] do
      refusal = DashboardView.invitation_refusal(reason, request_id)
      html = DashboardView.devices("Dana", [], [], nil, [], refusal: refusal)
      assert html =~ title
      assert html =~ ~s(<form method="post" action="/devices/invitation/new" class="actions">)
      assert html =~ ~s(<input type="hidden" name="request_id" value="#{request_id}">)
    end
  end

  test "a decision that was not saved offers to try again from the approval" do
    refusal = DashboardView.approval_refusal(:storage_unavailable, "K7PQ3MZ2DW")
    assert refusal.title == "Your decision was not saved"
    assert refusal.action == {:link, "Try again", "/devices/waiting/K7PQ3MZ2DW"}

    gone = DashboardView.approval_refusal(:approval_request_changed, "K7PQ3MZ2DW")
    assert gone.title == "This request is no longer available"
    assert gone.action == nil

    assert DashboardView.approval_refusal(:approval_invalid_origin, "K7PQ3MZ2DW").title ==
             "This page is out of date"
  end
end
