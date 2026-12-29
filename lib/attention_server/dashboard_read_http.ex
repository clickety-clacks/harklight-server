defmodule AttentionServer.DashboardReadHTTP do
  @moduledoc """
  Authenticated browser routes for the self-hosted device dashboard.

  A backend resolves an opaque browser session and rechecks owner authority for
  each invitation, exact pending request, and decision. A TLS listener supplies
  the pinned host; this plug never accepts a browser claim as owner authority.

  Options: `:expected_origin` fixes the origin that form posts, join checks and
  sign-in must come from (default: the request's own host and port, so a server
  behind a public front end names its public address here); `:hosted` selects
  the hosted wording, which never tells a person to ask an owner. Self-hosted
  mode serves the pinned web client with its local sign-in help;
  `:hosted_addresses` (hosted only) names where a browser goes without a usable
  Server session (`:sign_in`), after Sign out (`:sign_out`, defaulting to
  `:sign_in`) and for the Account link (`:account`).
  """

  @behaviour Plug

  import Plug.Conn

  alias AttentionServer.{
    ActivityText,
    BrowserAuth,
    ConnectionsSignInPage,
    DashboardBrand,
    DashboardConnections,
    DashboardView,
    DeviceProof,
    Diagnostics,
    InvitationPage,
    JSON,
    LocalSignInPage,
    Message
  }

  @cookie "__Host-harklight"
  @invite_cookie "__Host-harklight-invite"
  @invite_cookie_age 30 * 24 * 60 * 60
  @dashboard_csp "default-src 'none'; script-src 'self'; connect-src 'self'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; frame-ancestors 'none'"
  # Where a self-hosted browser lands after signing out or losing its session.
  # The sign-in page shows that it is signed out instead of an invalid link.
  @signed_out_path "/sign-in?signed_out=1"
  @web_client_csp "default-src 'none'; script-src 'self'; connect-src 'self'; " <>
                    "style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' blob: data:; " <>
                    "manifest-src 'self'; frame-src 'self'; base-uri 'none'; frame-ancestors 'none'"
  # The static frame that renders a message's inline HTML in a sandboxed
  # iframe. It runs the message's own scripts but can reach nothing else.
  @inline_frame_path "/app/inline-frame.html"
  @inline_frame_csp "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"
  @web_content_types %{
    ".html" => "text/html",
    ".js" => "text/javascript",
    ".css" => "text/css",
    ".woff2" => "font/woff2",
    ".woff" => "font/woff",
    ".map" => "application/json",
    ".webmanifest" => "application/manifest+json"
  }

  @impl Plug
  def init(opts) do
    backend = Keyword.fetch!(opts, :backend)
    skill_path = Keyword.fetch!(opts, :skill_path)
    hosted = Keyword.get(opts, :hosted, false) == true

    skill_path_saas =
      Keyword.get(opts, :skill_path_saas) ||
        sibling_skill_path(skill_path, "harklight-agent-saas")

    %{
      backend: backend,
      web_progress_supported: bundled_web_progress_supported?(),
      skill_path: skill_path,
      expected_origin: Keyword.get(opts, :expected_origin),
      hosted: hosted,
      invitations_configured: Keyword.get(opts, :invitations_configured, false),
      hosted_addresses:
        if(hosted, do: hosted_addresses(Keyword.get(opts, :hosted_addresses)), else: %{}),
      hosted_testflight_url:
        if(
          hosted,
          do: hosted_testflight_url(Keyword.get(opts, :hosted_testflight_url)),
          else: nil
        ),
      dashboard_fonts:
        Plug.Static.init(
          at: "/components/fonts",
          from: {:attention_server, "priv/dashboard/fonts"}
        ),
      web_static:
        Plug.Static.init(
          at: "/app",
          from: {:attention_server, "priv/static/app"},
          only: ~w(index.html inline-frame.html push-worker.js assets),
          content_types: web_asset_content_types(),
          cache_control_for_vsn_requests: "no-store",
          cache_control_for_etags: "no-store"
        ),
      skill_path_saas: skill_path_saas,
      skill_path_harklight: sibling_skill_path(skill_path, "harklight"),
      skill_path_core:
        Keyword.get(opts, :skill_path_core) ||
          Path.join(Path.dirname(Path.dirname(skill_path)), "core.md")
    }
  end

  defp sibling_skill_path(skill_path, name) do
    Path.join([Path.dirname(Path.dirname(skill_path)), name, "SKILL.md"])
  end

  defp hosted_addresses(addresses) when is_map(addresses) do
    sign_in = address(Map.get(addresses, :sign_in))

    %{
      sign_in: sign_in,
      sign_out: address(Map.get(addresses, :sign_out)) || sign_in,
      account: address(Map.get(addresses, :account))
    }
  end

  defp hosted_addresses(_), do: %{sign_in: nil, sign_out: nil, account: nil}

  defp hosted_testflight_url(url) when is_binary(url) do
    uri = URI.parse(url)

    if uri.scheme == "https" and uri.host == "testflight.apple.com" and
         uri.port in [nil, 443] and
         is_nil(uri.userinfo) and is_binary(uri.path) and
         String.starts_with?(uri.path, "/join/") and byte_size(uri.path) > byte_size("/join/"),
       do: url,
       else: nil
  rescue
    ArgumentError -> nil
  end

  defp hosted_testflight_url(_), do: nil

  defp address(url) when is_binary(url) and url != "", do: url
  defp address(_), do: nil

  @impl Plug
  def call(conn, opts) do
    AttentionServer.ActivityLog.put_address(conn.remote_ip)

    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("content-security-policy", content_security_policy(conn, opts))
      |> put_resp_header("referrer-policy", "no-referrer")
      |> put_resp_header("x-content-type-options", "nosniff")

    cond do
      conn.scheme != :https ->
        send_resp(conn, 403, "HTTPS required")

      conn.method == "GET" and conn.request_path == "/" and local_code_available?(opts) ->
        conn |> put_resp_header("location", "/inbox") |> send_resp(303, "")

      opts.hosted and conn.method in ["GET", "HEAD"] and
          match?(["components", "fonts" | _], conn.path_info) ->
        case Plug.Static.call(conn, opts.dashboard_fonts) do
          %{halted: true} = served -> served
          conn -> send_resp(conn, 404, "")
        end

      conn.method == "GET" and conn.request_path == "/sign-in/company" ->
        company_member_entry(conn, opts)

      conn.method == "GET" and conn.request_path == "/company-sign-in/callback" and company_member_callback?(conn, opts) ->
        company_member_callback(conn, opts)

      conn.method == "POST" and conn.request_path == "/invitation/company" ->
        company_invitation_start(conn, opts)

      conn.method == "GET" and conn.request_path == "/sign-in" ->
        sign_in_get(conn, opts)

      conn.method == "GET" and conn.request_path == "/sign-in/code.js" ->
        if local_code_available?(opts) do
          conn
          |> put_resp_content_type("text/javascript", "utf-8")
          |> send_resp(200, LocalSignInPage.script())
        else
          send_resp(conn, 404, "")
        end

      conn.method == "GET" and conn.request_path == "/sign-in/passkey.js" ->
        if local_code_available?(opts) do
          conn
          |> put_resp_content_type("text/javascript", "utf-8")
          |> send_resp(200, LocalSignInPage.passkey_script())
        else
          send_resp(conn, 404, "")
        end

      conn.method == "POST" and conn.request_path == "/sign-in/create/options" ->
        local_passkey_request(conn, opts, :claim_options)

      conn.method == "POST" and conn.request_path == "/sign-in/create/finish" ->
        local_passkey_request(conn, opts, :claim_finish)

      conn.method == "POST" and conn.request_path == "/sign-in/passkey/options" ->
        local_passkey_request(conn, opts, :assertion_options)

      conn.method == "POST" and conn.request_path == "/sign-in/passkey/finish" ->
        local_passkey_request(conn, opts, :assertion_finish)

      conn.method == "POST" and conn.request_path == "/devices/passkey/options" ->
        local_passkey_request(fetch_cookies(conn), opts, :registration_options)

      conn.method == "POST" and conn.request_path == "/devices/passkey/finish" ->
        local_passkey_request(fetch_cookies(conn), opts, :registration_finish)

      conn.method == "GET" and conn.request_path == "/invitation" ->
        if people?(opts) do
          conn
          |> connections_sign_in_csp()
          |> put_resp_content_type("text/html", "utf-8")
          |> send_resp(200, InvitationPage.html(company_available?(opts)))
        else
          send_resp(conn, 404, "")
        end

      conn.method == "GET" and conn.request_path == "/invitation.js" ->
        if people?(opts) do
          conn
          |> put_resp_content_type("text/javascript", "utf-8")
          |> send_resp(200, InvitationPage.script())
        else
          send_resp(conn, 404, "")
        end

      conn.method == "POST" and conn.request_path == "/invitation/open" ->
        invitation_request(conn, opts, :open_invitation)

      conn.method == "POST" and conn.request_path == "/invitation/passkey/options" ->
        invitation_request(conn, opts, :join_options)

      conn.method == "POST" and conn.request_path == "/invitation/passkey/finish" ->
        invitation_request(conn, opts, :join_finish)

      conn.method == "POST" and conn.request_path == "/sign-in/code" ->
        redeem_local_code(conn, opts)

      conn.method == "GET" and conn.request_path == "/sign-in.js" ->
        sign_in_script(conn, opts)

      conn.method == "POST" and conn.request_path == "/sign-in" ->
        redeem_sign_in(conn, opts)

      conn.method == "POST" and conn.request_path == "/sign-out" ->
        sign_out(fetch_cookies(conn), opts)

      conn.method == "GET" and conn.request_path == "/join" ->
        join_page(conn, opts)

      conn.method == "GET" and conn.request_path == "/join.js" ->
        join_script(conn, opts)

      conn.method == "POST" and conn.request_path == "/join/resolve" ->
        resolve_join(conn, opts)

      conn.method == "GET" and conn.request_path == "/agent-skills/SKILL.md" ->
        serve_skill_file(conn, opts.skill_path)

      conn.method == "GET" and
          conn.request_path == "/agent-skills/harklight-agent-saas/SKILL.md" ->
        serve_skill_file(conn, opts.skill_path_saas, fn skill ->
          String.replace(
            skill,
            "@HOSTED_APP_INSTALL@",
            hosted_app_install(opts.hosted_testflight_url)
          )
        end)

      conn.method == "GET" and conn.request_path == "/agent-skills/harklight/SKILL.md" ->
        serve_skill_file(conn, opts.skill_path_harklight)

      conn.method == "GET" and conn.request_path == "/agent-skills/core.md" ->
        serve_skill_file(conn, opts.skill_path_core)

      conn.method not in ["GET", "POST"] ->
        send_resp(conn, 405, "Method not allowed")

      true ->
        authenticated_request(fetch_cookies(conn), opts)
    end
  rescue
    error ->
      Diagnostics.failure(:dashboard_http, :request_dispatch, error, :outcome_unknown)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      Diagnostics.failure(:dashboard_http, :request_dispatch, {kind, reason}, :outcome_unknown)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp authenticated_request(conn, opts) do
    case session(conn, opts) do
      {:ok, cookie, principal} ->
        conn |> carry_account() |> route(opts |> Map.put(:principal, principal) |> Map.put(:browser_cookie, cookie), principal)

      {:error, :storage_unavailable} -> send_resp(conn, 503, "Session unavailable")
      _ -> no_session(conn, opts)
    end
  end

  # The first cookie with a live session, of the named account if one is named.
  defp session(conn, opts) do
    account = BrowserAuth.account(conn)

    Enum.reduce_while(BrowserAuth.cookies(conn), {:error, :invalid_session}, fn cookie, refused ->
      case backend_call(opts.backend, :resolve_session, cookie) do
        {:ok, principal} when is_nil(account) or :erlang.map_get(:person_id, principal) == account ->
          {:halt, {:ok, cookie, principal}}

        {:error, :storage_unavailable} = error ->
          {:halt, error}

        _ ->
          {:cont, refused}
      end
    end)
  end

  # A page opened for one account keeps naming it in its links, forms, scripts
  # and redirects on this origin.
  defp carry_account(conn) do
    case BrowserAuth.account(conn) do
      nil -> conn
      account -> register_before_send(conn, &name_account(&1, account))
    end
  end

  defp name_account(conn, account) do
    conn =
      case get_resp_header(conn, "location") do
        [location] -> put_resp_header(conn, "location", with_account(location, account, "&"))
        _ -> conn
      end

    case get_resp_header(conn, "content-type") do
      ["text/html" <> _] when conn.state == :set ->
        body =
          Regex.replace(
            ~r/(\s(?:href|action|src)=")([^"]*)"/,
            IO.iodata_to_binary(conn.resp_body),
            fn _, attribute, url -> attribute <> with_account(url, account, "&amp;") <> ~s(") end
          )

        %{conn | resp_body: body}

      _ ->
        conn
    end
  end

  defp with_account("//" <> _ = url, _account, _separator), do: url

  defp with_account("/" <> _ = url, account, separator) do
    [path | fragment] = String.split(url, "#", parts: 2)
    joiner = if String.contains?(path, "?"), do: separator, else: "?"
    Enum.join([path <> joiner <> account_query(account) | fragment], "#")
  end

  defp with_account(url, _account, _separator), do: url

  defp account_query(account), do: URI.encode_query(%{"account" => account})

  # Ends the named account's session in this browser, or the newest sign-in when
  # none is named, and clears only the cookies that held it.
  defp sign_out(conn, opts) do
    account = BrowserAuth.account(conn)
    newest = Map.get(conn.req_cookies, @cookie)

    with {:ok, %{"confirm" => "sign_out"}, conn} <- form(conn, opts, ~w(confirm)),
         {:ok, newest_person} <- session_person(opts, newest),
         person = account || newest_person,
         own = if(person, do: Map.get(conn.req_cookies, BrowserAuth.account_cookie(person))),
         {:ok, own_person} <- session_person(opts, own),
         newest? = is_nil(account) or newest_person == account,
         sessions =
           Enum.uniq(
             if(newest? and newest, do: [newest], else: []) ++
               if(own && own_person == person, do: [own], else: [])
           ),
         :ok <- end_sessions(opts, sessions) do
      conn = if newest?, do: BrowserAuth.delete_cookie(conn), else: conn

      conn =
        if own, do: BrowserAuth.delete_cookie(conn, BrowserAuth.account_cookie(person)), else: conn

      conn |> put_resp_header("location", signed_out_location(opts, person)) |> send_resp(303, "")
    else
      {:error, :storage_unavailable} -> send_resp(conn, 503, "Sign out unavailable")
      {_, _, conn} -> send_resp(conn, 403, "Sign out refused")
    end
  end

  defp session_person(_opts, nil), do: {:ok, nil}

  defp session_person(opts, cookie) do
    case backend_call(opts.backend, :session_person, cookie) do
      {:ok, person} -> {:ok, person}
      {:error, :storage_unavailable} = error -> error
      _ -> {:ok, nil}
    end
  end

  defp end_sessions(opts, sessions) do
    Enum.reduce_while(sessions, :ok, fn session, :ok ->
      case backend_call(opts.backend, :end_session, session) do
        :ok -> {:cont, :ok}
        _ -> {:halt, {:error, :storage_unavailable}}
      end
    end)
  end

  defp signed_out_location(%{hosted: false}, _person), do: @signed_out_path

  defp signed_out_location(%{hosted_addresses: addresses}, person) do
    location = addresses.sign_out || "/connections"

    # Only Hosted's own sign-out takes the account, not the sign-in page used
    # when no sign-out address is configured.
    if person && location not in [addresses.sign_in, "/connections"] do
      joiner = if String.contains?(location, "?"), do: "&", else: "?"
      location <> joiner <> account_query(person)
    else
      location
    end
  end

  # A request for an account that is not signed in here says so, and leaves the
  # other accounts' cookies alone. Otherwise a hosted deployment sends a browser
  # with no usable dashboard session to its sign-in page.
  defp no_session(%{method: "GET", request_path: "/api/connect-agent"} = conn, %{hosted: true}),
    do: send_levels_json(conn, %{"error" => "unauthorized"}, 401)

  defp no_session(conn, opts) do
    if BrowserAuth.account(conn),
      do: send_resp(conn, 401, "Sign in to view your devices"),
      else: no_browser_session(conn, opts)
  end

  defp no_browser_session(conn, %{hosted: true, hosted_addresses: %{sign_in: url}})
       when is_binary(url) do
    conn
    |> BrowserAuth.delete_cookie()
    |> put_resp_header("location", url)
    |> send_resp(303, "")
  end

  defp no_browser_session(conn, %{hosted: false} = opts) do
    cond do
      conn.method == "GET" and agent_connect_path?(conn.path_info) ->
        if local_code_available?(opts) do
          location = "/sign-in?" <> URI.encode_query(%{"return" => conn.request_path})
          conn |> put_resp_header("location", location) |> send_resp(303, "")
        else
          conn
          |> connections_sign_in_csp()
          |> put_resp_content_type("text/html", "utf-8")
          |> send_resp(401, ConnectionsSignInPage.link_html(self_hosted_sign_in_help_copy()))
        end

      conn.method == "GET" and conn.request_path == "/connections" ->
        if local_code_available?(opts) do
          conn |> put_resp_header("location", "/sign-in?return=connections") |> send_resp(303, "")
        else
          conn
          |> connections_sign_in_csp()
          |> put_resp_content_type("text/html", "utf-8")
          |> send_resp(401, ConnectionsSignInPage.link_html(self_hosted_sign_in_help_copy()))
        end

      conn.method == "GET" and self_hosted_page_request?(conn.request_path) and
          local_code_available?(opts) ->
        conn |> put_resp_header("location", "/sign-in") |> send_resp(303, "")

      self_hosted_page_request?(conn.request_path) ->
        conn
        |> connections_sign_in_csp()
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(401, self_hosted_sign_in_help_page())

      true ->
        send_resp(conn, 401, "Sign in to view your devices")
    end
  end

  defp no_browser_session(conn, _opts), do: send_resp(conn, 401, "Sign in to view your devices")

  defp agent_connect_path?(["account", "agents", "connect", ref]),
    do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, ref)

  defp agent_connect_path?(_), do: false

  defp self_hosted_page_request?(path) do
    path in ["/connections", "/devices", "/components", "/prioritization", "/inbox", "/settings", "/admin/activity"] or
      path in ["/people", "/company-sign-in"] or
      String.starts_with?(path, "/app/")
  end

  defp connections_sign_in_csp(conn) do
    put_resp_header(conn, "content-security-policy", @dashboard_csp <> "; font-src data:")
  end

  defp self_hosted_sign_in_help_page do
    ConnectionsSignInPage.html(
      ~s(<div class="alternatives">#{self_hosted_sign_in_help_copy()}<p><a href="/sign-in">Open a sign-in link</a></p></div>),
      "",
      heading: "Sign in to Harklight"
    )
  end

  defp self_hosted_sign_in_help_copy do
    ~s(<p>To get a new one-use sign-in link, ask the server owner to run <code>bin/harklight owner browser-sign-in</code> as shown in the packaged <code>SELF_HOST.md</code>.</p>) <>
      ~s(<p>Use the owner listener address for <code>--connect</code> and its certificate hostname for <code>--name</code>. The address can be loopback even when the certificate uses a DNS name. Verify that the command succeeded and wrote the link to a nonempty owner-private file. On <strong>Connections</strong>, paste the full link to sign in and return there.</p>)
  end

  # The web client uses same-origin fetch and server-sent events only.
  defp content_security_policy(%{request_path: @inline_frame_path}, %{hosted: false}),
    do: @inline_frame_csp

  defp content_security_policy(conn, %{hosted: false}) do
    if web_client_response?(conn.request_path),
      do: @web_client_csp,
      else: @dashboard_csp
  end

  defp content_security_policy(_conn, _opts), do: @dashboard_csp <> "; font-src 'self'"

  defp web_client_response?(path),
    do: path in ["/inbox", "/settings"] or String.starts_with?(path, "/app/")

  defp web_asset_content_types do
    case :code.priv_dir(:attention_server) do
      priv_dir when is_list(priv_dir) ->
        priv_dir
        |> List.to_string()
        |> Path.join("static/app/**/*")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Map.new(fn path ->
          {Path.basename(path),
           Map.get(@web_content_types, Path.extname(path), MIME.from_path(path))}
        end)

      _ ->
        %{}
    end
  end

  # Hosted-only page chrome: the Account link and the Sign out control.
  defp chrome(%{hosted: true, hosted_addresses: addresses} = opts),
    do: [
      hosted: true,
      account_url: addresses.account,
      sign_out: true,
      agent_enrollment_only: "email_code" in sign_in_methods(opts),
      testflight_url: opts.hosted_testflight_url
    ]

  defp chrome(opts) do
    local_code? = local_code_available?(opts)

    [
      prioritization: true,
      invitations_configured: opts.invitations_configured,
      sign_out: local_code?,
      local_sign_in_code: local_code?,
      agent_enrollment_only: local_code?,
      people: administrator?(opts),
      company_setup: company_administrator?(opts),
      company_members: company_available?(opts)
    ]
  end

  defp route(
         %{method: "GET", request_path: "/api/profile"} = conn,
         _opts,
         %{display_name: display_name}
       )
       when is_binary(display_name) do
    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> send_resp(200, JSON.encode!(%{"display_name" => display_name}))
  end

  defp route(
         %{method: "GET", request_path: "/api/profile"} = conn,
         %{hosted: false},
         _principal
       ),
       do:
         conn
         |> put_resp_content_type("application/json", "utf-8")
         |> send_resp(200, JSON.encode!(%{"display_name" => ""}))

  defp route(
         %{method: "GET", request_path: "/api/profile"} = conn,
         %{hosted: true},
         _principal
       ),
       do: send_resp(conn, 503, "Profile unavailable")

  defp route(
         %{method: "GET", request_path: "/app/config.json"} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    config = %{
      "accountUrl" => "",
      "sessionEndedPath" => @signed_out_path,
      "flags" => %{
        "webClient" => true,
        "attachments" => true,
        "answerForms" => true,
        "progressSeen" =>
          opts.web_progress_supported and web_progress_enabled?(opts.backend, principal)
      }
    }

    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> send_resp(200, JSON.encode!(config))
  end

  defp route(
         %{method: "GET", request_path: path} = conn,
         %{hosted: false} = opts,
         _principal
       )
       when path in ["/inbox", "/settings"] do
    serve_web_index(conn, opts)
  end

  defp route(
         %{method: "GET", request_path: "/app/"} = conn,
         %{hosted: false} = opts,
         _principal
       ),
       do: serve_web_index(conn, opts)

  defp route(
         %{method: "GET", path_info: ["app" | _]} = conn,
         %{hosted: false} = opts,
         _principal
       ),
       do: serve_web_static(conn, opts)

  defp route(%{method: "GET", request_path: "/devices/passkey"} = conn, opts, _principal) do
    if local_code_available?(opts) do
      conn
      |> connections_sign_in_csp()
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(200, LocalSignInPage.setup_html())
    else
      send_resp(conn, 404, "")
    end
  end

  defp route(%{method: "POST", request_path: "/devices/sign-in-code"} = conn, opts, principal) do
    if local_code_available?(opts) do
      case form(conn, opts, ~w(confirm)) do
        {:ok, %{"confirm" => "create_code"}, conn} ->
          case backend_call(opts.backend, :issue_owner_code, principal) do
            {:ok, %{"code" => code}} ->
              conn
              |> put_resp_content_type("text/html", "utf-8")
              |> send_resp(
                200,
                DashboardView.one_time_code(display_name(principal), code, chrome(opts))
              )

            _ ->
              send_resp(conn, 503, "One-time code unavailable")
          end

        _ ->
          send_resp(conn, 403, "One-time code request refused")
      end
    else
      send_resp(conn, 404, "")
    end
  end

  # Bookmarks of the page's earlier address keep working.
  defp route(%{method: "GET", request_path: "/devices"} = conn, _opts, _principal) do
    location =
      case conn.query_string do
        "" -> "/connections"
        query -> "/connections?" <> query
      end

    conn |> put_resp_header("location", location) |> send_resp(303, "")
  end

  defp route(%{method: "GET", request_path: "/connections"} = conn, opts, principal) do
    conn = fetch_query_params(conn)

    case send_devices_page(conn, opts, principal, 200,
           notice: &devices_notice(conn.query_params, &1)
         ) do
      :error -> send_resp(conn, 403, "Connections unavailable")
      conn -> conn
    end
  end

  defp route(
         %{method: "GET", path_info: ["devices", "rename", device_key]} = conn,
         opts,
         principal
       ) do
    case removable_device(opts, principal, device_key) do
      {:ok, device} ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          200,
          DashboardView.rename_device(display_name(principal), device, chrome(opts))
        )

      :error ->
        connection_failure(conn, opts, principal, 404, :not_found, nil, :rename)
    end
  end

  defp route(
         %{method: "POST", path_info: ["devices", "rename", device_key]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"name" => name}, conn} <- form(conn, opts, ~w(name), 4_096) do
      case removable_device(opts, principal, device_key) do
        {:ok, device} ->
          case backend_call(opts.backend, :rename_device, {principal, device_key, name}) do
            ok when ok == :ok or (is_tuple(ok) and elem(ok, 0) == :ok) ->
              conn |> put_resp_header("location", "/connections") |> send_resp(303, "")

            {:error, :invalid_name} ->
              connection_failure(conn, opts, principal, 400, :invalid_name, device, :rename,
                open_rename: {device_key, name}
              )

            {:error, reason} when reason in [:not_found, :forbidden] ->
              connection_failure(conn, opts, principal, 404, :not_found, device, :rename)

            _ ->
              connection_failure(
                conn,
                opts,
                principal,
                503,
                :storage_unavailable,
                device,
                :rename
              )
          end

        :error ->
          connection_failure(conn, opts, principal, 404, :not_found, nil, :rename)
      end
    else
      {_, _, conn} ->
        devices_refusal(
          conn,
          opts,
          principal,
          403,
          DashboardView.approval_refusal(:invalid_form, nil)
        )
    end
  end

  defp route(
         %{method: "GET", path_info: ["devices", "remove", device_key]} = conn,
         opts,
         principal
       ) do
    case removable_device(opts, principal, device_key) do
      {:ok, device} ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          200,
          DashboardView.remove_device_confirmation(display_name(principal), device, chrome(opts))
        )

      :error ->
        connection_failure(conn, opts, principal, 404, :not_found, nil, {:remove, device_key})
    end
  end

  defp route(
         %{method: "POST", path_info: ["devices", "remove", device_key]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"confirm" => "remove"}, conn} <- form(conn, opts, ~w(confirm)) do
      case removable_device(opts, principal, device_key) do
        {:ok, device} ->
          case backend_call(opts.backend, :revoke_device, {principal, device_key}) do
            :ok ->
              conn
              |> put_resp_header(
                "location",
                "/connections?removed=" <> URI.encode_www_form(device_key)
              )
              |> send_resp(303, "")

            {:error, reason} when reason in [:not_found, :forbidden] ->
              connection_failure(
                conn,
                opts,
                principal,
                409,
                :not_found,
                device,
                {:remove, device_key}
              )

            _ ->
              connection_failure(
                conn,
                opts,
                principal,
                503,
                :storage_unavailable,
                device,
                {:remove, device_key}
              )
          end

        :error ->
          connection_failure(conn, opts, principal, 409, :not_found, nil, {:remove, device_key})
      end
    else
      {_, _, conn} ->
        devices_refusal(
          conn,
          opts,
          principal,
          409,
          DashboardView.approval_refusal(:invalid_form, nil)
        )
    end
  end

  defp route(
         %{method: "GET", request_path: "/levels"} = conn,
         opts,
         principal
       ) do
    case backend_call(opts.backend, :levels, principal) do
      {:ok, result} ->
        send_levels_json(conn, result, 200)

      {:error, :storage_unavailable} ->
        send_resp(conn, 503, "Priority levels are unavailable.")

      _ ->
        send_resp(conn, 403, "Priority levels are unavailable.")
    end
  end

  defp route(
         %{method: "POST", request_path: "/levels"} = conn,
         opts,
         principal
       ) do
    case json_body(conn, opts, 1_048_576) do
      {:ok, %{"levels" => rows} = body, conn}
      when map_size(body) == 1 and is_list(rows) ->
        case backend_call(opts.backend, :save_levels, {principal, rows}) do
          {:ok, result} ->
            send_levels_json(conn, result, 200)

          {:error, :invalid_levels} ->
            send_resp(conn, 400, "The level table is invalid.")

          {:error, :storage_unavailable} ->
            send_resp(conn, 503, "The server could not save these levels.")

          {:error, :forbidden} ->
            send_resp(conn, 403, "Priority levels were refused.")

          _ ->
            send_resp(conn, 400, "The level table is invalid.")
        end

      # json_body refuses a foreign origin, content type or body as
      # {:error, conn}; any other body shape is {:ok, body, conn}.
      {:error, conn} ->
        send_resp(conn, 400, "The level table is invalid.")

      {:ok, _body, conn} ->
        send_resp(conn, 400, "The level table is invalid.")
    end
  end

  defp route(
         %{method: "GET", request_path: "/prioritization"} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    case backend_call(opts.backend, :prioritization, principal) do
      {:ok, settings} -> send_prioritization_page(conn, principal, settings, nil, 200, opts)
      _ -> send_resp(conn, 403, "Prioritization settings unavailable")
    end
  end

  defp route(
         %{method: "POST", request_path: "/prioritization"} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    case form(conn, opts, ~w(algorithm_id endpoint model), 8_192) do
      {:ok, %{"algorithm_id" => algorithm, "endpoint" => endpoint, "model" => model}, conn} ->
        case backend_call(
               opts.backend,
               :save_prioritization,
               {principal, algorithm, endpoint, model}
             ) do
          {:ok, _settings} ->
            conn |> put_resp_header("location", "/prioritization") |> send_resp(303, "")

          {:error, reason, settings} ->
            send_prioritization_page(
              conn,
              principal,
              settings,
              prioritization_error(reason),
              400,
              opts
            )

          {:error, reason} ->
            case backend_call(opts.backend, :prioritization, principal) do
              {:ok, settings} ->
                send_prioritization_page(
                  conn,
                  principal,
                  settings,
                  prioritization_error(reason),
                  if(reason == :storage_unavailable, do: 503, else: 400),
                  opts
                )

              _ ->
                send_resp(conn, 503, "Prioritization settings unavailable")
            end

          _ ->
            send_resp(conn, 503, "Prioritization settings unavailable")
        end

      {_, _, conn} ->
        send_resp(conn, 403, "Prioritization settings refused")
    end
  end

  defp route(%{method: "GET", request_path: "/devices/add"} = conn, _opts, _principal) do
    conn |> put_resp_header("location", "/connections") |> send_resp(303, "")
  end

  defp route(%{method: "GET", request_path: "/invitation-share.js"} = conn, _opts, _principal) do
    conn
    |> put_resp_content_type("text/javascript", "utf-8")
    |> send_resp(200, invitation_share_script())
  end

  defp route(%{method: "GET", request_path: "/dashboard.js"} = conn, _opts, _principal) do
    conn
    |> put_resp_content_type("text/javascript", "utf-8")
    |> send_resp(200, dashboard_script())
  end

  defp route(%{method: "GET", request_path: "/components.js"} = conn, _opts, _principal) do
    conn
    |> put_resp_content_type("text/javascript", "utf-8")
    |> send_resp(200, components_script())
  end

  # Hosted phones sign in and agents connect through web sign-in, so a Hosted
  # invitation could only enroll an agent: Hosted creates none.
  defp route(%{method: "POST", request_path: path} = conn, %{hosted: true}, _principal)
       when path in ["/devices/add", "/devices/invitation/new"],
       do: send_resp(conn, 404, "Not found")

  defp route(%{method: "POST", request_path: "/devices/add"} = conn, opts, principal) do
    case form(conn, opts, ~w(confirm)) do
      {:ok, %{"confirm" => "invite"}, conn} ->
        case Map.get(conn.req_cookies, @invite_cookie) do
          request_id when is_binary(request_id) ->
            if Message.uuid_v4?(request_id) do
              create_invitation(conn, opts, principal, request_id)
            else
              invitation_failure(
                conn,
                opts,
                principal,
                409,
                :recovery
              )
            end

          _ ->
            invitation_failure(
              conn,
              opts,
              principal,
              403,
              :recovery
            )
        end

      {_, _, conn} ->
        invitation_failure(
          conn,
          opts,
          principal,
          403,
          :unverified
        )
    end
  end

  defp route(%{method: "POST", request_path: "/devices/invitation/new"} = conn, opts, principal) do
    case form(conn, opts, ~w(confirm request_id)) do
      {:ok, %{"confirm" => "new_invitation", "request_id" => request_id}, conn} ->
        if Message.uuid_v4?(request_id) do
          conn
          |> put_invite_cookie(request_id)
          |> create_invitation(opts, principal, request_id)
        else
          invitation_failure(
            conn,
            opts,
            principal,
            403,
            :not_usable
          )
        end

      {_, _, conn} ->
        invitation_failure(
          conn,
          opts,
          principal,
          403,
          :unverified
        )
    end
  end

  defp route(%{method: "GET", path_info: ["devices", "waiting", code]} = conn, opts, principal) do
    with true <- valid_code?(code),
         {:ok, request} <- backend_call(opts.backend, :review_pending, {principal, code}) do
      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(
        200,
        DashboardView.review_pending(display_name(principal), code, request, chrome(opts))
      )
    else
      _ -> send_resp(conn, 404, "Request unavailable")
    end
  end

  defp route(
         %{method: "POST", path_info: ["devices", "waiting", code, action]} = conn,
         opts,
         principal
       )
       when action in ["approve", "decline"] do
    with :ok <- approval_origin(conn, opts),
         {:ok, fields, conn} <-
           form(
             conn,
             opts,
             {:one_of,
              [
                ~w(key deadline),
                ~w(key deadline label),
                ~w(key deadline senders),
                ~w(key deadline label senders)
              ]},
             32_768
           ),
         {:ok, request} <- approval_request(opts, principal, code, action, fields) do
      save_approval(conn, opts, principal, code, action, request, fields)
    else
      {:error, reason, conn} ->
        approval_failure(conn, opts, principal, reason, code)

      {:error, reason} ->
        approval_failure(conn, opts, principal, reason, code)
    end
  end

  defp route(
         %{method: "GET", request_path: "/api/connect-agent"} = conn,
         %{hosted: true} = opts,
         principal
       ) do
    content =
      DashboardView.hosted_agent_setup(
        "email_code" in sign_in_methods(opts),
        new_invitation_request?(conn),
        skill_version(opts.skill_path_harklight),
        skill_version(opts.skill_path_saas)
      )
      |> Map.put("agent_connected", agent_connected(opts.backend, principal))

    send_levels_json(conn, content, 200)
  end

  defp route(%{method: "GET", request_path: "/agent-skills"} = conn, _opts, _principal) do
    conn |> put_resp_header("location", "/components") |> send_resp(303, "")
  end

  defp route(%{method: "GET", request_path: "/components"} = conn, opts, principal) do
    {guide_version, guide_available?} = skill_info(opts.skill_path)
    {coding_version, coding_available?} = skill_info(opts.skill_path_harklight)
    page_chrome = chrome(opts)

    page_chrome =
      if opts.hosted,
        do: page_chrome,
        else:
          Keyword.put(page_chrome, :standalone_setup, %{
            origin: expected_origin(conn, opts),
            guide_available?: guide_available?,
            coding_available?: coding_available?
          })

    html =
      DashboardView.components(
        display_name(principal),
        guide_version,
        skill_version(opts.skill_path_saas),
        coding_version,
        page_chrome
      )

    conn
    |> put_resp_content_type("text/html", "utf-8")
    |> send_resp(200, html)
  end

  # A self-hosted Server's own approval page for browser Agent Connect. Hosted
  # serves this path from its account component.
  defp route(
         %{method: "GET", path_info: ["account", "agents", "connect", ref]} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    agent_connect_decision(conn, opts, principal, ref, :inspect)
  end

  defp route(
         %{method: "POST", path_info: ["account", "agents", "connect", ref]} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    case form(conn, opts, {:one_of, [~w(decision), ~w(decision connection_name)]}, 32_768) do
      {:ok, %{"decision" => decision} = fields, conn} when decision in ["approve", "decline"] ->
        agent_connect_decision(
          conn,
          opts,
          principal,
          ref,
          String.to_existing_atom(decision),
          fields["connection_name"]
        )

      {_, _, conn} ->
        send_resp(conn, 403, "Connection refused")
    end
  end

  defp route(
         %{method: "GET", path_info: ["admin", "agent-logs", kind]} = conn,
         %{hosted: false} = opts,
         principal
       )
       when kind in ["feedback", "intent"] do
    case backend_call(opts.backend, :agent_logs, {principal, String.to_existing_atom(kind)}) do
      {:ok, rows} ->
        conn
        |> put_resp_content_type("text/html")
        |> send_resp(
          200,
          DashboardView.agent_logs(display_name(principal), kind, rows, chrome(opts))
        )

      {:error, :forbidden} ->
        send_resp(conn, 403, "Forbidden")

      _ ->
        send_resp(conn, 503, "Logs unavailable")
    end
  end

  @activity_csv_header ~w(when_utc who what_happened where_from kind person_id about_person about_person_id device how detail)

  defp route(
         %{method: "GET", request_path: "/admin/activity"} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    conn = fetch_query_params(conn)

    before =
      case Integer.parse(to_string(conn.query_params["before"])) do
        {id, ""} when id > 0 and id < 9_223_372_036_854_775_807 -> id
        _ -> nil
      end

    activity(conn, opts, principal, {:page, before}, fn page ->
      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(200, DashboardView.activity(display_name(principal), page, chrome(opts)))
    end)
  end

  defp route(
         %{method: "GET", request_path: "/admin/activity.csv"} = conn,
         %{hosted: false} = opts,
         principal
       ) do
    activity(conn, opts, principal, {:older, nil}, fn rows ->
      conn =
        conn
        |> put_resp_content_type("text/csv", "utf-8")
        |> put_resp_header("content-disposition", ~s(attachment; filename="harklight-activity.csv"))
        |> send_chunked(200)

      case chunk(conn, csv_lines([@activity_csv_header])) do
        {:ok, conn} -> send_activity(conn, opts, principal, rows)
        _ -> conn
      end
    end)
  end

  defp route(%{method: "POST", request_path: "/connections/company"} = conn, opts, _principal) do
    with true <- company_available?(opts),
         {:ok, %{"confirm" => "link"}, conn} <- form(conn, opts, ~w(confirm)) do
      company_member_start(conn, opts, %{"purpose" => "link", "return" => "/connections"}, opts.browser_cookie, false)
    else
      {:error, _, conn} -> send_resp(conn, 400, "Link request refused")
      _ -> send_resp(conn, 404, "Not found")
    end
  end

  defp route(%{path_info: ["company-sign-in" | _]} = conn, opts, principal) do
    cond do
      opts.hosted or not local_code_available?(opts) -> send_resp(conn, 404, "Not found")
      not company_administrator?(opts) -> send_resp(conn, 403, "Forbidden")
      true -> company_route(conn, opts, principal)
    end
  end

  defp route(%{path_info: ["people" | _]} = conn, opts, principal) do
    cond do
      not people?(opts) -> send_resp(conn, 404, "Not found")
      administrator?(opts) -> people_route(conn, opts, principal)
      true -> send_resp(conn, 403, "Forbidden")
    end
  end

  defp route(conn, _opts, _principal), do: send_resp(conn, 404, "Not found")

  defp activity(conn, opts, principal, request, send) do
    case backend_call(opts.backend, :activity, {principal, request}) do
      {:ok, result} -> send.(result)
      {:error, :forbidden} -> send_resp(conn, 403, "Forbidden")
      {:error, :not_found} -> send_resp(conn, 404, "Not found")
      _ -> send_resp(conn, 503, "Activity unavailable")
    end
  end

  # The record is read a piece at a time, so a send never waits for all of it.
  defp send_activity(conn, _opts, _principal, []), do: conn

  defp send_activity(conn, opts, principal, rows) do
    with {:ok, conn} <- chunk(conn, csv_lines(Enum.map(rows, &activity_csv_row/1))),
         {:ok, older} <-
           backend_call(opts.backend, :activity, {principal, {:older, List.last(rows).id}}) do
      send_activity(conn, opts, principal, older)
    else
      # Cut the connection, so a partial file is not taken for the whole record.
      _ -> raise "activity copy interrupted"
    end
  end

  defp activity_csv_row(row) do
    [
      row.at_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      ActivityText.who(row),
      ActivityText.sentence(row),
      row.address,
      row.kind,
      row.actor_person_id,
      ActivityText.about(row),
      row.target_person_id,
      row.target_device_name,
      row.method,
      row.detail
    ]
  end

  defp csv_lines(lines),
    do: Enum.map(lines, fn line -> [Enum.map_intersperse(line, ",", &csv_field/1), "\r\n"] end)

  defp csv_field(value),
    do: [?", String.replace(to_string(value), "\"", "\"\""), ?"]

  defp agent_connect_decision(conn, opts, principal, ref, operation, connection_name \\ nil) do
    case backend_call(opts.backend, :agent_connect, {principal, operation, ref, connection_name}) do
      {:ok, %{"state" => "pending", "label" => label}} when operation == :inspect ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          200,
          DashboardView.agent_connect(display_name(principal), ref, label, chrome(opts))
        )

      {:ok, %{"state" => state}} ->
        agent_connect_result(conn, opts, principal, state)

      {:error, error} ->
        agent_connect_result(conn, opts, principal, to_string(error))

      _ ->
        agent_connect_result(conn, opts, principal, "unavailable")
    end
  end

  defp agent_connect_result(conn, opts, principal, outcome) do
    {status, html} =
      DashboardView.agent_connect_result(display_name(principal), outcome, chrome(opts))

    conn
    |> put_resp_content_type("text/html", "utf-8")
    |> send_resp(status, html)
  end

  defp approval_origin(conn, opts) do
    if trusted_form_origin?(conn, expected_origin(conn, opts)),
      do: :ok,
      else: {:error, :approval_invalid_origin}
  end

  defp approval_request(opts, principal, code, action, fields) do
    key = fields["key"]

    with true <- valid_code?(code) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key),
         {:ok, deadline} <- parse_deadline(fields["deadline"]),
         true <- action == "approve" or map_size(Map.drop(fields, ~w(key deadline))) == 0 do
      case backend_call(opts.backend, :review_pending, {principal, code}) do
        {:ok, %{key: ^key, expires_at: ^deadline} = request} -> {:ok, request}
        {:error, :storage_unavailable} = error -> error
        _ -> {:error, :approval_request_changed}
      end
    else
      _ -> {:error, :approval_invalid_binding}
    end
  end

  # Approval asks only for the connection name, prefilled with the name the
  # request sent. Sender IDs from an older page are accepted and ignored.
  defp save_approval(conn, opts, principal, code, action, request, fields) do
    result =
      if action == "decline",
        do:
          backend_call(
            opts.backend,
            :decline_pending,
            {principal, code, request.key, request.expires_at}
          ),
        else:
          backend_call(
            opts.backend,
            :approve_pending,
            {principal, code, request.key, request.expires_at, Map.get(fields, "label")}
          )

    done =
      if action == "decline",
        do: "/connections?declined=1",
        else: "/connections?connected=" <> URI.encode_www_form(request.key)

    case result do
      :ok ->
        conn |> put_resp_header("location", done) |> send_resp(303, "")

      {:ok, _} ->
        conn |> put_resp_header("location", done) |> send_resp(303, "")

      {:error, :storage_unavailable} ->
        approval_failure(conn, opts, principal, :storage_unavailable, code)

      {:error, reason} when reason in [:not_found, :expired, :revoked, :cancelled, :declined] ->
        approval_failure(conn, opts, principal, :approval_request_changed, code)

      _ ->
        approval_failure(conn, opts, principal, :approval_refused, code)
    end
  end

  # A refused or failed decision opens as a modal: over the approval page when
  # the request is still waiting to be decided again, otherwise over Connections.
  defp approval_failure(conn, opts, principal, reason, code) do
    Diagnostics.failure(:dashboard_http, :request_dispatch, reason, :rejected)
    refusal = DashboardView.approval_refusal(reason, code)

    with :storage_unavailable <- reason,
         true <- valid_code?(code),
         {:ok, request} <- backend_call(opts.backend, :review_pending, {principal, code}) do
      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(
        409,
        DashboardView.review_pending(display_name(principal), code, request, chrome(opts),
          refusal: refusal
        )
      )
    else
      _ -> devices_refusal(conn, opts, principal, 409, refusal)
    end
  end

  # The Connections page with a modal drawn over it.
  defp devices_refusal(conn, opts, principal, status, refusal, page \\ []) do
    case send_devices_page(conn, opts, principal, status, [refusal: refusal] ++ page) do
      :error ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          status,
          DashboardView.devices(display_name(principal), [], [], nil, chrome(opts),
            refusal: refusal
          )
        )

      conn ->
        conn
    end
  end

  defp send_devices_page(conn, opts, principal, status, page) do
    case backend_call(opts.backend, :list_devices, principal) do
      {:ok, %{person_name: name, devices: devices, waiting: waiting}}
      when is_list(devices) and is_list(waiting) ->
        new_form_request_id =
          Keyword.get_lazy(page, :new_request_id, fn ->
            if new_invitation_request?(conn), do: Ecto.UUID.generate()
          end)

        page =
          case Keyword.get(page, :notice) do
            notice when is_function(notice, 1) -> Keyword.put(page, :notice, notice.(devices))
            _ -> page
          end

        chrome = chrome(opts)

        page =
          if not opts.hosted and not Keyword.fetch!(chrome, :agent_enrollment_only),
            do: Keyword.put(page, :phone_request_id, Ecto.UUID.generate()),
            else: page

        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          status,
          DashboardView.devices(name, devices, waiting, new_form_request_id, chrome, page)
        )

      _ ->
        :error
    end
  end

  # The confirmation a finished change returns to Connections with, named from the
  # current list.
  defp devices_notice(%{"connected" => key}, devices) do
    case find_device(devices, key) do
      %{revoked: false} = device -> "#{device_label(device)} is connected."
      _ -> nil
    end
  end

  defp devices_notice(%{"removed" => key}, devices) do
    case find_device(devices, key) do
      %{revoked: true} = device -> "#{device_label(device)} was removed."
      _ -> nil
    end
  end

  defp devices_notice(%{"declined" => "1"}, _devices),
    do: "The request was declined. Nothing was connected."

  defp devices_notice(_params, _devices), do: nil

  defp find_device(devices, key) when is_binary(key),
    do: Enum.find(devices, &(Map.get(&1, :device_id) == key))

  defp find_device(_devices, _key), do: nil

  defp device_label(device), do: Map.get(device, :label) || "The connection"

  defp connection_failure(conn, opts, principal, status, reason, device, operation, page \\ []) do
    name = if device, do: device_label(device), else: "That connection"

    devices_refusal(
      conn,
      opts,
      principal,
      status,
      DashboardView.connection_refusal(reason, name, operation),
      page
    )
  end

  defp agent_connected({module, _} = backend, principal) do
    with true <- function_exported?(module, :agent_connected, 2),
         {:ok, value} when is_boolean(value) <- backend_call(backend, :agent_connected, principal) do
      value
    else
      _ -> nil
    end
  end

  defp agent_connected(_backend, _principal), do: nil

  defp new_invitation_request?(conn) do
    case Map.get(conn.req_cookies, @invite_cookie) do
      request_id when is_binary(request_id) -> not Message.uuid_v4?(request_id)
      _ -> true
    end
  end

  defp serve_web_index(conn, opts) do
    conn
    |> Map.put(:path_info, ["app", "index.html"])
    |> serve_web_static(opts)
  end

  defp serve_web_static(conn, opts) do
    case Plug.Static.call(conn, opts.web_static) do
      %{halted: true} = conn -> conn
      conn -> send_resp(conn, 404, "Not found")
    end
  end

  defp removable_device(opts, principal, device_key) do
    if DashboardConnections.valid_id?(device_key) do
      case backend_call(opts.backend, :list_devices, principal) do
        {:ok, %{devices: devices}} when is_list(devices) ->
          case Enum.find(devices, fn device ->
                 Map.get(device, :device_id) == device_key and
                   Map.get(device, :can_revoke) == true
               end) do
            nil -> :error
            device -> {:ok, device}
          end

        _ ->
          :error
      end
    else
      :error
    end
  end

  defp send_prioritization_page(conn, principal, settings, message, status, opts) do
    conn
    |> put_resp_content_type("text/html", "utf-8")
    |> send_resp(
      status,
      DashboardView.prioritization(display_name(principal), settings, message, chrome(opts))
    )
  end

  defp prioritization_error(:invalid_endpoint), do: "Enter a valid HTTPS Jev endpoint."
  defp prioritization_error(:invalid_model), do: "Enter a model name."
  defp prioritization_error(:storage_unavailable), do: "The server could not save these settings."
  defp prioritization_error(_), do: "The server could not update prioritization settings."

  defp hosted_app_install(nil), do: ""

  defp hosted_app_install(url) do
    "Harklight for iPhone is available through Apple's TestFlight app. " <>
      "On your iPhone, open the [Harklight TestFlight invitation](<#{url}>) and follow TestFlight's prompts to install Harklight. " <>
      "If you don't have TestFlight yet, install it from the App Store first."
  end

  defp serve_skill_file(conn, skill_path, render \\ &Function.identity/1) do
    case Diagnostics.result(
           :dashboard_http,
           :request_read,
           File.read(skill_path),
           :unavailable
         ) do
      {:ok, skill} ->
        conn
        |> put_resp_content_type("text/plain", "utf-8")
        |> send_resp(200, render.(skill))

      _ ->
        send_resp(conn, 503, "Skill unavailable")
    end
  end

  defp skill_version(skill_path) do
    {version, _available?} = skill_info(skill_path)
    version
  end

  defp skill_info(skill_path) do
    case File.read(skill_path) do
      {:ok, contents} ->
        case Regex.run(~r/^version:\s*"([^"]+)"/m, contents) do
          [_, version] -> {{:ok, version}, true}
          nil -> {:error, true}
        end

      {:error, _reason} ->
        {:error, false}
    end
  end

  # A waiting request created now has no deadline; the form carries "".
  defp parse_deadline(""), do: {:ok, nil}

  defp parse_deadline(value) do
    case Integer.parse(value) do
      {deadline, ""} -> {:ok, deadline}
      _ -> :error
    end
  end

  defp valid_code?(code), do: is_binary(code) and Regex.match?(~r/\A[A-Z2-7]{10}\z/, code)

  # Where the fix is a new invitation, the page behind the modal offers the
  # same new request; an uncertain failure keeps the same-request retry.
  defp invitation_failure(conn, opts, principal, status, reason) do
    request_id = Ecto.UUID.generate()
    refusal = DashboardView.invitation_refusal(reason, request_id, chrome(opts))

    page =
      if reason in [:recovery, :expired, :used, :not_usable, :unverified],
        do: [new_request_id: request_id],
        else: []

    devices_refusal(conn, opts, principal, status, refusal, page)
  end

  defp put_invite_cookie(conn, request_id) do
    put_resp_cookie(conn, @invite_cookie, request_id,
      secure: true,
      http_only: true,
      same_site: "Lax",
      path: "/",
      max_age: @invite_cookie_age
    )
  end

  defp create_invitation(conn, opts, principal, request_id) do
    case backend_call(opts.backend, :create_invitation, {principal, request_id}) do
      {:ok, invitation} ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          200,
          DashboardView.invitation(
            display_name(principal),
            invitation,
            Ecto.UUID.generate(),
            chrome(opts)
          )
        )

      {:error, :forbidden} ->
        invitation_failure(
          conn,
          opts,
          principal,
          403,
          :forbidden
        )

      {:error, :capacity} ->
        invitation_failure(
          conn,
          opts,
          principal,
          503,
          :capacity
        )

      {:error, :used} ->
        invitation_failure(
          conn,
          opts,
          principal,
          409,
          :used
        )

      {:error, :expired} ->
        invitation_failure(
          conn,
          opts,
          principal,
          409,
          :expired
        )

      {:error, :request_conflict} ->
        invitation_failure(
          conn,
          opts,
          principal,
          409,
          :not_usable
        )

      _ ->
        invitation_failure(
          conn,
          opts,
          principal,
          503,
          :unavailable
        )
    end
  end

  # The signed-in person is named by the readable label a hosted session carries,
  # or by the person identifier a self-hosted owner signed in as.
  defp display_name(principal) do
    case Map.get(principal, :display_name) do
      name when is_binary(name) -> name
      _ -> principal.person_id
    end
  end

  defp expected_origin(conn, opts), do: AttentionServer.BrowserOrigin.expected(conn, opts)

  defp form(conn, opts, keys, limit \\ 512) do
    with true <- trusted_form_origin?(conn, expected_origin(conn, opts)),
         [content_type] <- get_req_header(conn, "content-type"),
         true <- form_content_type?(content_type) do
      case read_body(conn, length: limit, read_length: limit) do
        {:ok, body, conn} ->
          try do
            fields = URI.decode_query(body)

            accepted_keys =
              case keys do
                {:one_of, choices} -> choices
                keys -> [keys]
              end

            if Enum.any?(accepted_keys, &(Enum.sort(Map.keys(fields)) == Enum.sort(&1))),
              do: {:ok, fields, conn},
              else: {:error, :invalid_form, conn}
          rescue
            error ->
              Diagnostics.failure(:dashboard_http, :request_read, error, :rejected)
              {:error, :invalid_form, conn}
          end

        {:more, _, conn} ->
          {:error, :invalid_form, conn}

        {:error, reason} ->
          Diagnostics.failure(:dashboard_http, :request_read, reason, :rejected)
          {:error, :invalid_form, conn}

        other ->
          Diagnostics.failure(:dashboard_http, :request_read, other, :rejected)
          {:error, :invalid_form, conn}
      end
    else
      _ -> {:error, :invalid_form, conn}
    end
  rescue
    error ->
      Diagnostics.failure(:dashboard_http, :request_read, error, :rejected)
      {:error, :invalid_form, conn}
  end

  defp json_body(conn, opts, limit) do
    with true <- trusted_form_origin?(conn, expected_origin(conn, opts)),
         [content_type] <- get_req_header(conn, "content-type"),
         true <- json_content_type?(content_type) do
      case read_body(conn, length: limit, read_length: limit) do
        {:ok, body, conn} ->
          case JSON.decode_line(body <> "\n", limit + 1) do
            {:ok, value} when is_map(value) and not is_struct(value) -> {:ok, value, conn}
            _ -> {:error, conn}
          end

        {:more, _, conn} ->
          {:error, conn}

        {:error, _reason} ->
          {:error, conn}

        _ ->
          {:error, conn}
      end
    else
      _ -> {:error, conn}
    end
  rescue
    _ -> {:error, conn}
  end

  defp json_content_type?(value) when is_binary(value) do
    case String.split(value, ";", trim: true) |> Enum.map(&String.trim/1) do
      [type] ->
        String.downcase(type) == "application/json"

      [type, charset] ->
        String.downcase(type) == "application/json" and
          String.downcase(charset) == "charset=utf-8"

      _ ->
        false
    end
  end

  defp json_content_type?(_), do: false

  defp send_levels_json(conn, body, status) do
    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> send_resp(status, JSON.encode!(body))
  end

  defp trusted_form_origin?(conn, expected_origin) do
    case get_req_header(conn, "origin") do
      [^expected_origin] ->
        true

      origin when origin in [["null"], []] ->
        # A no-referrer HTML form navigation can carry Origin: null. Fetch
        # metadata still binds that navigation to this exact origin; a
        # cross-site form cannot supply same-origin in a browser.
        get_req_header(conn, "sec-fetch-site") == ["same-origin"] and
          get_req_header(conn, "sec-fetch-mode") == ["navigate"]

      _ ->
        false
    end
  end

  defp form_content_type?(value) do
    case String.split(value, ";", trim: true) |> Enum.map(&String.trim/1) do
      [type] ->
        String.downcase(type) == "application/x-www-form-urlencoded"

      [type, charset] ->
        String.downcase(type) == "application/x-www-form-urlencoded" and
          String.downcase(charset) == "charset=utf-8"

      _ ->
        false
    end
  end

  defp sign_in_get(
         conn,
         %{hosted: true, hosted_addresses: %{sign_in: url}, backend: {module, _}} = opts
       )
       when is_binary(url) do
    conn = fetch_query_params(conn)

    with %{"return" => "app", "transaction" => transaction} <- conn.query_params,
         true <- DeviceProof.secret?(transaction),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :local_methods, 2),
         {:ok, methods} <- backend_call(opts.backend, :local_methods, nil),
         true <- "email_code" in methods do
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")
      query = Map.merge(query, %{"return" => "app", "transaction" => transaction})
      method = conn.query_params["method"]
      query = if method in methods, do: Map.put(query, "method", method), else: query

      location = URI.to_string(%{uri | query: URI.encode_query(query)})
      conn |> put_resp_header("location", location) |> send_resp(303, "")
    else
      _ -> sign_in_page(conn, opts)
    end
  end

  defp sign_in_get(conn, opts) do
    if local_code_available?(opts) do
      {:ok, methods} = backend_call(opts.backend, :local_methods, nil)
      conn = fetch_query_params(conn)
      signed_out? = conn.query_params["signed_out"] == "1"

      connections? = conn.query_params["return"] == "connections"
      conn = connections_sign_in_csp(conn)

      code_path = "/sign-in?" <> URI.encode_query(Map.put(conn.query_params, "method", "code"))

      setup = conn.query_params["setup"]

      unclaimed =
        if conn.query_params["method"] != "code",
          do: backend_call(opts.backend, :local_passkey, {:unclaimed, setup && %{"setup" => setup}})

      page =
        case unclaimed do
          {:ok, true} -> LocalSignInPage.create_html(connections?, code_path)
          {:ok, :setup_link_required} -> LocalSignInPage.setup_link_html(code_path)
          _ -> LocalSignInPage.html("passkey" in methods, signed_out?, connections?, company_available?(opts))
        end

      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(200, page)
    else
      sign_in_page(conn, opts)
    end
  end

  # A hosted page with a sign-in address carries a hidden link back to it that
  # the script shows when the one-use link fails. Self-hosted output is unchanged.
  defp sign_in_page(conn, opts) do
    again =
      case opts do
        %{hosted: true, hosted_addresses: %{sign_in: url}} when is_binary(url) ->
          ~s(<p><a id="sign-in-again" href="#{Plug.HTML.html_escape(url)}" hidden>Sign in again</a></p>)

        _ ->
          ""
      end

    self_hosted_help =
      if opts.hosted,
        do: "",
        else: ~s(<div class="alternatives">#{self_hosted_sign_in_help_copy()}</div>)

    html =
      ConnectionsSignInPage.html(
        ~s(<p id="status" role="status">Checking your one-use link…</p>#{again}#{self_hosted_help}),
        ~s(<script src="/sign-in.js" defer></script>),
        heading: "Sign in to Harklight"
      )

    conn = if opts.hosted, do: conn, else: connections_sign_in_csp(conn)
    conn |> put_resp_content_type("text/html", "utf-8") |> send_resp(200, html)
  end

  defp sign_in_script(conn, %{hosted: true}) do
    script =
      ~S|const status=document.getElementById("status");const again=document.getElementById("sign-in-again");const fail=message=>{status.textContent=message;if(again){again.hidden=false}};const token=location.hash.slice(1);history.replaceState(null,"",location.pathname);if(!/^hbs1_[0-9a-f]{64}$/.test(token)){fail("This sign-in link is invalid.")}else{fetch("/sign-in",{method:"POST",headers:{"content-type":"text/plain"},credentials:"same-origin",body:token}).then(r=>{if(r.status===204){location.replace("/inbox")}else{fail("This sign-in link is expired or already used.")}}).catch(()=>{fail("The server could not be reached.")})}|

    conn |> put_resp_content_type("text/javascript", "utf-8") |> send_resp(200, script)
  end

  defp sign_in_script(conn, _opts) do
    script =
      ConnectionsSignInPage.link_script()

    conn |> put_resp_content_type("text/javascript", "utf-8") |> send_resp(200, script)
  end

  defp invitation_share_script do
    ~S"""
    const link = document.getElementById("tappable-link");
    const full = document.getElementById("join-link");
    const status = document.getElementById("share-status");
    const share = document.getElementById("share-invitation");

    if (link && status && share) {
      if (!navigator.share || (navigator.canShare && !navigator.canShare({text: link.value}))) {
        share.hidden = true;
      }

      share.addEventListener("click", async () => {
        try {
          await navigator.share({text: link.value});
          status.textContent = "Share sheet finished.";
        } catch (error) {
          status.textContent = error && error.name === "AbortError"
            ? "Sharing cancelled."
            : "Sharing unavailable.";
        }
      });
    }

    const copyFields = [
      ["copy-invitation", link, "Tappable invitation copied.", "tappable link"],
      ["copy-full-invitation", full, "Full invitation copied.", "full link"],
      ["copy-link", link, "Link copied.", "link"],
    ];

    for (const [id, field, copied, label] of copyFields) {
      const button = document.getElementById(id);
      if (!button || !field || !status) continue;

      button.addEventListener("click", async () => {
        try {
          await navigator.clipboard.writeText(field.value ?? field.textContent);
          status.textContent = copied;
        } catch (_error) {
          if (field instanceof HTMLInputElement) {
            field.focus();
            field.select();
          } else {
            const range = document.createRange();
            range.selectNodeContents(field);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
          }
          status.textContent = `Automatic copy is unavailable. The ${label} is selected.`;
        }
      });
    }
    """
  end

  # Row menus, rename and remove in the row, and the modal the server draws,
  # as on Hosted's account pages. Without it the pages still work: menus are
  # <details>, Rename and Remove… open their own pages and Close is a link.
  defp dashboard_script do
    ~S"""
    (() => {
      // ---- Row actions menus: <details class="rowmenu">, a disclosure with its
      // actions as buttons. Without JavaScript the details element still opens.
      const menus = () => document.querySelectorAll("details.rowmenu[open]");
      const items = (menu) => Array.from(menu.querySelectorAll(".rowmenu-list .item"));
      const closeMenu = (menu, refocus) => {
        if (!menu.open) return;
        menu.open = false;
        if (refocus) menu.querySelector("summary").focus();
      };
      const openMenu = (menu) => {
        menus().forEach((other) => { if (other !== menu) closeMenu(other, false); });
        menu.open = true;
      };
      document.addEventListener("toggle", (event) => {
        const menu = event.target;
        if (!(menu instanceof HTMLDetailsElement) || !menu.classList.contains("rowmenu") || !menu.open) return;
        menus().forEach((other) => { if (other !== menu) closeMenu(other, false); });
      }, true);
      document.addEventListener("keydown", (event) => {
        const summary = event.target.closest && event.target.closest("details.rowmenu > summary");
        if (summary && (event.key === "Enter" || event.key === " " || event.key === "ArrowDown")) {
          // From the keyboard, open at once and put focus on the first action.
          event.preventDefault();
          const menu = summary.parentElement;
          if (menu.open && event.key !== "ArrowDown") { closeMenu(menu, true); return; }
          openMenu(menu);
          (items(menu)[0] || summary).focus();
          return;
        }
        const menu = event.target.closest && event.target.closest("details.rowmenu[open]");
        if (!menu) return;
        const list = items(menu);
        const at = list.indexOf(document.activeElement);
        if (event.key === "Escape") {
          event.preventDefault();
          event.stopPropagation();
          closeMenu(menu, true);
        } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
          event.preventDefault();
          const step = event.key === "ArrowDown" ? 1 : -1;
          list[(at + step + list.length) % list.length].focus();
        } else if (event.key === "Home" || event.key === "End") {
          event.preventDefault();
          list[event.key === "Home" ? 0 : list.length - 1].focus();
        }
      });
      document.addEventListener("keyup", (event) => {
        // Space activates on key up; the key down above already toggled the menu.
        if (event.key === " " && event.target.closest && event.target.closest("details.rowmenu > summary")) event.preventDefault();
      });
      document.addEventListener("click", (event) => {
        menus().forEach((menu) => { if (!menu.contains(event.target)) closeMenu(menu, false); });
      });
      document.addEventListener("focusout", (event) => {
        const menu = event.target.closest && event.target.closest("details.rowmenu[open]");
        if (menu && event.relatedTarget && !menu.contains(event.relatedTarget)) closeMenu(menu, false);
      });

      // ---- Destructive row actions: the first press opens the confirmation in the
      // row; only its filled button sends the form.
      document.addEventListener("click", (event) => {
        const trigger = event.target.closest("[data-confirm]");
        if (trigger) {
          const panel = document.getElementById(trigger.dataset.confirm);
          if (!panel) return;
          event.preventDefault();
          const menu = trigger.closest("details.rowmenu");
          if (menu) menu.open = false;
          panel.hidden = false;
          panel.returnFocus = menu ? menu.querySelector("summary") : trigger;
          const cancel = panel.querySelector("[data-confirm-cancel]");
          if (cancel) cancel.focus();
          return;
        }
        const cancel = event.target.closest("[data-confirm-cancel]");
        if (cancel) {
          const panel = cancel.closest(".confirm");
          panel.hidden = true;
          if (panel.returnFocus) panel.returnFocus.focus();
        }
      });
      // ---- Rename, opened in the row (without JavaScript, the link opens a page).
      document.addEventListener("click", (event) => {
        const trigger = event.target.closest("[data-rename]");
        if (trigger) {
          const panel = document.getElementById(trigger.dataset.rename);
          if (!panel) return;
          event.preventDefault();
          const menu = trigger.closest("details.rowmenu");
          if (menu) menu.open = false;
          panel.hidden = false;
          panel.returnFocus = menu ? menu.querySelector("summary") : trigger;
          const field = panel.querySelector("input[type=text]");
          if (field) { field.focus(); field.select(); }
          return;
        }
        const cancel = event.target.closest("[data-rename-cancel]");
        if (cancel) {
          const panel = cancel.closest(".rename");
          panel.hidden = true;
          if (panel.returnFocus) panel.returnFocus.focus();
        }
      });
      document.addEventListener("keydown", (event) => {
        if (event.key !== "Escape") return;
        const panel = event.target.closest && event.target.closest(".rename:not([hidden])");
        if (panel) { event.preventDefault(); panel.querySelector("[data-rename-cancel]").click(); }
      });
      document.addEventListener("keydown", (event) => {
        if (event.key !== "Escape") return;
        const panel = event.target.closest && event.target.closest(".confirm:not([hidden])");
        if (panel && panel.querySelector("[data-confirm-cancel]")) panel.querySelector("[data-confirm-cancel]").click();
      });

      // ---- The refusal modal, drawn by the server over the page the person was on.
      const scrim = document.querySelector("[data-refusal]");
      if (!scrim) return;
      const modal = scrim.querySelector(".modal");
      const close = scrim.querySelector("[data-modal-close]");
      const behind = Array.from(document.body.children).filter((el) => el !== scrim && el.tagName !== "SCRIPT");
      const closeHref = close.getAttribute("href");
      try {
        // A refusal answered a form post: reloading should show the page, not send it again.
        const target = new URL(closeHref, location.href);
        if (closeHref !== "#" && target.origin === location.origin && target.href !== location.href) {
          history.replaceState(null, "", target.pathname + target.search);
        }
      } catch (error) { /* keep the address as it is */ }
      behind.forEach((el) => el.setAttribute("inert", ""));
      document.body.classList.add("modal-open");
      const focusables = () => Array.from(modal.querySelectorAll("a[href], button:not([disabled])"));
      (modal.querySelector("[data-modal-primary]") || close).focus();
      const dismiss = (then) => {
        scrim.remove();
        behind.forEach((el) => el.removeAttribute("inert"));
        document.body.classList.remove("modal-open");
        const next = then || document.querySelector("[data-after-refusal]");
        if (next) {
          next.focus();
          if (next.select) next.select();
          next.scrollIntoView({ block: "center" });
        }
      };
      close.addEventListener("click", (event) => { event.preventDefault(); dismiss(); });
      const focusTarget = modal.querySelector("[data-modal-focus]");
      if (focusTarget) {
        focusTarget.addEventListener("click", (event) => {
          const field = document.getElementById(focusTarget.dataset.modalFocus);
          if (!field) return;
          event.preventDefault();
          dismiss(field);
        });
      }
      scrim.addEventListener("click", (event) => { if (event.target === scrim) dismiss(); });
      document.addEventListener("keydown", (event) => {
        if (!scrim.isConnected) return;
        if (event.key === "Escape") { event.preventDefault(); dismiss(); }
        if (event.key === "Tab") {
          const list = focusables();
          const at = list.indexOf(document.activeElement);
          if (event.shiftKey && at <= 0) { event.preventDefault(); list[list.length - 1].focus(); }
          else if (!event.shiftKey && at === list.length - 1) { event.preventDefault(); list[0].focus(); }
        }
      });
    })();
    """
  end

  defp components_script do
    ~S"""
    const code = document.querySelector("#install-command code");
    const copy = document.getElementById("copy-install-command");
    const status = document.getElementById("install-copy-status");

    if (code && copy && status) {
      copy.addEventListener("click", async () => {
        const command = code.textContent.trim();

        try {
          await navigator.clipboard.writeText(command);
          status.textContent = "Command copied.";
        } catch (_error) {
          selectForCopy(code);
          status.textContent = "Automatic copy is unavailable. The command is selected.";
        }
      });
    }

    for (const button of document.querySelectorAll("[data-copy-instructions]")) {
      const instructions = document.getElementById(button.getAttribute("aria-controls"));
      const feedback = button.nextElementSibling;

      button.addEventListener("click", async () => {
        try {
          await navigator.clipboard.writeText(instructions.textContent.trim());
          feedback.textContent = "Instructions copied.";
        } catch (_error) {
          selectForCopy(instructions);
          feedback.textContent = "Automatic copy is unavailable. The instructions are selected.";
        }
      });
    }

    function selectForCopy(element) {
      const range = document.createRange();
      range.selectNodeContents(element);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
    }
    """
  end

  defp join_page(conn, %{hosted: true}) do
    html =
      ~s|<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Connect an iPhone</title>#{DashboardBrand.favicon()}</head><body><main>#{DashboardBrand.lockup(decorative: true)}<h1>Connect an iPhone</h1><p>Open the Harklight app on your iPhone and sign in to your Hosted account. See the <a href="/account/setup#phone">Hosted iPhone setup steps</a>.</p><p>If you have an older device invitation, reopen the original link on your iPhone. When the link is ready, choose <strong>Open in Harklight</strong> and follow the prompts in the app.</p><p id="join-status" role="status">Checking link…</p><noscript>Opening an older device link requires JavaScript.</noscript><p id="join-details"></p><a id="open-harklight" hidden>Open in Harklight</a><p>To use Harklight on the Web, <a href="/account/sign-in">sign in to your Hosted account</a>.</p><h2>Agent CLI setup</h2><p>To connect an agent, follow the <a href="/agent-skills/harklight-agent-saas/SKILL.md">Hosted Agent guide</a>. Setup opens a page where you sign in and approve the connection; no invitation is needed.</p></main><script src="/join.js" defer></script></body></html>|

    conn |> put_resp_content_type("text/html", "utf-8") |> send_resp(200, html)
  end

  defp join_page(conn, _opts) do
    html =
      ~s|<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Join Harklight</title>#{DashboardBrand.favicon()}</head><body><main>#{DashboardBrand.lockup(decorative: true)}<h1>Join Harklight</h1><p id="join-status" role="status">Checking invitation…</p><noscript>This invitation needs JavaScript. Ask the account owner for the full invitation link.</noscript><p id="join-details"></p><p>Install the Harklight iPhone app first. Then reopen the original invitation on the iPhone and tap Open in Harklight when the invitation is ready. Check the account and trust details before choosing Join.</p><a id="open-harklight" hidden>Open in Harklight</a><p>After joining, ask the account owner to match the code shown in the app to the request in Connections and approve that request separately.</p></main><script src="/join.js" defer></script></body></html>|

    conn |> put_resp_content_type("text/html", "utf-8") |> send_resp(200, html)
  end

  defp join_script(conn, %{hosted: true}) do
    script =
      ~S"""
      const status = document.getElementById("join-status");
      const details = document.getElementById("join-details");
      const open = document.getElementById("open-harklight");
      const token = location.hash.slice(1);
      history.replaceState(null, "", location.pathname);

      if (!/^[0-9a-f]{64}$/.test(token)) {
        status.textContent = "This invitation link is invalid.";
      } else {
        fetch("/join/resolve", {
          method: "POST",
          headers: {"content-type": "text/plain"},
          credentials: "omit",
          cache: "no-store",
          body: token
        }).then(async response => {
          if (response.status === 503) {
            status.textContent = "The server could not check this invitation.";
            return;
          }
          if (!response.ok) {
            const reason = response.status === 410 ? await response.text() : "";
            status.textContent = reason === "Invitation reissue required"
              ? "This older device link can no longer be used. Open Harklight on your iPhone and sign in."
              : "This invitation is expired, used, or unavailable.";
            return;
          }
          const invitation = await response.json();
          if (typeof invitation.join_url !== "string" || !invitation.join_url.startsWith("harklight://join#")) {
            throw new Error("invalid invitation");
          }
          const account = typeof invitation.account_label === "string" ? invitation.account_label : "The account";
          const expiry = invitation.expires_at == null
            ? "No expiry"
            : "expires " + new Date(invitation.expires_at).toLocaleString();
          details.textContent = account + " on " + invitation.server_name + "; " + expiry + ".";
          open.href = invitation.join_url;
          open.hidden = false;
          status.textContent = "Invitation ready.";
        }).catch(() => {
          status.textContent = "The invitation could not be checked.";
        });
      }
      """

    conn |> put_resp_content_type("text/javascript", "utf-8") |> send_resp(200, script)
  end

  defp join_script(conn, _opts) do
    script =
      ~S"""
      const status = document.getElementById("join-status");
      const details = document.getElementById("join-details");
      const open = document.getElementById("open-harklight");
      const token = location.hash.slice(1);
      history.replaceState(null, "", location.pathname);

      if (!/^[0-9a-f]{64}$/.test(token)) {
        status.textContent = "This invitation link is invalid. Ask the account owner for a new one.";
      } else {
        fetch("/join/resolve", {
          method: "POST",
          headers: {"content-type": "text/plain"},
          credentials: "omit",
          cache: "no-store",
          body: token
        }).then(async response => {
          if (response.status === 503) {
            status.textContent = "The server could not check this invitation. Reopen the same link and try again.";
            return;
          }
          if (!response.ok) {
            const reason = response.status === 410 ? await response.text() : "";
            status.textContent = reason === "Invitation reissue required"
              ? "This invitation is from an older Harklight Server. Ask the account owner for a new invitation."
              : "This invitation is expired, used, or unavailable. Ask the account owner for a new one.";
            return;
          }
          const invitation = await response.json();
          if (typeof invitation.join_url !== "string" || !invitation.join_url.startsWith("harklight://join#")) {
            throw new Error("invalid invitation");
          }
          const expiry = invitation.expires_at == null
            ? "No expiry"
            : "expires " + new Date(invitation.expires_at).toLocaleString();
          details.textContent = "Account " + invitation.person_id + " on " + invitation.server_name + "; " + expiry + ".";
          open.href = invitation.join_url;
          open.hidden = false;
          status.textContent = "Invitation ready. Open it in Harklight, then review the account and trust details before joining.";
        }).catch(() => {
          status.textContent = "The invitation could not be checked. Reopen the original link or ask the owner for help.";
        });
      }
      """

    conn |> put_resp_content_type("text/javascript", "utf-8") |> send_resp(200, script)
  end

  defp resolve_join(conn, opts) do
    expected_origin = expected_origin(conn, opts)

    with [^expected_origin] <- get_req_header(conn, "origin"),
         ["text/plain"] <- get_req_header(conn, "content-type") do
      case read_body(conn, length: 128, read_length: 128) do
        {:ok, token, conn} ->
          if byte_size(token) == 64 and Regex.match?(~r/\A[0-9a-f]{64}\z/, token) do
            case backend_call(opts.backend, :resolve_invitation, token) do
              {:ok, invitation} ->
                conn
                |> put_resp_content_type("application/json")
                |> send_resp(200, JSON.encode!(invitation))

              {:error, reason} when reason in [:used, :expired] ->
                send_resp(conn, 410, "Invitation no longer available")

              {:error, :reissue_required} ->
                send_resp(conn, 410, "Invitation reissue required")

              {:error, :storage_unavailable} ->
                send_resp(conn, 503, "Invitation check unavailable; try the same link again")

              _ ->
                send_resp(conn, 404, "Invitation unavailable")
            end
          else
            send_resp(conn, 400, "Invalid invitation request")
          end

        {:more, _, conn} ->
          send_resp(conn, 400, "Invalid invitation request")

        _ ->
          send_resp(conn, 400, "Invalid invitation request")
      end
    else
      _ -> send_resp(conn, 400, "Invalid invitation request")
    end
  end

  defp local_code_available?(%{hosted: false} = opts), do: "owner_code" in sign_in_methods(opts)

  defp local_code_available?(_opts), do: false

  defp sign_in_methods(%{backend: {module, _} = backend}) do
    with true <- Code.ensure_loaded?(module) and function_exported?(module, :local_methods, 2),
         {:ok, methods} <- backend_call(backend, :local_methods, nil) do
      methods
    else
      _ -> []
    end
  end

  defp sign_in_methods(_opts), do: []

  # One line for each sign-in this dashboard completed or refused. Adding a
  # passkey to a signed-in browser is not a sign-in.
  defp record_sign_in(conn, %{backend: {module, _} = backend}, outcome, method, hints) do
    if function_exported?(module, :record_sign_in, 2) do
      event =
        Map.merge(hints, %{
          kind: if(outcome == :ok, do: "sign_in", else: "sign_in_failed"),
          method: method,
          address: conn.remote_ip,
          detail: hints[:detail] || if(outcome != :ok, do: to_string(outcome))
        })

      backend_call(backend, :record_sign_in, event)
    end

    :ok
  end

  defp record_sign_in(_conn, _opts, _outcome, _method, _hints), do: :ok

  # A first set-up refused for the setup secret ends at the options step.
  defp passkey_method(:claim_options), do: "first passkey set-up"
  defp passkey_method(:claim_finish), do: "first passkey set-up"
  defp passkey_method(:assertion_finish), do: "passkey"
  defp passkey_method(_), do: nil

  defp record_passkey(conn, opts, operation, outcome, hints) do
    if method = passkey_method(operation),
      do: record_sign_in(conn, opts, outcome, method, hints),
      else: :ok
  end

  defp passkey_hints(%{} = request) do
    hints = %{passkey_id: request["credential_id"]}

    if request["transaction"],
      do: Map.put(hints, :detail, "refused in the app's sign-in"),
      else: hints
  end

  defp local_passkey_request(conn, opts, operation) do
    if local_code_available?(opts) do
      with true <- get_req_header(conn, "origin") == [expected_origin(conn, opts)],
           [content_type] <- get_req_header(conn, "content-type"),
           true <- json_content_type?(content_type),
           {:ok, raw, conn} <- read_body(conn, length: 16_384, read_length: 16_384),
           {:ok, request} when is_map(request) <- JSON.decode_line(raw <> "\n") do
        payload =
          if operation in [:registration_options, :registration_finish],
            do: {passkey_cookie(conn, opts), request},
            else: request

        case backend_call(opts.backend, :local_passkey, {operation, payload}) do
          {:ok, %{cookie: cookie, method: method}} ->
            record_passkey(conn, opts, operation, :ok, %{cookie: cookie})

            conn
            |> BrowserAuth.put_cookie(cookie, true)
            |> send_levels_json(%{"method" => method}, 200)

          # A step inside the app's sign-in. The app's redemption records it.
          {:ok, %{transaction: reference}} ->
            send_levels_json(conn, %{"transaction" => reference}, 200)

          {:ok, result} ->
            send_levels_json(conn, result, 200)

          {:error, :invalid_passkey} ->
            record_passkey(conn, opts, operation, "refused", passkey_hints(request))
            send_levels_json(conn, %{"error" => "unauthorized"}, 401)

          _ ->
            record_passkey(conn, opts, operation, "server could not check it", %{})
            send_levels_json(conn, %{"error" => "storage_unavailable"}, 503)
        end
      else
        _ ->
          record_passkey(conn, opts, operation, "request refused", %{})
          send_levels_json(conn, %{"error" => "invalid_request"}, 400)
      end
    else
      send_resp(conn, 404, "")
    end
  end

  defp company_available?(%{hosted: false, backend: {AttentionServer.DashboardBackend, _}} = opts),
    do: local_code_available?(opts) and backend_call(opts.backend, :company_available, nil)
  defp company_available?(_), do: false

  defp company_member_callback?(conn, %{hosted: false, backend: {AttentionServer.DashboardBackend, _}} = opts) do
    conn = fetch_query_params(conn)
    backend_call(opts.backend, :company_member_pending, conn.query_params["state"])
  end
  defp company_member_callback?(_, _), do: false

  defp company_member_entry(conn, opts) do
    if company_available?(opts) do
      conn = fetch_query_params(conn)
      context = %{"purpose" => "sign_in", "return" => company_return(conn.query_params["return"])}
      context = if conn.query_params["return"] == "app",
        do: Map.put(context, "transaction", conn.query_params["transaction"] || ""), else: context
      company_member_start(conn, opts, context, nil, false)
    else
      send_resp(conn, 404, "Not found")
    end
  end

  defp company_invitation_start(conn, opts) do
    if people?(opts) and company_available?(opts) do
      case json_body(conn, opts, 16_384) do
        {:ok, %{"token" => token}, conn} -> company_member_start(conn, opts, %{"purpose" => "join", "token" => token, "return" => "/inbox"}, nil, true)
        {_, _, conn} -> send_levels_json(conn, %{"error" => "invalid_request"}, 400)
        {:error, conn} -> send_levels_json(conn, %{"error" => "invalid_request"}, 400)
      end
    else
      send_resp(conn, 404, "Not found")
    end
  end

  defp company_member_start(conn, opts, context, session, json?) do
    browser = BrowserAuth.new_secret()
    case backend_call(opts.backend, :company_member_start, {context, browser, session}) do
      {:ok, %{url: url, state: reference}} ->
        conn = put_resp_cookie(conn, company_flow_cookie(reference), browser, secure: true, http_only: true, same_site: "Lax", path: "/")
        if json?, do: send_levels_json(conn, %{"url" => url}, 200),
          else: conn |> put_resp_header("location", url) |> send_resp(303, "")
      {:error, :not_found} when json? ->
        send_levels_json(conn, %{"error" => "invitation_gone"}, 410)
      _ ->
        if context["purpose"] == "sign_in", do: record_sign_in(conn, opts, "refused", "company", %{})
        company_member_refused(conn, opts)
    end
  end

  defp company_member_callback(conn, opts) do
    conn = conn |> fetch_query_params() |> fetch_cookies()
    reference = conn.query_params["state"]
    browser = conn.req_cookies[company_flow_cookie(reference)]
    account_session = case session(conn, opts) do
      {:ok, cookie, _principal} -> cookie
      _ -> nil
    end
    result = backend_call(opts.backend, :company_member_finish, {reference, browser, account_session, conn.query_params})
    case result do
      {:ok, %{cookie: cookie} = result, back} ->
        if result.company_purpose == "sign_in", do: record_sign_in(conn, opts, :ok, "company", %{cookie: cookie})
        conn |> delete_resp_cookie(company_flow_cookie(reference), secure: true, http_only: true, same_site: "Lax", path: "/") |> BrowserAuth.put_cookie(cookie, true) |> put_resp_header("location", company_return(back)) |> send_resp(303, "")
      {:ok, %{transaction: transaction}, _} ->
        conn |> delete_resp_cookie(company_flow_cookie(reference), secure: true, http_only: true, same_site: "Lax", path: "/") |> put_resp_header("location", "harklight://sign-in?" <> URI.encode_query(%{"transaction" => transaction})) |> send_resp(303, "")
      {:ok, %{linked: true}, _} ->
        conn |> delete_resp_cookie(company_flow_cookie(reference), secure: true, http_only: true, same_site: "Lax", path: "/") |> put_resp_header("location", "/connections") |> send_resp(303, "")
      {:error, _reason, purpose} ->
        if purpose == "sign_in", do: record_sign_in(conn, opts, "refused", "company", %{})
        company_member_refused(conn, opts)
      _ -> company_member_refused(conn, opts)
    end
  end

  defp company_flow_cookie(reference), do: "__Host-harklight-company-" <> Base.url_encode64(BrowserAuth.hash(to_string(reference)), padding: false)

  defp company_return("connections"), do: "/connections"
  defp company_return("/connections"), do: "/connections"
  defp company_return("/account/agents/connect/" <> ref = back) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, ref), do: back, else: "/inbox"
  end
  defp company_return(_), do: "/inbox"

  defp company_member_refused(conn, opts) do
    settings = case backend_call(opts.backend, :company_help, nil) do
      {:ok, settings} -> settings
      _ -> %{}
    end
    contact = [settings["contact_name"], settings["contact_email"]] |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.join(" · ")
    help = if contact == "", do: "Ask your company’s sign-in administrator for help.", else: "Contact " <> contact <> " for help."
    body = AttentionServer.ConnectionsSignInPage.html("<p>Company sign-in could not be completed. Use an existing sign-in method or an invitation to join.</p><p>" <> Plug.HTML.html_escape(help) <> "</p><p><a href=\"/sign-in\">Return to sign-in</a></p>", "", heading: "Company sign-in")
    conn |> put_resp_content_type("text/html", "utf-8") |> send_resp(401, body)
  end

  defp company_administrator?(%{hosted: false, principal: principal,
         backend: {AttentionServer.DashboardBackend, _}} = opts),
    do: local_code_available?(opts) and backend_call(opts.backend, :administrator?, principal)
  defp company_administrator?(_), do: false

  defp company_route(%{method: "GET", path_info: ["company-sign-in"]} = conn, opts, principal),
    do: company_page(conn, opts, principal, 200, nil)

  defp company_route(%{method: "POST", path_info: ["company-sign-in"]} = conn, opts, principal) do
    with {:ok, fields, conn} <- form(conn, opts, ~w(issuer client_id client_secret contact_name contact_email), 16_384),
         {:ok, _} <- backend_call(opts.backend, :company_save, {principal, fields}) do
      company_page(conn, opts, principal, 200, "Connection settings saved.")
    else
      {:error, _, conn} -> company_page(conn, opts, principal, 400, "The settings could not be saved.")
      _ -> company_page(conn, opts, principal, 503, "The settings could not be saved.")
    end
  end

  defp company_route(%{method: "POST", path_info: ["company-sign-in", "enabled"]} = conn, opts, principal) do
    with {:ok, %{"enabled" => value}, conn} when value in ["yes", "no"] <- form(conn, opts, ~w(enabled)),
         {:ok, _} <- backend_call(opts.backend, :company_enable, {principal, value == "yes"}) do
      company_page(conn, opts, principal, 200, "Company sign-in setting saved.")
    else
      {:error, _, conn} -> company_page(conn, opts, principal, 400, "The setting could not be saved.")
      _ -> company_page(conn, opts, principal, 503, "The setting could not be saved.")
    end
  end

  defp company_route(%{method: "POST", path_info: ["company-sign-in", "test"]} = conn, opts, principal) do
    with {:ok, %{"test" => "own_sign_in"}, conn} <- form(conn, opts, ~w(test)),
         {:ok, url} <- backend_call(opts.backend, :company_test, {principal, opts.browser_cookie}) do
      conn |> put_resp_header("location", url) |> send_resp(303, "")
    else
      {:error, _, conn} -> company_page(conn, opts, principal, 400, "The test could not start. Check the saved connection settings.")
      _ -> company_page(conn, opts, principal, 200, "The test could not start. Check the saved connection settings and provider availability.")
    end
  end

  defp company_route(%{method: "GET", path_info: ["company-sign-in", "callback"]} = conn, opts, principal) do
    conn = fetch_query_params(conn)
    result = backend_call(opts.backend, :company_complete, {principal, opts.browser_cookie, conn.query_params})
    notice = if result == :ok,
      do: "Your provider sign-in test succeeded. This tested only your login; it did not connect an account or enable company sign-in.",
      else: "Your provider sign-in test did not succeed. Check the connection settings or try again."
    company_page(conn, opts, principal, 200, notice)
  end

  defp company_route(conn, _opts, _principal), do: send_resp(conn, 404, "Not found")

  defp company_page(conn, opts, principal, status, notice) do
    case backend_call(opts.backend, :company_settings, principal) do
      {:ok, settings} ->
        callback = backend_call(opts.backend, :company_callback, principal)
        conn |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(status, DashboardView.company_setup(display_name(principal), settings, callback, chrome(opts), notice))
      _ -> send_resp(conn, 503, "Company connection unavailable")
    end
  end

  defp people?(%{backend: {_module, %{people: true}}} = opts), do: local_code_available?(opts)
  defp people?(_opts), do: false

  defp administrator?(%{principal: principal} = opts),
    do: people?(opts) and backend_call(opts.backend, :administrator?, principal)

  defp administrator?(_opts), do: false

  defp people_route(%{method: "GET", path_info: ["people"]} = conn, opts, principal),
    do: people_page(conn, opts, principal, 200)

  defp people_route(
         %{method: "GET", path_info: ["people", "invitations", id]} = conn,
         opts,
         principal
       ) do
    case backend_call(opts.backend, :person_invitation, {principal, id}) do
      {:ok, invitation} ->
        notice =
          if conn.query_string == "created=1",
            do: "Invitation created for #{invitation.name}."

        people_page(conn, opts, principal, 200, invitation: invitation, notice: notice)

      {:error, reason} ->
        people_refused(conn, opts, principal, reason)
    end
  end

  defp people_route(
         %{method: "POST", path_info: ["people", "invitations"]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"name" => name}, conn} <- form(conn, opts, ~w(name), 4_096) do
      case backend_call(opts.backend, :invite_person, {principal, name}) do
        {:ok, %{id: id}} -> people_changed(conn, "/people/invitations/" <> id <> "?created=1")
        {:error, reason} -> people_refused(conn, opts, principal, reason)
      end
    else
      {_, reason, conn} -> people_refused(conn, opts, principal, reason)
    end
  end

  defp people_route(
         %{method: "POST", path_info: ["people", "invitations", id, "cancel"]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"confirm" => "cancel"}, conn} <- form(conn, opts, ~w(confirm)) do
      opts.backend
      |> backend_call(:cancel_person_invitation, {principal, id})
      |> people_result(conn, opts, principal)
    else
      {_, _, conn} -> people_refused(conn, opts, principal, :invalid_form)
    end
  end

  defp people_route(%{method: "GET", path_info: ["people", person, "name"]} = conn, opts, principal) do
    with {:ok, %{people: people}} <- backend_call(opts.backend, :list_people, principal),
         %{name: name} <- Enum.find(people, :missing, &(&1.person_id == person)) do
      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(
        200,
        DashboardView.name_person(display_name(principal), person, name, chrome(opts))
      )
    else
      :missing -> people_refused(conn, opts, principal, :not_found)
      {:error, reason} -> people_refused(conn, opts, principal, reason)
    end
  end

  defp people_route(
         %{method: "POST", path_info: ["people", person, "name"]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"name" => name}, conn} <- form(conn, opts, ~w(name), 4_096) do
      opts.backend
      |> backend_call(:name_person, {principal, person, name})
      |> people_result(conn, opts, principal)
    else
      {_, _, conn} -> people_refused(conn, opts, principal, :invalid_form)
    end
  end

  defp people_route(
         %{method: "GET", path_info: ["people", person, operation]} = conn,
         opts,
         principal
       )
       when operation in ["lock", "delete"] do
    with {:ok, %{people: people}} <- backend_call(opts.backend, :list_people, principal),
         %{} = found <- Enum.find(people, &(&1.person_id == person)) do
      conn
      |> put_resp_content_type("text/html", "utf-8")
      |> send_resp(
        200,
        DashboardView.confirm_person(display_name(principal), operation, found, chrome(opts))
      )
    else
      nil -> people_refused(conn, opts, principal, :not_found)
      {:error, reason} -> people_refused(conn, opts, principal, reason)
    end
  end

  defp people_route(
         %{method: "POST", path_info: ["people", person, operation]} = conn,
         opts,
         principal
       )
       when operation in ["lock", "unlock", "delete"] do
    change =
      case operation do
        "lock" -> :lock_person
        "unlock" -> :unlock_person
        "delete" -> :delete_person
      end

    with {:ok, %{"confirm" => ^operation}, conn} <- form(conn, opts, ~w(confirm)) do
      opts.backend
      |> backend_call(change, {principal, person})
      |> people_result(conn, opts, principal)
    else
      {_, _, conn} -> people_refused(conn, opts, principal, :invalid_form)
    end
  end

  defp people_route(
         %{method: "POST", path_info: ["people", person, "administrator"]} = conn,
         opts,
         principal
       ) do
    with {:ok, %{"administrator" => value}, conn} when value in ["yes", "no"] <-
           form(conn, opts, ~w(administrator)) do
      opts.backend
      |> backend_call(:set_administrator, {principal, person, value == "yes"})
      |> people_result(conn, opts, principal)
    else
      {_, _, conn} -> people_refused(conn, opts, principal, :invalid_form)
    end
  end

  defp people_route(conn, _opts, _principal), do: send_resp(conn, 404, "Not found")

  defp people_result(:ok, conn, _opts, _principal), do: people_changed(conn, "/people")

  defp people_result({:error, reason}, conn, opts, principal),
    do: people_refused(conn, opts, principal, reason)

  defp people_changed(conn, location),
    do: conn |> put_resp_header("location", location) |> send_resp(303, "")

  defp people_refused(conn, opts, principal, reason) do
    status =
      case reason do
        :not_found -> 404
        reason when reason in [:invalid_name, :own_role, :configured_owner, :not_lockable, :not_deletable, :not_locked] -> 400
        :invalid_form -> 403
        _ -> 503
      end

    people_page(conn, opts, principal, status, refusal: DashboardView.people_refusal(reason))
  end

  defp people_page(conn, opts, principal, status, page \\ []) do
    case backend_call(opts.backend, :list_people, principal) do
      {:ok, listed} ->
        conn
        |> put_resp_content_type("text/html", "utf-8")
        |> send_resp(
          status,
          DashboardView.people(
            display_name(principal),
            principal.person_id,
            listed,
            chrome(opts),
            page
          )
        )

      _ ->
        send_resp(conn, 503, "People unavailable")
    end
  end

  # What an invited person's browser sends carries the token from their link.
  defp invitation_request(conn, opts, operation) do
    if people?(opts) do
      case json_body(conn, opts, 16_384) do
        {:ok, %{"token" => token} = request, conn} ->
          payload =
            if operation == :join_finish, do: {token, Map.delete(request, "token")}, else: token

          case backend_call(opts.backend, operation, payload) do
            {:ok, %{cookie: cookie, method: method}} ->
              conn
              |> BrowserAuth.put_cookie(cookie, true)
              |> send_levels_json(%{"method" => method}, 200)

            {:ok, %{name: name}} ->
              send_levels_json(conn, %{"name" => name}, 200)

            {:ok, options} ->
              send_levels_json(conn, options, 200)

            {:error, :not_found} ->
              send_levels_json(conn, %{"error" => "invitation_gone"}, 410)

            {:error, :invalid_passkey} ->
              send_levels_json(conn, %{"error" => "unauthorized"}, 401)

            _ ->
              send_levels_json(conn, %{"error" => "storage_unavailable"}, 503)
          end

        {_, _, conn} ->
          send_levels_json(conn, %{"error" => "invalid_request"}, 400)

        {:error, conn} ->
          send_levels_json(conn, %{"error" => "invalid_request"}, 400)
      end
    else
      send_resp(conn, 404, "")
    end
  end

  defp passkey_cookie(conn, opts) do
    if BrowserAuth.account(conn) do
      with {:ok, cookie, _principal} <- session(conn, opts), do: cookie
    else
      Map.get(conn.req_cookies, @cookie)
    end
  end

  defp redeem_local_code(conn, opts) do
    if local_code_available?(opts) do
      with [content_type] <- get_req_header(conn, "content-type"),
           true <- json_content_type?(content_type),
           {:ok, raw, conn} <- read_body(conn, length: 1024, read_length: 1024),
           {:ok, %{"code" => code} = request} when is_binary(code) <-
             JSON.decode_line(raw <> "\n"),
           {:ok, transaction} <- local_code_context(conn, opts, request) do
        case backend_call(opts.backend, :redeem_owner_code, {code, transaction}) do
          {:ok, %{cookie: cookie, method: method}} ->
            record_sign_in(conn, opts, :ok, "one-time code", %{cookie: cookie})

            conn
            |> BrowserAuth.put_cookie(cookie, true)
            |> send_levels_json(%{"method" => method}, 200)

          {:ok, %{transaction: reference}} ->
            send_levels_json(conn, %{"transaction" => reference}, 200)

          {:error, :invalid_sign_in} ->
            hints = %{owner_code: code}

            hints =
              if transaction,
                do: Map.put(hints, :detail, "refused in the app's sign-in"),
                else: hints

            record_sign_in(conn, opts, "refused", "one-time code", hints)
            send_levels_json(conn, %{"error" => "unauthorized"}, 401)

          _ ->
            record_sign_in(conn, opts, "server could not check it", "one-time code", %{})
            send_levels_json(conn, %{"error" => "storage_unavailable"}, 503)
        end
      else
        _ ->
          record_sign_in(conn, opts, "request refused", "one-time code", %{})
          send_levels_json(conn, %{"error" => "invalid_request"}, 400)
      end
    else
      send_resp(conn, 404, "")
    end
  end

  defp local_code_context(conn, opts, %{"code" => _} = request) when map_size(request) == 1 do
    if get_req_header(conn, "origin") == [expected_origin(conn, opts)],
      do: {:ok, nil},
      else: {:error, :origin}
  end

  defp local_code_context(conn, opts, %{"transaction" => ref} = request)
       when is_binary(ref) and map_size(request) == 2 do
    case get_req_header(conn, "origin") do
      [] ->
        {:ok, ref}

      [origin] ->
        if origin == expected_origin(conn, opts), do: {:ok, ref}, else: {:error, :origin}

      _ ->
        {:error, :origin}
    end
  end

  defp local_code_context(_, _, _), do: {:error, :invalid_request}

  defp redeem_sign_in(conn, opts) do
    if get_req_header(conn, "origin") != [expected_origin(conn, opts)] or
         get_req_header(conn, "content-type") != ["text/plain"] do
      record_link(conn, opts, "request refused", %{})
      send_resp(conn, 403, "Sign-in refused")
    else
      case read_body(conn, length: 256, read_length: 256) do
        {:ok, token, conn} when byte_size(token) == 69 ->
          case backend_call(opts.backend, :redeem_sign_in, token) do
            {:ok, cookie, persistence} ->
              record_link(conn, opts, :ok, %{cookie: cookie})

              conn
              |> BrowserAuth.put_cookie(cookie, persistence == :persistent)
              |> send_resp(204, "")

            _ ->
              record_link(conn, opts, "expired or used", %{})
              send_resp(conn, 401, "Sign-in link expired or used")
          end

        {:ok, _, conn} ->
          record_link(conn, opts, "not a sign-in link", %{})
          send_resp(conn, 400, "Invalid sign-in link")

        {:more, _, conn} ->
          record_link(conn, opts, "not a sign-in link", %{})
          send_resp(conn, 400, "Invalid sign-in link")

        _ ->
          record_link(conn, opts, "not a sign-in link", %{})
          send_resp(conn, 400, "Invalid sign-in link")
      end
    end
  end

  # Hosted keeps no record, and its sign-in path is left as it was.
  defp record_link(_conn, %{hosted: true}, _outcome, _hints), do: :ok

  defp record_link(conn, opts, outcome, hints),
    do: record_sign_in(conn, opts, outcome, "one-use link", hints)

  # The manifest travels with the pinned, archive-verified bundle. Older
  # bundles lack this API contract and must not advertise Progress availability.
  defp bundled_web_progress_supported? do
    path = Application.app_dir(:attention_server, "priv/harklight-web/manifest.json")

    with {:ok, bytes} <- File.read(path),
         {:ok, %{"api_version" => version}} when is_binary(version) <-
           JSON.decode_line(bytes <> "\n") do
      version >= AttentionServer.ApiVersions.SeenAcknowledgedSplit.version()
    else
      _ -> false
    end
  end

  defp web_progress_enabled?({module, _context} = backend, principal) do
    function_exported?(module, :progress_seen?, 2) and
      backend_call(backend, :progress_seen?, principal) == true
  end

  defp web_progress_enabled?(module, principal) do
    function_exported?(module, :progress_seen?, 1) and
      backend_call(module, :progress_seen?, principal) == true
  end

  defp backend_call(backend, operation, value) do
    result =
      case backend do
        {module, context} -> apply(module, operation, [context, value])
        module -> apply(module, operation, [value])
      end

    Diagnostics.result(
      :dashboard_http,
      :request_dispatch,
      result,
      :automatic,
      backend_operation_id(operation, value)
    )
  end

  defp backend_operation_id(:create_invitation, {_principal, request_id}),
    do: if(Message.uuid_v4?(request_id), do: request_id)

  defp backend_operation_id(_operation, _value), do: nil
end
