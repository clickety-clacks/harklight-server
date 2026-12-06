defmodule AttentionServer.DashboardReadHTTPTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{DashboardReadHTTP, JSON}

  defmodule Backend do
    def resolve_session("member-session"), do: {:ok, %{person_id: "mike"}}

    def resolve_session("labeled-session"),
      do:
        {:ok, %{person_id: "00000000-0000-4000-8000-000000000001", display_name: "Test account"}}

    def resolve_session("fallback-session"),
      do: {:ok, %{person_id: "self-hosted-owner"}}

    def resolve_session(_), do: {:error, :invalid_session}

    def resolve_session(:agent_only, session), do: resolve_session(session)
    def local_methods(:agent_only, nil), do: {:ok, ["email_code"]}

    def resolve_invitation("a" <> _ = token) when byte_size(token) == 64,
      do: {:error, :reissue_required}

    def resolve_invitation(_token), do: {:error, :unavailable}

    def list_devices(%{person_id: "mike"}) do
      {:ok,
       %{
         person_name: "Mike",
         devices: [%{label: "Mike's iPad", person_name: "Mike", revoked: false}],
         waiting: []
       }}
    end

    def create_invitation({%{person_id: "mike"}, request_id}) do
      if AttentionServer.Message.uuid_v4?(request_id), do: {:error, :unavailable}
    end

    def prioritization(%{person_id: "mike"}) do
      {:ok,
       %{
         person_id: "mike",
         algorithm_id: "jev-set",
         endpoint: "https://api.typesafe.ai/v1/systemone",
         model: "jev-latest",
         key_status: "not readable",
         basis: "fallback"
       }}
    end

    def save_prioritization({%{person_id: "mike"}, "baseline", _endpoint, "jev-latest"}),
      do: {:ok, %{}}

    def save_prioritization({%{person_id: "mike"}, "jev-set", "", ""}),
      do: {:ok, %{}}

    def levels(%{person_id: "mike"}), do: {:ok, %{"levels" => []}}

    def save_levels({%{person_id: "mike"}, rows}),
      do: {:ok, %{"levels" => rows}}
  end

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "harklight-dashboard-skill-#{System.unique_integer([:positive])}.md"
      )

    File.write!(
      path,
      "---\nname: harklight-agent\nversion: \"0.1.0\"\n---\n\n# Operate Harklight\n"
    )

    on_exit(fn -> File.rm(path) end)

    path_saas =
      Path.join(
        System.tmp_dir!(),
        "harklight-dashboard-skill-saas-#{System.unique_integer([:positive])}.md"
      )

    File.write!(
      path_saas,
      "---\nname: harklight-agent-saas\nversion: \"0.2.0\"\n---\n\n# Harklight for hosted agents\n"
    )

    on_exit(fn -> File.rm(path_saas) end)

    core_path = path <> ".core.md"
    File.write!(core_path, "# Shared core\n")
    on_exit(fn -> File.rm(core_path) end)

    %{
      opts:
        DashboardReadHTTP.init(
          backend: Backend,
          skill_path: path,
          skill_path_saas: path_saas,
          skill_path_core: core_path
        )
    }
  end

  test "the bridge asks for a new invitation when the stored one predates invitation v2",
       %{opts: opts} do
    resolve = fn token ->
      %{Plug.Test.conn(:post, "/join/resolve", token) | scheme: :https, port: 443}
      |> Plug.Conn.put_req_header("origin", "https://www.example.com")
      |> Plug.Conn.put_req_header("content-type", "text/plain")
      |> DashboardReadHTTP.call(opts)
    end

    old = resolve.(String.duplicate("a", 64))
    assert old.status == 410
    assert old.resp_body == "Invitation reissue required"

    gone = resolve.(String.duplicate("b", 64))
    assert gone.status == 404

    script = "/join.js" |> secure_get() |> DashboardReadHTTP.call(opts)
    assert script.status == 200
    assert script.resp_body =~ ~s(reason === "Invitation reissue required")

    assert script.resp_body =~
             "from an older Harklight Server. Ask the account owner for a new invitation."
  end

  test "the retired browser transport paths are ordinary unknown dashboard paths",
       %{opts: opts} do
    requests = [
      {:get, "/browser/relay", nil},
      {:post, "/browser/v1", ~s({"v":1,"type":"resync"})},
      {:post, "/browser/v1/upload", "bytes"},
      {:get, "/browser/v1/files/00000000-0000-4000-8000-000000000002", nil}
    ]

    for {method, path, body} <- requests, session <- [nil, "member-session"] do
      conn =
        %{Plug.Test.conn(method, path, body) | scheme: :https, port: 443}
        |> Plug.Conn.put_req_header("origin", "https://www.example.com")
        |> Plug.Conn.put_req_header("upgrade", "websocket")
        |> Plug.Conn.put_req_header("connection", "Upgrade")
        |> Plug.Conn.put_req_header("sec-websocket-version", "13")
        |> Plug.Conn.put_req_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")

      conn =
        if session,
          do: Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=#{session}"),
          else: conn

      response = DashboardReadHTTP.call(conn, opts)

      if session do
        assert {response.status, response.resp_body} == {404, "Not found"}
      else
        assert {response.status, response.resp_body} == {401, "Sign in to view your devices"}
      end
    end
  end

  test "device records are unavailable before sign-in", %{opts: opts} do
    for path <- ["/devices", "/components", "/agent-skills", "/levels"] do
      response = path |> secure_get() |> DashboardReadHTTP.call(opts)
      assert response.status == 401
      refute response.resp_body =~ "Mike's iPad"
      assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
    end
  end

  test "owner and setup pages contain the packaged logo and tab icon", %{opts: opts} do
    brand = Path.join(List.to_string(:code.priv_dir(:attention_server)), "dashboard/brand")
    lockup = brand |> Path.join("harklight-navy.svg") |> File.read!() |> Base.encode64()
    favicon = brand |> Path.join("favicon.svg") |> File.read!() |> Base.encode64()
    mist = brand |> Path.join("harklight-mist.svg") |> File.read!() |> Base.encode64()

    hosted =
      DashboardReadHTTP.init(
        backend: Backend,
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        skill_path_core: opts.skill_path_core,
        hosted: true
      )

    for {mode, path, session, status, alt} <- [
          {opts, "/devices", "member-session", 200, "Harklight"},
          {hosted, "/components", "member-session", 200, "Harklight"},
          {opts, "/devices", nil, 401, ""},
          {opts, "/sign-in", nil, 200, ""},
          {hosted, "/sign-in", nil, 200, ""},
          {opts, "/join", nil, 200, ""},
          {hosted, "/join", nil, 200, ""}
        ] do
      response = path |> secure_get(session) |> DashboardReadHTTP.call(mode)

      assert response.status == status

      if path in ["/devices", "/components"] and status == 200 do
        # Account pages: the light lockup on the dark default, navy in light mode.
        assert response.resp_body =~ ~s(<source srcset="data:image/svg+xml;base64,#{lockup}")
        assert response.resp_body =~ ~s(<img src="data:image/svg+xml;base64,#{mist}" alt="#{alt}")
      else
        assert response.resp_body =~ ~s(<img src="data:image/svg+xml;base64,#{lockup}" alt="#{alt}")
      end

      assert response.resp_body =~
               ~s(<link rel="icon" type="image/svg+xml" href="data:image/svg+xml;base64,#{favicon}">)

      [policy] = Plug.Conn.get_resp_header(response, "content-security-policy")
      assert "img-src data:" in String.split(policy, "; ")
    end
  end

  test "levels JSON endpoints require the owner session and submit a complete table", %{
    opts: opts
  } do
    get = "/levels" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)
    assert get.status == 200
    assert Plug.Conn.get_resp_header(get, "content-type") == ["application/json; charset=utf-8"]
    assert {:ok, %{"levels" => []}} = JSON.decode_line(get.resp_body <> "\n")

    rows = [
      %{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil},
      %{"name" => "Follow up", "lower_bound" => 0.6, "bounce_after_days" => 1.5}
    ]

    response = json_post("/levels", %{"levels" => rows}, "member-session")
    response = DashboardReadHTTP.call(response, opts)
    assert response.status == 200
    assert {:ok, %{"levels" => returned}} = JSON.decode_line(response.resp_body <> "\n")

    assert Enum.map(returned, & &1["name"]) == ["Routine", "Follow up"]
    assert Enum.at(returned, 0)["bounce_after_days"] == nil
    assert Enum.at(returned, 1)["bounce_after_days"] == %JSON.DecimalToken{raw: "1.5"}

    invalid = json_post("/levels", %{"level" => rows}, "member-session")
    invalid = DashboardReadHTTP.call(invalid, opts)
    assert invalid.status == 400

    # A refused origin, content type or body is a 400, not a server error.
    refused = [
      json_post("/levels", %{"levels" => rows}, "member-session")
      |> Plug.Conn.put_req_header("origin", "https://elsewhere.example"),
      json_post("/levels", %{"levels" => rows}, "member-session")
      |> Plug.Conn.put_req_header("content-type", "text/plain"),
      %{
        Plug.Test.conn(:post, "/levels", "not json")
        | scheme: :https,
          port: 443
      }
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=member-session")
      |> Plug.Conn.put_req_header("origin", "https://www.example.com")
      |> Plug.Conn.put_req_header("content-type", "application/json")
    ]

    for conn <- refused do
      response = DashboardReadHTTP.call(conn, opts)
      assert {response.status, response.resp_body} == {400, "The level table is invalid."}
    end
  end

  test "all three guidance files are served without a dashboard session", %{opts: opts} do
    skill = "/agent-skills/SKILL.md" |> secure_get() |> DashboardReadHTTP.call(opts)

    assert skill.status == 200

    assert skill.resp_body ==
             "---\nname: harklight-agent\nversion: \"0.1.0\"\n---\n\n# Operate Harklight\n"

    skill_saas =
      "/agent-skills/harklight-agent-saas/SKILL.md"
      |> secure_get()
      |> DashboardReadHTTP.call(opts)

    core = "/agent-skills/core.md" |> secure_get() |> DashboardReadHTTP.call(opts)
    assert core.status == 200
    assert core.resp_body == "# Shared core\n"

    assert skill_saas.status == 200

    assert skill_saas.resp_body ==
             "---\nname: harklight-agent-saas\nversion: \"0.2.0\"\n---\n\n# Harklight for hosted agents\n"
  end

  test "a resolved person sees only backend-authorized device records", %{opts: opts} do
    response = "/devices" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert response.status == 200
    assert response.resp_body =~ "<b>Mike&#39;s iPad</b>"
    assert response.resp_body =~ ~s(<span class="pill ok">Active</span>)
    refute response.resp_body =~ "Unknown"
    refute response.resp_body =~ "Connected now"
  end

  test "the self-hosted prioritization page shows connection status without key material", %{
    opts: opts
  } do
    page = "/prioritization" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert page.status == 200
    assert page.resp_body =~ "Prioritization"
    assert page.resp_body =~ "Most urgent first, then soonest deadline, then newest"
    assert page.resp_body =~ "Jev re-ranking"
    assert page.resp_body =~ "not readable"

    assert length(
             Regex.scan(
               ~r/Jev setup is incomplete; waiting items are in basic order\./,
               page.resp_body
             )
           ) == 1

    assert page.resp_body =~ ~s(name="endpoint")
    assert page.resp_body =~ ~s(name="model")
    refute page.resp_body =~ "ATTENTION_SERVER_JEV_KEY_PATH"
    refute page.resp_body =~ ~s(name="key")
    refute page.resp_body =~ ~s(name="key_path")
    refute page.resp_body =~ "/protected/key/location"
    refute page.resp_body =~ "Choose how waiting items are ordered on this server."
    refute page.resp_body =~ "The key is read from the server's configured key file."
    refute page.resp_body =~ ">Baseline</option>"
    assert page.resp_body =~ ~s(href="/prioritization")
  end

  test "SaaS dashboard does not expose the prioritization page", %{opts: opts} do
    hosted =
      DashboardReadHTTP.init(
        backend: Backend,
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        hosted: true
      )

    response = "/prioritization" |> secure_get("member-session") |> DashboardReadHTTP.call(hosted)
    assert response.status == 404
  end

  test "hosted profile returns only the signed-in account display name", %{opts: opts} do
    hosted =
      DashboardReadHTTP.init(
        backend: Backend,
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        hosted: true,
        hosted_addresses: %{sign_in: "https://account.example/sign-in"}
      )

    profile = "/api/profile" |> secure_get("labeled-session") |> DashboardReadHTTP.call(hosted)

    assert profile.status == 200

    assert Plug.Conn.get_resp_header(profile, "content-type") == [
             "application/json; charset=utf-8"
           ]

    assert {:ok, %{"display_name" => "Test account"} = body} =
             JSON.decode_line(profile.resp_body <> "\n")

    assert map_size(body) == 1

    missing_session = "/api/profile" |> secure_get() |> DashboardReadHTTP.call(hosted)
    assert missing_session.status == 303

    assert Plug.Conn.get_resp_header(missing_session, "location") == [
             "https://account.example/sign-in"
           ]
  end

  test "Hosted Connect an agent serves only setup content to a signed-in account", %{opts: opts} do
    hosted =
      DashboardReadHTTP.init(
        backend: {Backend, :agent_only},
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        hosted: true,
        hosted_addresses: %{sign_in: "https://account.example/sign-in"}
      )

    hosted = %{hosted | skill_path_harklight: opts.skill_path <> ".missing"}
    path = "/api/connect-agent"
    response = path |> secure_get("member-session") |> DashboardReadHTTP.call(hosted)

    assert response.status == 200
    assert Plug.Conn.get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
    assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
    assert Plug.Conn.get_resp_header(response, "set-cookie") == []

    assert JSON.decode_line(response.resp_body <> "\n") ==
             {:ok,
              %{
                "install_command" => "brew install clickety-clacks/tap/harklight-agent",
                "releases_url" => "https://github.com/clickety-clacks/harklight-agent/releases/latest",
                "devices_url" => "/devices",
                "invitation_label" => "Create Agent invitation",
                "enrollment_mode" => "agent_only",
                "agent_connected" => nil,
                "skills" => [
                  %{
                    "label" => "Harklight skill for coding agents",
                    "url" => "/agent-skills/harklight/SKILL.md",
                    "version" => nil
                  },
                  %{
                    "label" => "Hosted Agent guide",
                    "url" => "/agent-skills/harklight-agent-saas/SKILL.md",
                    "version" => "0.2.0"
                  }
                ],
                "setup_links" => [
                  %{"label" => "Shared conversation core", "url" => "/agent-skills/core.md"}
                ]
              }}

    for session <- [nil, "invalid"] do
      signed_out = path |> secure_get(session) |> DashboardReadHTTP.call(hosted)
      assert signed_out.status == 401
      assert JSON.decode_line(signed_out.resp_body <> "\n") == {:ok, %{"error" => "unauthorized"}}
      assert Plug.Conn.get_resp_header(signed_out, "cache-control") == ["no-store"]
      assert Plug.Conn.get_resp_header(signed_out, "location") == []
    end

    assert DashboardReadHTTP.call(secure_get(path, "member-session"), opts).status == 404
  end

  test "Hosted Connect an agent reports its invitation action; Hosted Devices offers no device invitation", %{
    opts: opts
  } do
    hosted = DashboardReadHTTP.init(backend: Backend, skill_path: opts.skill_path, hosted: true)

    for {invite_cookie, expected_label} <- [
          {"invalid", "Create a new invitation"},
          {"123e4567-e89b-42d3-a456-426614174000", "Create invitation"}
        ] do
      cookie = "__Host-harklight=member-session; __Host-harklight-invite=#{invite_cookie}"

      response =
        "/api/connect-agent"
        |> secure_get()
        |> Plug.Conn.put_req_header("cookie", cookie)
        |> DashboardReadHTTP.call(hosted)

      devices =
        "/devices"
        |> secure_get()
        |> Plug.Conn.put_req_header("cookie", cookie)
        |> DashboardReadHTTP.call(hosted)

      assert response.status == 200
      assert devices.status == 200

      assert {:ok, %{"enrollment_mode" => "device_and_agent", "invitation_label" => ^expected_label}} =
               JSON.decode_line(response.resp_body <> "\n")

      refute devices.resp_body =~ ~s(type="submit">#{expected_label}</button>)
      refute devices.resp_body =~ "Add a device without signing in"
      assert devices.resp_body =~ "Add your iPhone"
    end
  end

  test "hosted sign-in lands on the web client inbox", %{opts: opts} do
    hosted =
      DashboardReadHTTP.init(
        backend: Backend,
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        hosted: true
      )

    script = "/sign-in.js" |> secure_get() |> DashboardReadHTTP.call(hosted)

    assert script.status == 200
    assert script.resp_body =~ ~s|location.replace("/inbox")|
    refute script.resp_body =~ ~s|location.replace("/devices")|
  end

  test "the prioritization form accepts a full configured endpoint", %{opts: opts} do
    endpoint = "https://example.test/" <> String.duplicate("a", 1_020)

    body =
      URI.encode_query(%{
        "algorithm_id" => "baseline",
        "endpoint" => endpoint,
        "model" => "jev-latest"
      })

    conn = %{Plug.Test.conn(:post, "/prioritization", body) | scheme: :https, port: 443}

    response =
      conn
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=member-session")
      |> Plug.Conn.put_req_header("origin", "https://www.example.com")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> DashboardReadHTTP.call(opts)

    assert response.status == 303
    assert Plug.Conn.get_resp_header(response, "location") == ["/prioritization"]
  end

  test "the prioritization form accepts a saved choice before connection setup", %{opts: opts} do
    body = URI.encode_query(%{"algorithm_id" => "jev-set", "endpoint" => "", "model" => ""})
    conn = %{Plug.Test.conn(:post, "/prioritization", body) | scheme: :https, port: 443}

    response =
      conn
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=member-session")
      |> Plug.Conn.put_req_header("origin", "https://www.example.com")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> DashboardReadHTTP.call(opts)

    assert response.status == 303
    assert Plug.Conn.get_resp_header(response, "location") == ["/prioritization"]
  end

  test "the signed-in components page serves the packaged skill without granting access", %{
    opts: opts
  } do
    page = "/components" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    skill =
      "/agent-skills/SKILL.md" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert page.status == 200
    assert page.resp_body =~ "v0.1.0"
    assert skill.status == 200

    assert skill.resp_body ==
             "---\nname: harklight-agent\nversion: \"0.1.0\"\n---\n\n# Operate Harklight\n"
  end

  test "components show invitation setup for Hosted and configured self-hosted servers", %{
    opts: opts
  } do
    for options <- [[hosted: true], [invitations_configured: true]] do
      configured =
        DashboardReadHTTP.init([backend: Backend, skill_path: opts.skill_path] ++ options)

      page = "/components" |> secure_get("member-session") |> DashboardReadHTTP.call(configured)

      assert page.status == 200
      assert page.resp_body =~ "brew install"
      assert page.resp_body =~ "Copy setup command"
      assert page.resp_body =~ "Connected."

      assert page.resp_body =~
               ~s(<a href="/devices">Devices</a>, choose <strong>Create invitation</strong>)

      refute page.resp_body =~ "--origin-port"
      refute page.resp_body =~ "Download the public CA certificate"
    end

    page = "/components" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert page.status == 200
    assert page.resp_body =~ "brew install"
    assert page.resp_body =~ "harklight-agent setup FILE"
    refute page.resp_body =~ "Copy setup command"
  end

  test "hosted components show the account label and ordered guide links only after sign-in", %{
    opts: opts
  } do
    hosted =
      DashboardReadHTTP.init(
        backend: Backend,
        skill_path: opts.skill_path,
        skill_path_saas: opts.skill_path_saas,
        hosted: true,
        hosted_addresses: %{sign_in: "https://account.example/sign-in"}
      )

    signed_out = "/components" |> secure_get() |> DashboardReadHTTP.call(hosted)
    assert signed_out.status == 303
    assert Plug.Conn.get_resp_header(signed_out, "location") == ["https://account.example/sign-in"]
    refute signed_out.resp_body =~ "/agent-skills/"

    page =
      "/components"
      |> secure_get("labeled-session")
      |> DashboardReadHTTP.call(hosted)

    assert page.status == 200
    assert page.resp_body =~ "<span>Signed in as Test account</span>"
    refute page.resp_body =~ "00000000-0000-4000-8000-000000000001"
    assert page.resp_body =~ ~s(href="/devices")

    assert Regex.scan(~r{href="(/agent-skills/[^"]+)"}, page.resp_body, capture: :all_but_first) ==
             [
               ["/agent-skills/harklight/SKILL.md"],
               ["/agent-skills/SKILL.md"],
               ["/agent-skills/harklight-agent-saas/SKILL.md"],
               ["/agent-skills/core.md"]
             ]
  end

  test "self-hosted components retain the person identifier when no display label exists", %{
    opts: opts
  } do
    page = "/components" |> secure_get("fallback-session") |> DashboardReadHTTP.call(opts)

    assert page.status == 200
    assert page.resp_body =~ "<span>Signed in as self-hosted-owner</span>"
    assert page.resp_body =~ ~s(href="/devices")
  end

  test "the components page tolerates a skill file with no version field", %{opts: opts} do
    path =
      Path.join(
        System.tmp_dir!(),
        "harklight-dashboard-skill-noversion-#{System.unique_integer([:positive])}.md"
      )

    File.write!(path, "# Operate Harklight\n")
    on_exit(fn -> File.rm(path) end)
    opts = %{opts | skill_path: path}

    page = "/components" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert page.status == 200
    refute page.resp_body =~ "v0.1.0"
    assert page.resp_body =~ "v0.2.0"
  end

  test "the agent skills page redirects to the components page for a signed-in session", %{
    opts: opts
  } do
    response = "/agent-skills" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)

    assert response.status == 303
    assert Plug.Conn.get_resp_header(response, "location") == ["/components"]
  end

  test "the components page requires sign-in and discloses no skill content", %{opts: opts} do
    response = "/components" |> secure_get("unknown") |> DashboardReadHTTP.call(opts)

    assert response.status == 401
    refute response.resp_body =~ "0.1.0"
  end

  test "an invitation failure is an actionable page and never invents a link", %{opts: opts} do
    devices = "/devices" |> secure_get("member-session") |> DashboardReadHTTP.call(opts)
    assert Plug.Conn.get_resp_header(devices, "set-cookie") == []
    [_, request_id] = Regex.run(~r/name="request_id" value="([^"]+)"/, devices.resp_body)

    body = URI.encode_query(%{"confirm" => "new_invitation", "request_id" => request_id})
    conn = %{Plug.Test.conn(:post, "/devices/invitation/new", body) | scheme: :https, port: 443}

    response =
      conn
      |> Plug.Conn.put_req_header(
        "cookie",
        "__Host-harklight=member-session"
      )
      |> Plug.Conn.put_req_header("origin", "https://www.example.com")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> DashboardReadHTTP.call(opts)

    assert response.status == 503
    # The modal opens over Devices.
    assert response.resp_body =~ "<h1>Devices</h1>"
    assert response.resp_body =~ ~s(<div class="scrim" data-refusal>)
    assert response.resp_body =~ "The invitation was not created"
    assert response.resp_body =~ "Harklight couldn’t create it just now."
    assert response.resp_body =~ "Try again"
    assert [invite_cookie] = Plug.Conn.get_resp_header(response, "set-cookie")
    assert invite_cookie =~ "__Host-harklight-invite=#{request_id}"
    refute response.resp_body =~ "harklight://join#"
  end

  test "plain HTTP and an invalid browser session disclose no device list", %{opts: opts} do
    plain = Plug.Test.conn(:get, "/devices")
    assert DashboardReadHTTP.call(plain, opts).status == 403

    invalid = "/devices" |> secure_get("unknown") |> DashboardReadHTTP.call(opts)
    assert invalid.status == 401
    refute invalid.resp_body =~ "Mike's iPad"
  end

  defp secure_get(path, session \\ nil) do
    conn = %{Plug.Test.conn(:get, path) | scheme: :https}

    if session do
      Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=#{session}")
    else
      conn
    end
  end

  defp json_post(path, body, session) do
    conn = %{Plug.Test.conn(:post, path, JSON.encode!(body)) | scheme: :https, port: 443}

    conn
    |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{session}")
    |> Plug.Conn.put_req_header("origin", "https://www.example.com")
    |> Plug.Conn.put_req_header("content-type", "application/json")
  end
end
