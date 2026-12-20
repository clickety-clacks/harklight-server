defmodule AttentionServer.PeopleTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{DashboardBackend, DashboardBrowserSession, DashboardReadHTTP, JSON, Relay, Store}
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
    assert {:error, :forbidden} = DashboardBackend.agent_logs(server.backend, {other, :feedback})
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
    assert get(server, location, cookie).status == 404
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
