defmodule AttentionServer.PeopleTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{
    BrowserAuth,
    ChangeLog,
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    DeviceIdentity,
    DeviceProof,
    GuidedJoin,
    JSON,
    Relay,
    Store,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Migration.SourceTables
  alias AttentionServer.Store.RecordTable

  @moduletag :tmp_dir
  @owner_key String.duplicate("a", 64)
  @origin "https://local.example.test"
  @host "local.example.test"

  setup %{tmp_dir: directory} do
    path = Path.join(directory, "relay.sqlite3")
    # The operator adds two people with the Server stopped, as before.
    {:ok, stopped} = Relay.start_link(store_path: path)
    {:ok, owner} = GenServer.call(stopped, {:operator_bootstrap, @owner_key})
    {:ok, second} = GenServer.call(stopped, {:operator_bootstrap, String.duplicate("b", 64)})
    :ok = GenServer.stop(stopped)

    %{path: path, owner: %{person_id: owner, owner_key: @owner_key}, second: second}
  end

  test "an invited person joins a running Server and keeps their account after a restart",
       %{path: path, owner: owner} do
    server = start(path, owner)
    assert {:error, :invalid_name} = DashboardBackend.invite_person(server.backend, {owner, "  "})
    assert {:ok, %{id: id}} = DashboardBackend.invite_person(server.backend, {owner, "Dana  Whitfield"})

    assert {:ok, %{link: @origin <> "/invitation#" <> token, name: "Dana Whitfield"}} =
             DashboardBackend.person_invitation(server.backend, {owner, id})

    assert {:ok, %{invitations: [%{id: ^id, name: "Dana Whitfield"}], people: before}} =
             DashboardBackend.list_people(server.backend, owner)

    assert length(before) == 2
    assert get(server, "/invitation").status == 200
    assert {200, %{"name" => "Dana Whitfield"}} = post(server, "/invitation/open", %{"token" => token})

    stale = options(server, token)
    passkey = new_passkey()
    joined = finish(server, token, options(server, token), passkey)
    assert joined.status == 200
    cookie = joined.resp_cookies["__Host-harklight"].value

    # The link works once, also for a browser that had opened it before.
    assert {410, _} = post(server, "/invitation/open", %{"token" => token})
    assert finish(server, token, stale).status == 410

    assert {:ok, %{person_id: dana, owner_key: key, display_name: "Dana Whitfield"} = principal} =
             DashboardBackend.resolve_session(server.backend, cookie)

    assert {:ok, %{invitations: [], people: people}} =
             DashboardBackend.list_people(server.backend, owner)

    assert %{name: "Dana Whitfield", administrator: false, joined_at: at, devices: []} =
             Enum.find(people, &(&1.person_id == dana))

    assert is_integer(at)
    assert {:error, :forbidden} = DashboardBackend.list_people(server.backend, principal)

    stop(server)
    restarted = start(path, owner)
    assert {:ok, ^principal} = DashboardBackend.resolve_session(restarted.backend, cookie)
    assert {:ok, 1} = Relay.owner_revision(restarted.relay, dana, key)
    assert %{status: 200} = again = sign_in(restarted, passkey)
    assert {:ok, ^principal} = DashboardBackend.resolve_session(restarted.backend, cookie(again))
    stop(restarted)
  end

  test "a sign-in step that cannot be saved leaves no person and an open invitation",
       %{path: path, owner: owner} do
    server = start(path, owner)
    passkey = new_passkey()
    {:ok, %{token: first}} = DashboardBackend.invite_person(server.backend, {owner, "Dana"})
    {:ok, %{token: token}} = DashboardBackend.invite_person(server.backend, {owner, "Sam"})
    assert finish(server, first, options(server, first), passkey).status == 200

    # The same passkey cannot belong to two people.
    refute finish(server, token, options(server, token), passkey).status == 200

    assert {:ok, %{people: people, invitations: [%{name: "Sam"}]}} =
             DashboardBackend.list_people(server.backend, owner)

    assert length(people) == 3
    assert finish(server, token, options(server, token)).status == 200
    stop(server)
  end

  test "saas mode has no people tables or pages", %{tmp_dir: directory, owner: owner} do
    path = Path.join(directory, "hosted.sqlite3")
    {:ok, created} = Relay.start_link(store_path: path, deployment_mode: :saas)
    :ok = GenServer.stop(created)
    server = start(path, owner, relay: [deployment_mode: :saas])
    assert {:error, :disabled} = Relay.people(server.relay, :name, owner.person_id)
    assert get(server, "/invitation").status == 404
    assert get(server, "/people").status == 401
    stop(server)

    {:ok, store} = Store.open_relay(path)

    assert {:ok, []} =
             RecordTable.select(
               store.db,
               "SELECT name FROM sqlite_schema WHERE name LIKE 'harklight_people%' OR name LIKE 'harklight_person_%'"
             )

    :ok = Store.close(store)
  end

  test "a cancelled invitation no longer opens", %{path: path, owner: owner} do
    server = start(path, owner)
    {:ok, %{id: id, token: token}} = DashboardBackend.invite_person(server.backend, {owner, "Sam"})
    options = options(server, token)
    assert :ok = DashboardBackend.cancel_person_invitation(server.backend, {owner, id})
    assert {:error, :not_found} = DashboardBackend.cancel_person_invitation(server.backend, {owner, id})
    assert {410, _} = post(server, "/invitation/open", %{"token" => token})
    assert finish(server, token, options).status == 410
    assert {:ok, %{rows: [cancelled, invited]}} =
             DashboardBackend.activity(server.backend, {owner, {:page, nil}})

    assert %{kind: "person_invited", target_name: "Sam", target_person_id: person} = invited
    assert %{kind: "invitation_cancelled", target_name: "Sam", target_person_id: ^person} = cancelled
    stop(server)
  end

  test "an administrator does what the first one can, until the role is removed",
       %{path: path, owner: owner, second: second} do
    server = start(path, owner)
    other = %{person_id: second, owner_key: String.duplicate("b", 64)}

    assert {:ok, %{people: [first, unnamed]}} = DashboardBackend.list_people(server.backend, owner)
    assert %{configured_owner: true, administrator: true, name: nil} = first
    assert %{person_id: ^second, administrator: false, name: nil, joined_at: at} = unnamed
    assert is_integer(at)

    assert :ok = DashboardBackend.name_person(server.backend, {owner, second, "Priya Shah"})
    assert {:error, :not_found} = DashboardBackend.name_person(server.backend, {owner, "nobody", "X"})

    for denied <- [
          &DashboardBackend.agent_logs(&1, {other, :feedback}),
          &DashboardBackend.prioritization(&1, other),
          &DashboardBackend.invite_person(&1, {other, "Someone"}),
          &DashboardBackend.set_administrator(&1, {other, second, true})
        ],
        do: assert({:error, :forbidden} = denied.(server.backend))

    assert :ok = DashboardBackend.set_administrator(server.backend, {owner, second, true})
    assert {:ok, []} = DashboardBackend.agent_logs(server.backend, {other, :feedback})
    assert {:ok, _} = DashboardBackend.prioritization(server.backend, other)
    assert {:ok, _} = DashboardBackend.save_prioritization(server.backend, {other, "baseline", "", ""})
    assert {:ok, %{person_name: "Server owner"}} = DashboardBackend.list_devices(server.backend, other)
    assert {:ok, %{people: people}} = DashboardBackend.list_people(server.backend, other)
    assert %{name: "Priya Shah", administrator: true} = Enum.find(people, &(&1.person_id == second))

    assert {:error, :own_role} = DashboardBackend.set_administrator(server.backend, {other, second, false})

    assert {:error, :configured_owner} =
             DashboardBackend.set_administrator(server.backend, {other, owner.person_id, false})

    assert :ok = DashboardBackend.set_administrator(server.backend, {owner, second, false})
    assert {:ok, %{rows: [%{kind: "administrator_removed", target_name: "Priya Shah"} | _]}} =
             DashboardBackend.activity(server.backend, {owner, {:page, nil}})
    assert {:error, :forbidden} = DashboardBackend.agent_logs(server.backend, {other, :feedback})
    stop(server)
  end

  test "locking a person out stops every way in until they are let back in",
       %{path: path, owner: owner} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, join} = GuidedJoin.configuration(@host, 18444, 18443, File.read!(Path.join(certs, "ca.pem")))
    server = start(path, owner, relay: [join_configuration: join])
    {person, key, passkey, cookie} = joined(server, owner, "Jordan Lee")
    agent = agent(server, person, key, TLSFixtures.certificate_der!(certs, "a1"))
    {200, phone} = phone_sign_in(server, approved_phone(server, person, key))
    waiting_phone = approved_phone(server, person, key)
    {:ok, invite} = Relay.owner_invite_create(server.relay, person, key)
    assert {:ok, _} = Relay.invitation_resolve(server.relay, invite["invite_token"])
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(server.relay, person, key)
    assert agent_status(server, agent) == 200
    assert phone_status(server, phone) == 200
    assert {:ok, ^person, 1} = Relay.owner_identity(server.relay, key)
    :ok = ChangeLog.subscribe_closing(%{kind: :device, key: "any", person: person})
    {:ok, session} = DashboardBackend.browser_context(server.backend, cookie)
    :ok = ChangeLog.subscribe_closing(Map.merge(session, %{kind: :browser, session_id: session.browser_session_id}))

    assert :ok = DashboardBackend.lock_person(server.backend, {owner, person})
    assert_receive {:client_closing, {:person, ^person}, :account_paused}
    assert_receive {:client_closing, {:browser_session, _}, :revoked}

    refused = fn server ->
      assert {:error, :invalid_session} = DashboardBackend.resolve_session(server.backend, cookie)
      assert sign_in(server, passkey).status == 401
      assert post_conn(server, "/sign-in/code", %{"code" => code}).status == 401
      assert agent_status(server, agent) == 403
      assert phone_status(server, phone) == 403
      assert {401, _} = phone_sign_in(server, waiting_phone)
      assert {:error, :forbidden} = Relay.owner_identity(server.relay, key)
      assert {:error, :forbidden} = Relay.owner_sign_in_code(server.relay, person, key)
      assert {:error, _} = Relay.invitation_resolve(server.relay, invite["invite_token"])
      assert {:error, _} = Relay.owner_invite_create(server.relay, person, key)
    end

    refused.(server)
    # Repeating it keeps who locked them out first, and when.
    {:ok, locks} = Relay.people(server.relay, :locks, person)
    assert :ok = DashboardBackend.lock_person(server.backend, {owner, person})
    assert {:ok, ^locks} = Relay.people(server.relay, :locks, person)

    # Everybody else carries on, and the lock outlasts a restart.
    assert {:ok, _, 1} = Relay.owner_identity(server.relay, @owner_key)
    stop(server)
    server = start(path, owner, relay: [join_configuration: join])
    refused.(server)

    assert :ok = DashboardBackend.unlock_person(server.backend, {owner, person})
    assert {:ok, []} = Relay.people(server.relay, :locks, person)
    assert {:error, :invalid_session} = DashboardBackend.resolve_session(server.backend, cookie)
    assert agent_status(server, agent) == 200
    assert phone_status(server, phone) == 200
    assert {401, _} = phone_sign_in(server, waiting_phone)
    assert %{status: 200} = again = sign_in(server, passkey)
    assert {:ok, %{person_id: ^person}} = DashboardBackend.resolve_session(server.backend, cookie(again))
    stop(server)
  end

  test "an enrolled device's /v2/me reports only a company-source hold", %{path: path, owner: owner} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    {:ok, join} = GuidedJoin.configuration(@host, 18444, 18443, File.read!(Path.join(certs, "ca.pem")))
    server = start(path, owner, relay: [join_configuration: join])
    {person, key, _passkey, _cookie} = joined(server, owner, "Jordan Lee")
    {other, other_key, _, _} = joined(server, owner, "Sam Poe")
    {200, phone} = phone_sign_in(server, approved_phone(server, person, key))
    {200, other_phone} = phone_sign_in(server, approved_phone(server, other, other_key))
    agent = agent(server, person, key, TLSFixtures.certificate_der!(certs, "a1"))

    me = fn bearer -> phone_me(server, bearer) end
    held = &get_in(&1, ["account", "company_locked"])

    assert {200, %{"account" => %{"state" => "active", "company_locked" => false}}} = me.(phone)
    assert {200, %{"account" => %{"company_locked" => false}}} = agent_me(server, agent)

    # An administrator hold is not a company hold.
    assert :ok = DashboardBackend.lock_person(server.backend, {owner, person})
    assert {200, %{"account" => %{"state" => "paused", "company_locked" => false}}} = me.(phone)

    # A company hold alongside it, then each alone.
    assert :ok = Relay.people(server.relay, :lock, {person, "company", nil})
    assert {200, %{"account" => %{"state" => "paused", "company_locked" => true}}} = me.(phone)
    assert {200, %{"account" => %{"company_locked" => true}}} = agent_me(server, agent)
    assert :ok = DashboardBackend.unlock_person(server.backend, {owner, person})
    assert {200, %{"account" => %{"state" => "paused", "company_locked" => true}}} = me.(phone)

    # The marker reports the hold itself and nobody else's.
    assert {200, %{"account" => %{"state" => "active", "company_locked" => false}}} = me.(other_phone)
    assert {200, body} = me.(other_phone)
    refute inspect(body) =~ person

    stop(server)
    server = start(path, owner, relay: [join_configuration: join])
    assert {200, %{"account" => %{"company_locked" => true}}} = phone_me(server, phone)

    assert :ok = Relay.people(server.relay, :unlock, {person, "company", nil})
    assert {200, %{"account" => %{"state" => "active", "company_locked" => false}}} = phone_me(server, phone)

    # A hold under another source name, or a retired device, says nothing about a company.
    assert :ok = Relay.people(server.relay, :lock, {person, "company_sign_in", nil})
    assert false == held.(elem(phone_me(server, phone), 1))

    # Unauthenticated requests are refused as before.
    unauthenticated = Plug.Test.conn(:get, "/v2/me") |> Router.call(web_router(server))
    assert unauthenticated.status == 401
    stop(server)
  end

  test "a person stays locked out while any source holds a lock", %{path: path, owner: owner} do
    server = start(path, owner)
    {person, key, _passkey, _cookie} = joined(server, owner, "Jordan Lee")
    locked? = fn -> Relay.owner_identity(server.relay, key) == {:error, :forbidden} end

    assert :ok = Relay.people(server.relay, :lock, {person, "company_sign_in", nil})
    assert locked?.()
    assert :ok = DashboardBackend.lock_person(server.backend, {owner, person})
    assert :ok = Relay.people(server.relay, :unlock, {person, "company_sign_in", nil})
    assert {:ok, [%{source: "administrator"}]} = Relay.people(server.relay, :locks, person)
    assert locked?.()

    assert :ok = Relay.people(server.relay, :lock, {person, "company_sign_in", nil})
    assert :ok = DashboardBackend.unlock_person(server.backend, {owner, person})
    assert locked?.()
    assert :ok = Relay.people(server.relay, :unlock, {person, "company_sign_in", nil})
    refute locked?.()
    assert :ok = Relay.people(server.relay, :unlock, {person, "company_sign_in", nil})
    assert {:error, :not_found} = Relay.people(server.relay, :lock, {"nobody", "administrator", nil})
    stop(server)
  end

  test "who can be locked out, and by whom", %{path: path, owner: owner, second: second} do
    server = start(path, owner)
    other = %{person_id: second, owner_key: String.duplicate("b", 64)}
    {person, _, _, _} = joined(server, owner, "Jordan Lee")
    assert {:error, :forbidden} = DashboardBackend.lock_person(server.backend, {other, person})
    :ok = DashboardBackend.set_administrator(server.backend, {owner, second, true})
    assert {:error, :not_lockable} = DashboardBackend.lock_person(server.backend, {other, second})

    assert {:error, :not_lockable} =
             DashboardBackend.lock_person(server.backend, {other, owner.person_id})

    assert :ok = DashboardBackend.lock_person(server.backend, {other, person})
    assert :ok = DashboardBackend.unlock_person(server.backend, {owner, person})
    stop(server)
  end

  test "deleting a locked-out person removes everything of theirs and nothing else",
       %{path: path, owner: owner, second: second} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    server = start(path, owner, relay: [shared_messages: true])
    {person, key, passkey, person_cookie} = joined(server, owner, "Jordan Lee")
    {kept, _, kept_passkey, kept_cookie} = joined(server, owner, "Sam Ortiz")
    agent = agent(server, person, key, TLSFixtures.certificate_der!(certs, "a1"))
    {200, phone} = phone_sign_in(server, approved_phone(server, person, key))

    :ok = DashboardBackend.set_administrator(server.backend, {owner, person, true})
    jordan = %{person_id: person, owner_key: key}
    {:ok, %{token: unused}} = DashboardBackend.invite_person(server.backend, {jordan, "Dana"})

    cookies = "__Host-harklight=#{kept_cookie}; #{BrowserAuth.account_cookie(person)}=#{person_cookie}"

    named_request = fn path, account ->
      Plug.Test.conn(:get, path <> "?account=" <> account)
      |> Plug.Conn.put_req_header("cookie", cookies)
      |> Plug.Conn.put_req_header("origin", @origin)
    end

    assert %Plug.Conn{status: 200} =
             Router.call(named_request.("/v2/me", person), web_router(server))

    assert_named_access_revoked = fn server ->
      assert %Plug.Conn{status: 401, resp_cookies: cookies} =
               Router.call(named_request.("/v2/me", person), web_router(server))

      assert cookies == %{}

      assert %Plug.Conn{status: 401, resp_cookies: cookies} =
               call(server, named_request.("/connections", person))

      assert cookies == %{}
      assert %Plug.Conn{status: 200} = Router.call(named_request.("/v2/me", kept), web_router(server))
    end

    assert {:error, :not_locked} = DashboardBackend.delete_person(server.backend, {owner, person})
    :ok = DashboardBackend.lock_person(server.backend, {owner, person})
    assert_named_access_revoked.(server)
    assert {:error, :not_deletable} = DashboardBackend.delete_person(server.backend, {owner, owner.person_id})
    assert :ok = DashboardBackend.delete_person(server.backend, {owner, person})
    assert {:error, :not_found} = DashboardBackend.delete_person(server.backend, {owner, person})

    gone = fn server ->
      assert_named_access_revoked.(server)
      {:ok, %{people: people, invitations: []}} = DashboardBackend.list_people(server.backend, owner)
      assert Enum.sort(Enum.map(people, & &1.person_id)) == Enum.sort([owner.person_id, second, kept])
      assert sign_in(server, passkey).status == 401
      assert sign_in(server, kept_passkey).status == 200
      assert agent_status(server, agent) == 401
      assert phone_status(server, phone) == 401
      assert {410, _} = post(server, "/invitation/open", %{"token" => unused})
      assert {:error, _} = GenServer.call(server.relay, {:operator_bootstrap, key})
    end

    gone.(server)
    stop(server)

    {:ok, store} = Store.open_relay(path)
    {:ok, tables} = RecordTable.select(store.db, "SELECT name FROM sqlite_schema WHERE type = 'table'")

    for [table] <- tables,
        {:ok, columns} = RecordTable.select(store.db, "SELECT name FROM pragma_table_info('#{table}')"),
        [column] <- columns,
        column in ["person_id", "person", "invited_by"],
        table != "relay_audit" do
      assert {table, []} ==
               {table,
                elem(RecordTable.select(store.db, "SELECT 1 FROM #{table} WHERE #{column} = ?", [person]), 1)}
    end

    # The PostgreSQL export still knows every table.
    for [table] <- tables,
        do: refute(match?({:error, _}, SourceTables.disposition(table)), table)

    :ok = Store.close(store)
    server = start(path, owner, relay: [shared_messages: true])
    gone.(server)
    stop(server)
  end

  test "an administrator uses the People page", %{path: path, owner: owner, second: second} do
    server = start(path, owner)
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(server.relay, owner.person_id, @owner_key)
    signed_in = post_conn(server, "/sign-in/code", %{"code" => code})
    cookie = signed_in.resp_cookies["__Host-harklight"].value

    assert %{status: 200, resp_body: page} = get(server, "/people", cookie)
    assert page =~ "No name yet"
    assert page =~ ~s(aria-current="page">People</a>)
    assert page =~ "/people/#{second}/administrator"
    refute page =~ "/people/#{owner.person_id}/administrator"
    assert page =~ "Add a name"
    refute page =~ "Change name"

    assert submit(server, "/people/#{second}/name", %{"name" => "Priya <Shah>"}, cookie).status == 303
    assert submit(server, "/people/#{second}/administrator", %{"administrator" => "yes"}, cookie).status == 303
    page = get(server, "/people", cookie).resp_body
    assert page =~ "Priya &lt;Shah&gt;"
    assert page =~ "Remove administrator role"
    assert page =~ "Change name"
    assert get(server, "/people/#{second}/name", cookie).resp_body =~ ~s(value="Priya &lt;Shah&gt;")
    assert get(server, "/people/nobody/name", cookie).status == 404

    invited = submit(server, "/people/invitations", %{"name" => "Dana"}, cookie)
    assert invited.status == 303
    [location] = Plug.Conn.get_resp_header(invited, "location")
    shown = get(server, location, cookie).resp_body
    assert shown =~ "Invitation created for Dana."
    assert [_, token] = Regex.run(~r{<code id="tappable-link">#{@origin}/invitation#([^<]+)</code>}, shown)

    dana = finish(server, token, options(server, token)).resp_cookies["__Host-harklight"].value
    assert get(server, "/people", dana).status == 403
    assert submit(server, "/people/invitations", %{"name" => "X"}, dana).status == 403
    refute get(server, "/connections", dana).resp_body =~ ~s(href="/people")

    assert %{status: 400, resp_body: refused} =
             submit(server, "/people/invitations", %{"name" => " "}, cookie)

    assert refused =~ "That name can’t be used"

    page = get(server, "/people", cookie).resp_body
    [_, jordan] = Regex.run(~r{/people/([^/"]+)/lock" class="confirm"[^>]*>(?:(?!</form>).)*<b>Dana</b>}, page)
    refute page =~ "/people/#{owner.person_id}/lock"
    assert get(server, "/people/#{jordan}/lock", cookie).resp_body =~ "Lock out <b>Dana</b>?"
    assert submit(server, "/people/#{jordan}/lock", %{"confirm" => "lock"}, dana).status == 403
    assert submit(server, "/people/#{jordan}/lock", %{"confirm" => "lock"}, cookie).status == 303
    page = get(server, "/people", cookie).resp_body
    assert page =~ ~r/Locked out [A-Z][a-z]{2} \d+, \d{4}</
    assert page =~ "Let back in"
    assert page =~ "Delete <b>Dana</b>’s account?"
    assert get(server, "/people/#{jordan}/delete", cookie).resp_body =~ "This can’t be undone."
    assert get(server, "/inbox", dana).status in [302, 303]
    assert submit(server, "/people/#{jordan}/unlock", %{"confirm" => "unlock"}, cookie).status == 303
    page = get(server, "/people", cookie).resp_body
    refute page =~ "Let back in"
    refute page =~ "Delete account"
    assert submit(server, "/people/#{jordan}/delete", %{"confirm" => "delete"}, cookie).status == 400
    own = submit(server, "/people/#{owner.person_id}/delete", %{"confirm" => "delete"}, cookie)
    assert own.status == 400
    assert own.resp_body =~ "This account can’t be deleted"
    assert submit(server, "/people/#{jordan}/lock", %{"confirm" => "lock"}, cookie).status == 303
    assert submit(server, "/people/#{jordan}/delete", %{"confirm" => "delete"}, cookie).status == 303
    refute get(server, "/people", cookie).resp_body =~ jordan
    assert get(server, location, cookie).status == 404

    assert {:ok, %{rows: activity}} = DashboardBackend.activity(server.backend, {owner, {:page, nil}})
    assert Enum.map(Enum.filter(activity, &(&1.target_person_id == jordan)), & &1.kind) == [
             "person_deleted",
             "person_locked_out",
             "person_let_back_in",
             "person_locked_out",
             "person_invited"
           ]

    assert [%{kind: "person_deleted", target_name: "Dana", address: "127.0.0.1"} | _] = activity
    assert Enum.any?(activity, &match?(%{kind: "person_joined", actor_name: "Dana"}, &1))
    assert Enum.any?(activity, &match?(%{kind: "person_renamed", target_name: "Priya <Shah>"}, &1))
    assert Enum.any?(activity, &match?(%{kind: "administrator_added", target_name: "Priya <Shah>"}, &1))
    refute inspect(activity) =~ token
    assert get(server, "/admin/activity", cookie).resp_body =~ "Deleted Dana’s account"
    stop(server)
  end

  test "held enrolled Me reads only the configured company help contact, including Off and edits",
       %{path: path, owner: owner} do
    server = start(path, owner)
    {person, key, _, _} = joined(server, owner, "Jordan Example")
    {other, other_key, _, _} = joined(server, owner, "Sam Example")
    {200, phone} = phone_sign_in(server, approved_phone(server, person, key))
    {200, other_phone} = phone_sign_in(server, approved_phone(server, other, other_key))

    contact = fn phone ->
      {200, body} = phone_me(server, phone)
      refute JSON.encode!(body) =~ "invented-client-secret"
      get_in(body, ["account", "company_sign_in_contact"])
    end

    db = :sys.get_state(server.relay).store.db
    absent = {:ok, []}

    assert RecordTable.select(
             db,
             "SELECT name FROM sqlite_schema WHERE name = 'harklight_company_settings'"
           ) == absent

    assert is_nil(contact.(phone))
    assert :ok = Relay.people(server.relay, :lock, {person, "company", nil})
    assert is_nil(contact.(phone))
    # A held read does not initialize optional settings.
    assert RecordTable.select(
             db,
             "SELECT name FROM sqlite_schema WHERE name = 'harklight_company_settings'"
           ) == absent

    assert :ok = Relay.people(server.relay, :lock, {person, "administrator", owner.person_id})

    fields = %{
      "issuer" => "https://provider.example.test",
      "client_id" => "fixture-client",
      "client_secret" => "invented-client-secret",
      "contact_name" => "Morgan Example",
      "contact_email" => "help@example.test"
    }

    save = fn name, email ->
      assert {:ok, _} =
               Relay.company_setup(
                 server.relay,
                 {owner.person_id, owner.person_id},
                 :save,
                 Map.merge(fields, %{"contact_name" => name, "contact_email" => email})
               )
    end

    save.(" Morgan Example ", " help@example.test ")
    assert contact.(phone) == %{"name" => "Morgan Example", "email" => "help@example.test"}
    assert is_nil(contact.(other_phone))

    assert {:ok, _} =
             Relay.company_setup(
               server.relay,
               {owner.person_id, owner.person_id},
               :set_enabled,
               true
             )

    assert {:ok, _} =
             Relay.company_setup(
               server.relay,
               {owner.person_id, owner.person_id},
               :set_enabled,
               false
             )

    assert contact.(phone) == %{"name" => "Morgan Example", "email" => "help@example.test"}
    save.("New Helper", "")
    assert contact.(phone) == %{"name" => "New Helper"}
    save.("", "new-help@example.test")
    assert contact.(phone) == %{"email" => "new-help@example.test"}
    save.(" ", " ")
    assert is_nil(contact.(phone))
    save.("Restart Helper", "")
    stop(server)
    server = start(path, owner)

    assert {200,
            %{
              "account" => %{
                "company_sign_in_contact" => %{"name" => "Restart Helper"},
                "state" => "paused",
                "company_locked" => true
              }
            }} = phone_me(server, phone)

    assert :ok = Relay.people(server.relay, :unlock, {person, "company", nil})
    assert {200, %{"account" => account}} = phone_me(server, phone)
    assert account["state"] == "paused" and account["company_locked"] == false
    refute Map.has_key?(account, "company_sign_in_contact")
    assert {200, %{"account" => unrelated}} = phone_me(server, other_phone)
    refute Map.has_key?(unrelated, "company_sign_in_contact")
    stop(server)
  end

  test "people an earlier Server added keep the date they joined", %{path: path, owner: owner} do
    {:ok, store} = Store.open_relay(path)
    :ok = RecordTable.run(store.db, "DROP TABLE harklight_people", [])
    :ok = RecordTable.run(store.db, "DROP TABLE harklight_person_invitations", [])
    :ok = Store.close(store)

    server = start(path, owner)
    {:ok, %{people: people}} = DashboardBackend.list_people(server.backend, owner)
    assert length(people) == 2
    assert Enum.all?(people, &is_integer(&1.joined_at))
    stop(server)
  end

  test "with the flag off the invitation pages and people are absent",
       %{path: path, owner: owner, second: second} do
    server = start(path, owner, people: false)
    assert {:error, :disabled} = DashboardBackend.list_people(server.backend, owner)
    assert DashboardBackend.administrator?(server.backend, owner)
    refute DashboardBackend.administrator?(server.backend, %{person_id: second})
    assert get(server, "/invitation").status == 404
    assert get(server, "/invitation.js").status == 404
    assert post_conn(server, "/invitation/open", %{"token" => "x"}).status == 404
    assert {:ok, []} = DashboardBackend.agent_logs(server.backend, {owner, :feedback})
    stop(server)
  end

  defp start(path, owner, options \\ []) do
    {:ok, relay} =
      Relay.start_link(
        [store_path: path, sign_in_s1: true, dashboard_origin: @origin] ++
          Keyword.get(options, :relay, [])
      )

    {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

    backend = %DashboardBackend{
      relay: relay,
      sessions: sessions,
      configured_owner_person: owner.person_id,
      origin: @origin,
      people: Keyword.get(options, :people, true)
    }

    dashboard =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, backend},
        skill_path: __ENV__.file,
        expected_origin: @origin
      )

    %{relay: relay, sessions: sessions, backend: backend, dashboard: dashboard}
  end

  defp stop(server) do
    :ok = GenServer.stop(server.sessions)
    :ok = GenServer.stop(server.relay)
  end

  defp options(server, token) do
    assert {200, options} = post(server, "/invitation/passkey/options", %{"token" => token})
    options
  end

  defp joined(server, owner, name) do
    {:ok, %{token: token}} = DashboardBackend.invite_person(server.backend, {owner, name})
    passkey = new_passkey()
    cookie = cookie(finish(server, token, options(server, token), passkey))
    {:ok, %{person_id: person, owner_key: key}} = DashboardBackend.resolve_session(server.backend, cookie)
    {person, key, passkey, cookie}
  end

  # An agent that asked to connect and that the person approved.
  defp agent(server, person, key, certificate) do
    {:ok, %{approval_code: code, expires_at: deadline}} =
      Relay.pending_enroll(server.relay, certificate, "Agent", "agent")

    {:ok, device} = DeviceIdentity.from_certificate(certificate)

    {:ok, _} =
      Relay.owner_pending_approve(server.relay, person, key, code, device, deadline, [], "Agent")

    certificate
  end

  defp agent_status(server, certificate) do
    Plug.Test.conn(:get, "/v2/inbox")
    |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
    |> Router.call(Router.init(relay: server.relay))
    |> Map.fetch!(:status)
  end

  # An app sign-in the person has approved with a one-time code.
  defp approved_phone(server, person, key) do
    verifier = BrowserAuth.new_secret()
    {:ok, transaction} = Relay.create_native_transaction(server.relay, DeviceProof.digest(verifier))
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(server.relay, person, key)
    {:ok, %{transaction: ^transaction}} = Relay.redeem_owner_code(server.relay, code, transaction)
    %{transaction: transaction, verifier: verifier}
  end

  # The app's half: it proves its key and holds the bearer it made.
  defp phone_sign_in(server, approved) do
    bearer = BrowserAuth.new_secret()
    hash = DeviceProof.digest(bearer)
    {public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    prefix = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
    proof = DeviceProof.sign_in_bytes(approved.transaction, hash)

    conn =
      Plug.Test.conn(
        :post,
        "/v2/auth/sign-in",
        JSON.encode!(%{
          "transaction" => approved.transaction,
          "verifier" => approved.verifier,
          "public_key" => encode(prefix <> public),
          "session_hash" => hash,
          "signature" => encode(:crypto.sign(:ecdsa, :sha256, proof, [private, :secp256r1])),
          "label" => "Phone"
        })
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Router.call(web_router(server))

    {conn.status, bearer}
  end

  defp phone_status(server, bearer) do
    Plug.Test.conn(:get, "/v2/inbox")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
    |> Router.call(web_router(server))
    |> Map.fetch!(:status)
  end

  defp phone_me(server, bearer) do
    conn =
      Plug.Test.conn(:get, "/v2/me")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
      |> Router.call(web_router(server))

    {conn.status, JSON.decode_line(conn.resp_body <> "\n") |> elem(1)}
  end

  defp agent_me(server, certificate) do
    conn =
      Plug.Test.conn(:get, "/v2/me")
      |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
      |> Router.call(Router.init(relay: server.relay))

    {conn.status, JSON.decode_line(conn.resp_body <> "\n") |> elem(1)}
  end

  defp web_router(server),
    do:
      Router.init(
        relay: server.relay,
        auth: {:browser, {DashboardBackend, server.backend}, @origin}
      )

  defp new_passkey do
    {public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    %{id: :crypto.strong_rand_bytes(32), public: public, private: private}
  end

  defp sign_in(server, passkey) do
    {200, %{"reference" => reference, "publicKey" => %{"challenge" => challenge}}} =
      post(server, "/sign-in/passkey/options", %{})

    data = <<:crypto.hash(:sha256, @host)::binary, 0x05, 0::32>>
    client = client_data("webauthn.get", challenge)

    signature =
      :crypto.sign(:ecdsa, :sha256, data <> :crypto.hash(:sha256, client), [
        passkey.private,
        :secp256r1
      ])

    post_conn(server, "/sign-in/passkey/finish", %{
      "reference" => reference,
      "credential_id" => encode(passkey.id),
      "authenticator_data" => encode(data),
      "client_data" => encode(client),
      "signature" => encode(signature)
    })
  end

  defp cookie(conn), do: conn.resp_cookies["__Host-harklight"].value

  defp client_data(type, challenge),
    do:
      JSON.encode!(%{
        "type" => type,
        "challenge" => challenge,
        "origin" => @origin,
        "crossOrigin" => false
      })

  defp finish(
         server,
         token,
         %{"reference" => reference, "publicKey" => %{"challenge" => challenge}},
         passkey \\ new_passkey()
       ) do
    %{id: id, public: <<4, x::binary-size(32), y::binary-size(32)>>} = passkey
    cose = CBOR.encode(%{1 => 2, 3 => -7, -1 => 1, -2 => bytes(x), -3 => bytes(y)})
    rp = :crypto.hash(:sha256, @host)
    auth = <<rp::binary, 0x45, 0::32, 0::128, byte_size(id)::16, id::binary, cose::binary>>

    post_conn(server, "/invitation/passkey/finish", %{
      "token" => token,
      "reference" => reference,
      "attestation" =>
        encode(CBOR.encode(%{"fmt" => "none", "authData" => bytes(auth), "attStmt" => %{}})),
      "client_data" => encode(client_data("webauthn.create", challenge))
    })
  end

  defp bytes(value), do: %CBOR.Tag{tag: :bytes, value: value}
  defp encode(value), do: Base.url_encode64(value, padding: false)

  defp get(server, path, cookie \\ nil),
    do: call(server, with_cookie(Plug.Test.conn(:get, path), cookie))

  defp submit(server, path, fields, cookie) do
    conn =
      Plug.Test.conn(:post, path, URI.encode_query(fields))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")

    call(server, with_cookie(conn, cookie))
  end

  defp with_cookie(conn, nil), do: conn

  defp with_cookie(conn, cookie),
    do: Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=" <> cookie)

  defp post(server, path, payload) do
    conn = post_conn(server, path, payload)
    {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
    {conn.status, body}
  end

  defp post_conn(server, path, payload) do
    conn =
      Plug.Test.conn(:post, path, JSON.encode!(payload))
      |> Plug.Conn.put_req_header("origin", @origin)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    call(server, conn)
  end

  defp call(server, conn),
    do: conn |> Map.merge(%{scheme: :https, port: 443}) |> DashboardReadHTTP.call(server.dashboard)
end
