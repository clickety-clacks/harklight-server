defmodule AttentionServer.ActivityEventsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{
    ActivityLog,
    BrowserAuth,
    DashboardBackend,
    DashboardBrowserSession,
    DashboardReadHTTP,
    DeviceProof,
    Engine,
    GuidedJoin,
    JSON,
    Relay,
    Store,
    TLSFixtures
  }

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @person "00000000-0000-4000-8000-000000000001"
  @owner String.duplicate("a", 64)
  @origin "https://local.example.test"
  # The fixture owner has no name.
  @name nil

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    path = Path.join(dir, "relay.sqlite3")
    {:ok, store} = Store.open_relay(path)
    store = Store.track_relay_writes(store)
    {:ok, engine} = Engine.operator_bootstrap(store.engine, @person, @owner)
    {:ok, store} = Store.commit(store, engine, %{person: @person, actor: @owner, action: "fixture"})
    :ok = Store.close(store)

    {:ok, join} =
      GuidedJoin.configuration("relay.test", 18444, 18443, File.read!(Path.join(certs, "ca.pem")))

    relay =
      start_supervised!(
        {Relay,
         store_path: path,
         sign_in_s1: true,
         join_configuration: join,
         dashboard_origin: @origin}
      )

    {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

    backend =
      {DashboardBackend,
       %DashboardBackend{relay: relay, sessions: sessions, configured_owner_person: @person}}

    dashboard =
      DashboardReadHTTP.init(backend: backend, skill_path: __ENV__.file, expected_origin: @origin)

    router = Router.init(relay: relay, auth: {:browser, backend, @origin})

    %{
      path: path,
      relay: relay,
      certs: certs,
      backend: backend,
      dashboard: dashboard,
      router: router
    }
  end

  test "each sign-in and each refused sign-in is one line", ctx do
    %{dashboard: dashboard, path: path} = ctx

    assert %{status: 401} = post(ctx, "/sign-in/code", %{"code" => "WRONGWRONG"})
    cookie = sign_in(ctx)

    assert %{status: 401} =
             post(ctx, "/sign-in/passkey/finish", %{"reference" => "none", "credential_id" => "AAAA"})

    assert %{status: 401} = post(ctx, "/sign-in/create/finish", %{})

    assert %{status: 400} =
             post(ctx, "/sign-in/code", %{"code" => "WRONGWRONG"}, nil, "https://other.example.test")

    # A one-use link, which a Server with durable sign-in refuses.
    assert %{status: 401} =
             conn(:post, "/sign-in", String.duplicate("x", 69), nil)
             |> Plug.Conn.put_req_header("content-type", "text/plain")
             |> DashboardReadHTTP.call(dashboard)

    # Looking at a page with a session, or without one, is not a sign-in.
    assert %{status: 200} = get(ctx, "/connections", cookie)

    assert lines(path) == [
             ["sign_in_failed", nil, "one-time code", nil, "refused"],
             ["sign_in", @name, "one-time code", nil, nil],
             ["sign_in_failed", nil, "passkey", nil, "refused"],
             ["sign_in_failed", nil, "first passkey set-up", nil, "refused"],
             ["sign_in_failed", nil, "one-time code", nil, "request refused"],
             ["sign_in_failed", nil, "one-use link", nil, "expired or used"]
           ]

    assert addresses(path) == ["127.0.0.1"]
  end

  test "setting up a first passkey and signing in with it are lines", ctx do
    %{path: path} = ctx
    assert %{status: 200} = options = post(ctx, "/sign-in/create/options", %{})
    %{"reference" => reference, "publicKey" => %{"challenge" => challenge}} = body(options)

    {<<4, x::binary-size(32), y::binary-size(32)>>, private} =
      :crypto.generate_key(:ecdh, :secp256r1)

    id = :crypto.strong_rand_bytes(32)
    cose = CBOR.encode(%{1 => 2, 3 => -7, -1 => 1, -2 => bytes(x), -3 => bytes(y)})
    rp = :crypto.hash(:sha256, "local.example.test")
    auth = <<rp::binary, 0x45, 0::32, 0::128, byte_size(id)::16, id::binary, cose::binary>>
    attestation = CBOR.encode(%{"fmt" => "none", "authData" => bytes(auth), "attStmt" => %{}})

    assert %{status: 200} =
             post(ctx, "/sign-in/create/finish", %{
               "reference" => reference,
               "attestation" => encode(attestation),
               "client_data" => encode(client_data("webauthn.create", challenge))
             })

    assert %{status: 200} = options = post(ctx, "/sign-in/passkey/options", %{})
    %{"reference" => reference, "publicKey" => %{"challenge" => challenge}} = body(options)
    data = <<rp::binary, 0x05, 0::32>>
    client = client_data("webauthn.get", challenge)

    signature =
      :crypto.sign(:ecdsa, :sha256, data <> :crypto.hash(:sha256, client), [private, :secp256r1])

    assert %{status: 200} =
             post(ctx, "/sign-in/passkey/finish", %{
               "reference" => reference,
               "credential_id" => encode(id),
               "authenticator_data" => encode(data),
               "client_data" => encode(client),
               "signature" => encode(signature)
             })

    assert lines(path) == [
             ["sign_in", @name, "first passkey set-up", nil, nil],
             ["sign_in", @name, "passkey", nil, nil]
           ]

    assert query(path, "SELECT DISTINCT actor_person_id FROM harklight_activity") == [[@person]]
  end

  test "the app's sign-in and its removal of a device are lines", ctx do
    %{relay: relay, router: router, path: path, tmp_dir: dir} = ctx
    verifier = BrowserAuth.new_secret()

    {:ok, transaction} =
      Relay.create_native_transaction(relay, DeviceProof.digest(verifier))

    assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(relay, @person, @owner)

    assert %{status: 200} =
             post(ctx, "/sign-in/code", %{"code" => code, "transaction" => transaction})

    hash = DeviceProof.digest(BrowserAuth.new_secret())
    {key, signature} = proof(dir, DeviceProof.sign_in_bytes(transaction, hash))

    request = %{
      "transaction" => transaction,
      "verifier" => verifier,
      "public_key" => key,
      "session_hash" => hash,
      "signature" => signature,
      "label" => "Test phone"
    }

    redeem = fn body ->
      Plug.Test.conn(:post, "/v2/auth/sign-in", JSON.encode!(body)) |> Router.call(router)
    end

    # The app's own certificate swap is not a sign-in, refused or not.
    assert %{status: 401} = redeem.(Map.put(Map.delete(request, "transaction"), "token", BrowserAuth.new_secret()))

    assert %{status: 401} = redeem.(%{request | "verifier" => BrowserAuth.new_secret()})
    assert %{status: 200} = signed_in = redeem.(request)
    assert %{status: 200} = redeem.(request)
    {:ok, %{"device_id" => device}} = JSON.decode_line(signed_in.resp_body <> "\n")

    cookie = sign_in(ctx)

    removed =
      conn(:delete, "/v2/devices/" <> device, "", cookie) |> Router.call(router)

    assert removed.status == 204

    assert [
             ["sign_in_failed", @name, "app", nil, "refused"],
             ["sign_in", @name, "app", "Test phone", "with a one-time code"],
             ["sign_in", @name, "one-time code", nil, nil],
             ["device_removed", @name, nil, "Test phone", nil]
           ] = lines(path)

    assert addresses(path) == ["127.0.0.1"]
  end

  test "approving, declining, renaming, removing and changing settings are lines", ctx do
    %{relay: relay, certs: certs, path: path} = ctx
    cookie = sign_in(ctx)
    ActivityLog.put_address({10, 0, 0, 5})

    {code, device} = request_to_join(ctx, certs, "a2", "New laptop", 1)

    assert {:ok, ^device} =
             Relay.owner_pending_approve(relay, @person, @owner, code, device, nil, [], "Laptop")

    {declined_code, declined} = request_to_join(ctx, certs, "b1", "Stranger", 2)

    assert :ok =
             Relay.owner_pending_decline(relay, @person, @owner, declined_code, declined, nil)

    assert %{status: 303} = form(ctx, "/devices/rename/" <> device, %{"name" => "Desk"}, cookie)

    assert %{status: 303} =
             form(ctx, "/devices/remove/" <> device, %{"confirm" => "remove"}, cookie)

    %{"levels" => [first | rest]} = body(get(ctx, "/levels", cookie))
    changed = [%{first | "name" => "Later"} | rest]
    assert %{status: 200} = post(ctx, "/levels", %{"levels" => changed}, cookie)
    # Saving the same table again changes nothing.
    assert %{status: 200} = post(ctx, "/levels", %{"levels" => changed}, cookie)

    settings = %{
      "algorithm_id" => "baseline",
      "endpoint" => "https://jev.example.test/v1",
      "model" => "sample-model"
    }

    assert %{status: 303} = form(ctx, "/prioritization", settings, cookie)

    assert lines(path) == [
             ["sign_in", @name, "one-time code", nil, nil],
             ["device_approved", @name, nil, "Laptop", nil],
             ["device_declined", @name, nil, "Stranger", nil],
             ["device_renamed", @name, nil, "Desk", "was Laptop"],
             ["device_removed", @name, nil, "Desk", nil],
             ["settings_changed", @name, nil, nil, "priority levels"],
             ["settings_changed", @name, nil, nil, "prioritization"]
           ]

    assert addresses(path) == ["10.0.0.5", "127.0.0.1"]
  end

  test "an administrator reads the record page by page and saves all of it", ctx do
    assert %{status: 401} = post(ctx, "/sign-in/code", %{"code" => "WRONGWRONG"})
    cookie = sign_in(ctx)

    page = get(ctx, "/admin/activity", cookie)
    assert page.status == 200
    assert page.resp_body =~ "<td>Not known</td><td>Sign-in failed: wrong one-time code</td>"
    assert page.resp_body =~ "<td>No name yet 00000000</td><td>Signed in with a one-time code</td>"
    assert page.resp_body =~ ~s(<td class="from">127.0.0.1</td>)
    assert page.resp_body =~ "Showing the newest 2 of 2"
    refute page.resp_body =~ ">Older</a>"

    for _ <- 1..1_100 do
      assert :ok = Relay.record_activity(ctx.relay, %{kind: "sign_in_failed", method: "passkey"})
    end

    newest = get(ctx, "/admin/activity", cookie)
    assert newest.resp_body =~ "Showing the newest 50 of 1102"
    assert [_, before] = Regex.run(~r|href="/admin/activity\?before=(\d+)">Older</a>|, newest.resp_body)

    older = get(ctx, "/admin/activity?before=" <> before, cookie)
    assert older.resp_body =~ "Showing 51 to 100 of 1102"

    older = get(ctx, "/admin/activity?before=3", cookie)
    assert older.resp_body =~ "Showing 1101 to 1102 of 1102"
    assert older.resp_body =~ "Sign-in failed: wrong one-time code"
    refute older.resp_body =~ ">Older</a>"

    saved = get(ctx, "/admin/activity.csv", cookie)
    assert saved.status == 200
    assert [disposition] = Plug.Conn.get_resp_header(saved, "content-disposition")
    assert disposition =~ "harklight-activity.csv"
    assert [header | lines] = String.split(saved.resp_body, "\r\n", trim: true)
    assert header =~ ~s("when_utc","who","what_happened","where_from")
    assert length(lines) == 1102
    assert List.last(lines) =~ ~s("Not known","Sign-in failed: wrong one-time code","127.0.0.1")
    assert Enum.at(lines, -2) =~ ~s("No name yet 00000000","Signed in with a one-time code")
    assert Enum.at(lines, -2) =~ ~s("#{@person}")

    # Signed in, but not an administrator.
    {DashboardBackend, backend} = ctx.backend

    other =
      DashboardReadHTTP.init(
        backend: {DashboardBackend, %{backend | configured_owner_person: "someone-else"}},
        skill_path: __ENV__.file,
        expected_origin: @origin
      )

    for path <- ["/admin/activity", "/admin/activity.csv"] do
      refused = get(%{ctx | dashboard: other}, path, cookie)
      assert refused.status == 403
      refute refused.resp_body =~ "one-time"

      # Not signed in.
      assert get(ctx, path, nil).status in [303, 401]
    end
  end

  test "lines about people read as sentences", ctx do
    cookie = sign_in(ctx)

    for kind <- ~w(person_locked_out person_let_back_in person_deleted person_renamed) do
      assert :ok = Relay.record_activity(ctx.relay, %{kind: kind, target_name: "Sam Ortiz"})
    end

    page = get(ctx, "/admin/activity", cookie).resp_body

    for sentence <- [
          "Locked out Sam Ortiz",
          "Let Sam Ortiz back in",
          "Deleted Sam Ortiz’s account",
          "Changed Sam Ortiz’s name"
        ] do
      assert page =~ "<td>#{sentence}</td>"
    end
  end

  defp bytes(value), do: %CBOR.Tag{tag: :bytes, value: value}
  defp encode(value), do: Base.url_encode64(value, padding: false)

  defp client_data(type, challenge),
    do: JSON.encode!(%{"type" => type, "challenge" => challenge, "origin" => @origin, "crossOrigin" => false})

  defp request_to_join(ctx, certs, name, label, n) do
    request = "00000000-0000-4000-8000-" <> String.pad_leading("#{n}", 12, "0")
    {:ok, %{"invite_token" => token}} = Relay.owner_invite_create(ctx.relay, @person, @owner, request)
    secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    {:ok, %{"approval_code" => code, "device_id" => device}} =
      Relay.invited_enroll(
        ctx.relay,
        token,
        TLSFixtures.certificate_der!(certs, name),
        label,
        secret,
        nil
      )

    {code, device}
  end

  defp sign_in(ctx) do
    assert {:ok, %{"code" => code}} = Relay.owner_sign_in_code(ctx.relay, @person, @owner)
    assert %{status: 200} = signed_in = post(ctx, "/sign-in/code", %{"code" => code})
    signed_in.resp_cookies["__Host-harklight"].value
  end

  defp conn(method, path, body, cookie, origin \\ @origin) do
    conn =
      Plug.Test.conn(method, path, body)
      |> Map.put(:scheme, :https)
      |> Map.put(:port, 443)
      |> Plug.Conn.put_req_header("origin", origin)

    if cookie,
      do: Plug.Conn.put_req_header(conn, "cookie", "__Host-harklight=" <> cookie),
      else: conn
  end

  defp get(ctx, path, cookie),
    do: conn(:get, path, "", cookie) |> DashboardReadHTTP.call(ctx.dashboard)

  defp post(ctx, path, payload, cookie \\ nil, origin \\ @origin) do
    conn(:post, path, JSON.encode!(payload), cookie, origin)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> DashboardReadHTTP.call(ctx.dashboard)
  end

  defp form(ctx, path, fields, cookie) do
    conn(:post, path, URI.encode_query(fields), cookie)
    |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
    |> DashboardReadHTTP.call(ctx.dashboard)
  end

  defp body(conn) do
    {:ok, data} = JSON.decode_line(conn.resp_body <> "\n")
    data
  end

  defp proof(dir, bytes) do
    private = Path.join(dir, "device.pem")
    public = Path.join(dir, "device.public.der")
    input = Path.join(dir, "device.input")
    signature = Path.join(dir, "device.signature.der")
    File.write!(input, bytes)

    for args <- [
          ~w(genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out) ++ [private],
          ["pkey", "-in", private, "-pubout", "-outform", "DER", "-out", public],
          ["dgst", "-sha256", "-sign", private, "-out", signature, input]
        ] do
      assert {_, 0} = System.cmd("openssl", args)
    end

    {Base.url_encode64(File.read!(public), padding: false),
     Base.url_encode64(File.read!(signature), padding: false)}
  end

  defp lines(path),
    do: query(path, "SELECT kind, actor_name, method, target_device_name, detail FROM harklight_activity ORDER BY id")

  defp addresses(path),
    do: query(path, "SELECT DISTINCT address FROM harklight_activity ORDER BY address") |> List.flatten()

  defp query(path, sql) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, rows} = RecordTable.select(db, sql, [])
      rows
    after
      Sqlite3.close(db)
    end
  end
end
