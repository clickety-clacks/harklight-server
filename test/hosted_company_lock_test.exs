defmodule AttentionServer.HostedCompanyLockTest do
  @moduledoc """
  A Hosted account locked for a company reason: what the trusted Hosted component
  can set and clear, and what the Server then refuses. Everything here is a
  synthetic account in a temporary store.
  """

  use ExUnit.Case, async: true

  alias AttentionServer.{
    BrowserAuth,
    DashboardBackend,
    DashboardBrowserSession,
    DeviceProof,
    HostedRequests,
    JSON,
    Relay
  }

  alias AttentionServer.ClientAPI.Router
  alias AttentionServer.Store.AuthSchema
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @origin "https://account.example.test"

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "relay.sqlite3")
    opts = [store_path: path, deployment_mode: :saas, dashboard_origin: @origin, sign_in_s1: true, hosted_phone_configure: true]
    {:ok, relay} = Relay.start_link(opts)
    {:ok, alice} = Relay.hosted_account_create(relay, "fixture-alice")
    {:ok, bob} = Relay.hosted_account_create(relay, "fixture-bob")
    :ok = GenServer.stop(relay)

    {:ok, db} = Sqlite3.open(path)
    assert {:ok, %{minimum_generation: 1}} = AuthSchema.initialize(db)
    :ok = Sqlite3.close(db)

    {:ok, relay} = Relay.start_link(opts)
    %{opts: opts, relay: relay, alice: alice, bob: bob}
  end

  test "the lock request validates, is idempotent, keeps sources apart and survives restart", c do
    for body <- [
          %{},
          %{"person_id" => c.alice, "source" => "company"},
          %{"person_id" => c.alice, "source" => "company", "locked" => "yes"},
          %{"person_id" => c.alice, "source" => "billing", "locked" => true},
          %{"person_id" => 7, "source" => "company", "locked" => true}
        ] do
      assert {400, %{"error" => "invalid_request"}} = hosted(c.relay, "/person-locks", body)
    end

    assert {404, %{"error" => "unknown_person"}} =
             lock(c.relay, "nobody", "company", true)

    version = :sys.get_state(c.relay).store.version

    assert {200, %{"person_id" => alice, "source" => "company", "locked" => false, "sources" => []}} =
             lock(c.relay, c.alice, "company", false)

    assert alice == c.alice
    assert :sys.get_state(c.relay).store.version == version

    assert {200, %{"locked" => true, "sources" => ["company"], "restricted" => true, "billing_stopped" => false}} =
             lock(c.relay, c.alice, "company", true)

    assert {200, %{"locked" => true, "sources" => ["company"]}} = lock(c.relay, c.alice, "company", true)

    assert {200, %{"sources" => ["administrator", "company"]}} =
             lock(c.relay, c.alice, "administrator", true)

    assert {200, %{"sources" => ["administrator"]}} = lock(c.relay, c.alice, "company", false)
    assert {200, %{"sources" => ["administrator"]}} = lock(c.relay, c.alice, "company", false)

    assert {200, %{"person_id" => _, "sources" => ["administrator"], "billing_stopped" => false}} =
             locks(c.relay, c.alice)

    assert {200, %{"sources" => []}} = locks(c.relay, c.bob)
    assert {404, %{"error" => "unknown_person"}} = locks(c.relay, "nobody")

    :ok = GenServer.stop(c.relay)
    {:ok, restarted} = Relay.start_link(c.opts)
    assert {200, %{"sources" => ["administrator"]}} = locks(restarted, c.alice)
    assert {200, %{"sources" => ["administrator", "company"]}} = lock(restarted, c.alice, "company", true)
  end

  test "a failed write applies nothing and the same request succeeds on retry", c do
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    cookie = browser_session(c.relay, c.alice, "alice-failed-write")

    :sys.replace_state(c.relay, fn state ->
      :ok =
        Sqlite3.execute(
          state.store.db,
          "CREATE TRIGGER reject_lock BEFORE UPDATE ON relay_record_generation " <>
            "BEGIN SELECT RAISE(ABORT, 'forced storage failure'); END;"
        )

      state
    end)

    assert {503, %{"error" => "storage_unavailable"}} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"sources" => [], "billing_stopped" => false}} = locks(c.relay, c.alice)
    assert {:ok, %{person_id: _}} = DashboardBrowserSession.resolve(browser, cookie)
    assert {200, _} = hosted(c.relay, "/session-grants", %{
             "purpose" => "browser", "person_id" => c.alice, "transaction" => "still-open", "method" => "google"})

    :sys.replace_state(c.relay, fn state ->
      :ok = Sqlite3.execute(state.store.db, "DROP TRIGGER reject_lock")
      state
    end)

    assert {200, %{"locked" => true, "sources" => ["company"]}} = lock(c.relay, c.alice, "company", true)
    assert {:error, :invalid_session} = DashboardBrowserSession.resolve(browser, cookie)
  end

  test "an enrolled phone's /v2/me reports a company hold apart from billing and administrator holds", c do
    origin = "https://example.test"
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    backend = {DashboardBackend, %DashboardBackend{relay: c.relay, sessions: browser}}
    router = Router.init(relay: c.relay, auth: {:browser, backend, origin})
    {alice_phone, _} = phone(c, router, c.alice, "alice-me-phone")
    {bob_phone, _} = phone(c, router, c.bob, "bob-me-phone")

    me = fn bearer ->
      conn = get(router, "/v2/me", bearer)
      {conn.status, json(conn)["account"]}
    end

    billing = &hosted(c.relay, "/delivery-state", %{"person_id" => c.alice, "state" => &1})

    assert {200, %{"state" => "active", "company_locked" => false}} = me.(alice_phone)

    assert {200, _} = billing.("STOPPED")
    assert {200, %{"state" => "paused", "company_locked" => false}} = me.(alice_phone)
    assert {200, _} = billing.("RESTORED")

    assert {200, _} = lock(c.relay, c.alice, "administrator", true)
    assert {200, %{"state" => "paused", "company_locked" => false}} = me.(alice_phone)

    assert {200, _} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"state" => "paused", "company_locked" => true}} = me.(alice_phone)
    assert {200, %{"state" => "active", "company_locked" => false}} = me.(bob_phone)

    # Clearing the company hold leaves the administrator hold, and reports no company hold.
    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert {200, %{"state" => "paused", "company_locked" => false}} = me.(alice_phone)

    # Billing and a company hold together, and the hold survives a restart.
    assert {200, _} = lock(c.relay, c.alice, "administrator", false)
    assert {200, _} = billing.("STOPPED")
    assert {200, _} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"company_locked" => true}} = me.(alice_phone)
    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert {200, %{"state" => "paused", "company_locked" => false}} = me.(alice_phone)

    assert get(router, "/v2/me", "not-a-bearer").status == 401
  end

  test "Hosted company contact projection replaces display metadata only for the held enrolled person",
       c do
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    backend = {DashboardBackend, %DashboardBackend{relay: c.relay, sessions: browser}}
    router = Router.init(relay: c.relay, auth: {:browser, backend, @origin})
    {alice_phone, _} = phone(c, router, c.alice, "alice-contact-phone")
    {bob_phone, _} = phone(c, router, c.bob, "bob-contact-phone")
    me = fn bearer -> json(get(router, "/v2/me", bearer))["account"] end

    project = fn fields ->
      hosted(c.relay, "/person-locks", %{
        "person_id" => c.alice,
        "source" => "company",
        "locked" => true,
        "company_sign_in_contact" => fields
      })
    end

    refute Map.has_key?(me.(alice_phone), "company_sign_in_contact")

    for malformed <- ["helper", %{"name" => 1}, %{"email" => false}] do
      assert {400, %{"error" => "invalid_request"}} = project.(malformed)
    end

    assert {200, %{"sources" => []}} = locks(c.relay, c.alice)
    assert {200, %{"company_sign_in_contact" => nil}} = lock(c.relay, c.alice, "company", true)
    refute Map.has_key?(me.(alice_phone), "company_sign_in_contact")

    assert {200, %{"company_sign_in_contact" => contact}} =
             project.(%{
               "name" => " Morgan Example ",
               "email" => " help@example.test ",
               "issuer" => "not-display-data"
             })

    assert contact == %{"name" => "Morgan Example", "email" => "help@example.test"}
    assert me.(alice_phone)["company_sign_in_contact"] == contact
    refute Map.has_key?(me.(bob_phone), "company_sign_in_contact")
    refute JSON.encode!(me.(alice_phone)) =~ "not-display-data"
    # Old-call omission retains metadata; an administrator operation cannot edit it.
    assert {200, %{"company_sign_in_contact" => ^contact}} = lock(c.relay, c.alice, "company", true)

    assert {200, _} =
             hosted(c.relay, "/person-locks", %{
               "person_id" => c.alice,
               "source" => "administrator",
               "locked" => true,
               "company_sign_in_contact" => %{}
             })

    assert me.(alice_phone)["company_sign_in_contact"] == contact

    assert {200, %{"company_sign_in_contact" => %{"name" => "New Helper"}}} =
             project.(%{"name" => "New Helper"})

    assert me.(alice_phone)["company_sign_in_contact"] == %{"name" => "New Helper"}

    assert {200, %{"company_sign_in_contact" => %{"email" => "new@example.test"}}} =
             project.(%{"email" => "new@example.test"})

    assert me.(alice_phone)["company_sign_in_contact"] == %{"email" => "new@example.test"}
    assert {200, %{"company_sign_in_contact" => nil}} = project.(%{})
    refute Map.has_key?(me.(alice_phone), "company_sign_in_contact")
    assert {200, _} = project.(%{"name" => "Temporary Helper"})
    assert {200, %{"company_sign_in_contact" => nil}} = project.(nil)
    refute Map.has_key?(me.(alice_phone), "company_sign_in_contact")
    assert me.(alice_phone)["company_locked"] == true
    assert me.(alice_phone)["state"] == "paused"
    assert {200, %{"company_sign_in_contact" => nil}} = project.(%{"name" => " ", "email" => " "})
    assert {200, _} = project.(%{"name" => "Final Helper"})
    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert me.(alice_phone)["state"] == "paused" and me.(alice_phone)["company_locked"] == false
    refute Map.has_key?(me.(alice_phone), "company_sign_in_contact")
    assert get(router, "/v2/me", "not-enrolled").status == 401
  end

  test "a failed contact edit keeps the held contact and retries through the same transaction", c do
    old = %{"name" => "Original Helper"}
    new = %{"email" => "new-helper@example.test"}

    project = fn contact ->
      hosted(c.relay, "/person-locks", %{
        "person_id" => c.alice,
        "source" => "company",
        "locked" => true,
        "company_sign_in_contact" => contact
      })
    end

    assert {200, %{"company_sign_in_contact" => ^old}} = project.(old)

    :sys.replace_state(c.relay, fn state ->
      :ok =
        Sqlite3.execute(
          state.store.db,
          "CREATE TRIGGER reject_contact BEFORE UPDATE ON relay_record_generation BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END;"
        )

      state
    end)

    assert {503, %{"error" => "storage_unavailable"}} = project.(new)
    assert {200, %{"sources" => ["company"]}} = locks(c.relay, c.alice)

    assert AttentionServer.Engine.hosted_account(:sys.get_state(c.relay).store.engine, c.alice)[
             "company_sign_in_contact"
           ] == old

    :sys.replace_state(c.relay, fn state ->
      :ok = Sqlite3.execute(state.store.db, "DROP TRIGGER reject_contact")
      state
    end)

    assert {200, %{"company_sign_in_contact" => ^new, "sources" => ["company"]}} = project.(new)
  end

  test "contact metadata reopens and exports on its existing account row and deletion removes it",
       c do
    alias AttentionServer.{Engine, Store}
    alias AttentionServer.Migration.{Bundle, Frames}
    fields = %{"name" => "Export Helper", "email" => "export@example.test"}

    for person <- [c.alice, c.bob] do
      assert {200, %{"company_sign_in_contact" => ^fields}} =
               hosted(c.relay, "/person-locks", %{
                 "person_id" => person,
                 "source" => "company",
                 "locked" => true,
                 "company_sign_in_contact" => fields
               })
    end

    assert Engine.hosted_account(:sys.get_state(c.relay).store.engine, c.alice)[
             "company_sign_in_contact"
           ] == fields

    :ok = GenServer.stop(c.relay)
    path = Keyword.fetch!(c.opts, :store_path)
    destination = path <> "-contact-export"

    assert {:ok, _} =
             Bundle.export(path, destination,
               supervisor: {:operator, "synthetic fixture", "GenServer.stop returned"},
               material: %{}
             )

    assert {:ok, manifest, _} = Bundle.verify(destination)

    assert {:ok, exported} =
             Frames.fold(Path.join(destination, "records.frames"), manifest.data.records, [], fn
               {{:row, :hosted_accounts, _}, value}, acc -> {:ok, [value | acc]}
               _, acc -> {:ok, acc}
             end)

    assert Enum.count(exported, &(&1["company_sign_in_contact"] == fields)) == 2
    {:ok, reopened} = Store.open_relay(path)
    assert Engine.hosted_account(reopened.engine, c.alice)["company_sign_in_contact"] == fields
    :ok = Store.close(reopened)
    {:ok, relay} = Relay.start_link(c.opts)
    assert {:ok, :deleted} = Relay.delete_hosted_person(relay, c.alice)
    engine = :sys.get_state(relay).store.engine
    assert Engine.hosted_account(engine, c.alice) == nil
    assert Engine.hosted_account(engine, c.bob)["company_sign_in_contact"] == fields
    :ok = GenServer.stop(relay)
    {:ok, reopened} = Store.open_relay(path)
    assert Engine.hosted_account(reopened.engine, c.alice) == nil
    assert Engine.hosted_account(reopened.engine, c.bob)["company_sign_in_contact"] == fields
    :ok = Store.close(reopened)
  end

  test "a failure after earlier writes in the commit rolls all of them back", c do
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    cookie = browser_session(c.relay, c.alice, "alice-rollback")
    pending = grant(c.relay, c.alice, "pending-rollback", "google")

    # Ending the session is the last write; the pending approvals go before it.
    :sys.replace_state(c.relay, fn state ->
      :ok =
        Sqlite3.execute(
          state.store.db,
          "CREATE TRIGGER reject_session_end BEFORE DELETE ON harklight_browser_sessions " <>
            "BEGIN SELECT RAISE(ABORT, 'forced storage failure'); END;"
        )

      state
    end)

    assert {503, %{"error" => "storage_unavailable"}} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"sources" => []}} = locks(c.relay, c.alice)
    assert {:ok, %{person_id: _}} = DashboardBrowserSession.resolve(browser, cookie)

    :sys.replace_state(c.relay, fn state ->
      :ok = Sqlite3.execute(state.store.db, "DROP TRIGGER reject_session_end")
      state
    end)

    # The approval withdrawn before the failure is back, as if nothing happened.
    assert {200, _} = hosted(c.relay, "/session-grants/redeem", %{"grant" => pending, "transaction" => "pending-rollback"})
    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)
  end

  test "locking tolerates spent phone-link markers and keeps other people's pending links", c do
    phone = fn person ->
      %{"person_id" => person, "display_name" => "Fixture", "email" => "fixture@example.test"}
    end

    assert {200, %{"token" => _}} = hosted(c.relay, "/session-link-tokens", phone.(c.alice))
    assert {200, %{"token" => _}} = hosted(c.relay, "/session-link-tokens", phone.(c.bob))

    far = System.system_time(:millisecond) + 600_000

    :sys.replace_state(c.relay, fn state ->
      links = Map.put(state.hosted_phone_links, "spent-marker", %{used: true, expires: far})
      %{state | hosted_phone_links: links}
    end)

    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)

    links = :sys.get_state(c.relay).hosted_phone_links
    assert Map.has_key?(links, "spent-marker")
    assert Enum.count(links, fn {_, grant} -> Map.get(grant, :person) == c.bob end) == 1
    refute Enum.any?(links, fn {_, grant} -> Map.get(grant, :person) == c.alice end)
    assert {200, %{"sources" => ["company"]}} = locks(c.relay, c.alice)
  end

  test "locking keeps a spent transaction marker so the transaction cannot be issued again", c do
    grant = grant(c.relay, c.alice, "spent-once", "google")
    {:ok, %{cookie: _}} = Relay.redeem_hosted_browser_grant(c.relay, grant, "spent-once")
    _pending = grant(c.relay, c.alice, "pending-other", "google")

    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)
    assert {200, _} = lock(c.relay, c.alice, "company", false)

    assert {401, _} = hosted(c.relay, "/session-grants", %{
             "purpose" => "browser", "person_id" => c.alice, "transaction" => "spent-once", "method" => "google"})

    assert {:ok, [[0]]} =
             AttentionServer.Store.RecordTable.select(
               :sys.get_state(c.relay).store.db,
               "SELECT expires_ms FROM harklight_browser_grants WHERE transaction_id = ?",
               ["spent-once"]
             )

    assert {:ok, []} =
             AttentionServer.Store.RecordTable.select(
               :sys.get_state(c.relay).store.db,
               "SELECT 1 FROM harklight_browser_grants WHERE transaction_id = ?",
               ["pending-other"]
             )
  end

  test "billing and locks are independent in both orders", c do
    stopped = &hosted(c.relay, "/delivery-state", %{"person_id" => &1, "state" => &2})

    # Billing stopped, then locked: lifting the lock leaves billing in force.
    assert {200, %{"state" => "STOPPED"}} = stopped.(c.alice, "STOPPED")
    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"locked" => false, "sources" => []}} = lock(c.relay, c.alice, "company", false)
    assert {200, %{"billing_stopped" => true}} = locks(c.relay, c.alice)
    assert :sys.get_state(c.relay).store.engine.delivery_states[c.alice] == "STOPPED"

    # Billing restored while locked changes nothing until the lock lifts.
    assert {200, _} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"state" => "RESTORED"}} = stopped.(c.alice, "RESTORED")
    assert :sys.get_state(c.relay).store.engine.delivery_states[c.alice] == "STOPPED"
    assert {200, %{"billing_stopped" => false, "sources" => ["company"]}} = locks(c.relay, c.alice)
    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert :sys.get_state(c.relay).store.engine.delivery_states[c.alice] == "RESTORED"

    # Billing stopped while locked comes back stopped.
    assert {200, _} = lock(c.relay, c.alice, "company", true)
    assert {200, %{"state" => "STOPPED"}} = stopped.(c.alice, "STOPPED")
    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert :sys.get_state(c.relay).store.engine.delivery_states[c.alice] == "STOPPED"

    # The other account is untouched throughout.
    assert {200, %{"sources" => [], "billing_stopped" => false}} = locks(c.relay, c.bob)

    :ok = GenServer.stop(c.relay)
    {:ok, restarted} = Relay.start_link(c.opts)
    assert {200, %{"sources" => [], "billing_stopped" => true}} = locks(restarted, c.alice)
  end

  test "a locked account's sessions end and every sign-in method is declined, other accounts stay", c do
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    alice_cookie = browser_session(c.relay, c.alice, "alice-1")
    bob_cookie = browser_session(c.relay, c.bob, "bob-1")
    assert {:ok, %{person_id: _}} = DashboardBrowserSession.resolve(browser, alice_cookie)

    # Grants issued before the lock are refused when redeemed.
    pending = grant(c.relay, c.alice, "pending-before-lock", "company")
    pending_native = authorize_app(c.relay, c.alice, "native-before-lock", "company")
    assert {200, %{"sign_in_url" => link}} =
             hosted(c.relay, "/sign-in-links", %{"person_id" => c.alice, "label" => "Alice"})

    pending_link = URI.parse(link).fragment
    {:ok, link_browser} = DashboardBrowserSession.start_link(relay: c.relay)

    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)

    assert {:error, :invalid_session} = DashboardBrowserSession.resolve(browser, alice_cookie)
    assert {:ok, %{person_id: bob}} = DashboardBrowserSession.resolve(browser, bob_cookie)
    assert bob == c.bob

    for method <- ~w(google apple email_code passkey company) do
      assert {403, %{"error" => "locked"}} =
               hosted(c.relay, "/session-grants", %{
                 "purpose" => "browser",
                 "person_id" => c.alice,
                 "transaction" => "locked-#{method}",
                 "method" => method
               })

      assert {403, %{"error" => "locked"}} =
               hosted(c.relay, "/session-grants", %{
                 "purpose" => "app",
                 "person_id" => c.alice,
                 "transaction" => "locked-app-#{method}",
                 "method" => method
               })
    end

    assert {403, %{"error" => "locked"}} =
             hosted(c.relay, "/sign-in-links", %{"person_id" => c.alice, "label" => "Alice"})

    assert {401, %{"error" => "unauthorized"}} =
             hosted(c.relay, "/session-grants/redeem", %{"grant" => pending, "transaction" => "pending-before-lock"})

    assert {:error, 401} = redeem_app(c, pending_native, "native-before-lock")
    assert {:error, :invalid_link} = DashboardBrowserSession.redeem(link_browser, pending_link)

    phone = %{"person_id" => c.alice, "display_name" => "Alice", "email" => "alice@example.test"}
    assert {403, %{"error" => "locked"}} = hosted(c.relay, "/session-link-tokens", phone)
    assert {200, %{"token" => _}} = hosted(c.relay, "/session-link-tokens", %{phone | "person_id" => c.bob})

    # The other account signs in as before.
    assert {200, %{"sign_in_url" => _}} =
             hosted(c.relay, "/sign-in-links", %{"person_id" => c.bob, "label" => "Bob"})

    assert {200, _} = hosted(c.relay, "/session-grants", %{
             "purpose" => "browser", "person_id" => c.bob, "transaction" => "bob-2", "method" => "google"})

    # The lock holds across a restart, and only the company source lifts it.
    :ok = GenServer.stop(c.relay)
    {:ok, restarted} = Relay.start_link(c.opts)

    assert {403, %{"error" => "locked"}} =
             hosted(restarted, "/sign-in-links", %{"person_id" => c.alice, "label" => "Alice"})

    assert {200, _} = lock(restarted, c.alice, "administrator", true)
    assert {200, %{"sources" => ["administrator"]}} = lock(restarted, c.alice, "company", false)

    assert {403, %{"error" => "locked"}} =
             hosted(restarted, "/sign-in-links", %{"person_id" => c.alice, "label" => "Alice"})

    assert {200, %{"sources" => []}} = lock(restarted, c.alice, "administrator", false)
    assert {200, %{"sign_in_url" => _}} =
             hosted(restarted, "/sign-in-links", %{"person_id" => c.alice, "label" => "Alice"})

    # Approvals made before the lock do not come back when it lifts.
    assert {401, _} =
             hosted(restarted, "/session-grants/redeem", %{"grant" => pending, "transaction" => "pending-before-lock"})

    {:ok, after_browser} = DashboardBrowserSession.start_link(relay: restarted)
    assert {:error, :invalid_link} = DashboardBrowserSession.redeem(after_browser, pending_link)
    assert {200, %{"token" => _}} = hosted(restarted, "/session-link-tokens", phone)

    {:ok, restarted_browser} = DashboardBrowserSession.start_link(relay: restarted)
    assert {:error, :invalid_session} = DashboardBrowserSession.resolve(restarted_browser, alice_cookie)
    assert {:ok, %{person_id: ^bob}} = DashboardBrowserSession.resolve(restarted_browser, bob_cookie)
    assert {200, _} = hosted(restarted, "/session-grants", %{
             "purpose" => "browser", "person_id" => c.alice, "transaction" => "after", "method" => "company"})
  end

  test "a locked account's signed-in phone, reads, connectors and Agent access are refused until restored", c do
    origin = "https://example.test"
    {:ok, browser} = DashboardBrowserSession.start_link(relay: c.relay)
    backend = {DashboardBackend, %DashboardBackend{relay: c.relay, sessions: browser}}
    router = Router.init(relay: c.relay, auth: {:browser, backend, origin})

    {alice_bearer, _} = phone(c, router, c.alice, "alice-phone")
    {bob_bearer, _} = phone(c, router, c.bob, "bob-phone")
    assert get(router, "/v2/inbox", alice_bearer).status == 200
    assert get(router, "/v2/inbox", bob_bearer).status == 200

    grant = "00000000-0000-4000-8000-000000000011"
    peer = "00000000-0000-4000-8000-000000000012"
    assert {200, _} = hosted(c.relay, "/connector-grants", %{"account_ref" => "fixture-alice", "grant_id" => grant})
    assert {200, _} = hosted(c.relay, "/connector-grants", %{"account_ref" => "fixture-bob", "grant_id" => peer})

    send_body = fn n ->
      %{
        "op_id" => "00000000-0000-4000-8000-0000000001#{n}",
        "message" => %{"title" => "Connector test", "created_at" => 1}
      }
    end

    assert {200, %{"conversation" => conversation}} =
             hosted(c.relay, "/connector-grants/#{grant}/send", send_body.(10))

    :ok = AttentionServer.ChangeLog.subscribe_closing(%{kind: :device, key: "alice-feed", person: c.alice})

    assert {200, %{"locked" => true}} = lock(c.relay, c.alice, "company", true)
    assert_receive {:client_closing, {:person, alice}, :account_paused} when alice == c.alice

    assert get(router, "/v2/inbox", alice_bearer).status == 403
    assert %{"error" => "account_paused"} = json(get(router, "/v2/inbox", alice_bearer))
    assert get(router, "/v2/inbox", bob_bearer).status == 200

    assert {403, %{"error" => "account_paused"}} =
             hosted(c.relay, "/connector-grants/#{grant}/send", send_body.(11))

    assert {403, %{"error" => "account_paused"}} =
             hosted(c.relay, "/connector-grants/#{grant}/updates", %{"conversation" => conversation})

    assert {200, _} = hosted(c.relay, "/connector-grants/#{peer}/send", send_body.(12))

    # The Agent API through a connector grant is refused the same way.
    agent = HostedRequests.init(relay: c.relay)

    refused =
      Plug.Test.conn(:get, "/v2/inbox")
      |> Plug.Conn.put_req_header("harklight-connector-grant", grant)
      |> HostedRequests.call(agent)

    assert refused.status == 403
    assert %{"error" => "account_paused"} = json(refused)

    assert {200, _} = lock(c.relay, c.alice, "company", false)
    assert get(router, "/v2/inbox", alice_bearer).status == 200
    assert {200, _} = hosted(c.relay, "/connector-grants/#{grant}/send", send_body.(13))
  end

  # ---- helpers

  defp lock(relay, person, source, locked?),
    do: hosted(relay, "/person-locks", %{"person_id" => person, "source" => source, "locked" => locked?})

  defp locks(relay, person) do
    conn = HostedRequests.call(Plug.Test.conn(:get, "/persons/#{person}/locks"), HostedRequests.init(relay: relay))
    {conn.status, json(conn)}
  end

  defp hosted(relay, path, body) do
    conn =
      Plug.Test.conn(:post, path, JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> HostedRequests.call(HostedRequests.init(relay: relay))

    case conn.resp_body do
      "" -> {conn.status, %{}}
      _ -> {conn.status, json(conn)}
    end
  end

  defp json(conn) do
    {:ok, value} = JSON.decode_line(conn.resp_body <> "\n")
    value
  end

  defp grant(relay, person, transaction, method) do
    assert {200, %{"grant" => grant}} =
             hosted(relay, "/session-grants", %{
               "purpose" => "browser",
               "person_id" => person,
               "transaction" => transaction,
               "method" => method
             })

    grant
  end

  defp browser_session(relay, person, transaction) do
    grant = grant(relay, person, transaction, "google")
    {:ok, %{cookie: cookie}} = Relay.redeem_hosted_browser_grant(relay, grant, transaction)
    cookie
  end

  # An app sign-in the Hosted side authorized but the phone has not yet redeemed.
  defp authorize_app(relay, person, transaction, method) do
    router = Router.init(relay: relay, auth: {:browser, nil, "https://example.test"})
    verifier = BrowserAuth.new_secret()

    started =
      Plug.Test.conn(:post, "/v2/auth/transactions", JSON.encode!(%{"verifier_hash" => DeviceProof.digest(verifier)}))
      |> Router.call(router)

    %{"transaction" => reference} = json(started)

    assert {200, _} =
             hosted(relay, "/session-grants", %{
               "purpose" => "app",
               "person_id" => person,
               "transaction" => reference,
               "method" => method
             })

    %{reference: reference, verifier: verifier, router: router, transaction: transaction}
  end

  defp redeem_app(c, %{reference: reference, verifier: verifier, router: router}, label) do
    bearer = BrowserAuth.new_secret()
    session_hash = DeviceProof.digest(bearer)
    {key, signature} = proof(c.tmp_dir, DeviceProof.sign_in_bytes(reference, session_hash), label)

    response =
      Plug.Test.conn(
        :post,
        "/v2/auth/sign-in",
        JSON.encode!(%{
          "transaction" => reference,
          "verifier" => verifier,
          "public_key" => key,
          "label" => label,
          "session_hash" => session_hash,
          "signature" => signature
        })
      )
      |> Router.call(router)

    if response.status == 200, do: {:ok, bearer}, else: {:error, response.status}
  end

  defp phone(c, router, person, label) do
    verifier = BrowserAuth.new_secret()
    bearer = BrowserAuth.new_secret()

    %{"transaction" => reference} =
      Plug.Test.conn(:post, "/v2/auth/transactions", JSON.encode!(%{"verifier_hash" => DeviceProof.digest(verifier)}))
      |> Router.call(router)
      |> json()

    assert {200, _} =
             hosted(c.relay, "/session-grants", %{
               "purpose" => "app",
               "person_id" => person,
               "transaction" => reference,
               "method" => "google"
             })

    session_hash = DeviceProof.digest(bearer)
    {key, signature} = proof(c.tmp_dir, DeviceProof.sign_in_bytes(reference, session_hash), label)

    redeemed =
      Plug.Test.conn(
        :post,
        "/v2/auth/sign-in",
        JSON.encode!(%{
          "transaction" => reference,
          "verifier" => verifier,
          "public_key" => key,
          "label" => label,
          "session_hash" => session_hash,
          "signature" => signature
        })
      )
      |> Router.call(router)

    assert redeemed.status == 200
    {bearer, json(redeemed)["device_id"]}
  end

  defp get(router, path, bearer) do
    Plug.Test.conn(:get, path)
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
    |> Router.call(router)
  end

  defp proof(dir, bytes, id) do
    id = String.replace(id, ~r/[^a-z0-9-]/, "-")
    private = Path.join(dir, id <> ".pem")
    public = Path.join(dir, id <> ".public.der")
    input = Path.join(dir, id <> ".input")
    signature = Path.join(dir, id <> ".signature.der")

    {_, 0} = System.cmd("openssl", ["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", private])
    {_, 0} = System.cmd("openssl", ["pkey", "-in", private, "-pubout", "-outform", "DER", "-out", public])
    File.write!(input, bytes)
    {_, 0} = System.cmd("openssl", ["dgst", "-sha256", "-sign", private, "-out", signature, input])

    {Base.url_encode64(File.read!(public), padding: false), Base.url_encode64(File.read!(signature), padding: false)}
  end
end
