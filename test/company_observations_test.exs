defmodule AttentionServer.CompanyObservationsTest.Observer do
  @behaviour AttentionServer.CompanyObserver
  def supported_issuers(context), do: Agent.get(context, & &1.issuers)

  def observe(context, identity) do
    %{owner: owner, result: result} = Agent.get(context, & &1)
    send(owner, {:observed, self(), identity})

    case result do
      :blocked -> receive do: ({:observation, result} -> result)
      fun when is_function(fun, 1) -> fun.(identity)
      result -> result
    end
  end
end

defmodule AttentionServer.CompanyObservationsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    BrowserAuth,
    ChangeLog,
    CompanyObservations,
    DashboardBackend,
    DeviceProof,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  alias AttentionServer.CompanyObserver.Worker

  import AttentionServer.ClientAPIFeedClient,
    only: [open_feed: 3, await_open: 2, until_closing: 2, events: 3]

  alias AttentionServer.Store.RecordTable
  @moduletag :tmp_dir
  @owner_key String.duplicate("a", 64)
  @member_key String.duplicate("b", 64)
  @sibling_key String.duplicate("c", 64)

  setup_all do
    certs = TLSFixtures.create!(server_san: "DNS:localhost")
    :ok = :public_key.cacerts_load(Path.join(certs, "ca.pem"))
    key = JOSE.JWK.generate_key({:rsa, 2048})

    on_exit(fn ->
      :public_key.cacerts_clear()
      File.rm_rf!(certs)
    end)

    %{certs: certs, provider_key: key}
  end

  setup c do
    path = Path.join(c.tmp_dir, "state.sqlite3")
    {:ok, seed} = Relay.start_link(store_path: path)
    {:ok, owner} = GenServer.call(seed, {:operator_bootstrap, @owner_key})
    {:ok, member} = GenServer.call(seed, {:operator_bootstrap, @member_key})
    {:ok, sibling} = GenServer.call(seed, {:operator_bootstrap, @sibling_key})
    GenServer.stop(seed)
    {:ok, clock} = Agent.start_link(fn -> System.system_time(:millisecond) end)
    test = self()

    {:ok, observer} =
      Agent.start_link(fn -> %{owner: test, issuers: [], result: :inconclusive} end)

    {:ok, provider} =
      Agent.start_link(fn ->
        %{
          issuer: nil,
          key: c.provider_key,
          codes: %{},
          refuse: false,
          public: false,
          subject: "member-subject"
        }
      end)

    listener =
      start_supervised!(
        {Bandit,
         plug: {AttentionServer.CompanySetupTest.Provider, provider},
         scheme: :https,
         port: 0,
         ip: {127, 0, 0, 1},
         certfile: Path.join(c.certs, "server.pem"),
         keyfile: Path.join(c.certs, "server.key")}
      )

    {:ok, {_, provider_port}} = ThousandIsland.listener_info(listener)
    issuer = "https://localhost:#{provider_port}"
    Agent.update(provider, &%{&1 | issuer: issuer})

    c =
      Map.merge(c, %{
        path: path,
        owner: owner,
        member: member,
        sibling: sibling,
        clock: clock,
        observer: observer,
        provider: provider,
        issuer: issuer
      })

    server = start_server(c)
    c = Map.merge(c, server)
    owner_cookie = sign_in(c, owner, @owner_key)
    member_cookie = sign_in(c, member, @member_key)
    sibling_cookie = sign_in(c, sibling, @sibling_key)
    assert request(c, :post, "/company-sign-in", fields(c), owner_cookie, :form).status == 200

    Map.merge(c, %{
      owner_cookie: owner_cookie,
      member_cookie: member_cookie,
      sibling_cookie: sibling_cookie
    })
  end

  test "normal startup has no observer; Off, unsupported and unlinked identities create no scheduling rows",
       c do
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    enable(c)
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    link(c, c.member_cookie)
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    Agent.update(c.observer, &%{&1 | issuers: [c.issuer <> "/unsupported"]})
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    Agent.update(c.observer, &%{&1 | issuers: [c.issuer]})

    assert request(
             c,
             :post,
             "/company-sign-in",
             Map.put(fields(c), "client_id", ""),
             c.owner_cookie,
             :form
           ).status == 200

    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    assert request(c, :get, "/sign-in/company").status == 401
    assert request(c, :post, "/company-sign-in", fields(c), c.owner_cookie, :form).status == 200

    assert request(
             c,
             :post,
             "/company-sign-in/enabled",
             %{"enabled" => "no"},
             c.owner_cookie,
             :form
           ).status == 200

    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    Supervisor.stop(c.supervisor)
    plain = start_server(c, false)

    refute Enum.any?(
             Supervisor.which_children(plain.supervisor),
             &(elem(&1, 0) == :company_observer)
           )

    refute observation_table?(Map.merge(c, plain))
    refute_receive {:observed, _, _}
  end

  test "exact denial withdraws target browser and native access, keeps sibling and owner, and interactive proof alone recovers",
       c do
    enable(c)
    link(c, c.member_cookie)
    # A recovery owner can be explicitly linked, but is never an observation target.
    Agent.update(c.provider, &%{&1 | subject: "owner-subject"})
    link(c, c.owner_cookie)
    Agent.update(c.provider, &%{&1 | subject: "member-subject"})
    enrolled = enrolled_device(c, c.member, @member_key, "a1")
    assert device_status(c, enrolled) == 200
    phone = native_sign_in(c, c.member, @member_key)
    sibling_phone = native_sign_in(c, c.sibling, @sibling_key)
    pending = native_approval(c, c.member, @member_key)
    assert inbox(c, c.member_cookie).status == 200
    assert inbox(c, c.sibling_cookie).status == 200
    assert inbox(c, nil, phone).status == 200
    assert inbox(c, nil, sibling_phone).status == 200
    :ok = ChangeLog.subscribe_closing(%{kind: :device, key: "observer-fixture", person: c.member})
    backend = backend(c)
    {:ok, session} = DashboardBackend.browser_context(backend, c.member_cookie)

    :ok =
      ChangeLog.subscribe_closing(
        Map.merge(session, %{kind: :browser, session_id: session.browser_session_id})
      )

    previous = Application.fetch_env(:attention_server, :client_api_feed_heartbeat_ms)
    Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)

    on_exit(fn ->
      case previous do
        {:ok, value} ->
          Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, value)

        :error ->
          Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms)
      end
    end)

    {browser_conn, browser_feed} = live_feed(c, c.member_cookie)
    {phone_conn, phone_feed} = live_feed(c, nil, phone)
    {other_conn, other_feed} = live_feed(c, nil, sibling_phone)
    prepare(c)
    assert observations(c) |> Enum.map(&hd/1) == ["member-subject"]
    set_result(c, &denial/1)
    due(c)
    assert Worker.run_once(c.worker) == {:ok, :denied}

    assert_receive {:observed, _,
                    %{issuer: issuer, subject: "member-subject", client_id: "fixture-client"}}

    assert issuer == c.issuer
    assert_receive {:client_closing, {:person, person}, :account_paused}
    assert person == c.member
    assert_receive {:client_closing, {:browser_session, _}, :revoked}
    {browser_conn, _, browser_closing} = until_closing(browser_conn, browser_feed)
    assert browser_closing.event == "closing"
    assert browser_closing.data["reason"] in ["account_paused", "revoked"]
    {phone_conn, _, phone_closing} = until_closing(phone_conn, phone_feed)
    assert phone_closing == %{event: "closing", data: %{"reason" => "account_paused"}}
    {other_conn, _, other_events} = events(other_conn, other_feed, 2)
    refute Enum.any?(other_events, &(&1[:event] == "closing"))
    Enum.each([browser_conn, phone_conn, other_conn], &Mint.HTTP.close/1)
    assert inbox(c, c.member_cookie).status == 401
    assert inbox(c, nil, phone).status == 403
    assert device_status(c, enrolled) == 403
    assert redeem_native(c, pending).status == 401
    assert inbox(c, c.sibling_cookie).status == 200
    assert inbox(c, nil, sibling_phone).status == 200
    assert inbox(c, c.owner_cookie).status == 200
    assert {:ok, [%{source: "company"}]} = Relay.people(c.relay, :locks, c.member)
    # Positive background information does not restore this hold.
    set_result(c, &Map.put(denial(&1), :decision, :allowed))
    due(c)
    assert Worker.run_once(c.worker) == {:ok, :allowed}
    assert {:ok, [%{source: "company"}]} = Relay.people(c.relay, :locks, c.member)
    assert company_sign_in(c).status == 303
    assert {:ok, []} = Relay.people(c.relay, :locks, c.member)
    # Recovery preserves the existing native-session effective lock semantics.
    assert inbox(c, nil, phone).status == 200
    assert device_status(c, enrolled) == 200
    assert inbox(c, c.member_cookie).status == 401
    assert redeem_native(c, pending).status == 401
    assert :ok = Relay.people(c.relay, :lock, {c.member, "administrator", c.owner})
    set_result(c, &denial/1)
    due(c)
    assert Worker.run_once(c.worker) == {:ok, :denied}
    assert company_sign_in(c).status == 401
    assert {:ok, [%{source: "administrator"}]} = Relay.people(c.relay, :locks, c.member)
    assert :ok = Relay.people(c.relay, :lock, {c.member, "company", c.owner})

    assert request(
             c,
             :post,
             "/company-sign-in/enabled",
             %{"enabled" => "no"},
             c.owner_cookie,
             :form
           ).status == 200

    due(c)
    assert Worker.run_once(c.worker) == :idle
    assert {:ok, holds} = Relay.people(c.relay, :locks, c.member)
    assert Enum.sort(Enum.map(holds, & &1.source)) == ~w(administrator company)
  end

  test "ambiguous, transient, mismatched and allowed results never lock or retain raw provider output",
       c do
    enable(c)
    link(c, c.member_cookie)
    prepare(c)

    for result <- [
          fn _ -> {:error, :timeout} end,
          fn _ -> %{"error" => "invalid_grant", "detail" => "synthetic provider detail"} end,
          fn i -> Map.put(denial(i), :conclusive, false) end,
          fn i -> Map.put(denial(i), :authority, :authentication) end,
          fn i -> Map.put(denial(i), :issuer, i.issuer <> "/other") end,
          fn i -> Map.put(denial(i), :subject, "other-subject") end,
          fn i -> Map.put(denial(i), :client_id, "other-client") end,
          fn i -> Map.put(denial(i), :decision, :allowed) end
        ] do
      set_result(c, result)
      due(c)
      assert Worker.run_once(c.worker) in [{:ok, :inconclusive}, {:ok, :allowed}]
      assert {:ok, []} = Relay.people(c.relay, :locks, c.member)
      assert inbox(c, c.member_cookie).status == 200
    end

    {:ok, [[outcome]]} =
      RecordTable.select(db(c), "SELECT outcome FROM harklight_company_observations")

    assert outcome == "allowed"

    {:ok, columns} =
      RecordTable.select(db(c), "PRAGMA table_info(harklight_company_observations)")

    assert Enum.map(columns, &Enum.at(&1, 1)) ==
             ~w(issuer subject person_id next_due_ms claim_id settings_revision proof_revision last_attempt_ms outcome)
  end

  test "I/O does not occupy Relay and settings, Off, newer proof and removed membership supersede an in-flight denial",
       c do
    enable(c)
    link(c, c.member_cookie)
    prepare(c)

    for change <- [:settings, :off, :proof, :membership] do
      set_result(c, :blocked)
      due(c)
      task = Task.async(fn -> Worker.run_once(c.worker) end)
      assert_receive {:observed, worker, identity}
      assert inbox(c, c.sibling_cookie).status == 200

      case change do
        :settings ->
          assert request(
                   c,
                   :post,
                   "/company-sign-in",
                   fields(c) |> Map.put("client_id", "changed-client"),
                   c.owner_cookie,
                   :form
                 ).status == 200

        :off ->
          assert request(
                   c,
                   :post,
                   "/company-sign-in/enabled",
                   %{"enabled" => "no"},
                   c.owner_cookie,
                   :form
                 ).status == 200

        :proof ->
          assert company_sign_in(c).status == 303

        :membership ->
          assert :ok = Relay.operator_organization_member(c.relay, c.member, false)
      end

      send(worker, {:observation, denial(identity)})
      assert Task.await(task) == {:ok, :superseded}
      assert {:ok, []} = Relay.people(c.relay, :locks, c.member)
      assert request(c, :post, "/company-sign-in", fields(c), c.owner_cookie, :form).status == 200
      enable(c)
      assert :ok = Relay.operator_organization_member(c.relay, c.member, true)
      prepare(c)
    end
  end

  test "provider proof from superseded settings cannot update observation state or release the company hold",
       c do
    enable(c)
    link(c, c.member_cookie)
    prepare(c)
    assert :ok = Relay.people(c.relay, :lock, {c.member, "company", c.owner})
    {path, jar} = provider_return(request(c, :get, "/sign-in/company"), nil)
    parent = self()
    Agent.update(c.provider, &Map.put(&1, :token_gate, parent))
    proof = Task.async(fn -> request(c, :get, path, nil, jar) end)
    assert_receive {:provider_token, token_worker}, 5_000
    before = observations(c)

    assert request(
             c,
             :post,
             "/company-sign-in",
             Map.put(fields(c), "client_id", "changed-client"),
             c.owner_cookie,
             :form
           ).status == 200

    send(token_worker, :continue_token)
    assert Task.await(proof, 10_000).status == 401
    assert observations(c) == before
    assert {:ok, [%{source: "company"}]} = Relay.people(c.relay, :locks, c.member)
    Agent.update(c.provider, &Map.delete(&1, :token_gate))
    assert request(c, :post, "/company-sign-in", fields(c), c.owner_cookie, :form).status == 200
    # Off/on also invalidates a previously authorized provider return.
    {old_path, old_jar} = provider_return(request(c, :get, "/sign-in/company"), nil)

    assert request(
             c,
             :post,
             "/company-sign-in/enabled",
             %{"enabled" => "no"},
             c.owner_cookie,
             :form
           ).status == 200

    enable(c)
    assert request(c, :get, old_path, nil, old_jar).status == 401
    assert observations(c) == before
    assert {:ok, [%{source: "company"}]} = Relay.people(c.relay, :locks, c.member)
    assert company_sign_in(c).status == 303
    assert {:ok, []} = Relay.people(c.relay, :locks, c.member)
  end

  test "missing affiliation and explicit affiliation removal are independently unscheduled", c do
    enable(c)
    link(c, c.member_cookie)
    Agent.update(c.observer, &%{&1 | issuers: [c.issuer]})

    :sys.replace_state(c.relay, fn state ->
      next = AttentionServer.Engine.delete_row(state.store.engine, :local_organizations, :default)

      {:ok, store} =
        AttentionServer.Store.commit(state.store, next, %{
          person: c.owner,
          actor: "fixture",
          action: "legacy_affiliation_fixture"
        })

      %{state | store: store}
    end)

    Supervisor.stop(c.supervisor)
    c = Map.merge(c, start_server(c))
    refute Map.has_key?(:sys.get_state(c.relay).store.engine.local_organizations, :default)
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    assert :ok = Relay.operator_organization_member(c.relay, c.member, false)
    assert Worker.run_once(c.worker) == :idle
    refute observation_table?(c)
    refute_receive {:observed, _, _}
    assert Map.has_key?(:sys.get_state(c.relay).store.engine.local_organizations, :default)
  end

  test "cadence and holds survive restart; deletion removes only the person's metadata and leaves settings",
       c do
    enable(c)
    link(c, c.member_cookie)
    Agent.update(c.provider, &%{&1 | subject: "sibling-subject"})
    link(c, c.sibling_cookie)
    Agent.update(c.provider, &%{&1 | subject: "member-subject"})
    prepare(c)
    set_result(c, &denial/1)
    due(c, "member-subject")
    assert Worker.run_once(c.worker) == {:ok, :denied}
    saved = observations(c)
    target = Enum.find(saved, &(hd(&1) == "member-subject"))
    assert Enum.at(target, 2) == Agent.get(c.clock, & &1) + CompanyObservations.interval_ms()
    assert length(saved) == 2
    Supervisor.stop(c.supervisor)
    restarted = start_server(c)
    c = Map.merge(c, restarted)
    assert Worker.run_once(c.worker) == :idle
    assert observations(c) == saved
    assert {:ok, [%{source: "company"}]} = Relay.people(c.relay, :locks, c.member)
    assert :ok = Relay.people(c.relay, :delete, {c.member, c.owner})
    assert [remaining] = observations(c)
    assert hd(remaining) == "sibling-subject"

    assert {:ok, [[1]]} =
             RecordTable.select(db(c), "SELECT count(*) FROM harklight_company_settings")

    assert {:ok, []} =
             RecordTable.select(
               db(c),
               "SELECT person_id FROM harklight_company_bindings WHERE person_id = ?",
               [c.member]
             )
  end

  defp start_server(c, compose \\ true) do
    port = available_port()
    origin = "https://localhost:#{port}"
    relay_name = {:global, {__MODULE__, make_ref()}}

    opts = [
      store_path: c.path,
      relay_name: relay_name,
      certfile: Path.join(c.certs, "server.pem"),
      keyfile: Path.join(c.certs, "server.key"),
      cacertfile: Path.join(c.certs, "ca.pem"),
      port: 0,
      enroll_port: 0,
      owner_port: 0,
      sign_in_s1: true,
      join_name: "localhost",
      public_base_url: origin,
      clock: fn -> Agent.get(c.clock, & &1) end,
      dashboard: [
        port: port,
        ip: {127, 0, 0, 1},
        owner_person: c.owner,
        people: true,
        skill_path: __ENV__.file,
        skill_path_saas: __ENV__.file
      ]
    ]

    opts =
      if compose,
        do:
          Keyword.put(
            opts,
            :company_observer,
            {AttentionServer.CompanyObservationsTest.Observer, c.observer}
          ),
        else: opts

    {:ok, supervisor} = Server.start_link(opts)
    Process.unlink(supervisor)
    on_exit(fn -> if Process.alive?(supervisor), do: Supervisor.stop(supervisor) end)

    worker =
      Enum.find_value(Supervisor.which_children(supervisor), fn {id, pid, _, _} ->
        if id == :company_observer, do: pid
      end)

    %{
      supervisor: supervisor,
      relay: Server.relay(supervisor),
      worker: worker,
      origin: origin,
      relay_name: relay_name
    }
  end

  defp live_feed(c, cookie, bearer \\ nil) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "localhost", URI.parse(c.origin).port,
        protocols: [:http2],
        mode: :passive,
        transport_opts: [cacertfile: Path.join(c.certs, "ca.pem"), versions: [:"tlsv1.3"]]
      )

    headers =
      if bearer,
        do: [{"authorization", "Bearer " <> bearer}],
        else: [{"cookie", "__Host-harklight=" <> cookie}]

    snapshot = inbox(c, cookie, bearer)
    assert snapshot.status == 200
    {:ok, %{"rev" => revision}} = JSON.decode_line(snapshot.body <> "\n")
    {conn, feed} = open_feed(conn, "?after=#{revision}", headers)
    {conn, feed} = await_open(conn, feed)
    assert feed.status == 200
    {conn, feed}
  end

  defp backend(c),
    do: %DashboardBackend{
      relay: c.relay,
      sessions: {:global, {AttentionServer.DashboardHTTPS, c.relay_name}},
      configured_owner_person: c.owner,
      origin: c.origin,
      people: true
    }

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)
    port
  end

  defp fields(c),
    do: %{
      "issuer" => c.issuer,
      "client_id" => "fixture-client",
      "client_secret" => "invented-secret",
      "contact_name" => "Morgan Example",
      "contact_email" => "help@example.test"
    }

  defp enable(c),
    do:
      assert(
        request(
          c,
          :post,
          "/company-sign-in/enabled",
          %{"enabled" => "yes"},
          c.owner_cookie,
          :form
        ).status == 200
      )

  defp db(c), do: :sys.get_state(c.relay).store.db

  defp observation_table?(c),
    do:
      RecordTable.select(
        db(c),
        "SELECT 1 FROM sqlite_schema WHERE name = 'harklight_company_observations'"
      ) != {:ok, []}

  defp observations(c),
    do:
      RecordTable.select(
        db(c),
        "SELECT subject, person_id, next_due_ms, claim_id, settings_revision, proof_revision, last_attempt_ms, outcome FROM harklight_company_observations ORDER BY subject"
      )
      |> elem(1)

  defp prepare(c) do
    Agent.update(c.observer, &%{&1 | issuers: [c.issuer]})
    assert Worker.run_once(c.worker) == :idle
  end

  defp due(c, subject \\ "member-subject"),
    do:
      RecordTable.run(
        db(c),
        "UPDATE harklight_company_observations SET next_due_ms = ? WHERE subject = ?",
        [Agent.get(c.clock, & &1), subject]
      )

  defp set_result(c, result), do: Agent.update(c.observer, &%{&1 | result: result})

  defp denial(identity),
    do: Map.merge(identity, %{decision: :denied, conclusive: true, authority: :company_access})

  defp sign_in(c, person, key) do
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(c.relay, person, key)
    response = request(c, :post, "/sign-in/code", %{"code" => code})
    assert response.status == 200
    cookies(response)["__Host-harklight"]
  end

  defp link(c, cookie) do
    response = request(c, :post, "/connections/company", %{"confirm" => "link"}, cookie, :form)
    {path, jar} = provider_return(response, cookie)
    assert request(c, :get, path, nil, jar).status == 303
  end

  defp company_sign_in(c) do
    {path, jar} = provider_return(request(c, :get, "/sign-in/company"), nil)
    request(c, :get, path, nil, jar)
  end

  defp provider_return(response, cookie) do
    assert response.status == 303
    result = Req.get!(hd(response.headers["location"]), redirect: false)
    callback = hd(result.headers["location"]) |> URI.parse()
    jar = Map.merge(jar(cookie), cookies(response))
    {callback.path <> "?" <> callback.query, jar}
  end

  defp request(c, method, path, fields \\ nil, cookie \\ nil, type \\ :json, bearer \\ nil) do
    headers =
      [{"origin", c.origin}] ++ if(bearer, do: [{"authorization", "Bearer " <> bearer}], else: [])

    headers =
      if map_size(jar(cookie)) > 0,
        do: [
          {"cookie", Enum.map_join(jar(cookie), "; ", fn {k, v} -> k <> "=" <> v end)} | headers
        ],
        else: headers

    opts = [
      method: method,
      url: c.origin <> path,
      headers: headers,
      redirect: false,
      decode_body: false
    ]

    opts =
      cond do
        is_nil(fields) -> opts
        type == :form -> Keyword.put(opts, :form, fields)
        true -> Keyword.put(opts, :json, fields)
      end

    Req.request!(opts)
  end

  defp jar(nil), do: %{}
  defp jar(cookie) when is_binary(cookie), do: %{"__Host-harklight" => cookie}
  defp jar(cookie), do: cookie

  defp cookies(response),
    do:
      Map.new(response.headers["set-cookie"] || [], fn header ->
        [name, value] =
          header |> String.split(";", parts: 2) |> hd() |> String.split("=", parts: 2)

        {name, value}
      end)

  defp inbox(c, cookie, bearer \\ nil),
    do: request(c, :get, "/v2/inbox", nil, cookie, :json, bearer)

  defp encode(value), do: Base.url_encode64(value, padding: false)

  defp enrolled_device(c, person, key, name) do
    certificate = TLSFixtures.certificate_der!(c.certs, name)

    {:ok, %{approval_code: code, expires_at: deadline}} =
      Relay.pending_enroll(c.relay, certificate, "Invented agent", "agent")

    {:ok, device} = AttentionServer.DeviceIdentity.from_certificate(certificate)

    assert {:ok, _} =
             Relay.owner_pending_approve(
               c.relay,
               person,
               key,
               code,
               device,
               deadline,
               [],
               "Invented agent"
             )

    {Path.join(c.certs, name <> ".pem"), Path.join(c.certs, name <> ".key")}
  end

  defp device_status(c, identity) do
    endpoint = %{
      address: {127, 0, 0, 1},
      name: "localhost",
      ca_file: Path.join(c.certs, "ca.pem"),
      port: Server.port(c.supervisor)
    }

    {:ok, status, _} = AttentionServer.HeadlessTLS.v2_get(endpoint, identity, "/v2/inbox")
    status
  end

  defp native_approval(c, person, key) do
    verifier = BrowserAuth.new_secret()
    {:ok, transaction} = Relay.create_native_transaction(c.relay, DeviceProof.digest(verifier))
    {:ok, %{"code" => code}} = Relay.owner_sign_in_code(c.relay, person, key)
    {:ok, %{transaction: ^transaction}} = Relay.redeem_owner_code(c.relay, code, transaction)
    %{transaction: transaction, verifier: verifier}
  end

  defp redeem_native(c, approved) do
    bearer = BrowserAuth.new_secret()
    hash = DeviceProof.digest(bearer)
    {public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    prefix = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

    response =
      request(c, :post, "/v2/auth/sign-in", %{
        "transaction" => approved.transaction,
        "verifier" => approved.verifier,
        "public_key" => encode(prefix <> public),
        "session_hash" => hash,
        "signature" =>
          encode(
            :crypto.sign(:ecdsa, :sha256, DeviceProof.sign_in_bytes(approved.transaction, hash), [
              private,
              :secp256r1
            ])
          ),
        "label" => "Invented phone"
      })

    Map.put(response, :fixture_bearer, bearer)
  end

  defp native_sign_in(c, person, key) do
    response = redeem_native(c, native_approval(c, person, key))
    assert response.status == 200
    response.fixture_bearer
  end
end
