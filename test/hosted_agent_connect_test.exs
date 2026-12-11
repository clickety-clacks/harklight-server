defmodule AttentionServer.HostedAgentConnectTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    ClientAPIFeedClient,
    ConversationFiles,
    DeviceIdentity,
    Engine,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  @origin "https://app.example.test"
  @public "/v2/agent-connect/"
  @private "/agent-connect/"

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "agent-connect-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "Hosted approval binds the stored label and key once across restart and separates revocation",
       ctx do
    server = start_server(ctx)
    relay = Server.relay(server)
    assert {:ok, person} = Relay.hosted_account_create(relay, "synthetic-first")
    assert {:ok, other} = Relay.hosted_account_create(relay, "synthetic-second")

    label = "  Work <exact> & punctuation  "
    {request, secret} = start_request(ctx, "a1", label)

    assert {200, started} = public(server, ctx, "POST", @public <> "start", request)
    assert %{"attempt_id" => id, "approval_url" => url, "state" => "pending"} = started
    assert map_size(started) == 3
    assert String.starts_with?(url, @origin <> "/account/agents/connect/")
    ref = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    assert id != ref and id != secret and ref != secret
    browser = %{"browser_attempt_ref" => ref, "person_id" => person}
    proof = %{"attempt_id" => id, "status_secret" => secret}

    assert {404, %{"error" => "not_found"}} = public(server, ctx, "GET", @public <> "start")

    assert {404, %{"error" => "not_found"}} =
             public(server, ctx, "POST", @public <> "approve", browser)

    assert {405, _} = management(server, "GET", @private <> "approve", browser)

    assert {200, %{"state" => "pending", "label" => ^label} = view} =
             management(server, "POST", @private <> "inspect", browser)

    assert map_size(view) == 2

    assert {200, %{"state" => "pending"}} =
             public(server, ctx, "POST", @public <> "status", proof)

    assert {401, %{"error" => "unauthorized", "retryable" => false, "request_id" => _}} =
             public(server, ctx, "POST", @public <> "status", %{proof | "status_secret" => ref})

    assert {404, %{"error" => "not_found"}} =
             public(server, ctx, "POST", @public <> "status", %{proof | "attempt_id" => ref})

    assert {401, %{"error" => "unauthorized"}} =
             management(server, "POST", @private <> "approve", %{
               browser
               | "person_id" => "unmapped"
             })

    assert {400, %{"error" => "invalid_field"}} =
             management(
               server,
               "POST",
               @private <> "approve",
               Map.put(browser, "label", "replaced")
             )

    assert :ok = Supervisor.stop(server)
    server = start_server(ctx)
    relay = Server.relay(server)
    assert {200, ^started} = public(server, ctx, "POST", @public <> "start", request)

    assert {409, %{"error" => "conflict"}} =
             public(server, ctx, "POST", @public <> "start", %{request | "label" => "changed"})

    assert {200, %{"state" => "approved", "connection_id" => key} = approved} =
             management(server, "POST", @private <> "approve", browser)

    assert map_size(approved) == 2

    assert {:ok, ^key} =
             DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a1"))

    assert {200, ^approved} = management(server, "POST", @private <> "approve", browser)

    assert {409, %{"error" => "conflict"}} =
             management(server, "POST", @private <> "approve", %{browser | "person_id" => other})

    assert {200,
            %{
              "state" => "approved",
              "person_id" => ^person,
              "device_id" => ^key,
              "request_generation" => 1
            } = completed} =
             public(server, ctx, "POST", @public <> "status", proof)

    assert %{
             "server_name" => "relay.test",
             "device_url" => device_url,
             "ca_pem" => pem,
             "ca_sha256" => pin
           } = completed

    assert device_url == "https://relay.test:#{Server.port(server)}"
    [{:Certificate, ca_der, :not_encrypted}] = :public_key.pem_decode(pem)

    assert [{:Certificate, ^ca_der, :not_encrypted}] =
             ctx.certs |> Path.join("ca.pem") |> File.read!() |> :public_key.pem_decode()

    assert pin == Base.encode16(:crypto.hash(:sha256, ca_der), case: :lower)

    assert {200, ^completed} = public(server, ctx, "POST", @public <> "cancel", proof)

    assert {200, %{"principal" => %{"person_id" => ^person, "device_id" => ^key}}} =
             device_me(server, ctx, "a1")

    assert %{label: ^label, revoked: false} = :sys.get_state(relay).store.engine.devices[key]

    {second_request, second_secret} = start_request(ctx, "a2", "Second connection")
    assert {200, second_attempt} = public(server, ctx, "POST", @public <> "start", second_request)

    second_browser = %{
      browser
      | "browser_attempt_ref" => Path.basename(second_attempt["approval_url"])
    }

    assert {200, %{"state" => "approved", "connection_id" => second_key}} =
             management(server, "POST", @private <> "approve", second_browser)

    refute second_key == key

    owner = Engine.hosted_owner_key(:sys.get_state(relay).store.engine, person)
    assert :ok = Relay.owner_revoke_device(relay, person, owner, key)

    assert_revoked(server, ctx, browser, proof, key)

    assert {200, %{"principal" => %{"person_id" => ^person, "device_id" => ^second_key}}} =
             device_me(server, ctx, "a2")

    assert :ok = Supervisor.stop(server)
    server = start_server(ctx)
    assert_revoked(server, ctx, browser, proof, key)

    assert {200, %{"state" => "approved", "connection_id" => ^second_key}} =
             management(server, "POST", @private <> "approve", second_browser)

    assert {200, %{"principal" => %{"person_id" => ^person, "device_id" => ^second_key}}} =
             device_me(server, ctx, "a2")

    second_proof = %{
      "attempt_id" => second_attempt["attempt_id"],
      "status_secret" => second_secret
    }

    assert {200, ^second_attempt} =
             public(server, ctx, "POST", @public <> "start", second_request)

    assert {200, %{"state" => "approved", "device_id" => ^second_key}} =
             public(server, ctx, "POST", @public <> "status", second_proof)
  end

  test "decline and private cancel are terminal and apply only to the exact attempt", ctx do
    server = start_server(ctx)
    assert {:ok, person} = Relay.hosted_account_create(Server.relay(server), "synthetic")
    {one, one_secret} = start_request(ctx, "a1", "Decline this connection")
    {two, two_secret} = start_request(ctx, "a2", "Cancel this connection")

    assert {200, started_one} = public(server, ctx, "POST", @public <> "start", one)
    assert {200, started_two} = public(server, ctx, "POST", @public <> "start", two)
    first = %{"attempt_id" => started_one["attempt_id"], "status_secret" => one_secret}
    second = %{"attempt_id" => started_two["attempt_id"], "status_secret" => two_secret}

    assert {401, %{"error" => "unauthorized"}} =
             public(server, ctx, "POST", @public <> "cancel", %{
               first
               | "status_secret" => two_secret
             })

    assert {200, %{"state" => "pending"}} =
             public(server, ctx, "POST", @public <> "status", first)

    browser_one = %{
      "browser_attempt_ref" => Path.basename(started_one["approval_url"]),
      "person_id" => person
    }

    browser_two = %{
      browser_one
      | "browser_attempt_ref" => Path.basename(started_two["approval_url"])
    }

    assert {200, %{"state" => "declined"}} =
             management(server, "POST", @private <> "decline", browser_one)

    assert {200, %{"state" => "declined"}} =
             public(server, ctx, "POST", @public <> "status", first)

    assert {200, %{"state" => "pending"}} =
             public(server, ctx, "POST", @public <> "status", second)

    assert {200, %{"state" => "cancelled"}} =
             public(server, ctx, "POST", @public <> "cancel", second)

    assert :ok = Supervisor.stop(server)
    server = start_server(ctx)

    assert {200, %{"state" => "declined"}} =
             management(server, "POST", @private <> "approve", browser_one)

    assert {200, %{"state" => "cancelled"}} =
             management(server, "POST", @private <> "approve", browser_two)

    assert {200, ^started_one} = public(server, ctx, "POST", @public <> "start", one)
    assert {200, ^started_two} = public(server, ctx, "POST", @public <> "start", two)
  end

  for s1? <- [false, true] do
    @standalone_s1 s1?
    test "standalone agent consent on the exact dashboard with S1 #{s1?}", ctx do
      {server, port, origin, person, owner_key, other, other_key} =
        start_standalone(ctx, @standalone_s1)

      relay = Server.relay(server)
      label = "Private <agent> & name"
      {request, secret} = start_request(ctx, "a1", label)
      assert {200, %{"approval_url" => url, "attempt_id" => id} = started} =
               public(server, ctx, "POST", @public <> "start", request)

      assert String.starts_with?(url, origin <> "/connections/agent-connect/")
      assert {200, ^started} = public(server, ctx, "POST", @public <> "start", request)
      path = URI.parse(url).path
      proof = %{"attempt_id" => id, "status_secret" => secret}
      assert {200, %{"state" => "pending"}} = public(server, ctx, "POST", @public <> "status", proof)

      sign_in = dashboard_http(ctx, port, "GET", path)
      assert sign_in.status == if(@standalone_s1, do: 200, else: 401)
      assert sign_in.body =~ ~s(data-return-path="#{path}")
      refute sign_in.body =~ "Private &lt;agent&gt;"
      assert dashboard_http(ctx, port, "POST", path, connect_form(origin), "confirm=connect").status == 401

      first = local_owner_cookie(ctx, port, origin, relay, person, owner_key, @standalone_s1)
      second = local_owner_cookie(ctx, port, origin, relay, person, owner_key, @standalone_s1)
      wrong = local_owner_cookie(ctx, port, origin, relay, other, other_key, @standalone_s1)
      refute first == second
      assert dashboard_http(ctx, port, "GET", path, [wrong]).status == 403
      assert dashboard_http(ctx, port, "POST", path, [wrong | connect_form(origin)], "confirm=connect").status == 403

      for cookie <- [first, second] do
        page = dashboard_http(ctx, port, "GET", path, [cookie])
        assert page.status == 200
        assert page.body =~ "Private &lt;agent&gt; &amp; name"
        assert page.body =~ origin
        assert page.body =~ ~s(action="#{path}")
      end

      assert dashboard_http(ctx, port, "POST", path, [second | connect_form("https://wrong.example.test")], "confirm=connect").status == 403
      assert {200, %{"state" => "pending"}} = public(server, ctx, "POST", @public <> "status", proof)
      assert dashboard_http(ctx, port, "POST", path, [first | connect_form(origin)], "confirm=connect").status == 303
      assert {200, %{"state" => "approved", "person_id" => ^person, "device_id" => id1,
                     "device_url" => device_url, "server_name" => "relay.test",
                     "ca_sha256" => pin, "ca_pem" => ca, "request_generation" => 1}} =
               public(server, ctx, "POST", @public <> "status", proof)
      assert device_url == "https://relay.test:#{Server.port(server)}"
      [{:Certificate, ca_der, :not_encrypted}] = :public_key.pem_decode(ca)
      assert pin == Base.encode16(:crypto.hash(:sha256, ca_der), case: :lower)
      assert {200, %{"principal" => %{"person_id" => ^person, "device_id" => ^id1}}} =
               device_me(server, ctx, "a1")

      {other_request, other_secret} = start_request(ctx, "a2", "Independent connection")
      assert {200, %{"approval_url" => other_url, "attempt_id" => other_id}} =
               public(server, ctx, "POST", @public <> "start", other_request)
      assert dashboard_http(ctx, port, "POST", URI.parse(other_url).path, [second | connect_form(origin)], "confirm=connect").status == 303
      assert dashboard_http(ctx, port, "POST", "/devices/remove/#{id1}", [first | connect_form(origin)], "confirm=remove").status == 303
      assert {404, %{"error" => "not_found"}} = public(server, ctx, "POST", @public <> "status", proof)
      assert dashboard_http(ctx, port, "GET", path, [second]).status == 404
      assert {200, %{"state" => "approved"}} =
               public(server, ctx, "POST", @public <> "status", %{"attempt_id" => other_id, "status_secret" => other_secret})
      assert {200, %{"principal" => %{"person_id" => ^person}}} = device_me(server, ctx, "a2")
    end
  end

  defp start_standalone(ctx, s1?) do
    path = Path.join(ctx.dir, "state.sqlite3")
    {:ok, seed} = Relay.start_link(store_path: path)
    owner_cert = TLSFixtures.certificate_der!(ctx.certs, "b1")
    other_cert = TLSFixtures.certificate_der!(ctx.certs, "unknown")
    assert {:ok, person} = Relay.operator_bootstrap(seed, owner_cert)
    assert {:ok, other} = Relay.operator_bootstrap(seed, other_cert)
    assert {:ok, owner_key} = DeviceIdentity.from_certificate(owner_cert)
    assert {:ok, other_key} = DeviceIdentity.from_certificate(other_cert)
    assert :ok = GenServer.stop(seed)

    [port, device_port, enroll_port] = available_ports()
    origin = "https://relay.test:#{port}"
    {:ok, server} =
      Server.start_link(
        store_path: path,
        certfile: Path.join(ctx.certs, "server.pem"),
        keyfile: Path.join(ctx.certs, "server.key"),
        cacertfile: Path.join(ctx.certs, "ca.pem"),
        public_base_url: origin,
        join_name: "relay.test",
        port: device_port,
        enroll_port: enroll_port,
        sign_in_s1: s1?,
        dashboard: [port: port, owner_person: person, ip: {127, 0, 0, 1}, skill_path: Path.join(ctx.dir, "SKILL.md")],
        relay_name: :"local_connect_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    {server, port, origin, person, owner_key, other, other_key}
  end

  defp available_ports do
    sockets = for _ <- 1..3 do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      socket
    end

    Enum.map(sockets, fn socket ->
      {:ok, {_, port}} = :inet.sockname(socket)
      :ok = :gen_tcp.close(socket)
      port
    end)
  end

  defp local_owner_cookie(ctx, port, origin, relay, person, key, s1?) do
    result =
      if s1? do
        assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(relay, person, key)
        dashboard_http(ctx, port, "POST", "/sign-in/code", [{"origin", origin}, {"content-type", "application/json"}], JSON.encode!(%{"code" => code}))
      else
        assert {:ok, %{"sign_in_url" => url}} = Relay.owner_browser_sign_in_create(relay, person, key)
        dashboard_http(ctx, port, "POST", "/sign-in", [{"origin", origin}, {"content-type", "text/plain"}], URI.parse(url).fragment)
      end

    assert result.status == if(s1?, do: 200, else: 204)
    {_, cookie} = List.keyfind(result.headers, "set-cookie", 0)
    {"cookie", hd(String.split(cookie, ";"))}
  end

  defp connect_form(origin),
    do: [{"origin", origin}, {"content-type", "application/x-www-form-urlencoded"}]

  defp dashboard_http(ctx, port, method, path, headers \\ [], body \\ nil) do
    conn = ClientAPIFeedClient.connect(port, ctx.certs, nil)
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp assert_revoked(server, ctx, browser, proof, key) do
    for operation <- ["inspect", "approve", "approve"] do
      assert {404, %{"error" => "not_found"}} =
               management(server, "POST", @private <> operation, browser)
    end

    assert {404, %{"error" => "not_found"}} =
             public(server, ctx, "POST", @public <> "status", proof)

    assert {:error, :unauthorized} = Relay.certificate_device_person(Server.relay(server), key)
  end

  defp start_request(ctx, name, label) do
    raw = :crypto.strong_rand_bytes(32)

    request = %{
      "request_id" => ConversationFiles.new_upload_id(),
      "public_certificate" => File.read!(Path.join(ctx.certs, name <> ".pem")),
      "label" => label,
      "status_secret_hash" => Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
    }

    {request, Base.encode16(raw, case: :lower)}
  end

  defp start_server(ctx) do
    {:ok, device} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, enrollment} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, {_, device_port}} = :inet.sockname(device)
    {:ok, {_, enrollment_port}} = :inet.sockname(enrollment)
    :ok = :gen_tcp.close(device)
    :ok = :gen_tcp.close(enrollment)

    {:ok, server} =
      Server.start_link(
        store_path: Path.join(ctx.dir, "state.sqlite3"),
        certfile: Path.join(ctx.certs, "server.pem"),
        keyfile: Path.join(ctx.certs, "server.key"),
        cacertfile: Path.join(ctx.certs, "ca.pem"),
        deployment_mode: :saas,
        public_base_url: @origin,
        join_name: "relay.test",
        port: device_port,
        enroll_port: enrollment_port,
        sign_in_s1: true,
        hosted_port: 0,
        dashboard: [port: 0, ip: {127, 0, 0, 1}, skill_path: Path.join(ctx.dir, "SKILL.md")],
        relay_name: :"connect_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    server
  end

  defp public(server, ctx, method, path, body \\ nil) do
    {:dashboard_https, dashboard, _, _} =
      Enum.find(Supervisor.which_children(server), &(elem(&1, 0) == :dashboard_https))

    {:dashboard_listener, listener, _, _} =
      Enum.find(Supervisor.which_children(dashboard), &(elem(&1, 0) == :dashboard_listener))

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    request(port, ctx, nil, method, path, body)
  end

  defp device_me(server, ctx, cert),
    do: request(Server.port(server), ctx, cert, "GET", "/v2/me", nil)

  defp request(port, ctx, cert, method, path, body) do
    conn = ClientAPIFeedClient.connect(port, ctx.certs, cert)
    headers = [{"content-type", "application/json"}]
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body && JSON.encode!(body))
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {response.status, decoded}
  end

  defp management(server, method, path, data) do
    body = JSON.encode!(data)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, Server.hosted_port(server), [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n",
        "Connection: close\r\nContent-Length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    {header, raw} =
      socket
      |> recv_all([])
      |> IO.iodata_to_binary()
      |> then(fn response ->
        [head, body] = String.split(response, "\r\n\r\n", parts: 2)
        {head, body}
      end)

    [_, status] = Regex.run(~r/\AHTTP\/1\.1 (\d{3})/, header)
    decoded = if raw == "", do: nil, else: elem(JSON.decode_line(raw <> "\n"), 1)
    {String.to_integer(status), decoded}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> recv_all(socket, [chunk | acc])
      {:error, :closed} -> Enum.reverse(acc)
    end
  end
end
