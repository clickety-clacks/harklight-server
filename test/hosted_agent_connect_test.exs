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

  test "company browser continuation approves the existing agent attempt", ctx do
    server = start_server(ctx)
    relay = Server.relay(server)
    assert {:ok, person} = Relay.hosted_account_create(relay, "company-fixture")
    :sys.replace_state(relay, fn state ->
      assert {:ok, _} = AttentionServer.Store.AuthSchema.initialize(state.store.db)
      state
    end)
    {request, secret} = start_request(ctx, "a1", "Company agent")
    assert {200, started} = public(server, ctx, "POST", @public <> "start", request)
    ref = started["approval_url"] |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    assert {200, %{"grant" => grant}} =
             management(server, "POST", "/session-grants", %{
               "purpose" => "browser", "person_id" => person,
               "transaction" => "company-agent-continuation", "method" => "company"
             })
    response =
      Plug.Test.conn(:post, "/session-grants/redeem", JSON.encode!(%{
        "grant" => grant, "transaction" => "company-agent-continuation"
      }))
      |> AttentionServer.HostedRequests.call(AttentionServer.HostedRequests.init(relay: relay))
    assert response.status == 200
    assert {:ok, %{"method" => "company"}} = JSON.decode_line(response.resp_body <> "\n")
    [header] = Plug.Conn.get_resp_header(response, "set-cookie")
    ["__Host-harklight=" <> cookie | _] = String.split(header, ";")
    {:ok, sessions} = AttentionServer.DashboardBrowserSession.start_link(relay: relay)
    assert {:ok, %{person_id: ^person}} =
             AttentionServer.DashboardBrowserSession.resolve(sessions, cookie)
    assert {200, %{"state" => "approved"}} =
             management(server, "POST", @private <> "approve", %{
               "browser_attempt_ref" => ref, "person_id" => person
             })
    assert {200, %{"state" => "approved", "person_id" => ^person}} =
             public(server, ctx, "POST", @public <> "status", %{
               "attempt_id" => started["attempt_id"], "status_secret" => secret
             })
    :ok = GenServer.stop(sessions)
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
