defmodule AttentionServer.SelfHostedAgentConnectTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    ClientAPIFeedClient,
    ConversationFiles,
    DashboardHTTPS,
    DeviceIdentity,
    GuidedJoin,
    JSON,
    Relay,
    TLSFixtures
  }

  # A LAN address the agent reached the Server at; the approval link uses it.
  @lan "192.168.1.20"

  setup do
    certs = TLSFixtures.create!()

    dir =
      Path.join(System.tmp_dir!(), "self-hosted-connect-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    on_exit(fn ->
      File.rm_rf!(certs)
      File.rm_rf!(dir)
    end)

    skill_path = Path.join(dir, "SKILL.md")
    File.write!(skill_path, "---\nname: harklight-agent\nversion: \"0.1.0\"\n---\n")
    port = available_port()

    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    {:ok, relay} =
      Relay.start_link(
        store_path: Path.join(dir, "relay.sqlite3"),
        join_configuration: join,
        dashboard_origin: "https://relay.test:#{port}"
      )

    device_listener =
      start_supervised!(
        {AttentionServer.ClientAPI.Listener,
         relay: relay,
         certfile: Path.join(certs, "server.pem"),
         keyfile: Path.join(certs, "server.key"),
         cacertfile: Path.join(certs, "ca.pem")}
      )

    device_port = AttentionServer.ClientAPI.Listener.port(device_listener)

    owner_cert = TLSFixtures.certificate_der!(certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    {:ok, key} = DeviceIdentity.from_certificate(owner_cert)

    {:ok, listener} =
      DashboardHTTPS.start_link(
        relay: relay,
        owner_person: person,
        port: port,
        ip: {127, 0, 0, 1},
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        skill_path: skill_path
      )

    Process.unlink(listener)
    on_exit(fn -> if Process.alive?(listener), do: Supervisor.stop(listener) end)

    {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, key)
    host = "#{@lan}:#{port}"

    {204, headers, _} =
      https(certs, port, "POST", "/sign-in", host,
        body: credential["sign_in_token"],
        type: "text/plain",
        origin: "https://#{host}"
      )

    [_, cookie] = Regex.run(~r/__Host-harklight=([^;\r\n]+)/, headers)

    %{
      device_port: device_port,
      certs: certs,
      port: port,
      host: host,
      cookie: cookie,
      person: person,
      relay: relay,
      skill_path: skill_path
    }
  end

  test "a self-hosted Server connects an agent through its own browser approval page", ctx do
    label = "Work laptop <Codex> & more"
    {request, secret} = start_request(ctx.certs, "a2", label)

    {200, _, started} = api(ctx, "start", request)
    assert %{"attempt_id" => id, "approval_url" => url, "state" => "pending"} = started
    assert map_size(started) == 3
    assert String.starts_with?(url, "https://#{ctx.host}/account/agents/connect/")
    path = URI.parse(url).path
    proof = %{"attempt_id" => id, "status_secret" => secret}

    # Repeating the same intent returns the same attempt.
    assert {200, _, ^started} = api(ctx, "start", request)
    assert {200, _, %{"state" => "pending"}} = api(ctx, "status", proof)

    # Without a session the page asks the person to sign in, then returns here.
    {401, _, signed_out} = https(ctx.certs, ctx.port, "GET", path, ctx.host)
    assert signed_out =~ "Sign in"

    {200, _, page} = https(ctx.certs, ctx.port, "GET", path, ctx.host, cookie: ctx.cookie)
    assert page =~ "Connect this agent?"
    assert page =~ ~s(<label for="connection-name">Connection name</label>)

    assert page =~
             ~s(name="connection_name" type="text" autocomplete="off" maxlength="200" value="Work laptop &lt;Codex&gt; &amp; more")

    assert page =~ ~s(name="decision" value="approve")

    # A form from another origin cannot decide.
    {403, _, _} =
      https(ctx.certs, ctx.port, "POST", path, ctx.host,
        cookie: ctx.cookie,
        body: "decision=approve",
        origin: "https://elsewhere.test"
      )

    assert {200, _, %{"state" => "pending"}} = api(ctx, "status", proof)

    {200, _, done} =
      https(ctx.certs, ctx.port, "POST", path, ctx.host,
        cookie: ctx.cookie,
        body: "decision=approve",
        origin: "https://#{ctx.host}"
      )

    assert done =~ "Agent connected"

    assert {200, _, approved} = api(ctx, "status", proof)
    person = ctx.person

    assert %{
             "state" => "approved",
             "person_id" => ^person,
             "device_id" => device,
             "server_name" => "relay.test",
             "ca_pem" => _,
             "ca_sha256" => _
           } = approved

    assert is_binary(device)

    assert [
             ["sign_in", "one-use link", nil],
             ["device_approved", nil, ^label]
           ] = activity(ctx.relay)

    # Approving again shows the same outcome; cancel cannot undo it.
    {200, _, again} = https(ctx.certs, ctx.port, "GET", path, ctx.host, cookie: ctx.cookie)
    assert again =~ "Agent connected"
    assert {200, _, %{"state" => "approved"}} = api(ctx, "cancel", proof)
  end

  for {fields, expected} <- [
        {%{"connection_name" => "  Project <helper> & more  "}, "Project <helper> & more"},
        {%{}, "Proposed agent"},
        {%{"connection_name" => " \t "}, "Proposed agent"}
      ] do
    test "dashboard approval names the connection with #{inspect(fields)}", ctx do
      {request, _secret} = start_request(ctx.certs, "a2", "Proposed agent")
      assert {200, _, %{"approval_url" => url}} = api(ctx, "start", request)

      {200, _, page} =
        https(ctx.certs, ctx.port, "GET", URI.parse(url).path, ctx.host, cookie: ctx.cookie)

      assert page =~ ~s(name="connection_name")
      assert page =~ ~s(value="Proposed agent")

      fields = Map.put(unquote(Macro.escape(fields)), "decision", "approve")

      assert {200, _, done} =
               https(ctx.certs, ctx.port, "POST", URI.parse(url).path, ctx.host,
                 cookie: ctx.cookie,
                 body: URI.encode_query(fields),
                 origin: "https://#{ctx.host}"
               )

      assert done =~ "Agent connected"
      expected = unquote(expected)
      assert {200, %{"principal" => %{"connection_name" => ^expected}}} = device_me(ctx, "a2")

      {200, _, connections} =
        https(ctx.certs, ctx.port, "GET", "/connections", ctx.host, cookie: ctx.cookie)

      escaped = expected |> Plug.HTML.html_escape() |> IO.iodata_to_binary()
      assert connections =~ escaped
    end
  end

  test "declining and cancelling end a self-hosted request", ctx do
    {request, secret} = start_request(ctx.certs, "a2", "Declined agent")
    {200, _, %{"attempt_id" => id, "approval_url" => url}} = api(ctx, "start", request)
    path = URI.parse(url).path

    {200, _, declined} =
      https(ctx.certs, ctx.port, "POST", path, ctx.host,
        cookie: ctx.cookie,
        body: "decision=decline",
        origin: "https://#{ctx.host}"
      )

    assert declined =~ "Connection declined"
    assert ["device_declined", nil, "Declined agent"] = List.last(activity(ctx.relay))

    assert {200, _, %{"state" => "declined"}} =
             api(ctx, "status", %{"attempt_id" => id, "status_secret" => secret})

    {request, secret} = start_request(ctx.certs, "b1", "Cancelled agent")
    {200, _, %{"attempt_id" => id, "approval_url" => url}} = api(ctx, "start", request)
    proof = %{"attempt_id" => id, "status_secret" => secret}
    assert {200, _, %{"state" => "cancelled"}} = api(ctx, "cancel", proof)

    {200, _, cancelled} =
      https(ctx.certs, ctx.port, "GET", URI.parse(url).path, ctx.host, cookie: ctx.cookie)

    assert cancelled =~ "Request cancelled"

    {404, _, missing} =
      https(ctx.certs, ctx.port, "GET", "/account/agents/connect/unknown", ctx.host,
        cookie: ctx.cookie
      )

    assert missing =~ "Request not found"
  end

  test "a self-hosted Server without guided enrollment says it can't connect agents", ctx do
    store = Path.join(System.tmp_dir!(), "no-join-#{System.unique_integer([:positive])}.sqlite3")
    on_exit(fn -> File.rm(store) end)
    {:ok, relay} = Relay.start_link(store_path: store)
    owner_cert = TLSFixtures.certificate_der!(ctx.certs, "a1")
    {:ok, person} = Relay.operator_bootstrap(relay, owner_cert)
    port = available_port()

    {:ok, listener} =
      DashboardHTTPS.start_link(
        relay: relay,
        owner_person: person,
        port: port,
        ip: {127, 0, 0, 1},
        certfile: Path.join(ctx.certs, "server.pem"),
        keyfile: Path.join(ctx.certs, "server.key"),
        skill_path: ctx.skill_path
      )

    Process.unlink(listener)
    on_exit(fn -> if Process.alive?(listener), do: Supervisor.stop(listener) end)

    {request, _secret} = start_request(ctx.certs, "a2", "Agent")

    assert {400, _, %{"error" => "unsupported", "retryable" => false}} =
             api(%{ctx | port: port, host: "#{@lan}:#{port}"}, "start", request)
  end

  defp activity(relay) do
    {:ok, rows} =
      AttentionServer.Store.RecordTable.select(
        :sys.get_state(relay).store.db,
        "SELECT kind, method, target_device_name FROM harklight_activity ORDER BY id",
        []
      )

    rows
  end

  defp device_me(ctx, cert) do
    conn = ClientAPIFeedClient.connect(ctx.device_port, ctx.certs, cert)
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/v2/me", [], nil)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {response.status, decoded}
  end

  defp api(ctx, operation, body) do
    {status, headers, raw} =
      https(ctx.certs, ctx.port, "POST", "/v2/agent-connect/" <> operation, ctx.host,
        body: JSON.encode!(body),
        type: "application/json"
      )

    {:ok, decoded} = JSON.decode_line(raw <> "\n")
    {status, headers, decoded}
  end

  defp start_request(certs, name, label) do
    raw = :crypto.strong_rand_bytes(32)

    request = %{
      "request_id" => ConversationFiles.new_upload_id(),
      "public_certificate" => File.read!(Path.join(certs, name <> ".pem")),
      "label" => label,
      "status_secret_hash" => Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
    }

    {request, Base.encode16(raw, case: :lower)}
  end

  defp https(certs, port, method, path, host, opts \\ []) do
    body = Keyword.get(opts, :body, "")

    headers =
      [
        "#{method} #{path} HTTP/1.1\r\nHost: #{host}\r\n",
        if(opts[:cookie], do: "Cookie: __Host-harklight=#{opts[:cookie]}\r\n", else: ""),
        if(opts[:origin], do: "Origin: #{opts[:origin]}\r\n", else: ""),
        if(method == "POST",
          do:
            "Content-Type: #{Keyword.get(opts, :type, "application/x-www-form-urlencoded")}\r\n" <>
              "Content-Length: #{byte_size(body)}\r\n",
          else: ""
        ),
        "Connection: close\r\n\r\n",
        body
      ]

    {:ok, socket} =
      :ssl.connect({127, 0, 0, 1}, port,
        versions: [:"tlsv1.3"],
        verify: :verify_peer,
        cacertfile: String.to_charlist(Path.join(certs, "ca.pem")),
        server_name_indication: ~c"relay.test",
        alpn_advertised_protocols: [<<"http/1.1">>],
        active: false,
        mode: :binary,
        packet: :raw
      )

    :ok = :ssl.send(socket, headers)
    response = read_all(socket, <<>>)
    :ssl.close(socket)

    [head, rest] = String.split(response, "\r\n\r\n", parts: 2)
    [_, status] = Regex.run(~r/\AHTTP\/1\.1 (\d{3})/, head)
    {String.to_integer(status), head, dechunk(head, rest)}
  end

  defp dechunk(head, body) do
    if head =~ ~r/transfer-encoding: chunked/i, do: chunks(body, []), else: body
  end

  defp chunks(body, acc) do
    [size, rest] = String.split(body, "\r\n", parts: 2)

    case String.to_integer(String.trim(size), 16) do
      0 ->
        IO.iodata_to_binary(Enum.reverse(acc))

      n ->
        <<chunk::binary-size(n), "\r\n", tail::binary>> = rest
        chunks(tail, [chunk | acc])
    end
  end

  defp read_all(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read_all(socket, acc <> bytes)
      {:error, :closed} -> acc
    end
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)
    port
  end
end
