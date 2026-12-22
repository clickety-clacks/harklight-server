Code.require_file("../support/migration_fixtures.ex", __DIR__)

defmodule AttentionServer.BrowserAccountsTest do
  # A running Hosted Server with browser notifications, driven over HTTPS by
  # browsers that keep their own cookies, as Hosted and Harklight Web do.
  use ExUnit.Case, async: false

  alias AttentionServer.{BrowserAuth, JSON, MigrationFixtures, Relay, Server, Store, TLSFixtures}
  alias AttentionServer.ClientAPIFeedClient
  alias AttentionServer.Migration.Format32
  alias AttentionServer.Store.RecordTable

  @moduletag :tmp_dir
  @origin "https://relay.test"
  @newest "__Host-harklight"

  defmodule Provider do
    @behaviour Plug
    def init(receiver), do: receiver

    def call(conn, receiver) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(receiver, {:push, conn.request_path, body})
      Plug.Conn.send_resp(conn, 201, "")
    end
  end

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!(server_san: "DNS:localhost,DNS:relay.test")
    on_exit(fn -> File.rm_rf!(certs) end)
    provider_port = available_port()

    {:ok, provider} =
      Bandit.start_link(
        plug: {Provider, self()},
        scheme: :https,
        ip: {127, 0, 0, 1},
        port: provider_port,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        startup_log: false
      )

    Process.unlink(provider)
    on_exit(fn -> if Process.alive?(provider), do: Supervisor.stop(provider) end)
    prior_vapid = Application.get_env(:web_push, :vapid)

    on_exit(fn ->
      if prior_vapid,
        do: Application.put_env(:web_push, :vapid, prior_vapid),
        else: Application.delete_env(:web_push, :vapid)
    end)

    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    key_path = Path.join(dir, "web-push-private-key")
    File.write!(key_path, b64(private) <> "\n")
    File.chmod!(key_path, 0o600)
    skill = Path.join([dir, "skills", "harklight-agent", "SKILL.md"])
    File.mkdir_p!(Path.dirname(skill))
    File.write!(skill, "fixture")

    c = %{
      certs: certs,
      dir: dir,
      skill: skill,
      store_path: Path.join(dir, "relay.sqlite3"),
      provider: "https://localhost:#{provider_port}",
      push: %{
        public_key: b64(public),
        private_key_path: key_path,
        subject: "mailto:operator@example.test",
        provider_origins: ["https://localhost:#{provider_port}"],
        cacerts: [ca_der(certs)]
      }
    }

    c = start_server(c)
    anna = create_account(c, "anna")
    ben = create_account(c, "ben")
    Map.merge(c, %{anna: anna, ben: ben})
  end

  test "the shared messages header counts shared items only for eligible accounts", c do
    sender = create_account(c, "shared-sender")
    assert :ok = Relay.replace_hosted_organization(c.relay, "test-workspace", [sender, c.anna])

    assert {:ok, key} =
             Relay.setup_device_certificate(
               c.relay,
               sender,
               TLSFixtures.certificate_der!(c.certs, "a1")
             )

    assert :ok = Relay.setup_sender(c.relay, key, "app:test")
    headers = [{"harklight-features", "shared_messages"}]

    message =
      JSON.encode!(%{
        "sender" => "app:test",
        "message" => %{"title" => "Shared question", "created_at" => 1},
        "recipients" => %{"kind" => "people", "people" => [c.anna]}
      })

    conn = ClientAPIFeedClient.connect(Server.port(c.server), c.certs, "a1")

    send_headers = [
      {"content-type", "application/json"},
      {"idempotency-key", "10000000-0000-4000-8000-000000000001"}
      | headers
    ]

    assert {:ok, conn, ref} =
             Mint.HTTP.request(conn, "POST", "/v2/agent/messages", send_headers, message)

    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    assert response.status == 200

    question(c, c.ben, "ben-1")
    browser = both_signed_in(c)

    assert {200, _, %{"accounts" => accounts}} =
             browser_request(c, browser, "GET", "/v2/browser-accounts", headers, nil)

    assert Enum.map(accounts, &{&1["person_id"], &1["waiting"]}) == [{c.anna, 1}, {c.ben, 1}]

    assert {200, _, %{"counts" => %{"unseen" => 1}}} =
             browser_request(
               c,
               browser,
               "GET",
               "/v2/inbox",
               [{"harklight-account", c.anna} | headers],
               nil
             )

    assert {200, _, %{"counts" => %{"unseen" => 0}}} =
             get(c, browser, "/v2/inbox", account: c.anna)
  end

  test "two accounts stay signed in, and each request is answered for the one it names", c do
    browser = sign_in(c, %{}, c.anna, "anna@one.example")
    assert Map.keys(browser) == [@newest]
    question(c, c.anna, "anna-1")
    question(c, c.anna, "anna-2")

    {response, browser} = accounts(c, browser)

    assert [%{"person_id" => anna, "signed_in_as" => "anna@one.example", "waiting" => 2}] = response
    assert anna == c.anna
    assert browser[cookie(c.anna)] == browser[@newest]

    browser = sign_in(c, browser, c.ben, "ben@two.example")
    {response, browser} = accounts(c, browser)

    assert [
             %{"person_id" => ^anna, "waiting" => 2},
             %{"person_id" => ben, "signed_in_as" => "ben@two.example", "waiting" => 0}
           ] = response

    assert ben == c.ben

    # Unnamed requests still mean the newest sign-in.
    assert me(c, browser) == c.ben

    for person <- [c.anna, c.ben] do
      assert me(c, browser, account: person) == person
      assert me(c, browser, query: person) == person

      assert {200, _, inbox} = get(c, browser, "/v2/inbox", account: person)
      assert inbox["counts"]["unseen"] == if(person == c.anna, do: 2, else: 0)

      assert {200, _, profile} = get(c, browser, "/api/profile", account: person)
      assert profile["display_name"] == "Label #{person}"
    end

    # The change feed names its account in its address.
    assert {200, _, %{"changes" => [_ | _]}} =
             get(c, browser, "/v2/changes?after=0&account=#{c.anna}")

    assert {200, _, %{"changes" => []}} =
             get(c, browser, "/v2/changes?after=0&account=#{c.ben}")

    # The header wins over the address.
    assert me(c, browser, account: c.anna, query: c.ben) == c.anna

    # Server pages keep the account in their links and forms.
    assert {200, _, page} = get(c, browser, "/connections?account=#{c.anna}")
    assert page =~ ~s(action="/sign-out?account=#{c.anna}")
    refute page =~ c.ben
    assert {200, _, page} = get(c, browser, "/connections")
    assert page =~ ~s(action="/sign-out")

    # Both stay signed in through a restart.
    c = restart(c)
    assert me(c, browser, account: c.anna) == c.anna
    assert me(c, browser, account: c.ben) == c.ben
  end

  test "browser search pages through matches for the selected account", c do
    browser = both_signed_in(c)
    path = "/v2/search?q=orchard"

    for n <- 1..21 do
      question(c, c.anna, "orchard-#{n}", %{
        "title" => "Anna orchard #{n}",
        "mementos" => ["sender-private"]
      })
    end

    question(c, c.anna, "nonmatch", %{"mementos" => ["orchard"]})
    question(c, c.ben, "orchard-1", %{"title" => "Ben orchard"})

    assert {401, _, _} = get(c, %{}, path)

    assert {200, headers, %{"items" => matches, "next_page" => next_page}} =
             get(c, browser, path, account: c.anna)

    assert {"harklight-account-search", "1"} in headers
    assert Enum.map(matches, & &1["message"]["title"]) == Enum.map(21..2//-1, &"Anna orchard #{&1}")
    assert Enum.all?(matches, &(&1["as"] == "knock"))
    refute Enum.any?(matches, &Map.has_key?(&1["message"], "mementos"))

    continuation = path <> "&" <> URI.encode_query(%{"page" => next_page})

    assert {200, _, %{"items" => [last]} = finished} =
             get(c, browser, continuation, account: c.anna)

    assert last["message"]["title"] == "Anna orchard 1"
    refute Map.has_key?(finished, "next_page")

    assert {200, _, %{"items" => [ben_match]}} = get(c, browser, path)
    assert ben_match["message"]["title"] == "Ben orchard"
    assert {200, _, %{"items" => [^ben_match]}} = get(c, browser, path, account: c.ben)
    assert {400, _, %{"error" => "invalid_field", "field" => "page"}} =
             get(c, browser, continuation, account: c.ben)
  end

  test "browser search finds an item by its item ID in either case", c do
    browser = both_signed_in(c)
    question(c, c.anna, "target", %{"title" => "Anna kestrel"})
    question(c, c.anna, "other", %{"title" => "Anna heron"})

    assert {200, _, %{"items" => [target]}} =
             get(c, browser, "/v2/search?q=kestrel", account: c.anna)

    "i" <> digits = id = target["item_id"]
    search = &get(c, browser, "/v2/search?" <> URI.encode_query(%{"q" => &1}), account: c.anna)

    for q <- [id, "I" <> digits, "  #{id} "] do
      assert {200, _, %{"items" => [found]}} = search.(q)
      assert found["item_id"] == id
      assert found["message"]["title"] == "Anna kestrel"
    end

    # Text matching is unchanged: a newer item quoting the ID is listed too,
    # newest first, and each item appears once.
    question(c, c.anna, "quote", %{"title" => "About #{id}"})
    assert {200, _, %{"items" => items}} = search.(id)
    assert Enum.map(items, & &1["message"]["title"]) == ["About #{id}", "Anna kestrel"]

    for q <- ["i#{digits}0", "i0#{digits}", "x#{digits}"] do
      assert {200, _, %{"items" => []}} = search.(q)
    end
  end

  test "an account that is not signed in here is refused and nobody else is signed out", c do
    browser = sign_in(c, %{}, c.anna, "anna@one.example")
    {_, browser} = accounts(c, browser)
    {_, stranger} = accounts(c, sign_in(c, %{}, c.ben, "ben@two.example"))

    for account <- [c.ben, "nobody", "", "%zz"], path <- ["/v2/me", "/api/profile", "/connections"] do
      assert {401, headers, _} = get(c, browser, path <> "?account=" <> account)
      refute List.keymember?(headers, "set-cookie", 0)
    end

    # A cookie kept under the wrong person's name never answers for them.
    forged = %{cookie(c.ben) => browser[@newest]}
    assert {401, _, _} = get(c, forged, "/v2/me", account: c.ben)
    assert {[], _} = accounts(c, forged)

    # Before an account has its own cookie, the newest sign-in answers for it.
    assert me(c, %{@newest => browser[@newest]}, account: c.anna) == c.anna

    # A dead per-person cookie falls back to the newest sign-in of that person.
    assert me(c, Map.put(browser, cookie(c.anna), "ended"), account: c.anna) == c.anna
    assert me(c, browser) == c.anna
    assert me(c, stranger) == c.ben
  end

  test "signing in without reading the list first replaces the account, as before", c do
    browser = sign_in(c, %{}, c.anna, "anna@one.example")
    browser = sign_in(c, browser, c.ben, "ben@two.example")
    assert {[%{"person_id" => only}], browser} = accounts(c, browser)
    assert only == c.ben
    assert {401, _, _} = get(c, browser, "/v2/me", account: c.anna)
  end

  test "signing out ends one account and names it to Hosted", c do
    browser = both_signed_in(c)

    assert {303, headers, browser} = sign_out(c, browser, nil)
    assert {"location", "#{@origin}/account/sign-out?account=#{c.ben}"} in headers
    assert Map.keys(browser) == [cookie(c.anna)]
    assert {200, _, page} = get(c, browser, "/connections?account=#{c.anna}")
    assert [_, script] = Regex.run(~r/src="(\/dashboard\.js[^"]*)"/, page)
    assert {200, _, _} = get(c, browser, script)
    assert {401, _, _} = get(c, browser, "/v2/me")
    assert me(c, browser, account: c.anna) == c.anna
    assert {[%{"person_id" => left}], browser} = accounts(c, browser)
    assert left == c.anna

    assert {303, headers, browser} = sign_out(c, browser, c.anna)
    assert {"location", "#{@origin}/account/sign-out?account=#{c.anna}"} in headers
    assert browser == %{}
    assert {[], _} = accounts(c, browser)

    # Naming the older account leaves the newest alone.
    browser = both_signed_in(c)
    assert {303, _, browser} = sign_out(c, browser, c.anna)
    assert me(c, browser) == c.ben
    assert me(c, browser, account: c.ben) == c.ben
    assert {401, _, _} = get(c, browser, "/v2/me", account: c.anna)
  end

  test "notifications reach every signed-in account and name the account they are for", c do
    browser = both_signed_in(c)
    receiver = receiver_keys()
    for person <- [c.anna, c.ben], do: register(c, browser, person, receiver)

    question(c, c.anna, "for-anna")
    anna_push = receive_push(receiver)
    assert anna_push["person_id"] == c.anna
    question(c, c.ben, "for-ben")
    assert receive_push(receiver)["person_id"] == c.ben

    intent = "/v2/browser-push/intents/" <> anna_push["intent_id"]
    assert {200, _, %{"item_id" => _}} = get(c, browser, intent, account: c.anna)
    assert {404, _, _} = get(c, browser, intent, account: c.ben)

    # The short form still says whose it is.
    question(c, c.anna, "long", %{"display_name" => String.duplicate("n", 4_000)})
    assert Enum.sort(Map.keys(receive_push(receiver))) == ["intent_id", "person_id"]

    # Signing in again moves the registration and ends the session it replaces.
    before = browser
    subscription = subscription_id(c, browser, c.anna)
    browser = sign_in(c, browser, c.anna, "anna@one.example")
    {list, browser} = accounts(c, browser)
    assert Enum.map(list, & &1["person_id"]) == [c.ben, c.anna]
    assert {401, _, _} = get(c, %{@newest => before[cookie(c.anna)]}, "/v2/me")
    assert subscription_id(c, browser, c.anna) == subscription
    question(c, c.anna, "after-signing-in-again")
    assert receive_push(receiver)["person_id"] == c.anna

    # Signing one out leaves the other's notifications alone.
    assert {303, _, _} = sign_out(c, browser, c.ben)
    question(c, c.ben, "signed-out")
    question(c, c.anna, "still-here")
    assert receive_push(receiver)["person_id"] == c.anna
    refute_receive {:push, _, _}, 300
  end

  test "an account replaced without signing out stops notifying this browser", c do
    receiver = receiver_keys()
    browser = sign_in(c, %{}, c.anna, "anna@one.example")
    register(c, browser, c.anna, receiver)
    browser = sign_in(c, browser, c.ben, "ben@two.example")
    register(c, browser, c.ben, receiver)
    question(c, c.anna, "replaced")
    question(c, c.ben, "current")
    assert receive_push(receiver)["person_id"] == c.ben
    refute_receive {:push, _, _}, 300
  end

  test "an existing store keeps its sign-ins and registrations", c do
    receiver = receiver_keys()
    browser = sign_in(c, %{}, c.anna, "anna@one.example")
    register(c, browser, c.anna, receiver)
    subscription = subscription_id(c, browser, c.anna)
    Supervisor.stop(c.server)

    with_store(c, fn db ->
      :ok = RecordTable.run(db, "DROP TABLE harklight_browser_signed_in_as", [])

      :ok =
        Exqlite.Sqlite3.execute(db, """
        ALTER TABLE harklight_browser_push_bindings RENAME TO kept;
        CREATE TABLE harklight_browser_push_bindings (
          session_hash BLOB PRIMARY KEY NOT NULL,
          person_id TEXT NOT NULL,
          subscription_id TEXT UNIQUE NOT NULL,
          endpoint TEXT UNIQUE NOT NULL,
          subscription TEXT NOT NULL
        );
        INSERT INTO harklight_browser_push_bindings SELECT * FROM kept;
        DROP TABLE kept;
        """)
    end)

    c = start_server(c)
    assert me(c, browser) == c.anna
    assert subscription_id(c, browser, c.anna) == subscription
    {[%{"signed_in_as" => nil, "display_name" => name}], browser} = accounts(c, browser)
    assert name == "Label #{c.anna}"
    browser = sign_in(c, browser, c.ben, "ben@two.example")
    {_, browser} = accounts(c, browser)
    register(c, browser, c.ben, receiver)
    assert subscription_id(c, browser, c.anna) == subscription

    # Starting again leaves the rebuilt table alone, and the PostgreSQL
    # migration accepts the store.
    c = restart(c)
    assert subscription_id(c, browser, c.anna) == subscription
    Supervisor.stop(c.server)
    with_store(c, fn _db -> :ok end)
    scratch = Path.join(c.dir, "preflight")
    File.mkdir!(scratch)
    File.chmod!(scratch, 0o700)

    assert {:ok, %{tables: tables}} =
             Format32.preflight(c.store_path,
               provenance: MigrationFixtures.provenance(c.store_path),
               scratch_root: scratch
             )

    assert tables["harklight_browser_signed_in_as"].count == 1
  end

  test "the list extends no session and leaves out ended and deleted accounts", c do
    browser = both_signed_in(c)
    hash = BrowserAuth.hash(browser[cookie(c.anna)])
    before = rows(c, "SELECT authenticated_at_ms FROM harklight_browser_activity ORDER BY 1")
    assert {[_, _], browser} = accounts(c, browser)
    assert rows(c, "SELECT authenticated_at_ms FROM harklight_browser_activity ORDER BY 1") == before

    # A sign-in that was never finished leaves what it was called only with its grant.
    assert {200, _} =
             hosted(c, "/session-grants", grant(c.anna, "unfinished", "anna@one.example"))

    {deleted, _, _} = request(c.hosted_port, :http, c, "DELETE", "/persons/" <> c.anna, [], nil)
    assert deleted in 200..299
    assert {[%{"person_id" => left}], browser} = accounts(c, browser)
    assert left == c.ben
    assert {401, _, _} = get(c, browser, "/v2/me", account: c.anna)
    assert rows(c, "SELECT signed_in_as FROM harklight_browser_signed_in_as") == [["ben@two.example"]]

    assert rows(c, "SELECT 1 FROM harklight_browser_sessions WHERE session_hash = ?", [
             {:blob, hash}
           ]) == []

    assert :ok = Relay.end_browser_session(c.relay, BrowserAuth.hash(browser[@newest]))
    assert {[], _} = accounts(c, browser)
    assert rows(c, "SELECT signed_in_as FROM harklight_browser_signed_in_as") == []
  end

  # Browser steps

  defp both_signed_in(c) do
    {_, browser} = accounts(c, sign_in(c, %{}, c.anna, "anna@one.example"))
    {_, browser} = accounts(c, sign_in(c, browser, c.ben, "ben@two.example"))
    browser
  end

  defp sign_in(c, browser, person, signed_in_as) do
    transaction = "transaction-#{System.unique_integer([:positive])}"
    {200, %{"grant" => grant}} = hosted(c, "/session-grants", grant(person, transaction, signed_in_as))

    {200, headers, _} =
      request(c.hosted_port, :http, c, "POST", "/session-grants/redeem", [], %{
        "grant" => grant,
        "transaction" => transaction
      })

    store_cookies(browser, headers)
  end

  defp grant(person, transaction, signed_in_as),
    do: %{
      "purpose" => "browser",
      "person_id" => person,
      "transaction" => transaction,
      "method" => "google",
      "signed_in_as" => signed_in_as
    }

  defp accounts(c, browser) do
    assert {200, headers, %{"accounts" => accounts}} = get(c, browser, "/v2/browser-accounts")
    {accounts, store_cookies(browser, headers)}
  end

  defp me(c, browser, options \\ []) do
    assert {200, _, body} = get(c, browser, "/v2/me", options)
    body["principal"]["person_id"]
  end

  defp sign_out(c, browser, account) do
    path = if account, do: "/sign-out?account=" <> account, else: "/sign-out"

    {status, headers, _} =
      browser_request(
        c,
        browser,
        "POST",
        path,
        [{"content-type", "application/x-www-form-urlencoded"}],
        "confirm=sign_out"
      )

    {status, headers, store_cookies(browser, headers)}
  end

  defp register(c, browser, person, receiver) do
    path = "/v2/browser-push/subscription"
    {200, _, %{"session_guard" => guard}} = get(c, browser, path, account: person)

    subscription = %{
      "endpoint" => c.provider <> "/push/one-browser",
      "expirationTime" => nil,
      "keys" => %{"p256dh" => b64(receiver.public), "auth" => b64(receiver.auth)}
    }

    headers = [{"harklight-account", person}, {"harklight-push-session", guard}]
    assert {200, _, _} = browser_request(c, browser, "PUT", path, headers, subscription)
  end

  defp subscription_id(c, browser, person) do
    {200, _, body} = get(c, browser, "/v2/browser-push/subscription", account: person)
    assert is_binary(body["subscription_id"])
    body["subscription_id"]
  end

  defp receive_push(receiver) do
    assert_receive {:push, "/push/one-browser", body}, 5_000
    decrypt(body, receiver)
  end

  defp get(c, browser, path, options \\ []) do
    headers = if account = options[:account], do: [{"harklight-account", account}], else: []
    path = if query = options[:query], do: path <> "?account=" <> query, else: path
    browser_request(c, browser, "GET", path, headers, nil)
  end

  defp browser_request(c, browser, method, path, headers, body) do
    cookies = Enum.map_join(browser, "; ", fn {name, value} -> name <> "=" <> value end)
    headers = if browser == %{}, do: headers, else: [{"cookie", cookies} | headers]
    request(c.port, :https, c, method, path, [{"origin", @origin} | headers], body)
  end

  defp store_cookies(browser, headers) do
    Enum.reduce(headers, browser, fn
      {"set-cookie", line}, browser ->
        [pair | attributes] = String.split(line, "; ")
        [name, value] = String.split(pair, "=", parts: 2)
        assert "secure" in attributes and "HttpOnly" in attributes and "path=/" in attributes

        if "max-age=0" in attributes,
          do: Map.delete(browser, name),
          else: Map.put(browser, name, value)

      _, browser ->
        browser
    end)
  end

  defp cookie(person), do: "__Host-harklight-a-" <> person

  # Server and Hosted

  defp create_account(c, reference) do
    {200, %{"person_id" => person}} = hosted(c, "/accounts", %{"account_ref" => reference})
    {200, _} = hosted(c, "/sign-in-links", %{"person_id" => person, "label" => "Label #{person}"})
    :ok = Relay.setup_device(c.relay, person, "agent-" <> person)
    :ok = Relay.setup_sender(c.relay, "agent-" <> person, "app:test")
    person
  end

  defp hosted(c, path, body) do
    {status, _, body} = request(c.hosted_port, :http, c, "POST", path, [], body)
    {status, body}
  end

  defp question(c, person, id, fields \\ %{}) do
    op = System.unique_integer([:positive]) |> Integer.to_string() |> String.pad_leading(12, "0")

    frame = %{
      "v" => 1,
      "type" => "forward",
      "op_id" => "00000000-0000-4000-8000-" <> op,
      "message" =>
        Map.merge(
          %{
            "sender_id" => "app:test",
            "message_id" => id,
            "created_at" => 1,
            "title" => "Question title",
            "body" => "Question body",
            "message_type" => "request",
            "answer_ui" => %{
              "schema" => "attention-client.actions/1",
              "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
            }
          },
          fields
        )
    }

    {:ok, line} = Relay.request_line(c.relay, "agent-" <> person, JSON.encode!(frame) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
  end

  defp start_server(c) do
    port = available_port()

    {:ok, server} =
      Server.start_link(
        store_path: c.store_path,
        certfile: Path.join(c.certs, "server.pem"),
        keyfile: Path.join(c.certs, "server.key"),
        cacertfile: Path.join(c.certs, "ca.pem"),
        relay_name: {:global, {__MODULE__, make_ref()}},
        deployment_mode: :saas,
        sign_in_s1: true,
        upload_cap: 1_000_000,
        progress_seen: true,
        shared_messages: true,
        agent_fixture_mode: true,
        browser_push: c.push,
        public_base_url: @origin,
        hosted_port: 0,
        hosted_sign_in_url: @origin <> "/account/sign-in",
        hosted_sign_out_url: @origin <> "/account/sign-out",
        dashboard: [
          port: port,
          ip: {127, 0, 0, 1},
          certfile: Path.join(c.certs, "server.pem"),
          keyfile: Path.join(c.certs, "server.key"),
          skill_path: c.skill
        ]
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)

    Map.merge(c, %{
      server: server,
      relay: Server.relay(server),
      port: port,
      hosted_port: Server.hosted_port(server)
    })
  end

  defp restart(c) do
    Supervisor.stop(c.server)
    start_server(c)
  end

  defp with_store(c, change) do
    {:ok, store} = Store.open_relay(c.store_path)
    :ok = change.(store.db)
    :ok = Store.close(store)
  end

  defp rows(c, sql, params \\ []) do
    {:ok, rows} = RecordTable.select(:sys.get_state(c.relay).store.db, sql, params)
    rows
  end

  defp request(port, scheme, c, method, path, headers, body) do
    {headers, body} =
      case body do
        body when is_map(body) -> {[{"content-type", "application/json"} | headers], JSON.encode!(body)}
        body -> {headers, body}
      end

    transport =
      if scheme == :https, do: [cacertfile: Path.join(c.certs, "ca.pem")], else: []

    {:ok, conn} =
      Mint.HTTP1.connect(scheme, "localhost", port, mode: :passive, skip_target_validation: true, transport_opts: transport)

    {:ok, conn, ref} = Mint.HTTP1.request(conn, method, path, headers, body)
    {status, headers, body} = receive_response(conn, ref, {nil, [], ""})

    case JSON.decode_line(body <> "\n") do
      {:ok, decoded} -> {status, headers, decoded}
      _ -> {status, headers, body}
    end
  end

  defp receive_response(conn, ref, response) do
    {:ok, conn, parts} = Mint.HTTP1.recv(conn, 0, 5_000)

    response =
      Enum.reduce(parts, response, fn
        {:status, ^ref, status}, {_, headers, body} -> {status, headers, body}
        {:headers, ^ref, headers}, {status, _, body} -> {status, headers, body}
        {:data, ^ref, data}, {status, headers, body} -> {status, headers, body <> data}
        {:done, ^ref}, response -> response
      end)

    if List.keymember?(parts, :done, 0) do
      Mint.HTTP1.close(conn)
      response
    else
      receive_response(conn, ref, response)
    end
  end

  # RFC 8291 aes128gcm decryption with the browser's private key.
  defp receiver_keys do
    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    %{public: public, private: private, auth: :crypto.strong_rand_bytes(16)}
  end

  defp decrypt(body, receiver) do
    <<salt::binary-size(16), _rs::32, 65, ephemeral::binary-size(65), encrypted::binary>> = body
    size = byte_size(encrypted) - 16
    <<ciphertext::binary-size(size), tag::binary-size(16)>> = encrypted
    shared = :crypto.compute_key(:ecdh, ephemeral, receiver.private, :prime256v1)
    info = "WebPush: info" <> <<0>> <> receiver.public <> ephemeral <> <<1>>
    prk = hmac(salt, hmac(hmac(receiver.auth, shared), info))
    cek = binary_part(hmac(prk, "Content-Encoding: aes128gcm" <> <<0, 1>>), 0, 16)
    nonce = binary_part(hmac(prk, "Content-Encoding: nonce" <> <<0, 1>>), 0, 12)
    plain = :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)
    {:ok, payload} = JSON.decode_line(binary_part(plain, 0, byte_size(plain) - 1) <> "\n")
    payload
  end

  defp available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp ca_der(certs) do
    [{:Certificate, der, :not_encrypted}] =
      :public_key.pem_decode(File.read!(Path.join(certs, "ca.pem")))

    der
  end

  defp b64(value), do: Base.url_encode64(value, padding: false)
  defp hmac(key, value), do: :crypto.mac(:hmac, :sha256, key, value)
end
