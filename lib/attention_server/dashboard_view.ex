defmodule AttentionServer.DashboardView do
  alias AttentionServer.{DashboardBrand, JevClient}
  alias AttentionServer.ActivityText

  @moduledoc """
  Render the person-scoped device page for an already authenticated browser session.

  The caller supplies only records the signed-in person may inspect. This module
  does not decide account access or infer presence from enrollment.
  """

  @agent_namespace "clickety-clacks"
  @agent_install_command "brew install #{@agent_namespace}/tap/harklight-agent"
  @agent_releases_url "https://github.com/clickety-clacks/harklight-agent/releases/latest"
  @standalone_guide_url "/agent-skills/SKILL.md"
  @coding_skill_url "/agent-skills/harklight/SKILL.md"
  @hosted_guide_url "/agent-skills/harklight-agent-saas/SKILL.md"
  @shared_core_url "/agent-skills/core.md"

  def hosted_agent_setup(agent_only?, _new_request?, coding_version, hosted_version) do
    %{
      "install_command" => @agent_install_command,
      "releases_url" => @agent_releases_url,
      "devices_url" => "/connections",
      "enrollment_mode" => if(agent_only?, do: "agent_only", else: "device_and_agent"),
      "skills" => [
        skill_link("Harklight skill for coding agents", @coding_skill_url, coding_version),
        skill_link("Hosted Agent guide", @hosted_guide_url, hosted_version)
      ],
      "setup_links" => [%{"label" => "Shared conversation core", "url" => @shared_core_url}]
    }
  end

  defp skill_link(label, url, {:ok, version}),
    do: %{"label" => label, "url" => url, "version" => version}

  defp skill_link(label, url, :error),
    do: %{"label" => label, "url" => url, "version" => nil}

  @help "Names this connection, the device or agent tool you’re approving. Several agents can share one connection, and each picks its own name on its messages."
  @standalone_approval_help "Choose a name you’ll recognize. Each independent agent app or supported connector needs its own named approval. Agents within one Tightbeam installation share that installation’s connection."

  @connections_intro_start "You set up one connection for each agent app on each computer: one for Tightbeam (covering all its agents), one for each app you run yourself, like Claude Code or Codex, and one for the Claude.ai connector. So Tightbeam plus your own Claude Code and Codex is 3 connections. Each agent hears only the conversations it asks for, and your answer goes to the agent that asked."
  @connections_intro_self_hosted "Paste the agent instructions from Setup into your agent. Its setup gives you a sign-in link for this Server; open it, check the connection name and choose Connect."
  @connections_intro_hosted "Paste the agent instructions from your Setup page into your agent, then approve the connection in your browser."
  @connections_intro_end "Setup suggests a name for each connection, such as Claude Code on MacBook or Codex on MacBook; you can change it when you approve and any time later."

  @kinds %{
    "device" => {"Device", "phone"},
    "agent" => {"Agent connection", "term"},
    "connector" => {"MCP client", "plug"}
  }

  @doc """
  The Connections page. `page` may carry `:refusal` (a modal drawn over the page,
  see `refusal/1`), `:notice` (a confirmation banner) and `:open_rename`
  (`{id, typed_name}`, the rename left open after a refused name).
  """
  @spec devices(String.t(), list(map()), list(map()), String.t() | nil, keyword(), keyword()) ::
          String.t()
  def devices(person_name, devices, waiting, _new_request_id \\ nil, chrome \\ [], page \\ [])
      when is_list(devices) and is_list(waiting) do
    agent_only? = Keyword.get(chrome, :agent_enrollment_only, false)
    hosted? = Keyword.get(chrome, :hosted, false)

    waiting_card =
      if waiting == [] do
        ""
      else
        ~s(<section class="card wait" aria-labelledby="waiting-heading"><div class="card-h"><h2 id="waiting-heading">Waiting for your approval</h2></div><ul class="rows" style="margin-top:12px">) <>
          Enum.map_join(waiting, &waiting_row(&1, person_name)) <> ~s(</ul></section>)
      end

    open_rename = Keyword.get(page, :open_rename)
    # Removed connections are not listed; nothing can be done with them.
    devices = Enum.reject(devices, &(&1[:revoked] || &1["revoked"]))

    list_card =
      if devices == [] do
        ~s(<section class="card"><div class="empty"><p><b style="font-weight:500">No devices yet</b></p><p class="muted small">Devices and agent connections appear here once they’re approved for your account.</p></div></section>)
      else
        rows =
          devices
          |> Enum.with_index(1)
          |> Enum.map_join(fn {device, index} ->
            device_row(device, index, person_name, open_rename)
          end)

        ~s(<section class="card" aria-labelledby="list-heading"><div class="card-h"><h2 id="list-heading">Connections</h2></div><ul class="rows" style="margin-top:12px">#{rows}</ul></section>)
      end

    empty? = devices == [] and waiting == []

    adding =
      hosted_phone_card(chrome, empty?) <>
        device_connection_steps(hosted?, agent_only?, Keyword.get(page, :phone_request_id))

    sign_in_action =
      if Keyword.get(chrome, :local_sign_in_code, false) do
        ~s(<div class="actions"><form action="/devices/sign-in-code" method="post"><input type="hidden" name="confirm" value="create_code"><button class="btn btn-secondary" type="submit">Create one-time code</button></form><a href="/devices/passkey">Set up a passkey</a></div>)
      else
        ""
      end

    company_card = if Keyword.get(chrome, :company_members, false),
      do: ~s(<section class="card"><h2>Company sign-in</h2><p>Link your company login to this signed-in Harklight account. Your existing sign-in methods stay available.</p><form action="/connections/company" method="post"><input type="hidden" name="confirm" value="link"><button class="btn" type="submit">Link company sign-in to this account</button></form></section>),
      else: ""

    back =
      case Keyword.get(chrome, :account_url) do
        url when is_binary(url) -> back_link(url, "Your account")
        _ -> ""
      end

    content =
      back <>
        ~s(<div class="hk-head"><div><h1>Connections</h1><p class="sub">The devices and agent connections approved for your Harklight account.</p></div>#{sign_in_action}</div>) <>
        ~s(<p class="intro">#{connections_intro(hosted?)}</p>) <>
        notice(Keyword.get(page, :notice)) <>
        ~s(<div class="stack">#{waiting_card}#{list_card}#{adding}#{company_card}</div>)

    layout(person_name, "Connections", content, chrome,
      page: "devices-page",
      refusal: Keyword.get(page, :refusal),
      current: "/connections"
    )
  end

  defp connections_intro(hosted?) do
    connect = if hosted?, do: @connections_intro_hosted, else: @connections_intro_self_hosted
    Enum.join([@connections_intro_start, connect, @connections_intro_end], " ")
  end

  defp notice(text) when is_binary(text),
    do:
      ~s(<div class="banners"><div class="note ok" role="status">#{icon("check")}<div>#{escape(text)}</div></div></div>)

  defp notice(_), do: ""

  defp back_link(href, label),
    do: ~s(<a class="hk-back" href="#{escape(href)}">#{icon("back")}#{escape(label)}</a>)

  # Every agent, Tightbeam included, connects through web sign-in.
  defp device_connection_steps(true, true, _phone_request_id) do
    fold(
      "Connect an agent",
      "Paste the agent instructions into your agent, then approve the connection in your browser.",
      [
        ~s(On your <a href="/account/setup#agent">Setup page</a>, choose <strong>Copy agent instructions</strong> and paste them into your agent, such as Claude Code, Codex or Tightbeam, on the computer where it runs.),
        ~s(Your agent runs setup, which opens a Harklight page in your browser, or gives you a link to open. Sign in if asked, check the connection name and choose <strong>Connect</strong>.),
        ~s(Check that the agent appears in the list as <strong>Active</strong>, and answer its test message in Harklight.)
      ]
    )
  end

  defp device_connection_steps(false, true, _phone_request_id) do
    fold(
      "Connect an agent",
      "Paste the agent instructions into your agent, then approve the connection in your browser.",
      self_hosted_agent_steps()
    )
  end

  # On Hosted, phones and other devices add themselves by signing in, and the
  # Server does not take owner approval of device requests there.
  defp device_connection_steps(true, false, _phone_request_id), do: ""

  defp device_connection_steps(false, false, phone_request_id) do
    phone_action =
      if is_binary(phone_request_id),
        do: new_invitation_form(phone_request_id, "Create phone invitation"),
        else: ""

    ~s(<section class="card" aria-labelledby="connect-heading"><div class="card-h"><h2 id="connect-heading">Connect an iPhone</h2></div><div class="card-b"><p class="muted">Add this Server’s account to Harklight on your iPhone.</p><ol class="steps">) <>
      steps([
        ~s(Create a fresh invitation for this phone.<div>#{phone_action}</div>),
        ~s(On <strong>Invitation ready</strong>, copy the full link. #{phone_check_invitation_step()}),
        phone_join_step(),
        phone_approval_step()
      ]) <>
      ~s(</ol></div></section><section class="card" aria-labelledby="agent-connect-heading"><div class="card-h"><h2 id="agent-connect-heading">Connect an agent</h2></div><div class="card-b"><ol class="steps">#{steps(self_hosted_agent_steps())}</ol></div></section>)
  end

  defp self_hosted_agent_steps do
    [
      ~s(On <a href="/components">Setup</a>, under <strong>Agent Install</strong>, copy the instructions for your agent, such as Claude Code, Codex or Tightbeam, and paste them into it on the computer where it runs.),
      ~s(Your agent runs setup, which opens a page on this Server in your browser, or gives you a link to open. Sign in if asked, check the connection name and choose <strong>Connect</strong>.),
      ~s(Check that the agent appears in the list as <strong>Active</strong>, and answer its test message in Harklight.)
    ]
  end

  defp phone_check_invitation_step do
    ~s(In the iPhone app, open <strong>Add account</strong> if you already have a connected account. Choose <strong>Sign in with an invite</strong>, paste the invitation and choose <strong>Check invitation</strong>.)
  end

  defp phone_join_step do
    ~s(Check the invited Server and account. If the app asks <strong>Add an account?</strong>, choose <strong>Add account</strong> to keep your current account. Then tap <strong>Join</strong>.)
  end

  defp phone_approval_step do
    ~s(In <a href="/connections">Connections</a> on the invited Server, the owner finds the request under <strong>Waiting for your approval</strong>. Choose <strong>Review and approve</strong> beside the phone’s connection name, match the code shown on the iPhone, and approve the connection.)
  end

  defp fold(title, sub, items, after_steps \\ "") do
    ~s(<details class="card fold"><summary class="linkrow"><span><span style="display:block">#{escape(title)}</span><span class="muted small">#{escape(sub)}</span></span>#{icon("chev")}</summary><div class="card-b"><ol class="steps">#{steps(items)}</ol>#{after_steps}</div></details>)
  end

  defp steps(items) do
    items
    |> Enum.with_index(1)
    |> Enum.map_join(fn {item, number} -> ~s(<li><i>#{number}</i><div>#{item}</div></li>) end)
  end

  # Hosted accounts sign in directly in the iPhone app, from the public TestFlight.
  defp hosted_phone_card(chrome, empty?) do
    if Keyword.get(chrome, :hosted, false) do
      tone = if empty?, do: "btn-primary", else: "btn-secondary"

      button =
        case Keyword.get(chrome, :testflight_url) do
          url when is_binary(url) ->
            ~s(<a class="btn #{tone}" href="#{escape(url)}">Get the iPhone app#{icon("ext")}</a>)

          _ ->
            ~s(<a class="btn #{tone}" href="/account/setup#phone">Get the iPhone app</a>)
        end

      ~s(<section class="card phone-card" aria-labelledby="iphone-heading"><div class="card-h"><h2 id="iphone-heading">Add your iPhone</h2></div><div class="card-b">) <>
        ~s(<p>Install the Harklight iPhone app from TestFlight, then sign in with your Harklight account.</p>) <>
        ~s(<p class="muted small">Already have the app? Use the one-tap setup link on <a href="/account/setup#phone">Setup</a>.</p>) <>
        ~s(<div class="actions">#{button}</div>) <>
        ~s(<div class="note" role="note">#{icon("info")}<div>The iPhone app is optional. Harklight works in the <a href="/app/">web app</a>.</div></div>) <>
        ~s(</div></section>)
    else
      ""
    end
  end

  defp kind(row) do
    case Map.get(row, :kind) || Map.get(row, "kind") do
      kind when is_map_key(@kinds, kind) -> kind
      _ -> "device"
    end
  end

  defp agent_kind?(row), do: kind(row) in ["agent", "connector"]

  # Who the row belongs to, only when it is not the signed-in person (the
  # self-hosted owner's account-wide view).
  defp other_person(row, person_name) do
    case row[:person_name] || row["person_name"] do
      name when is_binary(name) and name != "" and name != person_name -> [escape(name)]
      _ -> []
    end
  end

  defp device_row(device, index, person_name, open_rename) do
    name = device[:label] || device["label"] || "Unnamed device"
    label = escape(name)
    device_id = device[:device_id] || device["device_id"]
    revoked? = device[:revoked] || device["revoked"]
    {kind_label, kind_icon} = Map.fetch!(@kinds, kind(device))
    kind_label = if device[:platform] == "ios", do: "iPhone", else: kind_label

    line =
      Enum.join(
        [kind_label | other_person(device, person_name)] ++ added(device[:added_at]),
        " · "
      )

    status =
      if revoked?,
        do: ~s(<span class="tag">Removed</span>),
        else: ~s(<span class="pill ok">Active</span>)

    removable? = device[:can_revoke] == true and is_binary(device_id)
    gone = if revoked?, do: " gone", else: ""

    {actions, panels} =
      if removable? do
        id = escape(device_id)

        {rename_value, rename_open?} =
          case open_rename do
            {^device_id, typed} -> {typed, true}
            _ -> {name, false}
          end

        name_label = if agent_kind?(device), do: "Connection name", else: "Device name"
        hidden = if rename_open?, do: "", else: " hidden"
        after_refusal = if rename_open?, do: " data-after-refusal", else: ""

        question =
          if agent_kind?(device),
            do:
              "Remove <b>#{label}</b>? Agents using it stop reaching you right away. To use it again, connect it again.",
            else:
              "Remove <b>#{label}</b>? It stops getting your Harklight messages right away. To use it again, add it again."

        remove_label = if agent_kind?(device), do: "Remove connection", else: "Remove device"

        menu =
          ~s(<details class="rowmenu"><summary class="btn btn-secondary btn-sm" aria-label="Actions for #{label}">Actions#{icon("down")}</summary><div class="rowmenu-list">) <>
            ~s(<a class="item" href="/devices/rename/#{id}" data-rename="rename-#{index}">Rename</a><div class="sep" role="presentation"></div>) <>
            ~s(<a class="item danger" href="/devices/remove/#{id}" data-confirm="remove-#{index}" aria-label="Remove #{label}">Remove…</a></div></details>)

        panels =
          ~s(<form method="post" action="/devices/rename/#{id}" class="rename" id="rename-#{index}"#{hidden}><div class="field"><label for="rename-#{index}-name">#{name_label}</label><input type="text" id="rename-#{index}-name" name="name" value="#{escape(rename_value)}" maxlength="200" required autocomplete="off"#{after_refusal}></div><span class="actions"><button type="submit" class="btn btn-primary">Save</button><button type="button" class="btn btn-secondary" data-rename-cancel>Cancel</button></span></form>) <>
            ~s(<form method="post" action="/devices/remove/#{id}" class="confirm" id="remove-#{index}" role="group" aria-labelledby="remove-#{index}-q" hidden><input type="hidden" name="confirm" value="remove"><span id="remove-#{index}-q">#{question}</span><span class="actions"><button type="submit" class="btn btn-danger btn-sm">#{remove_label}</button><button type="button" class="btn btn-secondary btn-sm" data-confirm-cancel>Cancel</button></span></form>)

        {menu, panels}
      else
        {"", ""}
      end

    has_menu = if removable?, do: " has-menu", else: ""

    ~s(<li class="member dev#{has_menu}#{gone}"><span class="ini" aria-hidden="true">#{icon(kind_icon)}</span><span class="who"><span><b>#{label}</b><span class="sub2">#{line}</span></span>#{status}</span><span class="acts">#{actions}</span>#{panels}</li>)
  end

  defp waiting_row(item, person_name) do
    label = escape(item[:label] || item["label"] || "Unnamed device")
    code = escape(item[:code] || item["code"] || "")
    {kind_label, kind_icon} = Map.fetch!(@kinds, kind(item))

    line =
      Enum.join(
        [kind_label | other_person(item, person_name)] ++
          [~s(Code on the device <span class="mono">#{code}</span>)],
        " · "
      )

    review =
      if item[:can_review],
        do:
          ~s(<a class="btn btn-primary btn-sm" href="/devices/waiting/#{code}">Review and approve</a>),
        else: ~s(<span class="muted small">Its account owner approves it</span>)

    ~s(<li class="member dev"><span class="ini" aria-hidden="true">#{icon(kind_icon)}</span><span class="who"><span><b>#{label}</b><span class="sub2">#{line}</span></span></span><span class="acts">#{review}</span></li>)
  end

  # "Added today", "Added yesterday", "Added Dec 2" or "Added Dec 2, 2025", in UTC.
  defp added(ms) when is_integer(ms) and ms > 0 do
    day = ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()

    today =
      AttentionServer.Clock.now_ms() |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()

    text =
      cond do
        day == today -> "today"
        day == Date.add(today, -1) -> "yesterday"
        day.year == today.year -> "#{Calendar.strftime(day, "%b")} #{day.day}"
        true -> "#{Calendar.strftime(day, "%b")} #{day.day}, #{day.year}"
      end

    ["Added " <> text]
  end

  defp added(_), do: []

  def one_time_code(person_name, code, chrome) do
    layout(
      person_name,
      "One-time code",
      back_link("/connections", "Connections") <>
        ~s(<section class="card dialog-card"><h1>One-time code</h1><div class="codebox"><span class="eyebrow">Use this code within ten minutes</span><p class="code">#{escape(code)}</p></div></section>),
      chrome,
      page: "narrow devices-page",
      current: "/connections"
    )
  end

  @spec components(
          String.t(),
          {:ok, String.t()} | :error,
          {:ok, String.t()} | :error,
          {:ok, String.t()} | :error,
          keyword()
        ) :: String.t()
  def components(
        person_name,
        skill_version,
        skill_version_saas,
        skill_version_harklight,
        chrome \\ []
      ) do
    app_section = app_section(Keyword.get(chrome, :testflight_url))

    hosted? = Keyword.get(chrome, :hosted, false)

    starting_point =
      if hosted? do
        ~s(Your Hosted account already includes the Server. Open <a href="/app/">Harklight Web</a> in the same account to answer the setup question.)
      else
        "You already have a self-hosted Server. Open your usual Harklight client for this Server to answer the setup question."
      end

    enrollment_steps =
      cond do
        hosted? ->
          """
          <li>On your <a href="/account/setup#agent">Setup page</a>, choose <strong>Copy agent instructions</strong>
            and paste them into Claude Code or Codex on the computer where it runs.</li>
          <li>Your agent runs setup, which opens a Harklight page in your browser, or gives you a link
            to open. Sign in if asked, check the connection name and choose <strong>Connect</strong>.</li>
          <li>Check that the agent appears in <a href="/connections">Connections</a> as <strong>Active</strong>,
            and answer its test message in Harklight.</li>
          """

        Keyword.get(chrome, :invitations_configured) ->
          """
          <li>Copy the instructions for your agent below and paste them into it. Its setup
            opens a page on this Server in your browser, or gives you a sign-in link to open.</li>
          <li>Sign in if asked, check the connection name and choose <strong>Connect</strong>.</li>
          <li>Check that the agent appears in <a href="/connections">Connections</a> as
            <strong>Active</strong>, and answer its test message in your Harklight client.</li>
          """

        true ->
          """
          <li>This Server isn’t set up to connect agents yet. The Server owner turns it on by
            setting the Server’s connection name, as the
            <a href="https://github.com/clickety-clacks/harklight-server/blob/main/SELF_HOST.md#connect-claude-code-or-codex">self-hosted guide</a>
            describes.</li>
          """
      end

    install_command_markup =
      @agent_install_command
      |> String.replace("/", "/<wbr>")
      |> String.replace(
        @agent_namespace,
        ~s(<span class="brew-namespace">#{@agent_namespace}</span>)
      )

    install_command =
      ~s(<div class="install-command"><pre id="install-command"><code>#{install_command_markup}</code></pre><button class="button" id="copy-install-command" type="button" aria-controls="install-command">Copy install command</button><p class="copy-status" id="install-copy-status" role="status" aria-live="polite"></p></div>)

    setup_section = """
    <section>
      <h2>Agent Install</h2>
      #{standalone_picker(chrome)}
      <p>#{starting_point} If you only use the Harklight client, you can skip Agent Install.</p>
      <ol class="setup-steps">
        <li>Install the Harklight Agent CLI on the computer that runs the coding agent or script.
          It lets that agent send messages and receive answers through Harklight.
          Use Homebrew or download a <a href="#{@agent_releases_url}">prebuilt release</a>.
          #{install_command}</li>
        #{enrollment_steps}
      </ol>
      <p>Setup installs the Harklight skill for supported coding tools it finds on that computer.
        Ask Claude Code or Codex to send a question through Harklight, then answer it in the client.
        Scripts can use the CLI directly.</p>
    </section>
    """

    skill_section =
      skill_section(
        "For agents on self-hosted Harklight",
        "Connect to your own Harklight Server and send and receive messages.",
        "harklight-agent",
        skill_version,
        @standalone_guide_url
      )

    skill_section_saas =
      skill_section(
        "For people connecting an agent to Hosted Harklight",
        "Connect an agent to your Hosted account and send a test question.",
        "harklight-agent-saas",
        skill_version_saas,
        @hosted_guide_url
      )

    coding_agent_skill_section =
      skill_section(
        "For standalone agents like Claude Code and Codex",
        "Ask people questions, offer choices, and read their replies.",
        "harklight",
        skill_version_harklight,
        @coding_skill_url
      )

    body =
      ~s(<header class="page-head"><div><h1>Setup</h1><p>Harklight is an attention-based UI for messages and requests from your agents.</p></div></header>) <>
        setup_section <>
        ~s(<h2 class="reference-heading">Component reference</h2>) <>
        app_section <>
        coding_agent_skill_section <>
        skill_section <>
        skill_section_saas <>
        ~s(<section><h2>For developers integrating with Harklight</h2><p>Look up how identities, connections, messages, replies, and Chat work.</p><p><a href="#{@shared_core_url}">Read shared core</a></p></section>) <>
        ~s(<script src="/components.js" defer></script>)

    layout(person_name, "Setup", body, chrome)
  end

  defp standalone_picker(chrome) do
    case Keyword.fetch(chrome, :standalone_setup) do
      {:ok, %{origin: origin} = setup} ->
        handoff =
          "Setup opens a sign-in page on #{origin} in my browser, or prints a link. If you can’t open my browser, send me that link so I can sign in, check the connection name and choose Connect."

        """
        <div class="agent-picker" aria-labelledby="agent-picker-heading">
          <h3 id="agent-picker-heading">Where does your agent run?</h3>
          <p class="invitation-destination">Server: #{escape(origin)}</p>
          #{harness_option("claude-code", "Claude Code", setup, handoff)}
          #{harness_option("codex", "Codex", setup, handoff)}
          #{harness_option("tightbeam", "Tightbeam", setup, handoff)}
        </div>
        """

      :error ->
        ""
    end
  end

  defp harness_option(id, label, %{origin: origin} = setup, handoff) do
    guide =
      if setup.guide_available?,
        do: "Setup guide: #{origin}#{@standalone_guide_url}",
        else: "The setup guide is unavailable on this Server."

    instructions =
      [
        "Connect #{label} to my Harklight account on #{origin}.",
        guide,
        harness_setup(id, label, setup),
        handoff,
        "Once connected, send me a sample message and wait for my reply in #{label}."
      ]
      |> Enum.join("\n\n")

    """
    <details name="agent-harness" class="agent-option">
      <summary>#{label}</summary>
      <p>Paste these instructions into #{label}.</p>
      <pre class="wrapped-command" id="instructions-#{id}">#{escape(instructions)}</pre>
      <button class="btn btn-primary" type="button" data-copy-instructions aria-controls="instructions-#{id}">Copy instructions</button>
      <p class="copy-status" role="status"></p>
    </details>
    """
  end

  defp harness_setup("tightbeam", _label, %{origin: origin}) do
    "Follow the bundled Harklight guidance in Tightbeam and run tightbeam harklight-agent setup with this Server’s web address, #{origin}. Use one named connection for this installation. If gateway activation is needed, tell me what the gateway operator needs to do."
  end

  defp harness_setup(_id, label, %{origin: origin, coding_available?: available?}) do
    skill =
      if available?,
        do: "Harklight skill: #{origin}#{@coding_skill_url}",
        else:
          "The coding-agent skill is unavailable on this Server. Use the skill bundled with Harklight Agent."

    "#{skill}\n\nRun harklight-agent setup --account <name> --server #{origin}, with --account naming a separate local account for #{label}. If this Server uses its own certificate authority, add --ca-file with the CA file I give you. Install the Harklight skill for #{label} and read it before sending the sample."
  end

  defp app_section(nil),
    do:
      ~s(<section><h2>iPhone Setup</h2><p>Install Harklight for iPhone from its public TestFlight.</p></section>)

  defp app_section(url) when is_binary(url) do
    ~s(<section><h2>iPhone Setup</h2><p><a href="#{escape(url)}">Install Harklight for iPhone with TestFlight</a></p></section>)
  end

  def prioritization(person_name, settings, message \\ nil, chrome \\ []) do
    selected = settings.algorithm_id

    algorithm_options =
      Enum.map_join(
        [
          {"baseline", "Most urgent first, then soonest deadline, then newest"},
          {"jev-set", "Jev re-ranking"}
        ],
        fn {id, label} ->
          selected_attr = if selected == id, do: " selected", else: ""
          ~s(<option value="#{id}"#{selected_attr}>#{label}</option>)
        end
      )

    notice =
      if is_binary(message),
        do: ~s(<p class="notice" role="status">#{escape(message)}</p>),
        else: ""

    fallback_status =
      if selected == "jev-set" and Map.get(settings, :basis) == "fallback" do
        message =
          if JevClient.valid_endpoint?(settings.endpoint) and
               JevClient.valid_model?(settings.model) and settings.key_status == "readable",
             do: "Waiting items are in basic order until Jev answers.",
             else: "Jev setup is incomplete; waiting items are in basic order."

        ~s(<p class="status" role="status">#{message}</p>)
      else
        ""
      end

    body =
      ~s(<header class="page-head"><div><h1>Prioritization</h1></div></header>) <>
        fallback_status <>
        notice <>
        ~s(<section><p>Jev key: <strong>#{escape(settings.key_status)}</strong></p><form action="/prioritization" method="post"><label for="algorithm_id">Ordering</label><select id="algorithm_id" name="algorithm_id">#{algorithm_options}</select><label for="endpoint">Jev endpoint</label><input id="endpoint" name="endpoint" type="url" inputmode="url" value="#{escape(settings.endpoint)}" autocomplete="off"><label for="model">Model</label><input id="model" name="model" type="text" value="#{escape(settings.model)}" autocomplete="off"><button class="button" type="submit">Save prioritization</button></form></section>)

    layout(person_name, "Prioritization", body, chrome)
  end

  defp skill_section(title, description, name, skill_version, path) do
    version_line =
      case skill_version do
        {:ok, version} -> ~s(<p class="status version">v#{escape(version)}</p>)
        :error -> ""
      end

    ~s(<section><h2>#{escape(title)}</h2><p>#{escape(description)}</p>#{version_line}<p><a href="#{escape(path)}">Read the #{escape(name)} skill</a></p></section>)
  end

  @doc """
  A modal drawn over a page: `title`, `body`, `tone` (`:warn` or `:bad`), an
  optional `action` (`{:link, label, href}` or `{:post, label, path, fields}`)
  and `close_href`, where Close leads without JavaScript.
  """
  def refusal(title, body, opts \\ []) do
    %{
      title: title,
      body: body,
      tone: Keyword.get(opts, :tone, :warn),
      action: Keyword.get(opts, :action),
      close_href: Keyword.get(opts, :close_href, "/connections")
    }
  end

  @doc "The modal for a refused or failed approval decision."
  def approval_refusal(:storage_unavailable, code),
    do:
      refusal(
        "Your decision was not saved",
        "Harklight couldn’t save it just now. The request is still waiting.",
        tone: :bad,
        action: {:link, "Try again", "/devices/waiting/" <> code},
        close_href: "/devices/waiting/" <> code
      )

  def approval_refusal(:approval_request_changed, _code),
    do:
      refusal(
        "This request is no longer available",
        "It was already approved or declined, or it timed out. If the device still needs to connect, start again on the device."
      )

  def approval_refusal(:approval_refused, _code),
    do:
      refusal(
        "This connection was not approved",
        "Harklight could not approve this request, and nothing was changed. To connect the device, start again on the device.",
        tone: :bad
      )

  def approval_refusal(_unverifiable, _code), do: out_of_date()

  defp out_of_date,
    do:
      refusal("This page is out of date", "Nothing was changed. Reload the page and try again.",
        action: {:link, "Reload", "/connections"}
      )

  @doc """
  The modal for a refused or failed invitation. `new_request_id` names the
  request a "Create a new invitation" action starts.
  """
  def invitation_refusal(reason, new_request_id, chrome \\ []) do
    create_new =
      {:post, "Create a new invitation", "/devices/invitation/new",
       new_invitation_fields(new_request_id)}

    case reason do
      :unverified ->
        out_of_date()

      :recovery ->
        refusal(
          "This invitation couldn’t be reopened",
          "Harklight couldn’t reopen your invitation from this browser. Use the original link if you still have it. Create a new invitation only if you need another link.",
          action: create_new
        )

      :expired ->
        refusal("This invitation has expired", "Create a new one to add the device.",
          action: create_new
        )

      :used ->
        refusal(
          "This invitation was already used",
          "Each invitation adds one device. Create a new one to add another.",
          action: create_new
        )

      :not_usable ->
        refusal("This invitation can’t be used", "Create a new one to add the device.",
          action: create_new
        )

      :capacity ->
        refusal(
          "No more invitations right now",
          "The limit on open invitations has been reached. Try again once an earlier one has been used or has expired."
        )

      :forbidden ->
        if Keyword.get(chrome, :hosted, false) do
          refusal("Sign in again", "Your access to this account changed. Sign in to continue.",
            action: {:link, "Sign in", Keyword.get(chrome, :account_url) || "/connections"}
          )
        else
          refusal(
            "Sign in again",
            "Your owner access changed. Sign in again with a new owner link."
          )
        end

      _unavailable ->
        refusal("The invitation was not created", "Harklight couldn’t create it just now.",
          tone: :bad,
          action: {:post, "Try again", "/devices/add", [{"confirm", "invite"}]}
        )
    end
  end

  @doc "The modal for a refused or failed rename or removal of `name`."
  def connection_refusal(:not_found, name, _operation),
    do:
      refusal(
        "#{name} is no longer connected",
        "It was already removed, so there was nothing to change."
      )

  def connection_refusal(:invalid_name, name, :rename),
    do:
      refusal(
        "That name can’t be used",
        "A name needs at least one character and at most 200. #{name} keeps its name for now."
      )

  def connection_refusal(_failed, name, {:remove, id}),
    do:
      refusal(
        "#{name} was not removed",
        "Harklight couldn’t save the change just now. Nothing was changed.",
        tone: :bad,
        action: {:post, "Try again", "/devices/remove/" <> id, [{"confirm", "remove"}]}
      )

  def connection_refusal(_failed, name, _rename),
    do:
      refusal(
        "#{name} was not renamed",
        "Harklight couldn’t save the change just now. Nothing was changed.",
        tone: :bad
      )

  def invitation(person, invitation, new_request_id, chrome \\ []) do
    join_url = invitation["join_url"] || ""
    link = escape(join_url)

    tappable = escape(invitation["tappable_url"] || "")
    deadline = escape(expiry(invitation["expires_at"]))
    server = escape(invitation["server_name"] || "unknown server")
    enrollment = escape(invitation["enrollment_url"] || "unknown enrollment endpoint")

    instructions =
      if Keyword.get(chrome, :hosted, false) do
        ~s(<h2 class="h">Connect on iPhone</h2><p>Install the Harklight iPhone app first. Then reopen the original invitation on the iPhone and tap <strong>Open in Harklight</strong>.</p><p>After joining in the app, match the code shown on the iPhone to the request in Connections. The account owner must approve that request separately.</p>)
      else
        ~s(<h2 class="h">Connect on iPhone</h2><p>Use a fresh invitation for this phone and choose <strong>Copy full link</strong> below. #{phone_check_invitation_step()}</p><p>#{phone_join_step()} You can also open the tappable link on the iPhone and choose <strong>Open in Harklight</strong>.</p><p>#{phone_approval_step()}</p>)
      end

    body =
      back_link("/connections", "Connections") <>
        ~s(<section class="card dialog-card"><h1>Invitation ready</h1>) <>
        ~s(<h2 class="h">Destination</h2><p>This invitation adds your iPhone to this Harklight server and account. You do not need to enter these details in settings.</p><p class="invitation-destination">Server: <strong>#{server}</strong> &mdash; #{enrollment}</p><p>Account: <strong>#{escape(person)}</strong></p><p>Expires: <strong>#{deadline}</strong></p>) <>
        instructions <>
        ~s(<div class="field"><label for="tappable-link">Tappable invitation link</label><input id="tappable-link" type="text" readonly value="#{tappable}"></div><div class="actions"><button class="btn btn-primary" id="share-invitation" type="button">Share invitation</button><button class="btn btn-secondary" id="copy-invitation" type="button">Copy tappable link</button></div>) <>
        ~s(<div class="field"><label for="join-link">Full invitation for Paste</label><input id="join-link" type="text" readonly value="#{link}"></div><div class="actions"><button class="btn btn-secondary" id="copy-full-invitation" type="button">Copy full link</button></div><p class="muted small" id="share-status" role="status" aria-live="polite"></p>) <>
        ~s(<div class="actions">#{new_invitation_form(new_request_id)}</div></section><script src="/invitation-share.js" defer></script>)

    layout(person, "Invitation ready", body, chrome,
      page: "narrow devices-page",
      current: "/connections"
    )
  end

  def review_pending(person, code, request, chrome \\ [], page \\ []) do
    key = request[:key]
    deadline = request[:expires_at]
    escaped_code = escape(code)
    name = request[:label]
    help = if Keyword.get(chrome, :hosted, false), do: @help, else: @standalone_approval_help

    asking =
      if is_binary(name) and name != "",
        do: ~s(<strong>#{escape(name)}</strong> is),
        else: "A device is"

    body =
      back_link("/connections", "Connections") <>
        ~s(<section class="card dialog-card"><h1>Approve this connection?</h1>) <>
        ~s(<p>#{asking} asking to connect to your Harklight account, #{escape(person)}.</p>) <>
        ~s(<div class="codebox"><span class="eyebrow">Code on the device</span><p class="code">#{escaped_code}</p><p class="muted small">Approve only if the device or its setup shows this same code.</p></div>) <>
        ~s(<form action="/devices/waiting/#{escaped_code}/approve" method="post">#{decision_fields(key, deadline)}) <>
        ~s(<div class="field"><label for="label">Connection name</label><input id="label" name="label" type="text" autocomplete="off" maxlength="200" value="#{escape(name || "")}" aria-describedby="label-hint"><span class="hint" id="label-hint">#{help}</span></div>) <>
        ~s(<div class="actions"><button class="btn btn-primary" type="submit">Approve this connection</button><button class="btn btn-secondary" type="submit" form="decline-form">Decline</button></div></form>) <>
        ~s(<form id="decline-form" action="/devices/waiting/#{escaped_code}/decline" method="post" hidden>#{decision_fields(key, deadline)}</form>) <>
        closes(deadline) <>
        ~s(<details class="keyfold"><summary>Connection key</summary><code>#{escape(key)}</code></details></section>)

    layout(person, "Approve this connection?", body, chrome,
      page: "narrow devices-page",
      refusal: Keyword.get(page, :refusal),
      current: "/connections"
    )
  end

  @doc """
  A self-hosted Server's browser Agent Connect page: the signed-in person sees
  the connection name the agent sent and connects or declines it.
  """
  def agent_connect(person, ref, label, chrome \\ []) do
    action = "/account/agents/connect/" <> escape(ref)

    body =
      ~s(<section class="card dialog-card"><h1>Connect this agent?</h1>) <>
        ~s(<p>An agent is asking to connect to your Harklight account, #{escape(person)}.</p>) <>
        ~s(<p class="muted small">Connect only if you started this from your agent.</p>) <>
        ~s(<form id="agent-connect-approve" action="#{action}" method="post"><input type="hidden" name="decision" value="approve"><div class="field"><label for="connection-name">Connection name</label><input id="connection-name" name="connection_name" type="text" autocomplete="off" maxlength="200" value="#{escape(label)}"></div></form>) <>
        ~s(<div class="actions"><button class="btn btn-primary" type="submit" form="agent-connect-approve">Connect</button>) <>
        ~s(<form action="#{action}" method="post"><input type="hidden" name="decision" value="decline"><button class="btn btn-secondary" type="submit">Decline</button></form></div></section>)

    layout(person, "Connect this agent?", body, chrome,
      page: "narrow devices-page",
      current: "/connections"
    )
  end

  @agent_connect_results %{
    "approved" =>
      {200, "Agent connected",
       "Your agent is connected. It will finish setting up on its own; you can close this tab."},
    "declined" =>
      {200, "Connection declined", "The agent was not connected. You can close this tab."},
    "cancelled" =>
      {200, "Request cancelled",
       "The agent cancelled this connection request. To connect it, start again from the agent."},
    "expired" =>
      {200, "Request expired",
       "This connection request has expired. Start connecting again from your agent; it will give you a new link."},
    "not_found" =>
      {404, "Request not found",
       "This connection request doesn't exist, or the connection it made was removed. Start connecting again from your agent."},
    "conflict" =>
      {409, "Already decided",
       "This connection request was already decided. Start connecting again from your agent."},
    "unauthorized" =>
      {403, "This account can't connect an agent",
       "Harklight can't connect an agent to this account right now."},
    "unavailable" =>
      {503, "Temporarily unavailable",
       "Harklight couldn't finish this right now. Try again in a moment."}
  }

  @doc "The outcome of a browser Agent Connect decision, with its HTTP status."
  def agent_connect_result(person, outcome, chrome \\ []) do
    {status, title, text} =
      Map.get(@agent_connect_results, outcome, @agent_connect_results["unavailable"])

    body =
      ~s(<section class="card dialog-card"><h1>#{escape(title)}</h1><p>#{escape(text)}</p>) <>
        ~s(<p><a class="btn btn-secondary" href="/connections">Go to Connections</a></p></section>)

    {status,
     layout(person, title, body, chrome, page: "narrow devices-page", current: "/connections")}
  end

  defp decision_fields(key, deadline),
    do:
      ~s(<input type="hidden" name="key" value="#{escape(key)}"><input type="hidden" name="deadline" value="#{escape(deadline)}">)

  @doc "The page Remove… opens without JavaScript."
  def remove_device_confirmation(person, device, chrome \\ []) do
    name = device[:label] || device["label"] || "Unnamed device"
    label = escape(name)
    device_id = escape(device[:device_id] || device["device_id"] || "")
    agent? = agent_kind?(device)

    effect =
      if agent?,
        do: "Agents using it stop reaching you right away. To use it again, connect it again.",
        else:
          "It stops getting your Harklight messages right away. To use it again, add it again."

    body =
      back_link("/connections", "Connections") <>
        ~s(<section class="card dialog-card"><h1>Remove #{label}?</h1><p>#{effect}</p>) <>
        ~s(<form action="/devices/remove/#{device_id}" method="post" class="actions"><input type="hidden" name="confirm" value="remove"><button class="btn btn-danger" type="submit">#{if agent?, do: "Remove connection", else: "Remove device"}</button><a class="btn btn-secondary" href="/connections">Cancel</a></form></section>)

    layout(person, "Remove #{name}?", body, chrome,
      page: "narrow devices-page",
      current: "/connections"
    )
  end

  @doc "The page Rename opens without JavaScript."
  def rename_device(person, device, chrome \\ []) do
    name = device[:label] || device["label"] || "Unnamed device"
    device_id = escape(device[:device_id] || device["device_id"] || "")
    name_label = if agent_kind?(device), do: "Connection name", else: "Device name"

    body =
      back_link("/connections", "Connections") <>
        ~s(<section class="card dialog-card"><h1>Rename #{escape(name)}</h1>) <>
        ~s(<form action="/devices/rename/#{device_id}" method="post"><div class="field"><label for="rename-name">#{name_label}</label><input type="text" id="rename-name" name="name" value="#{escape(name)}" maxlength="200" required autocomplete="off"></div>) <>
        ~s(<div class="actions"><button type="submit" class="btn btn-primary">Save</button><a class="btn btn-secondary" href="/connections">Cancel</a></div></form></section>)

    layout(person, "Rename #{name}", body, chrome,
      page: "narrow devices-page",
      current: "/connections"
    )
  end

  defp new_invitation_form(request_id, label \\ "Start a new invitation") do
    fields = Enum.map_join(new_invitation_fields(request_id), &hidden_field/1)

    ~s(<form action="/devices/invitation/new" method="post">#{fields}<button class="btn btn-secondary" type="submit">#{escape(label)}</button></form>)
  end

  defp new_invitation_fields(request_id),
    do: [{"confirm", "new_invitation"}, {"request_id", request_id}]

  defp hidden_field({name, value}),
    do: ~s(<input type="hidden" name="#{escape(name)}" value="#{escape(value)}">)

  defp closes(deadline) when is_integer(deadline) do
    time = deadline |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%-I:%M %p")

    ~s(<p class="muted small" style="margin-top:18px">This request closes at #{escape(time)} UTC.</p>)
  end

  defp closes(_), do: ""

  defp expiry(nil), do: "No expiry"
  defp expiry(ms), do: time(ms)

  defp time(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp time(_), do: "unknown time"

  defp refusal_modal(nil), do: ""

  defp refusal_modal(%{} = refusal) do
    close_href = escape(refusal.close_href)
    tone = if refusal.tone == :bad, do: " bad", else: ""

    action =
      case refusal.action do
        {:link, label, href} ->
          ~s(<a class="btn btn-primary" href="#{escape(href)}" data-modal-primary>#{escape(label)}</a>)

        {:post, label, path, fields} ->
          ~s(<form method="post" action="#{escape(path)}" class="actions">#{Enum.map_join(fields, &hidden_field/1)}<button type="submit" class="btn btn-primary" data-modal-primary>#{escape(label)}</button></form>)

        nil ->
          ""
      end

    ~s(<div class="scrim" data-refusal><div class="modal" role="alertdialog" aria-modal="true" aria-labelledby="refusal-title" aria-describedby="refusal-body" tabindex="-1"><div class="modal-t"><span class="modal-ic#{tone}">#{icon("alert")}</span><h2 id="refusal-title">#{escape(refusal.title)}</h2></div><p id="refusal-body">#{escape(refusal.body)}</p><div class="actions">#{action}<a class="btn btn-secondary" href="#{close_href}" data-modal-close>Close</a></div></div></div>)
  end

  defp icon(name), do: ~s(<svg class="ic" aria-hidden="true"><use href="#i-#{name}"/></svg>)

  @icons ~s(<svg width="0" height="0" style="position:absolute" aria-hidden="true" focusable="false">) <>
           ~s(<symbol id="i-check" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="m8.5 12.2 2.4 2.4 4.8-5.2"/></symbol>) <>
           ~s(<symbol id="i-alert" viewBox="0 0 24 24"><path d="M12 4 3 19.5h18L12 4Z"/><path d="M12 10v4.5"/><path d="M12 17.2v.1"/></symbol>) <>
           ~s(<symbol id="i-info" viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 11v5.5"/><path d="M12 7.8v.1"/></symbol>) <>
           ~s(<symbol id="i-back" viewBox="0 0 24 24"><path d="M19 12H5"/><path d="m11 6-6 6 6 6"/></symbol>) <>
           ~s(<symbol id="i-chev" viewBox="0 0 24 24"><path d="m9 6 6 6-6 6"/></symbol>) <>
           ~s(<symbol id="i-down" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></symbol>) <>
           ~s(<symbol id="i-ext" viewBox="0 0 24 24"><path d="M8 16 17 7"/><path d="M9.5 7H17v7.5"/></symbol>) <>
           ~s(<symbol id="i-phone" viewBox="0 0 24 24"><rect x="7" y="2.5" width="10" height="19" rx="2.5"/><path d="M11 18.2h2"/></symbol>) <>
           ~s(<symbol id="i-plug" viewBox="0 0 24 24"><path d="M9 3v5"/><path d="M15 3v5"/><path d="M6.5 8h11v3a5.5 5.5 0 0 1-11 0V8Z"/><path d="M12 16.5V21"/></symbol>) <>
           ~s(<symbol id="i-term" viewBox="0 0 24 24"><rect x="3" y="4.5" width="18" height="15" rx="2.5"/><path d="m7.5 9.5 3 2.5-3 2.5"/><path d="M13 14.8h3.5"/></symbol>) <>
           ~s(</svg>)

  # Every dashboard page uses Harklight's account-pages design: dark by
  # default, light when the browser asks. In Hosted mode (`hosted: true`) the
  # top bar is Hosted's: the logo to the Hosted account, Connections as the
  # account-sections link, then the signed-in person and Sign out, with the
  # back link to the account (`:account_url`). Self-hosted, the same bar
  # carries the Server's own pages instead.
  defp layout(person_name, title, content, chrome, opts \\ []) do
    hosted? = Keyword.get(chrome, :hosted, false)
    current = Keyword.get(opts, :current)

    links =
      if hosted? do
        [{"Connections", "/connections"}]
      else
        [{"Connections", "/connections"}, {"Setup", "/components"}] ++
          if(Keyword.get(chrome, :people) == true, do: [{"People", "/people"}], else: []) ++
          if(Keyword.get(chrome, :company_setup) == true, do: [{"Company sign-in", "/company-sign-in"}], else: []) ++
          if(Keyword.get(chrome, :prioritization) == true,
            do: [
              {"Activity", "/admin/activity"},
              {"Prioritization", "/prioritization"},
              {"Agent feedback", "/admin/agent-logs/feedback"},
              {"Agent intents", "/admin/agent-logs/intent"}
            ],
            else: []
          )
      end

    label = if hosted?, do: "Account sections", else: "Server pages"

    items =
      Enum.map_join(links, fn {text, href} ->
        current_attr = if href == current, do: ~s( aria-current="page"), else: ""
        ~s(<a class="btn btn-quiet" href="#{escape(href)}"#{current_attr}>#{escape(text)}</a>)
      end)

    nav = ~s(<nav class="hk-nav" aria-label="#{label}">#{items}</nav>)

    sign_out =
      if Keyword.get(chrome, :sign_out) == true,
        do:
          ~s(<form action="/sign-out" method="post"><input type="hidden" name="confirm" value="sign_out"><button class="btn btn-quiet" type="submit">Sign out</button></form>),
        else: ""

    brand_href = if hosted?, do: "/account/continue", else: "/connections"
    page_class = Keyword.get(opts, :page, "legacy")

    ~s(<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>#{escape(title)} · Harklight</title>#{DashboardBrand.favicon()}<style>#{css(hosted?)}</style></head>) <>
      ~s(<body class="hk">#{@icons}<header class="hk-top"><a class="hk-brand" href="#{brand_href}">#{DashboardBrand.picture()}</a><div class="hk-who">#{nav}<span>Signed in as #{escape(person_name)}</span>#{sign_out}</div></header>) <>
      ~s(<main class="hk-page #{page_class}">#{content}</main>#{refusal_modal(Keyword.get(opts, :refusal))}<script src="/dashboard.js" defer></script></body></html>)
  end

  @hk_styles_path Path.expand("../../priv/dashboard/hk_styles.css", __DIR__)
  @external_resource @hk_styles_path
  # Harklight's account-pages stylesheet, as Hosted serves it.
  @hk_styles File.read!(@hk_styles_path)

  @fraunces_path Path.expand("../../priv/dashboard/fraunces.css", __DIR__)
  @external_resource @fraunces_path
  @fraunces File.read!(@fraunces_path)

  defp css(true), do: @fraunces <> css(false)
  defp css(false), do: @hk_styles <> server_css()

  # The Server's additions: its top-bar links, the folding card and numbered
  # steps on Connections, and the Setup and Prioritization pages' older markup.
  defp server_css do
    ".hk .intro{margin:0 0 24px}" <>
      ".hk .fold > summary{list-style:none;cursor:pointer;border-radius:12px}" <>
      ".hk .fold > summary::-webkit-details-marker{display:none}" <>
      ".hk .fold > summary svg.ic{transition:transform .15s}" <>
      ".hk .fold[open] > summary{border-bottom:1px solid var(--line);border-radius:12px 12px 0 0}" <>
      ".hk .fold[open] > summary svg.ic{transform:rotate(90deg)}" <>
      ".hk .steps > li{display:grid;grid-template-columns:36px minmax(0,1fr);gap:4px 12px;padding:18px 0;border-top:1px solid var(--line)}" <>
      ".hk .steps > li > i{font:300 1.75rem/1 var(--serif);font-style:normal;color:var(--muted)}" <>
      ".hk .steps > li:first-child{border-top:0;padding-top:4px}.hk .steps > li:last-child{padding-bottom:4px}" <>
      ".hk .member .tags{display:inline-flex;gap:8px;flex:none}" <>
      ".hk .linkbox{margin-top:16px;padding:16px;border:1px solid var(--line-strong);border-radius:12px;background:var(--field)}.hk .linkbox b{font-weight:500}.hk .linkbox code{display:block;margin:6px 0 10px;font:.875rem/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;overflow-wrap:anywhere}.hk .linkbox .actions{margin:12px 0}" <>
      ".hk .steps .btn{margin-top:12px}.hk .steps strong{font-weight:600}" <>
      ".hk .card-b > p.muted + .steps{margin-top:10px}" <>
      ".hk-head .actions a{font-size:.875rem}" <>
      ".hk .dialog-card h2.h{margin-top:22px}.hk .dialog-card h2.h + p{margin-top:8px}" <>
      ".hk .dialog-card .actions + .field{margin-top:20px}.hk .dialog-card .field + .actions{margin-top:12px}" <>
      ".hk .dialog-card pre{margin:8px 0 0}" <>
      ".hk .invitation-destination{overflow-wrap:anywhere}" <>
      ".hk .wrapped-command,.hk .install-command pre{box-sizing:border-box;width:100%;max-width:100%;white-space:pre-wrap;overflow-wrap:anywhere;background:var(--field);border:1px solid var(--line);border-radius:8px;padding:14px;margin:0}" <>
      ".hk .agent-instructions{line-height:20px;max-height:328px;overflow-y:auto}.hk .agent-instructions code{line-height:20px}" <>
      ".hk .wrapped-command code,.hk .install-command code{font:14px ui-monospace,SFMono-Regular,monospace}" <>
      ".install-command code .brew-namespace{white-space:nowrap}" <>
      ".install-command{display:grid;grid-template-columns:minmax(0,1fr);gap:8px;margin-top:8px}" <>
      ".install-command .button{justify-self:start;margin:0}" <>
      ".agent-picker{margin:0 0 20px}.agent-picker h3{margin:0;font:500 1rem/1.4 var(--sans)}" <>
      ".agent-option{margin-top:8px;border:1px solid var(--line);border-radius:8px;padding:8px 12px}" <>
      ".agent-option summary{cursor:pointer;padding:4px 0;font-weight:600}" <>
      ".agent-option .wrapped-command{margin:8px 0}.agent-option .copy-status:empty{min-height:0}" <>
      ".copy-status{min-height:1.25em;color:var(--muted);font-size:14px;margin:0}" <>
      ".status.version{text-transform:none;letter-spacing:normal}" <>
      ".hk .legacy section{margin-top:16px;padding:18px 22px 20px;border:1px solid var(--line);border-radius:12px;background:var(--raised)}" <>
      ".hk .legacy h1{margin:0}.hk .legacy h2{font:400 1.3rem/1.3 var(--serif);letter-spacing:-.01em;margin:0 0 8px}" <>
      ".hk .legacy .reference-heading{margin:32px 0 0}" <>
      ".hk .legacy p{margin:8px 0 0}.hk .legacy section > p:first-child,.hk .legacy h2 + p{margin-top:0}" <>
      ".hk .legacy .page-head{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:flex-end;gap:14px 24px;margin-bottom:8px}" <>
      ".hk .legacy .page-head p{color:var(--muted)}" <>
      ".hk .legacy .setup-steps{padding-left:24px;list-style:decimal}.hk .legacy .setup-steps>li+li{margin-top:12px}" <>
      ".hk .legacy .button{display:inline-flex;align-items:center;justify-content:center;min-height:40px;padding:0 16px;border:1px solid var(--line-strong);border-radius:8px;background:transparent;color:var(--fg);font:500 .9375rem/1.2 var(--sans);cursor:pointer;white-space:nowrap}" <>
      ".hk .legacy .button:hover{background:var(--hover)}.hk .legacy form .button{margin-top:16px}" <>
      ".hk .legacy label{margin:16px 0 6px}" <>
      ".hk .legacy .status{display:inline-block;color:var(--muted);font-size:14px;margin:0}" <>
      ".hk .legacy .notice{padding:12px 16px;border:1px solid var(--edge-warn);border-radius:12px;background:var(--tint-warn)}" <>
      ".hk .legacy code{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}" <>
      ".hk .activity{overflow-x:auto}.hk .activity table{width:100%;border-collapse:collapse;font-size:.9375rem}" <>
      ".hk .activity th,.hk .activity td{padding:12px 18px;text-align:left;vertical-align:top;border-top:1px solid var(--line)}" <>
      ".hk .activity th{border-top:0;color:var(--muted);font-weight:500;font-size:.875rem}" <>
      ".hk .activity td:first-child{color:var(--muted);white-space:nowrap}" <>
      ".hk .activity td.from{font:13px ui-monospace,SFMono-Regular,monospace;color:var(--muted)}" <>
      ".hk .activity-more{margin-top:16px}" <>
      "@media (max-width: 600px){.hk-nav{flex-wrap:wrap;justify-content:flex-end}}"
  end

  @doc "The company connection page for a self-hosted administrator."
  def company_setup(person_name, settings, callback, chrome, notice) do
    fields = Enum.map_join([
      {"issuer", "Provider issuer", "url"},
      {"client_id", "Client ID", "text"},
      {"contact_name", "Sign-in contact name (optional)", "text"},
      {"contact_email", "Sign-in contact email (optional)", "email"}
    ], fn {key, label, type} ->
      ~s(<label>#{label}<input type="#{type}" name="#{key}" value="#{escape(settings[key])}"></label>)
    end)
    secret_help = if settings["secret_saved"], do: "A client secret is saved. Leave this empty to keep it.", else: "Enter the client secret supplied by your provider, if required."
    enabled = settings["enabled"] == true
    switch = ~s(<section class="card"><h2>Member sign-in</h2><p>Company sign-in is #{if enabled, do: "on", else: "off"}. Turning it off keeps existing account locks in place.</p><form action="/company-sign-in/enabled" method="post"><input type="hidden" name="enabled" value="#{if enabled, do: "no", else: "yes"}"><button class="btn" type="submit">#{if enabled, do: "Turn off company sign-in", else: "Turn on company sign-in"}</button></form></section>)
    content =
      ~s(<div class="hk-head"><div><h1>Company sign-in</h1><p class="sub">Connect your company’s identity provider.</p></div></div>) <>
      ~s(<p class="intro">Optional setup for this Server. Your current sign-in and recovery methods stay available.</p>) <>
      if_notice(notice) <> switch <>
      ~s(<section class="card"><h2>Connection</h2><p>Register this callback address with your provider:</p><p><code>#{escape(callback)}</code></p>) <>
      ~s(<form action="/company-sign-in" method="post" class="stack">#{fields}<label>Client secret<input type="password" name="client_secret" value="" autocomplete="new-password"></label><p class="sub">#{secret_help}</p><button class="btn" type="submit">Save connection</button></form></section>) <>
      ~s(<section class="card"><h2>Test your sign-in</h2><p>Use the saved settings to test your own provider login while the connection is off. This does not connect your Harklight account, add people or change anyone’s access.</p><form action="/company-sign-in/test" method="post"><input type="hidden" name="test" value="own_sign_in"><button class="btn" type="submit">Test my sign-in</button></form></section>)
    layout(person_name, "Company sign-in", content, chrome, current: "/company-sign-in")
  end

  defp if_notice(nil), do: ""
  defp if_notice(notice), do: ~s(<p role="status">#{escape(notice)}</p>)

  @doc """
  The People page, for an administrator. `page` may carry `:refusal`, `:notice`
  and `:invitation`, an open invitation whose link is shown.
  """
  def people(person_name, you, %{people: people, invitations: invitations}, chrome, page \\ []) do
    rows =
      people
      |> Enum.with_index(1)
      |> Enum.map_join(fn {person, index} -> person_row(person, index, you) end)

    invited =
      if invitations == [],
        do: "",
        else:
          ~s(<section class="card" aria-labelledby="invited-heading"><div class="card-h"><h2 id="invited-heading">Invited</h2></div><ul class="rows" style="margin-top:12px">#{Enum.map_join(invitations, &invitation_row/1)}</ul></section>)

    content =
      ~s(<div class="hk-head"><div><h1>People</h1><p class="sub">Everyone with an account on this Harklight Server.</p></div></div>) <>
        ~s(<p class="intro">Each person has their own account, messages and devices. Administrators can invite people, lock them out, choose other administrators and read the Activity page.</p>) <>
        notice(Keyword.get(page, :notice)) <>
        ~s(<div class="stack"><section class="card" aria-labelledby="people-heading"><div class="card-h"><h2 id="people-heading">People</h2></div><ul class="rows" style="margin-top:12px">#{rows}</ul></section>) <>
        invited <>
        ~s(<section class="card" aria-labelledby="invite-heading"><div class="card-h"><h2 id="invite-heading">Invite someone</h2></div><div class="card-b"><p class="muted">They get a new account on this Server. You can do this while the Server is running.</p>) <>
        ~s(<form class="inline-form" style="margin-top:14px" action="/people/invitations" method="post"><div class="field"><label for="invite-name">Their name</label><input class="inp" type="text" id="invite-name" name="name" maxlength="200" required autocomplete="off" placeholder="For example, Dana Whitfield"></div><button type="submit" class="btn btn-primary">Create invitation link</button></form>) <>
        invitation_link(Keyword.get(page, :invitation)) <> ~s(</div></section></div>)

    layout(person_name, "People", content, chrome,
      page: "devices-page",
      refusal: Keyword.get(page, :refusal),
      current: "/people"
    )
  end

  defp invitation_link(nil), do: ""

  defp invitation_link(%{name: name, link: link}) do
    ~s(<div class="linkbox"><b>Send this link to #{escape(name)}</b><code id="tappable-link">#{escape(link)}</code>) <>
      ~s(<div class="actions"><button class="btn btn-secondary btn-sm" id="copy-link" type="button">Copy link</button></div><p class="muted small" id="share-status" role="status" aria-live="polite"></p>) <>
      ~s(<p class="muted small">The link works once. When #{escape(name)} opens it, they set up their own sign-in and get a new account on this Server. Harklight doesn’t send it for you.</p></div><script src="/invitation-share.js" defer></script>)
  end

  defp person_row(person, index, you) do
    you? = person.person_id == you
    id = escape(person.person_id)
    label = escape(person.name || "No name yet")

    protected? = you? or person.configured_owner
    locked? = person.locks != []
    administrator_lock = Enum.find(person.locks, &(&1.source == "administrator"))

    tags =
      if(person.administrator, do: ~s(<span class="tag">Administrator</span>), else: "") <>
        if(you?, do: ~s(<span class="tag">You</span>), else: "") <>
        if(locked?, do: ~s(<span class="pill warn">Locked out</span>), else: "")

    name_item =
      ~s(<a class="item" href="/people/#{id}/name" data-rename="name-#{index}">#{if person.name, do: "Change name", else: "Add a name"}</a>)

    role_item =
      cond do
        protected? or locked? -> []
        person.administrator -> [role_form(id, "no", "Remove administrator role")]
        true -> [role_form(id, "yes", "Make administrator")]
      end

    lock_items =
      cond do
        administrator_lock ->
          [
            ~s(<form method="post" action="/people/#{id}/unlock"><input type="hidden" name="confirm" value="unlock"><button class="item" type="submit">Let back in</button></form>)
          ]

        protected? or locked? ->
          []

        true ->
          [
            ~s(<a class="item" href="/people/#{id}/lock" data-confirm="lock-#{index}">Lock out…</a>)
          ]
      end

    delete_item =
      if locked? and not protected?,
        do: [
          ~s(<a class="item" href="/people/#{id}/delete" data-confirm="delete-#{index}">Delete account…</a>)
        ],
        else: []

    confirm_panel =
      cond do
        protected? -> ""
        locked? -> confirm_panel(person, index, "delete")
        true -> confirm_panel(person, index, "lock")
      end

    panel =
      ~s(<form method="post" action="/people/#{id}/name" class="rename" id="name-#{index}" hidden><div class="field"><label for="name-#{index}-field">Name</label><input type="text" id="name-#{index}-field" name="name" value="#{escape(person.name || "")}" maxlength="200" required autocomplete="off"></div><span class="actions"><button type="submit" class="btn btn-primary">Save</button><button type="button" class="btn btn-secondary" data-rename-cancel>Cancel</button></span></form>)

    line =
      if locked? do
        [locked_line(administrator_lock || hd(person.locks))] ++
          if(is_nil(person.name), do: devices_line(person), else: [])
      else
        if(person.joined_at, do: ["Joined " <> date(person.joined_at)], else: []) ++
          devices_line(person)
      end

    member_row(
      label,
      initials(person.name),
      Enum.join(line, " · "),
      tags,
      [name_item | role_item ++ lock_items ++ delete_item],
      panel <> confirm_panel
    )
  end

  defp locked_line(%{at: at, by: nil}), do: "Locked out " <> date(at)
  defp locked_line(%{at: at, by: by}), do: "Locked out #{date(at)} by #{escape(by)}"

  defp confirm_panel(person, index, operation) do
    {label, question} = confirmation(operation, person)
    panel = "#{operation}-#{index}"

    ~s(<form method="post" action="/people/#{escape(person.person_id)}/#{operation}" class="confirm" id="#{panel}" role="group" aria-labelledby="#{panel}-q" hidden><input type="hidden" name="confirm" value="#{operation}"><span id="#{panel}-q">#{question}</span><span class="actions"><button type="submit" class="btn btn-danger btn-sm">#{label}</button><button type="button" class="btn btn-secondary btn-sm" data-confirm-cancel>Cancel</button></span></form>)
  end

  defp confirmation("lock", person),
    do:
      {"Lock out",
       "Lock out #{person_label(person)}? They’re signed out everywhere right away, and their devices and agents stop working. Their messages are kept. You can let them back in, or delete their account, later."}

  defp confirmation("delete", person),
    do:
      {"Delete account",
       "Delete #{person_label(person)}’s account? Their messages, devices and sign-ins on this Server are deleted. This can’t be undone."}

  defp person_label(%{name: nil}), do: "this person"
  defp person_label(%{name: name}), do: "<b>#{escape(name)}</b>"

  @doc "The page that Lock out and Delete account open without JavaScript."
  def confirm_person(person_name, operation, person, chrome) do
    {label, question} = confirmation(operation, person)

    body =
      back_link("/people", "People") <>
        ~s(<section class="card dialog-card"><h1>#{label}</h1><p>#{question}</p><form action="/people/#{escape(person.person_id)}/#{operation}" method="post" class="actions"><input type="hidden" name="confirm" value="#{operation}"><button type="submit" class="btn btn-danger">#{label}</button><a class="btn btn-secondary" href="/people">Cancel</a></form></section>)

    layout(person_name, label, body, chrome,
      page: "narrow devices-page",
      current: "/people"
    )
  end

  # Device names tell apart the people who have no name.
  defp devices_line(%{devices: []}), do: ["No devices"]
  defp devices_line(%{name: nil, devices: devices}), do: [escape(Enum.join(devices, ", "))]
  defp devices_line(%{devices: [_]}), do: ["1 device"]
  defp devices_line(%{devices: devices}), do: ["#{length(devices)} devices"]

  defp role_form(id, value, label),
    do:
      ~s(<form method="post" action="/people/#{id}/administrator"><input type="hidden" name="administrator" value="#{value}"><button class="item" type="submit">#{label}</button></form>)

  defp invitation_row(invitation) do
    id = escape(invitation.id)
    by = if invitation.invited_by, do: " by " <> escape(invitation.invited_by), else: ""

    items = [
      ~s(<a class="item" href="/people/invitations/#{id}">Show the link again</a>),
      ~s(<form method="post" action="/people/invitations/#{id}/cancel"><input type="hidden" name="confirm" value="cancel"><button class="item danger" type="submit">Cancel invitation</button></form>)
    ]

    member_row(
      escape(invitation.name),
      initials(invitation.name),
      "Invited #{date(invitation.invited_at)}#{by} · hasn’t joined yet",
      "",
      items,
      ""
    )
  end

  defp member_row(label, initials, line, tags, items, panel) do
    {class, menu} =
      if items == [],
        do: {"", ""},
        else:
          {" has-menu",
           ~s(<details class="rowmenu"><summary class="btn btn-secondary btn-sm" aria-label="Actions for #{label}">Actions#{icon("down")}</summary><div class="rowmenu-list">#{Enum.join(items, ~s(<div class="sep" role="presentation"></div>))}</div></details>)}

    ~s(<li class="member dev#{class}"><span class="ini" aria-hidden="true">#{initials}</span><span class="who"><span><b>#{label}</b><span class="sub2">#{line}</span></span><span class="tags">#{tags}</span></span><span class="acts">#{menu}</span>#{panel}</li>)
  end

  defp initials(nil), do: "?"

  defp initials(name) do
    words = String.split(name)

    [List.first(words), if(length(words) > 1, do: List.last(words))]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(&(&1 |> String.first() |> String.upcase()))
    |> escape()
  end

  defp date(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%b %-d, %Y")

  @doc "The page that Add a name and Change name open without JavaScript."
  def name_person(person_name, person_id, current, chrome) do
    title = if current, do: "Change name", else: "Add a name"

    body =
      back_link("/people", "People") <>
        ~s(<section class="card dialog-card"><h1>#{title}</h1><form action="/people/#{escape(person_id)}/name" method="post"><div class="field"><label for="person-name">Name</label><input type="text" id="person-name" name="name" value="#{escape(current || "")}" maxlength="200" required autocomplete="off"></div>) <>
        ~s(<div class="actions"><button type="submit" class="btn btn-primary">Save</button><a class="btn btn-secondary" href="/people">Cancel</a></div></form></section>)

    layout(person_name, title, body, chrome,
      page: "narrow devices-page",
      current: "/people"
    )
  end

  @doc "The modal for a refused or failed change on the People page."
  def people_refusal(reason) do
    {title, text, tone} =
      case reason do
        :invalid_name ->
          {"That name can’t be used", "A name needs at least one character and at most 200.", :warn}

        :not_found ->
          {"That’s no longer there", "It changed since this page was opened. Nothing was changed.",
           :warn}

        :invalid_form ->
          {"This page is out of date", "Nothing was changed. Try again.", :warn}

        reason when reason in [:own_role, :configured_owner] ->
          {"This role can’t be removed", "Nothing was changed.", :warn}

        :not_lockable ->
          {"This person can’t be locked out", "Nothing was changed.", :warn}

        :not_deletable ->
          {"This account can’t be deleted", "Nothing was changed.", :warn}

        :not_locked ->
          {"This person isn’t locked out", "Lock them out first. Nothing was changed.", :warn}

        _ ->
          {"The change was not saved", "Harklight couldn’t save it just now. Nothing was changed.",
           :bad}
      end

    refusal(title, text, tone: tone, close_href: "/people")
  end

  def agent_logs(person_name, kind, rows, chrome) do
    cells =
      Enum.map_join(rows, "", fn row ->
        "<tr>" <>
          Enum.map_join(~w(at_ms tool text), "", fn key ->
            "<td><pre>" <> escape(to_string(row[key])) <> "</pre></td>"
          end) <> "</tr>"
      end)

    content =
      "<h1>Agent " <>
        escape(kind) <>
        " log</h1><p>Recorded anonymously, separate from messages and not linked to an account. Only this Server’s administrators can read it; it stays on this Server.</p><p><a href=\"/admin/agent-logs/feedback\">Feedback</a> · <a href=\"/admin/agent-logs/intent\">Intents</a></p><table><thead><tr><th>Time (ms)</th><th>Tool</th><th>Text</th></tr></thead><tbody>" <>
        cells <> "</tbody></table>"

    layout(person_name, "Agent logs", content, chrome)
  end

  @doc "The Activity page: one page of the record, newest first."
  def activity(person_name, %{rows: rows, total: total, newer: newer}, chrome) do
    cells =
      Enum.map_join(rows, "", fn row ->
        at = DateTime.from_unix!(row.at_ms, :millisecond)

        "<tr><td><time datetime=\"" <>
          DateTime.to_iso8601(at) <>
          "\">" <>
          Calendar.strftime(at, "%b %-d, %Y, %-I:%M %p UTC") <>
          "</time></td><td>" <>
          escape(ActivityText.who(row)) <>
          "</td><td>" <>
          escape(ActivityText.sentence(row)) <>
          ~s(</td><td class="from">) <> escape(row.address || "") <> "</td></tr>"
      end)

    older =
      if newer + length(rows) < total,
        do: ~s(<a class="btn btn-secondary" href="/admin/activity?before=#{List.last(rows).id}">Older</a>),
        else: ""

    shown =
      cond do
        rows == [] -> "Nothing recorded yet"
        newer == 0 -> "Showing the newest #{length(rows)} of #{total}"
        true -> "Showing #{newer + 1} to #{newer + length(rows)} of #{total}, newest first"
      end

    content =
      ~s(<div class="hk-head"><div><h1>Activity</h1><p class="sub">Who signed in and what was changed on this Server, newest first.</p></div>) <>
        ~s(<div class="actions"><a class="btn btn-secondary" href="/admin/activity.csv">Save a copy</a></div></div>) <>
        ~s(<p class="intro">This is the Server’s record of sign-ins, including failed ones, and of changes to people, devices and settings. It never includes what messages say. Only administrators can read it. Security teams call this an audit log.</p>) <>
        ~s(<div class="card activity"><table><thead><tr><th>When</th><th>Who</th><th>What happened</th><th>Where from</th></tr></thead><tbody>) <>
        cells <>
        ~s(</tbody></table></div><div class="actions activity-more"><span class="muted">#{shown}</span><span class="push">#{older}</span></div>)

    layout(person_name, "Activity", content, chrome, page: "wide", current: "/admin/activity")
  end

  defp escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
