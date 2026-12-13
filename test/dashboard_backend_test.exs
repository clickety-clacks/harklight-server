defmodule AttentionServer.DashboardBackendTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    GuidedJoin
  }

  alias AttentionServer.{DeviceIdentity, JSON, Relay, TLSFixtures}
  alias AttentionServer.AgentAPI.Focus

  @default_levels [
    %{"name" => "Low", "lower_bound" => 0, "bounce_after_days" => 7},
    %{"name" => "Normal", "lower_bound" => 0.3, "bounce_after_days" => 3},
    %{"name" => "High", "lower_bound" => 0.6, "bounce_after_days" => 1},
    %{"name" => "Urgent", "lower_bound" => 0.8, "bounce_after_days" => 0.5}
  ]

  test "priority levels default per owner when unset and whole-table saves are idempotent" do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    dir = Path.join(System.tmp_dir!(), "harklight-levels-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "relay.sqlite3")

    {:ok, relay} = Relay.start_link(store_path: path)
    on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)

    owner_a = TLSFixtures.certificate_der!(certs, "a1")
    owner_b = TLSFixtures.certificate_der!(certs, "b1")
    {:ok, person_a} = Relay.operator_bootstrap(relay, owner_a)
    {:ok, person_b} = Relay.operator_bootstrap(relay, owner_b)
    {:ok, key_a} = DeviceIdentity.from_certificate(owner_a)
    {:ok, key_b} = DeviceIdentity.from_certificate(owner_b)
    device_a = String.duplicate("c", 64)
    :ok = Relay.setup_device(relay, person_a, device_a)

    assert {:ok, %{"levels" => default_levels_a}} =
             Relay.dashboard_levels(relay, person_a, key_a)

    assert default_levels_a == @default_levels

    assert {:ok, %{"levels" => default_levels_b}} =
             Relay.dashboard_levels(relay, person_b, key_b)

    assert default_levels_b == @default_levels
    assert :sys.get_state(relay).store.engine.bounce_levels == %{}
    assert {:error, :forbidden} = Relay.dashboard_levels(relay, person_a, device_a)

    rows = [
      %{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil},
      %{"name" => "Follow up", "lower_bound" => 0.6, "bounce_after_days" => 1.5}
    ]

    assert {:ok, %{"levels" => ^rows}} =
             Relay.save_dashboard_levels(relay, person_a, key_a, rows)

    config_before = :sys.get_state(relay).store.engine.bounce_levels[person_a]
    assert config_before.after_delivery_seq == 0
    assert config_before.after_conversation_seq == 0

    assert {:ok, %{"levels" => ^rows}} =
             Relay.save_dashboard_levels(relay, person_a, key_a, rows)

    assert :sys.get_state(relay).store.engine.bounce_levels[person_a] == config_before

    invalid = [hd(rows), %{List.last(rows) | "lower_bound" => 1.1}]

    assert {:error, :invalid_levels} =
             Relay.save_dashboard_levels(relay, person_a, key_a, invalid)

    assert {:ok, %{"levels" => ^rows}} = Relay.dashboard_levels(relay, person_a, key_a)

    assert {:ok, %{"levels" => default_levels_b_after_save}} =
             Relay.dashboard_levels(relay, person_b, key_b)

    assert default_levels_b_after_save == @default_levels

    GenServer.stop(relay)
    assert {:ok, restarted} = Relay.start_link(store_path: path)
    on_exit(fn -> if Process.alive?(restarted), do: GenServer.stop(restarted) end)
    assert {:ok, %{"levels" => ^rows}} = Relay.dashboard_levels(restarted, person_a, key_a)

    assert {:ok, %{"levels" => default_levels_b_after_restart}} =
             Relay.dashboard_levels(restarted, person_b, key_b)

    assert default_levels_b_after_restart == @default_levels
    GenServer.stop(restarted)
  end

  test "enrollment provides focus access and the devices page has no grant controls" do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)

    dir =
      Path.join(
        System.tmp_dir!(),
        "harklight-focus-permissions-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "relay.sqlite3")

    {:ok, relay} = Relay.start_link(store_path: path)
    on_exit(fn -> if Process.alive?(relay), do: GenServer.stop(relay) end)

    owner_certificate = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_certificate)
    {:ok, owner_key} = DeviceIdentity.from_certificate(owner_certificate)
    device_key = String.duplicate("c", 64)
    :ok = Relay.setup_device(relay, person, device_key)

    {:ok, sessions} =
      DashboardBrowserSession.start_link(
        relay: relay,
        consume: fn token -> Relay.consume_browser_sign_in(relay, token) end
      )

    on_exit(fn -> if Process.alive?(sessions), do: GenServer.stop(sessions) end)
    backend = %DashboardBackend{relay: relay, sessions: sessions, configured_owner_person: person}
    skill = Path.join(System.tmp_dir!(), "dashboard-skill-#{System.unique_integer([:positive])}")
    File.write!(skill, "# Harklight")
    on_exit(fn -> File.rm(skill) end)

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: skill,
        skill_path_saas: skill
      )

    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, owner_key)

    sign_in =
      request_post(credential["sign_in_token"], "https://www.example.com")
      |> DashboardReadHTTP.call(opts)

    assert sign_in.status == 204
    [set_cookie] = Plug.Conn.get_resp_header(sign_in, "set-cookie")
    [_, cookie] = Regex.run(~r/__Host-harklight=([^;]+)/, set_cookie)

    page = request(cookie) |> DashboardReadHTTP.call(opts)
    assert page.status == 200
    assert page.resp_body =~ "/admin/agent-logs/feedback"
    principal = %AttentionServer.ClientAPI.Principal{person: person, key: device_key, kind: :device}
    :ok = Relay.agent_log_append(relay, :feedback, principal, "send_feedback", "<script>feedback</script>")
    :ok = Relay.agent_log_append(relay, :intent, principal, "read", "Read the result")
    for {kind, text} <- [{"feedback", "&lt;script&gt;feedback&lt;/script&gt;"}, {"intent", "Read the result"}] do
      log_page = Plug.Test.conn(:get, "https://www.example.com/admin/agent-logs/#{kind}")
        |> Plug.Conn.put_req_header("cookie", "__Host-harklight=" <> cookie)
        |> DashboardReadHTTP.call(opts)
      assert log_page.status == 200
      assert log_page.resp_body =~ text
      assert log_page.resp_body =~ device_key
    end
    assert {:error, :forbidden} = Relay.dashboard_agent_logs(relay, person, device_key, person, :feedback)
    assert {:error, :forbidden} = Relay.dashboard_agent_logs(relay, person, owner_key, "other-person", :intent)
    refute page.resp_body =~ "/devices/focus/"
    refute page.resp_body =~ "See what you're looking at"
    refute page.resp_body =~ "Open things on your screen"

    stale_form = owner_post("/devices/focus/#{device_key}/see", "", cookie)
    assert DashboardReadHTTP.call(stale_form, opts).status == 404

    agent = %{kind: :device, person: person, key: device_key}
    assert {:ok, %{"clients" => []}} = Focus.get(relay, agent)

    GenServer.stop(relay)
    {:ok, restarted} = Relay.start_link(store_path: path)
    on_exit(fn -> if Process.alive?(restarted), do: GenServer.stop(restarted) end)

    assert {:ok, %{"clients" => []}} = Focus.get(restarted, agent)
  end

  @tag :tmp_dir
  test "configured self-host owner sees device metadata across persons; another owner sees only their own",
       %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, relay} = Relay.start_link(store_path: Path.join(dir, "state.sqlite3"))

    owner_a = TLSFixtures.certificate_der!(certs, "a1")
    owner_b = TLSFixtures.certificate_der!(certs, "b1")
    {:ok, person_a} = Relay.operator_bootstrap(relay, owner_a)
    {:ok, person_b} = Relay.operator_bootstrap(relay, owner_b)
    {:ok, key_a} = DeviceIdentity.from_certificate(owner_a)
    {:ok, key_b} = DeviceIdentity.from_certificate(owner_b)
    device_a = String.duplicate("c", 64)
    device_b = String.duplicate("d", 64)
    :ok = Relay.setup_device(relay, person_a, device_a)
    :ok = Relay.setup_device(relay, person_b, device_b)
    {:ok, revision_a} = Relay.owner_revision(relay, person_a, key_a)
    {:ok, revision_b} = Relay.owner_revision(relay, person_b, key_b)

    principals = %{
      "owner-a" => %{
        person_id: person_a,
        owner_key: key_a,
        owner_revision: revision_a,
        scope: :person_owner
      },
      "owner-b" => %{
        person_id: person_b,
        owner_key: key_b,
        owner_revision: revision_b,
        scope: :person_owner
      }
    }

    {:ok, sessions} =
      DashboardBrowserSession.start_link(relay: relay, consume: &Map.fetch(principals, &1))

    {:ok, cookie_a, _} = DashboardBrowserSession.redeem(sessions, "owner-a")
    {:ok, cookie_b, _} = DashboardBrowserSession.redeem(sessions, "owner-b")

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: person_a
    }

    skill = Path.join(System.tmp_dir!(), "dashboard-skill-#{System.unique_integer([:positive])}")
    File.write!(skill, "# Harklight")
    on_exit(fn -> File.rm(skill) end)

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: skill,
        skill_path_saas: skill
      )

    owner = request(cookie_a) |> DashboardReadHTTP.call(opts)
    other = request(cookie_b) |> DashboardReadHTTP.call(opts)
    assert owner.status == 200
    assert owner.resp_body =~ person_a
    assert owner.resp_body =~ person_b
    assert other.status == 200
    assert other.resp_body =~ person_b
    refute other.resp_body =~ person_a
    refute owner.resp_body =~ "Unknown"
    assert owner.resp_body =~ ~s(href="/devices/remove/#{device_a}")
    refute owner.resp_body =~ ~s(href="/devices/remove/#{device_b}")
    assert other.resp_body =~ ~s(href="/devices/remove/#{device_b}")
    refute other.resp_body =~ ~s(href="/devices/remove/#{device_a}")

    cross_person_confirmation =
      %{
        Plug.Test.conn(:get, "/devices/remove/#{device_b}")
        | scheme: :https,
          path_info: ["devices", "remove", device_b]
      }
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{cookie_a}")
      |> DashboardReadHTTP.call(opts)

    assert cross_person_confirmation.status == 404

    replacement = TLSFixtures.certificate_der!(certs, "a2")
    :ok = Relay.operator_recover(relay, person_a, replacement)
    assert (request(cookie_a) |> DashboardReadHTTP.call(opts)).status == 401
  end

  @tag :tmp_dir
  test "one-use Relay owner link becomes a secure browser cookie and cannot be replayed",
       %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, relay} = Relay.start_link(store_path: Path.join(dir, "state.sqlite3"))
    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, key} = DeviceIdentity.from_certificate(owner_cert)
    :ok = Relay.setup_device(relay, person, String.duplicate("c", 64))

    {:ok, sessions} =
      DashboardBrowserSession.start_link(
        relay: relay,
        consume: fn token -> Relay.consume_browser_sign_in(relay, token) end
      )

    backend = %DashboardBackend{relay: relay, sessions: sessions, configured_owner_person: person}
    skill = Path.join(System.tmp_dir!(), "dashboard-skill-#{System.unique_integer([:positive])}")
    File.write!(skill, "# Harklight")
    on_exit(fn -> File.rm(skill) end)

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: skill,
        skill_path_saas: skill
      )

    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, key)
    token = credential["sign_in_token"]

    assert (request_post(token, "https://other.example") |> DashboardReadHTTP.call(opts)).status ==
             403

    response = request_post(token, "https://www.example.com") |> DashboardReadHTTP.call(opts)
    assert response.status == 204
    [set_cookie] = Plug.Conn.get_resp_header(response, "set-cookie")
    assert set_cookie =~ "__Host-harklight="
    assert set_cookie =~ "secure"
    assert set_cookie =~ "HttpOnly"
    assert set_cookie =~ "SameSite=Lax"
    [_, cookie] = Regex.run(~r/__Host-harklight=([^;]+)/, set_cookie)
    assert (request(cookie) |> DashboardReadHTTP.call(opts)).status == 200

    assert (request_post(token, "https://www.example.com") |> DashboardReadHTTP.call(opts)).status ==
             401
  end

  @tag :tmp_dir
  test "signed-in owner confirms removal, sees revoked state, and the removed device is refused",
       %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, relay} = Relay.start_link(store_path: Path.join(dir, "state.sqlite3"))
    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, owner_key} = DeviceIdentity.from_certificate(owner_cert)
    device_key = String.duplicate("c", 64)
    :ok = Relay.setup_device(relay, person, device_key)

    {:ok, sessions} =
      DashboardBrowserSession.start_link(
        relay: relay,
        consume: fn token -> Relay.consume_browser_sign_in(relay, token) end
      )

    backend = %DashboardBackend{relay: relay, sessions: sessions, configured_owner_person: person}
    opts = DashboardReadHTTP.init(backend: {DashboardBackend, backend}, skill_path: "/unused")
    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, owner_key)

    sign_in =
      request_post(credential["sign_in_token"], "https://www.example.com")
      |> DashboardReadHTTP.call(opts)

    [set_cookie] = Plug.Conn.get_resp_header(sign_in, "set-cookie")
    [_, cookie] = Regex.run(~r/__Host-harklight=([^;]+)/, set_cookie)

    devices = request(cookie) |> DashboardReadHTTP.call(opts)
    assert devices.resp_body =~ ~s(href="/devices/remove/#{device_key}")
    assert devices.resp_body =~ ~s(action="/devices/rename/#{device_key}")
    refute :sys.get_state(relay).store.engine.devices[device_key].revoked

    rename_page =
      %{
        Plug.Test.conn(:get, "/devices/rename/#{device_key}")
        | scheme: :https,
          path_info: ["devices", "rename", device_key]
      }
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{cookie}")
      |> DashboardReadHTTP.call(opts)

    assert rename_page.status == 200
    assert rename_page.resp_body =~ ~s(<form action="/devices/rename/#{device_key}" method="post">)

    renamed =
      owner_post("/devices/rename/#{device_key}", "name=Kitchen++tablet", cookie)
      |> DashboardReadHTTP.call(opts)

    assert renamed.status == 303
    assert Plug.Conn.get_resp_header(renamed, "location") == ["/connections"]
    assert :sys.get_state(relay).store.engine.devices[device_key].label == "Kitchen tablet"

    refused_name =
      owner_post("/devices/rename/#{device_key}", "name=+++", cookie)
      |> DashboardReadHTTP.call(opts)

    assert refused_name.status == 400
    assert refused_name.resp_body =~ "That name can’t be used"
    assert refused_name.resp_body =~ "Kitchen tablet keeps its name for now."
    assert refused_name.resp_body =~ ~s(value="   " maxlength="200" required autocomplete="off" data-after-refusal>)
    assert :sys.get_state(relay).store.engine.devices[device_key].label == "Kitchen tablet"

    foreign_rename =
      owner_post("/devices/rename/#{device_key}", "name=Other", cookie, "https://other.example")
      |> DashboardReadHTTP.call(opts)

    assert foreign_rename.status == 403
    assert :sys.get_state(relay).store.engine.devices[device_key].label == "Kitchen tablet"

    confirmation =
      %{
        Plug.Test.conn(:get, "/devices/remove/#{device_key}")
        | scheme: :https,
          path_info: ["devices", "remove", device_key]
      }
      |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{cookie}")
      |> DashboardReadHTTP.call(opts)

    assert confirmation.status == 200
    assert confirmation.resp_body =~ ~s(action="/devices/remove/#{device_key}")
    assert confirmation.resp_body =~ "It stops getting your Harklight messages right away."
    refute :sys.get_state(relay).store.engine.devices[device_key].revoked

    cross_origin_post =
      owner_post(
        "/devices/remove/#{device_key}",
        "confirm=remove",
        cookie,
        "https://other.example"
      )
      |> DashboardReadHTTP.call(opts)

    assert cross_origin_post.status == 409
    assert cross_origin_post.resp_body =~ "This page is out of date"
    refute :sys.get_state(relay).store.engine.devices[device_key].revoked

    removed =
      owner_post("/devices/remove/#{device_key}", "confirm=remove", cookie)
      |> DashboardReadHTTP.call(opts)

    assert removed.status == 303
    assert Plug.Conn.get_resp_header(removed, "location") == ["/connections?removed=#{device_key}"]
    assert :sys.get_state(relay).store.engine.devices[device_key].revoked

    refreshed =
      request(cookie)
      |> Map.put(:query_string, "removed=#{device_key}")
      |> DashboardReadHTTP.call(opts)

    assert refreshed.status == 200
    refute refreshed.resp_body =~ ~s(<span class="tag">Removed</span>)
    assert refreshed.resp_body =~ " was removed.</div>"

    again =
      owner_post("/devices/remove/#{device_key}", "confirm=remove", cookie)
      |> DashboardReadHTTP.call(opts)

    assert again.status == 409
    assert again.resp_body =~ "That connection is no longer connected"
    refute refreshed.resp_body =~ ~s(href="/devices/remove/#{device_key}")

    forward = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => "00000000-0000-4000-8000-0000000000e1",
      "message" => %{
        "sender_id" => "app:test",
        "message_id" => "revoked-device-send",
        "created_at" => 1,
        "title" => "Revoked device",
        "unknown" => %{"text" => "must be refused"}
      }
    }

    assert {:error, :forbidden} =
             Relay.request_line(relay, device_key, JSON.encode!(forward) <> "\n")
  end

  @tag :tmp_dir
  test "signed-in owner preserves invitation approval and grants sender rights during CLI approval",
       %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)

    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(store_path: Path.join(dir, "state.sqlite3"), join_configuration: join)

    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    device_cert = TLSFixtures.certificate_der!(certs, "a2")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, owner_key} = DeviceIdentity.from_certificate(owner_cert)
    {:ok, device_key} = DeviceIdentity.from_certificate(device_cert)

    {:ok, sessions} =
      DashboardBrowserSession.start_link(
        relay: relay,
        consume: fn token -> Relay.consume_browser_sign_in(relay, token) end
      )

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: person,
      origin: "https://relay.test:18447"
    }

    opts =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: "/unused",
        skill_path_saas: "/unused"
      )

    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, owner_key)

    sign_in =
      request_post(credential["sign_in_token"], "https://www.example.com")
      |> DashboardReadHTTP.call(opts)

    [set_cookie] = Plug.Conn.get_resp_header(sign_in, "set-cookie")
    [_, cookie] = Regex.run(~r/__Host-harklight=([^;]+)/, set_cookie)

    devices = request(cookie) |> DashboardReadHTTP.call(opts)
    assert Plug.Conn.get_resp_header(devices, "set-cookie") == []
    [_, invite_request_id] = Regex.run(~r/name="request_id" value="([^"]+)"/, devices.resp_body)

    new_body =
      URI.encode_query(%{"confirm" => "new_invitation", "request_id" => invite_request_id})

    missing_request =
      owner_post("/devices/add", "confirm=invite", cookie)
      |> DashboardReadHTTP.call(opts)

    assert missing_request.status == 403
    assert missing_request.resp_body =~ "Use the original link if you still have it."
    assert map_size(:sys.get_state(relay).store.engine.join_invitations) == 0

    bad_origin =
      owner_post(
        "/devices/invitation/new",
        new_body,
        cookie,
        "https://other.example"
      )
      |> DashboardReadHTTP.call(opts)

    assert bad_origin.status == 403
    assert bad_origin.resp_body =~ "This page is out of date"
    assert bad_origin.resp_body =~ "Nothing was changed. Reload the page and try again."
    assert map_size(:sys.get_state(relay).store.engine.join_invitations) == 0

    old_add_page =
      %{request(cookie) | request_path: "/devices/add", path_info: ["devices", "add"]}
      |> DashboardReadHTTP.call(opts)

    assert old_add_page.status == 303
    assert Plug.Conn.get_resp_header(old_add_page, "location") == ["/connections"]

    invitation_page =
      owner_post(
        "/devices/invitation/new",
        new_body,
        cookie
      )
      |> DashboardReadHTTP.call(opts)

    assert invitation_page.status == 200
    assert [invite_cookie] = Plug.Conn.get_resp_header(invitation_page, "set-cookie")
    assert invite_cookie =~ "__Host-harklight-invite=#{invite_request_id}"
    [_, link] = Regex.run(~r/value="(harklight:\/\/join#[^"]+)"/, invitation_page.resp_body)
    "harklight://join#" <> encoded = link

    {:ok, payload} =
      encoded
      |> Base.url_decode64!(padding: false)
      |> Kernel.<>("\n")
      |> AttentionServer.JSON.decode_line()

    assert payload["person_id"] == person
    assert payload["server_name"] == "relay.test"
    assert invitation_page.resp_body =~ "https://relay.test:18447/join##{payload["invite_token"]}"

    secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    {:ok, pending} =
      Relay.invited_enroll(relay, payload["invite_token"], device_cert, "Ansible", secret)

    code = pending["approval_code"]
    assert pending["expires_at"] == nil
    deadline = ""
    review = request(cookie) |> Map.put(:request_path, "/devices/waiting/#{code}")
    review = %{review | path_info: ["devices", "waiting", code]} |> DashboardReadHTTP.call(opts)
    assert review.status == 200
    assert review.resp_body =~ "Ansible"
    assert review.resp_body =~ device_key
    assert review.resp_body =~ ~s(<label for="label">Connection name</label>)
    assert review.resp_body =~ ~s(name="label")
    assert review.resp_body =~ "Approve this connection"
    refute review.resp_body =~ ~s(name="senders")

    wrong =
      URI.encode_query(%{"key" => device_key, "deadline" => "12345"})

    assert (owner_post("/devices/waiting/#{code}/approve", wrong, cookie)
            |> DashboardReadHTTP.call(opts)).status == 409

    assert :sys.get_state(relay).store.engine.devices[device_key] == nil

    exact = URI.encode_query(%{"key" => device_key, "deadline" => deadline})

    approved =
      owner_post("/devices/waiting/#{code}/approve", exact, cookie, "null")
      |> Plug.Conn.put_req_header("sec-fetch-site", "same-origin")
      |> Plug.Conn.put_req_header("sec-fetch-mode", "navigate")
      |> DashboardReadHTTP.call(opts)

    assert approved.status == 303
    engine = :sys.get_state(relay).store.engine
    assert engine.devices[device_key].person == person
    assert Map.get(engine.sender_grants, {person, device_key}, MapSet.new()) == MapSet.new()

    cli_cert = TLSFixtures.certificate_der!(certs, "unknown")
    {:ok, cli_key} = DeviceIdentity.from_certificate(cli_cert)
    {:ok, cli_request} = Relay.pending_enroll(relay, cli_cert, "CLI workstation")
    cli_code = cli_request.approval_code
    assert cli_request.expires_at == nil
    cli_deadline = ""

    cli_queue = request(cookie) |> DashboardReadHTTP.call(opts)
    assert cli_queue.status == 200
    assert cli_queue.resp_body =~ "<b>CLI workstation</b>"
    assert cli_queue.resp_body =~ "Agent connection · Command-line enrollment · Code on the device"
    assert cli_queue.resp_body =~ cli_code
    assert cli_queue.resp_body =~ "/devices/waiting/#{cli_code}"

    cli_review =
      request(cookie)
      |> Map.put(:request_path, "/devices/waiting/#{cli_code}")
      |> Map.put(:path_info, ["devices", "waiting", cli_code])
      |> DashboardReadHTTP.call(opts)

    assert cli_review.status == 200
    assert cli_review.resp_body =~ ~s(value="CLI workstation")
    assert cli_review.resp_body =~ "Approve this connection"
    assert cli_review.resp_body =~ "Each independent agent app or supported connector needs its own named approval."
    assert cli_review.resp_body =~ "Agents within one Tightbeam installation share that installation’s connection."
    refute cli_review.resp_body =~ "app:agent/"
    refute cli_review.resp_body =~ ~r/sender/i

    sender = "app:tightbeam/codex"

    sender_ids =
      [sender] ++
        Enum.map(1..31, fn index ->
          suffix = Integer.to_string(index)
          "app:" <> String.duplicate("a", 251 - byte_size(suffix)) <> suffix
        end)

    cli_exact =
      URI.encode_query(%{
        "key" => cli_key,
        "deadline" => cli_deadline,
        "label" => "  Build box tool ",
        # A page from before this release still posts sender IDs; they are ignored.
        "senders" => Enum.join(sender_ids, ",")
      })

    cli_approved =
      owner_post("/devices/waiting/#{cli_code}/approve", cli_exact, cookie, "null")
      |> Plug.Conn.put_req_header("sec-fetch-site", "same-origin")
      |> Plug.Conn.put_req_header("sec-fetch-mode", "navigate")
      |> DashboardReadHTTP.call(opts)

    assert cli_approved.status == 303
    assert Plug.Conn.get_resp_header(cli_approved, "location") == ["/connections?connected=#{cli_key}"]

    after_approval = request(cookie) |> DashboardReadHTTP.call(opts)
    assert after_approval.resp_body =~ "<b>Build box tool</b>"
    refute after_approval.resp_body =~ cli_code

    engine = :sys.get_state(relay).store.engine
    assert engine.devices[cli_key].person == person
    assert engine.devices[cli_key].label == "Build box tool"
    assert %{"kind" => "device", "label" => "Build box tool"} = AttentionServer.Via.origin(engine, cli_key)

    # Sender IDs are free labels now: approval stores no grant.
    assert Map.get(engine.sender_grants, {person, cli_key}, MapSet.new()) == MapSet.new()
    assert AttentionServer.Engine.agent_connection?(engine, person, cli_key)

    send_frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => "00000000-0000-4000-8000-0000000000c1",
      "message" => %{
        "sender_id" => sender,
        "message_id" => "dashboard-approved-send",
        "created_at" => 1,
        "title" => "Dashboard approval send",
        "unknown" => %{"text" => "sent with the approved sender ID"}
      }
    }

    {:ok, send_reply} = Relay.request_line(relay, cli_key, JSON.encode!(send_frame) <> "\n")
    assert {:ok, %{"type" => "ok", "seq" => _}} = JSON.decode_line(send_reply)

    assert :sys.get_state(relay).store.engine.messages[
             {person, sender, "dashboard-approved-send"}
           ]

    other_sender_message =
      send_frame["message"]
      |> Map.put("sender_id", "app:another-sender")
      |> Map.put("message_id", "dashboard-ungranted-send")

    other_sender_frame =
      send_frame
      |> Map.put("op_id", "00000000-0000-4000-8000-0000000000c2")
      |> Map.put("message", other_sender_message)

    {:ok, denied_reply} =
      Relay.request_line(relay, cli_key, JSON.encode!(other_sender_frame) <> "\n")

    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(denied_reply)

    no_sender_cert = TLSFixtures.certificate_der!(certs, "b1")
    {:ok, no_sender_key} = DeviceIdentity.from_certificate(no_sender_cert)
    {:ok, no_sender_request} = Relay.pending_enroll(relay, no_sender_cert, "CLI without sender")

    no_sender_approval =
      URI.encode_query(%{
        "key" => no_sender_key,
        "deadline" => ""
      })

    no_sender_result =
      owner_post(
        "/devices/waiting/#{no_sender_request.approval_code}/approve",
        no_sender_approval,
        cookie
      )
      |> DashboardReadHTTP.call(opts)

    assert no_sender_result.status == 303

    assert Map.get(
             :sys.get_state(relay).store.engine.sender_grants,
             {person, no_sender_key},
             MapSet.new()
           ) == MapSet.new()
  end

  defp request(cookie) do
    %{Plug.Test.conn(:get, "/connections") | scheme: :https}
    |> Plug.Conn.put_req_header("cookie", "__Host-harklight=#{cookie}")
  end

  defp request_post(token, origin) do
    %{Plug.Test.conn(:post, "/sign-in", token) | scheme: :https, port: 443}
    |> Plug.Conn.put_req_header("origin", origin)
    |> Plug.Conn.put_req_header("content-type", "text/plain")
  end

  defp owner_post(path, body, cookie, origin \\ "https://www.example.com", request_id \\ nil) do
    cookies =
      "__Host-harklight=#{cookie}" <>
        if(request_id, do: "; __Host-harklight-invite=#{request_id}", else: "")

    %{Plug.Test.conn(:post, path, body) | scheme: :https, port: 443}
    |> Plug.Conn.put_req_header("cookie", cookies)
    |> Plug.Conn.put_req_header("origin", origin)
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
  end
end
