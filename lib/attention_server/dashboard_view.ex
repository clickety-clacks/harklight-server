defmodule AttentionServer.DashboardView do
  alias AttentionServer.{DashboardBrand, JevClient}

  @moduledoc """
  Render the person-scoped device page for an already authenticated browser session.

  The caller supplies only records the signed-in person may inspect. This module
  does not decide account access or infer presence from enrollment.
  """

  @agent_namespace "clickety-clacks"
  @agent_install_command "brew install #{@agent_namespace}/tap/harklight-agent"
  @agent_releases_url "https://github.com/clickety-clacks/harklight-agent/releases/latest"
  @agent_sender_prefix "app:agent/"
  @coding_skill_url "/agent-skills/harklight/SKILL.md"
  @hosted_guide_url "/agent-skills/harklight-agent-saas/SKILL.md"
  @shared_core_url "/agent-skills/core.md"

  def hosted_agent_setup(agent_only?, new_request?, coding_version, hosted_version) do
    %{
      "install_command" => @agent_install_command,
      "releases_url" => @agent_releases_url,
      "devices_url" => "/devices",
      "invitation_label" => invitation_label(agent_only?, new_request?),
      "sender_prefix" => @agent_sender_prefix,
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

  defp invitation_label(true, _new_request?), do: "Create Agent invitation"
  defp invitation_label(false, true), do: "Create a new invitation"
  defp invitation_label(false, false), do: "Create invitation"

  @spec devices(String.t(), list(map()), list(map()), String.t() | nil, keyword()) :: String.t()
  def devices(person_name, devices, waiting, new_request_id \\ nil, chrome \\ [])
      when is_list(devices) and is_list(waiting) do
    rows =
      devices
      |> Enum.map(&device_row/1)
      |> Enum.join()

    pending =
      waiting
      |> Enum.map(&waiting_row/1)
      |> Enum.join()

    body =
      if devices == [] and waiting == [] do
        ~s(<section class="empty"><h2>No devices yet</h2></section>)
      else
        ~s(<section><h2>Waiting for approval</h2><ul class="waiting">#{pending}</ul></section>) <>
          ~s(<section><h2>Devices</h2><table><thead><tr><th>Device</th><th>Person</th><th>Status</th><th>Connection</th><th>Action</th></tr></thead><tbody>#{rows}</tbody></table><p class="note">Enrolled means the device's key was approved. It does not say whether the device is reachable. Connection is unknown until the server has a supported presence reading.</p></section>)
      end

    agent_only? = Keyword.get(chrome, :agent_enrollment_only, false)
    invitation_label = invitation_label(agent_only?, false)

    invitation_action =
      if is_binary(new_request_id) do
        new_invitation_form(new_request_id, invitation_label(agent_only?, true))
      else
        invitation_form(invitation_label)
      end

    connection_steps = device_connection_steps(chrome, agent_only?, invitation_action)

    sign_in_action =
      if Keyword.get(chrome, :local_sign_in_code, false) do
        ~s(<form action="/devices/sign-in-code" method="post"><input type="hidden" name="confirm" value="create_code"><button class="button" type="submit">Create one-time code</button></form><p><a href="/devices/passkey">Set up a passkey</a></p>)
      else
        ""
      end

    layout(
      person_name,
      "Devices",
      ~s(<header class="page-head"><div><h1>Devices</h1><p>Your devices approved to receive Harklight messages.</p></div>#{sign_in_action}</header>) <>
        connection_steps <> body,
      chrome
    )
  end

  defp device_connection_steps(chrome, true, invitation_action) do
    hosted_phone_section(chrome) <>
      """
      <section>
        <h2>Connect an agent</h2>
        <ol class="setup-steps">
          <li>Follow <a href="/components">Agent Install</a> on the computer where your agent runs.</li>
          <li>Create an invitation for the agent. On <strong>Invitation ready</strong>,
            copy the setup command and run it on that computer.#{invitation_action}</li>
          <li>Return to Devices and choose <strong>Review exact request</strong>.
            Match the code shown by setup, set the sender IDs, then approve the agent.</li>
          <li>Check that the agent appears here as <strong>Enrolled</strong>. Answer
            <strong>Harklight is connected</strong> in your Harklight client and check
            that setup prints <strong>Connected.</strong></li>
        </ol>
      </section>
      """
  end

  defp device_connection_steps(chrome, false, invitation_action) do
    if Keyword.get(chrome, :hosted, false) do
      hosted_phone_section(chrome) <>
        """
        <section>
          <details>
            <summary>Add a device without signing in</summary>
            #{invitation_steps("Install the Harklight app on the device you want to add.", invitation_action)}
          </details>
        </section>
        """
    else
      """
      <section>
        <h2>Connect a device</h2>
        <p>Use these steps to add a device to the account you’re using now.
          For a coding agent, see <a href="/components">Agent Install</a>.</p>
        #{invitation_steps("Install the Harklight app on the device you want to add. Your server administrator can tell you where to get it.", invitation_action)}
      </section>
      """
    end
  end

  # Hosted accounts sign in directly in the iPhone app.
  defp hosted_phone_section(chrome) do
    if Keyword.get(chrome, :hosted, false) do
      install =
        case Keyword.get(chrome, :testflight_url) do
          url when is_binary(url) ->
            ~s(<a href="#{escape(url)}">Install the Harklight iPhone app with TestFlight</a>)

          _ ->
            "Install the Harklight iPhone app"
        end

      """
      <section>
        <h2>Add your iPhone</h2>
        <p>#{install}, then sign in with your Harklight account.</p>
        <p>Already have the app? Use the one-tap setup link in <a href="/account/setup#phone">Setup</a>.</p>
        <p>The iPhone app is optional. If you prefer the web, you don’t need it: Harklight works in <a href="/app/">Harklight Web</a>.</p>
      </section>
      """
    else
      ""
    end
  end

  defp invitation_steps(install, invitation_action) do
    """
    <ol class="setup-steps">
      <li>#{install}</li>
      <li>Create an invitation and open the original link on the device you’re adding.
        Choose <strong>Open in Harklight</strong>, check the server and account shown
        in the app, then join.#{invitation_action}</li>
      <li>Return to Devices and choose <strong>Review exact request</strong>.
        Match the code shown in the app before approving the connection request.</li>
      <li>Check that the new device appears here as <strong>Enrolled</strong>.
        Ask a connected agent to send your account a Harklight message and open it
        on the new device to confirm it can receive messages.</li>
    </ol>
    """
  end

  def one_time_code(person_name, code, chrome) do
    layout(
      person_name,
      "One-time code",
      ~s(<h1>One-time code</h1><p>Use this code within ten minutes.</p><p><code>#{escape(code)}</code></p><p><a href="/devices">Back to Devices</a></p>),
      chrome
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
      if hosted? or Keyword.get(chrome, :invitations_configured) do
        invitation_action =
          if Keyword.get(chrome, :agent_enrollment_only, false),
            do: "<strong>Create Agent invitation</strong>",
            else: "<strong>Create invitation</strong> or <strong>Create a new invitation</strong>"

        """
        <li>In <a href="/devices">Devices</a>, choose #{invitation_action}.
          On <strong>Invitation ready</strong>, choose <strong>Copy setup command</strong>.
          Run the command on the computer running the agent.</li>
        <li>Return to <a href="/devices">Devices</a> and open <strong>Review exact request</strong>.
          Match the code in the browser to the one printed by setup, enter <code>#{@agent_sender_prefix}</code>
          in <strong>Sender IDs</strong> and approve the request.</li>
        <li>Keep setup running and answer <strong>Harklight is connected</strong> in your
          Harklight client. The terminal prints your answer and <strong>Connected.</strong></li>
        """
      else
        """
        <li>Ask your Server owner for a private invitation file. The
          <a href="https://github.com/clickety-clacks/harklight-server/blob/main/SELF_HOST.md#connect-claude-code-or-codex">self-hosted guide</a>
          explains how the owner can create and approve an invitation with the owner CLI.
          Run <code>harklight-agent setup FILE</code> with the invitation file on the agent’s computer.</li>
        <li>Give the approval code printed by setup to the Server owner. Once they approve
          it with sender access, answer <strong>Harklight is connected</strong> in your
          Harklight client. The terminal prints your answer and <strong>Connected.</strong></li>
        """
      end

    install_command_markup =
      @agent_install_command
      |> String.replace("/", "/<wbr>")
      |> String.replace(@agent_namespace, ~s(<span class="brew-namespace">#{@agent_namespace}</span>))

    install_command =
      ~s(<div class="install-command"><pre id="install-command"><code>#{install_command_markup}</code></pre><button class="button" id="copy-install-command" type="button" aria-controls="install-command">Copy install command</button><p class="copy-status" id="install-copy-status" role="status" aria-live="polite"></p></div>)

    setup_section = """
    <section>
      <h2>Agent Install</h2>
      <p>#{starting_point} If you only use the Harklight client, you can skip Agent Install.</p>
      <ol class="setup-steps">
        <li>Install the Harklight Agent CLI on the computer that runs the coding agent or script.
          It lets that agent send messages and receive answers through Harklight.
          Use Homebrew or download a <a href="#{@agent_releases_url}">prebuilt release</a>.
          #{install_command}</li>
        #{enrollment_steps}
      </ol>
      <p>An agent authorized to install and run software on its host can install the CLI
        and run setup with an invitation you give it privately. The account owner creates
        the invitation and approves the matching request.</p>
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
        "/agent-skills/SKILL.md"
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
        ~s(<section><h2>For developers integrating with Harklight</h2><p>Look up how identities, sender grants, messages, replies, and Chat work.</p><p><a href="#{@shared_core_url}">Read shared core</a></p></section>) <>
        ~s(<script src="/components.js" defer></script>)

    layout(person_name, "Setup", body, chrome)
  end

  defp app_section(nil),
    do: ~s(<section><h2>iPhone Setup</h2><p class="status">Not available yet</p></section>)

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

  def invitation_failure(person, message, action \\ :retry, new_request_id \\ nil, chrome \\ []) do
    action_form =
      case action do
        :retry -> invitation_form("Try again")
        :new -> new_invitation_form(new_request_id)
        :none -> ""
      end

    body =
      ~s(<h1>Invitation unavailable</h1><section><p>#{escape(message)}</p>#{action_form}</section>) <>
        ~s(<p><a href="/devices">Back to devices</a></p>)

    layout(person, "Invitation unavailable", body, chrome)
  end

  def invitation(person, invitation, new_request_id, chrome \\ []) do
    join_url = invitation["join_url"] || ""
    link = escape(join_url)
    setup_command = escape("harklight-agent setup '#{join_url}'")
    tappable = escape(invitation["tappable_url"] || "")
    deadline = escape(expiry(invitation["expires_at"]))
    server = escape(invitation["server_name"] || "unknown server")
    enrollment = escape(invitation["enrollment_url"] || "unknown enrollment endpoint")

    instructions =
      if Keyword.get(chrome, :agent_enrollment_only, false) do
        ~s(<p>This invitation connects an Agent. Share or copy the invitation, then use the setup command below.</p>)
      else
        ~s(<h2>Connect on iPhone</h2><p>Install the Harklight iPhone app first. Then reopen the original invitation on the iPhone and tap <strong>Open in Harklight</strong>.</p><p>After joining in the app, match the code shown on the iPhone to the request in Devices. The account owner must approve that request separately.</p>)
      end

    body =
      ~s(<h1>Invitation ready</h1>) <>
        ~s(<section><h2>Destination</h2><p>This invitation configures the Harklight server and account for you. You do not need to enter these details in settings.</p><p class="invitation-destination">Server: <strong>#{server}</strong> &mdash; #{enrollment}</p><p>Account: <strong>#{escape(person)}</strong></p><p>Expires: <strong>#{deadline}</strong></p>#{instructions}<label for="tappable-link">Tappable invitation link</label><input id="tappable-link" readonly value="#{tappable}" style="width:100%"><p><button class="button" id="share-invitation" type="button">Share invitation</button> <button class="button" id="copy-invitation" type="button">Copy tappable link</button></p><label for="join-link">Full invitation for Paste</label><input id="join-link" readonly value="#{link}" style="width:100%"><p><button class="button" id="copy-full-invitation" type="button">Copy full link</button></p><p id="share-status" role="status" aria-live="polite"></p></section>) <>
        ~s(<section><h2>Agent CLI setup</h2><p id="agent-setup-label"><strong>On a computer</strong></p><pre class="wrapped-command" aria-labelledby="agent-setup-label" id="agent-setup-command"><code>#{setup_command}</code></pre><p><button class="button" id="copy-agent-setup" type="button" aria-controls="agent-setup-command">Copy setup command</button></p></section>) <>
        ~s(#{new_invitation_form(new_request_id)}<p><a href="/devices">Back to devices</a></p><script src="/invitation-share.js" defer></script>)

    layout(person, "Invitation ready", body, chrome)
  end

  def approval_failure(person, message, chrome) do
    body =
      ~s(<h1>Request not updated</h1><section><p role="alert">#{escape(message)}</p><p><a href="/devices">Back to Devices</a></p></section>)

    layout(person, "Request not updated", body, chrome)
  end

  def review_pending(person, code, request, chrome \\ []) do
    key = request[:key]
    deadline = request[:expires_at]
    label = escape(request[:label] || "New device")
    escaped_code = escape(code)
    escaped_key = escape(key)
    agent_only? = Keyword.get(chrome, :agent_enrollment_only, false)
    heading = if agent_only?, do: "Approve this Agent?", else: "Approve this device?"
    approval = if agent_only?, do: "Approve this exact Agent", else: "Approve this exact device"
    sender_ids_required? = agent_only? or Keyword.get(chrome, :sender_ids_required, false)

    body =
      ~s(<h1>#{heading}</h1>) <>
        ~s(<section><p>Device: #{label}</p><p>Joins as: #{escape(person)}</p><p>Code on device: <strong>#{escaped_code}</strong></p>#{closes(deadline)}<details><summary>Exact device key</summary><code>#{escaped_key}</code></details></section>) <>
        ~s(<section>) <>
        action_form(
          code,
          "approve",
          key,
          deadline,
          approval,
          {sender_ids_required?,
           Keyword.get(chrome, :sender_input, if(sender_ids_required?, do: @agent_sender_prefix, else: "")),
           Keyword.get(chrome, :sender_error)}
        ) <>
        action_form(code, "decline", key, deadline, "Decline") <>
        ~s(</section><p><a href="/devices">Back to devices</a></p><script src="/devices/approval.js" defer></script>)

    layout(person, "Review device", body, chrome)
  end

  def remove_device_confirmation(person, device, chrome \\ []) do
    label = escape(device[:label] || device["label"] || "Unnamed device")
    device_id = escape(device[:device_id] || device["device_id"] || "")

    body =
      ~s(<h1>Remove this device?</h1>) <>
        ~s(<section><p>Device: <strong>#{label}</strong></p><p>Key fingerprint: <code class="fingerprint">#{device_id}</code></p><p class="notice" role="alert">Removal is permanent. To use this device again, you must enroll it again.</p><form action="/devices/remove/#{device_id}" method="post"><input type="hidden" name="confirm" value="remove"><button class="button danger" type="submit">Remove device permanently</button></form></section>) <>
        ~s(<p><a href="/devices">Cancel and return to devices</a></p>)

    layout(person, "Remove device", body, chrome)
  end

  # OTP's sender regex includes U+180E in whitespace and accepts U+FEFF.
  @sender_id_pattern ~S([a-z][a-z0-9+.\-]*:[^\p{White_Space}\u180E,\p{Cc}]+)
  @sender_space ~S(\p{White_Space}*)
  @sender_list_pattern "#{@sender_space}(?:#{@sender_id_pattern})?#{@sender_space}(?:,#{@sender_space}(?:#{@sender_id_pattern})?#{@sender_space})*"

  defp action_form(code, action, key, deadline, label, sender_state \\ nil) do
    sender_field =
      case sender_state do
        {required?, value, error} -> sender_field(required?, value, error)
        nil -> ""
      end

    ~s(<form action="/devices/waiting/#{escape(code)}/#{action}" method="post"><input type="hidden" name="key" value="#{escape(key)}"><input type="hidden" name="deadline" value="#{escape(deadline)}">#{sender_field}<button class="button" type="submit">#{escape(label)}</button></form>)
  end

  defp sender_field(required?, value, error) do
    required = if required?, do: " required", else: ""
    invalid = if error, do: ~s( aria-invalid="true"), else: ""
    hidden = if error, do: "", else: " hidden"
    suggested = if required?, do: "Suggested; you can change it. ", else: ""

    ~s|<label for="senders">Which agents on this connection can send you messages</label>| <>
      ~s|<input id="senders" name="senders" type="text" autocomplete="off" placeholder="#{@agent_sender_prefix}" pattern="#{@sender_list_pattern}" data-sender-pattern="#{@sender_id_pattern}" value="#{escape(value)}" aria-describedby="sender-hint sender-preview sender-error"#{required}#{invalid}>| <>
      ~s|<p id="sender-hint">#{suggested}One connection can carry several agents, and each sends under its own name. Keep a prefix ending in <code>/</code>, such as <code>#{@agent_sender_prefix}</code>, to allow every agent whose name starts with it. Enter an exact name only to allow just that one agent. Separate several with commas.</p>| <>
      ~s|<p id="sender-preview" role="status" aria-live="polite">#{escape(sender_preview(value))}</p>| <>
      ~s|<p id="sender-error" class="fingerprint" role="alert"#{hidden}>#{escape(error || "")}</p>|
  end

  @doc false
  def sender_preview(value) when is_binary(value) do
    entries = value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    {prefixes, exact} = Enum.split_with(entries, &String.ends_with?(&1, "/"))

    allowed =
      Enum.map(prefixes, &"any agent named #{&1}… (for example #{&1}build)") ++
        Enum.map(exact, &"only #{&1}")

    case {allowed, prefixes} do
      {[], _} -> "No agent on this connection can send messages."
      {_, []} -> "Allows #{Enum.join(allowed, ", ")}. Other agents on this connection will be refused."
      _ -> "Allows #{Enum.join(allowed, ", ")}."
    end
  end

  def sender_preview(_), do: sender_preview("")

  @doc "The form to change which agents on an approved connection may send."
  def edit_senders(person_name, device, value, error, chrome \\ []) do
    device_id = escape(device[:device_id])
    label = escape(device[:label] || "Unnamed device")

    layout(
      person_name,
      "Change senders",
      ~s(<h1>Change senders</h1><section><p>Device: #{label}</p>) <>
        ~s(<form action="/devices/senders/#{device_id}" method="post">#{sender_field(true, value, error)}<button class="button" type="submit">Save</button></form>) <>
        ~s(</section><p><a href="/devices">Back to devices</a></p><script src="/devices/approval.js" defer></script>),
      chrome
    )
  end

  defp invitation_form(label) do
    ~s(<form action="/devices/add" method="post"><input type="hidden" name="confirm" value="invite"><button class="button" type="submit">#{escape(label)}</button></form>)
  end

  defp new_invitation_form(request_id, label \\ "Start a new invitation") do
    ~s(<form action="/devices/invitation/new" method="post"><input type="hidden" name="confirm" value="new_invitation"><input type="hidden" name="request_id" value="#{escape(request_id)}"><button class="button" type="submit">#{escape(label)}</button></form>)
  end

  defp device_row(device) do
    label = escape(device[:label] || device["label"] || "Unnamed device")
    person = escape(device[:person_name] || device["person_name"] || "")
    device_id = device[:device_id] || device["device_id"]
    status = if device[:revoked] || device["revoked"], do: "Revoked", else: "Enrolled"

    senders = device[:senders] || []
    editable? = device[:can_revoke] == true and is_binary(device_id)

    change =
      if editable? and senders != [] do
        ~s( <a class="button" href="/devices/senders/#{escape(device_id)}" aria-label="Change senders for #{label}">Change</a>)
      else
        ""
      end

    action =
      if editable? do
        ~s(<a class="button" href="/devices/remove/#{escape(device_id)}" aria-label="Remove #{label}">Remove</a>) <> change
      else
        ""
      end

    can_send =
      if senders == [],
        do: "",
        else:
          ~s(<br><small>Can send as: #{Enum.map_join(senders, ", ", fn s -> escape(if String.ends_with?(s, "/"), do: s <> "…", else: s) end)}</small>)

    ~s(<tr><td>#{label}#{can_send}</td><td>#{person}</td><td>#{status}</td><td>Unknown</td><td>#{action}</td></tr>)
  end

  defp waiting_row(item) do
    label = escape(item[:label] || item["label"] || "Unnamed device")
    person = escape(item[:person_name] || item["person_name"] || "")
    code = escape(item[:code] || item["code"] || "")

    review =
      if item[:can_review],
        do: ~s(<a href="/devices/waiting/#{code}">Review exact request</a>),
        else: "Current person owner approval required"

    ~s(<li><span>#{label} · #{person}</span><span>Code on device: #{code}</span><span>#{review}</span></li>)
  end

  defp closes(deadline) when is_integer(deadline),
    do: ~s(<p>Closes: #{escape(time(deadline))}</p>)

  defp closes(_), do: ""

  defp expiry(nil), do: "No expiry"
  defp expiry(ms), do: time(ms)

  defp time(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp time(_), do: "unknown time"

  # `chrome` adds hosted-only navigation: `:account_url` links the hosted
  # account page and `:sign_out` shows the Sign out control. Without it the
  # page is exactly the self-hosted page.
  defp layout(person_name, title, content, chrome) do
    account_link =
      case Keyword.get(chrome, :account_url) do
        url when is_binary(url) -> ~s(<a href="#{escape(url)}">Account</a>)
        _ -> ""
      end

    sign_out =
      if Keyword.get(chrome, :sign_out) == true,
        do:
          ~s(<form action="/sign-out" method="post"><input type="hidden" name="confirm" value="sign_out"><button class="button" type="submit">Sign out</button></form>),
        else: ""

    prioritization_link =
      if Keyword.get(chrome, :prioritization) == true,
        do: ~s(<a href="/prioritization">Prioritization</a>),
        else: ""

    ~s(<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>#{escape(title)} · Harklight</title>#{DashboardBrand.favicon()}<style>#{css()}</style></head><body><div class="shell"><aside>#{DashboardBrand.lockup()}<nav><a href="/devices">Devices</a><a href="/components">Setup</a>#{prioritization_link}#{account_link}</nav><div class="account">#{escape(person_name)}#{sign_out}</div></aside><main>#{content}</main></div></body></html>)
  end

  defp css do
    base_css() <>
      ".notice{padding:12px;background:#fff3d8;border-radius:8px}" <>
      ".notice[role=alert]{color:#6b1717;background:#fff0ef}" <>
      ".button:disabled{opacity:.6;cursor:not-allowed}" <>
      ".button.danger{background:#a12828}" <>
      ".fingerprint{overflow-wrap:anywhere;word-break:break-word}" <>
      "label{display:block;margin-top:18px;font-weight:600}" <>
      "input,select{box-sizing:border-box;width:100%;max-width:620px;padding:10px;margin-top:6px;font:inherit;border:1px solid #b9c2cd;border-radius:6px}" <>
      "main{box-sizing:border-box;max-width:100%;min-width:0}" <>
      ".status.version{text-transform:none;letter-spacing:normal}" <>
      ".install-command{display:grid;grid-template-columns:minmax(0,1fr);gap:8px}" <>
      ".install-command pre,.wrapped-command{box-sizing:border-box;width:100%;max-width:100%;white-space:pre-wrap;overflow-wrap:anywhere;background:#f5f6f8;border:1px solid #dce1e7;border-radius:8px;padding:14px;margin:0}" <>
      ".install-command code,.wrapped-command code{font:14px ui-monospace,SFMono-Regular,monospace}" <>
      ".install-command code .brew-namespace{white-space:nowrap}" <>
      ".invitation-destination{overflow-wrap:anywhere}@media(max-width:680px){nav{flex-wrap:wrap}}" <>
      ".reference-heading{margin:32px 0 0}.setup-steps{padding-left:24px}.setup-steps>li+li{margin-top:12px}.install-command{margin-top:8px}" <>
      ".install-command .button{justify-self:start;margin:0}" <>
      ".copy-status{min-height:1.25em;color:#5f6874;font-size:14px;margin:0}"
  end

  defp base_css do
    "body{margin:0;background:#f5f6f8;color:#202632;font:16px system-ui,-apple-system,sans-serif}.shell{display:flex;min-height:100vh}aside{width:210px;background:white;border-right:1px solid #dce1e7;padding:28px;display:flex;flex-direction:column;gap:32px}nav{display:grid;gap:12px}a{color:#1265b0;text-decoration:none}.account{margin-top:auto;color:#5f6874;font-size:14px}main{width:min(100%,900px);padding:40px}.page-head{display:flex;justify-content:space-between;align-items:center;gap:20px}h1{margin:0}h2{font-size:18px}.page-head p,.note{color:#5f6874}.status{display:inline-block;color:#5f6874;font-size:14px;text-transform:uppercase;letter-spacing:.04em;margin:0}.button{background:#1465b5;color:white;border:0;border-radius:20px;padding:10px 18px;white-space:nowrap;font:inherit;cursor:pointer}section{background:white;border:1px solid #dce1e7;border-radius:14px;padding:20px;margin-top:24px}.empty{max-width:480px}.waiting{list-style:none;padding:0}.waiting li{display:flex;gap:20px;justify-content:space-between;border-top:1px solid #e7e9ed;padding:12px 0}table{width:100%;border-collapse:collapse;text-align:left}th,td{padding:12px;border-bottom:1px solid #e7e9ed}th{color:#5f6874;font-size:14px}@media(max-width:680px){.shell{display:block}aside{width:auto;gap:12px;padding:16px}nav{display:flex;gap:20px}.account{margin:0}main{padding:20px}.page-head,.waiting li{display:block}.button{display:inline-block;margin-top:10px}}"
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
