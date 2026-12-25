if System.get_env("HARKLIGHT_POSTGRES_TEST_URL") do
  defmodule AttentionServer.Repository.PostgresTransactionTest do
    use ExUnit.Case, async: false

    alias AttentionServer.Repository.Postgres.{Attributes, Jobs, Operations, Pool, Repo, Transaction}

    defp assert_auth_log(cause, fun) do
      ref = make_ref()
      log = ExUnit.CaptureLog.capture_log(fn -> send(self(), {ref, fun.()}) end)
      assert_receive {^ref, result}
      lines =
        log
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "event=harklight_failure operation=client_api_auth"))

      if cause do
        assert [line] = lines
        assert line =~ "cause=#{cause} outcome=unauthorized"
        if match?(%Plug.Conn{}, result) do
          assert line =~ "request_id=#{result.assigns.client_api_request_id}"
        end
      else
        assert lines == []
      end
      refute log =~ "Bearer "
      refute log =~ "fixture-cookie"
      result
    end

    defmodule LargeTextTransportFixture do
      alias AttentionServer.ClientAPI.{Auth, Errors, Projection}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.{Identities, Settings, Transaction}

      def init(opts), do: opts

      def call(%Plug.Conn{path_info: ["v2", "items", item]} = conn, observer) do
        result =
          Transaction.snapshot(fn ->
            with {:ok, %{kind: :browser, person: person}} <- Auth.web(conn, Identities, :postgres),
                 :ok <- Settings.check_active(person),
                 {:ok, _, record} <- RecipientItems.fetch(:postgres, person, item) do
              {:ok, %{"message" => record.message}}
            end
          end)

        response = respond(conn, result)
        send(observer, :large_text_response_finished)
        response
      end

      defp respond(conn, result) do
        case result do
          {:ok, body} ->
            case Projection.capture(fn -> Errors.send_streamed_json(conn, 200, body) end) do
              {:error, %Projection{} = fault} -> Errors.projection_error(conn, fault)
              response -> response
            end

          {:error, reason} ->
            token =
              case Errors.token_for_reason(reason) do
                {:ok, token} -> token
                :error -> "storage_unavailable"
              end

            Errors.send_error(conn, token)
        end
      end
    end

    setup_all do
      config = [url: System.fetch_env!("HARKLIGHT_POSTGRES_TEST_URL"), queue_target: 25, queue_interval: 75]
      assert {:error, :postgres_disabled} = Pool.start_link(config)
      Application.put_env(:attention_server, :postgres_repository, true)
      on_exit(fn -> Application.delete_env(:attention_server, :postgres_repository) end)
      assert {:error, :postgres_not_active} = Pool.start_link(config)

      start_supervised!({Repo, config})
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.server_identity VALUES (true, 'fixture', $1, 1)",
                 [:binary.copy(<<1>>, 32)]
               )
      assert {:error, :postgres_not_active} = Transaction.verify_ready()
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.import_state
                   (import_id, source_sha256, schema_sha256, phase)
                 VALUES ('fixture', $1, $2, 'loading')
                 """,
                 [:binary.copy(<<2>>, 32), :binary.copy(<<3>>, 32)]
               )
      assert {:error, :postgres_not_active} = Transaction.verify_ready()
      assert {:ok, _} =
               Transaction.query(
                 """
                 UPDATE harklight.import_state
                 SET phase = 'validated', manifest_sha256 = $1
                 WHERE import_id = 'fixture' AND phase = 'loading'
                 """,
                 [:binary.copy(<<4>>, 32)]
               )
      assert {:error, :postgres_not_active} = Transaction.verify_ready()
      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.import_state SET phase = 'active' WHERE phase = 'validated'",
                 []
               )
      stop_supervised!(Repo)
      start_supervised!({Pool, config})
      assert :ok = Transaction.verify_ready()

      for person <- ["synthetic-one", "synthetic-two", "retry-person", "lock-a", "lock-b", "receipt-person"] do
        assert {:ok, _} =
                 Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      end

      :ok
    end

    test "Hosted loopback first-message counts read retained PostgreSQL messages" do
      alias AttentionServer.{ClientAPIFeedClient, HostedHTTP, JSON, Message}

      notice = Message.hosted_notice_sender()
      rows = [
        {"first-cli", "first-cli-key", "device", %{"agent_connection" => true}, ~U[2026-12-03 00:00:00Z]},
        {"first-connector", "hosted-connector:fixture", "agent", %{}, ~U[2026-12-05 00:00:00Z]},
        {"first-notice", notice, "agent", %{}, ~U[2026-12-01 23:59:59Z]},
        {"first-phone", "first-phone-key", "device", %{}, ~U[2026-12-01 00:00:00Z]}
      ]
      for {person, key, kind, attributes, time} <- rows do
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.principals (key,person_id,kind,revision,attributes) VALUES ($1,$2,$3,1,$4)",
          [key, person, kind, Attributes.encode(attributes)])
        for {suffix, offset} <- [{"early", 0}, {"later", 86400000}] do
          assert {:ok, _} = Transaction.query(
            "INSERT INTO harklight.messages (id,person_id,origin_key,sender_id,message_id,revision,accepted_at_ms) VALUES ($1,$2,$3,$5,$1,1,$4)",
            [person <> suffix, person, key, DateTime.to_unix(time, :millisecond) + offset, if(key == notice, do: notice, else: "app:test")])
        end
      end
      listener = start_supervised!({HostedHTTP, relay: :postgres, ip: {127, 0, 0, 1}, port: 0})
      {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", HostedHTTP.port(listener), mode: :passive)
      body = JSON.encode!(%{"person_ids" => Enum.map(rows, &elem(&1, 0)) ++ ["first-cli", "unknown"]})
      {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", "/admin/first-messages", [{"content-type", "application/json"}], body)
      {conn, response} = ClientAPIFeedClient.collect(conn, ref)
      Mint.HTTP.close(conn)
      assert response.status == 200
      assert {:ok, %{"accounts_sent" => 2, "days" => [
        %{"day" => "2026-12-03", "accounts" => 1}, %{"day" => "2026-12-05", "accounts" => 1}
      ]}} = JSON.decode_line(response.body <> "\n")
    end

    test "PostgreSQL listener serves enabled groups and refuses revoked devices on open and new connections" do
      alias AttentionServer.{ClientAPI, DeviceIdentity, JSON, TLSFixtures}
      alias AttentionServer.Repository.Postgres.Certificates

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      TLSFixtures.make_self_signed_client!(certs, "postgres-device")

      certificate = TLSFixtures.certificate_der!(certs, "postgres-device")
      assert {:ok, key} = DeviceIdentity.from_certificate(certificate)
      person = "postgres-device-listener"

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [key, person]
               )

      # The shared test database may already have an auth generation installed.
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.sender_grants (principal_key, pattern) VALUES ($1, 'app:listener-fixture')",
                 [key]
               )

      assert {:ok, ^person, :device} = Certificates.resolve(key, :self_hosted)

      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.organizations (id) VALUES ('listener-org')", [])

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.organization_members VALUES ('listener-org', $1)",
                 [person]
               )

      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.groups (id, organization_id, manager_id, name)
                 VALUES ('listener-group', 'listener-org', $1, 'Listener Group')
                 """,
                 [person]
               )

      listener =
        start_supervised!(
          {ClientAPI.Listener,
           repository: :postgres,
           deployment_mode: :self_hosted,
           shared_messages: true,
           groups: true,
           certfile: Path.join(certs, "server.pem"),
           keyfile: Path.join(certs, "server.key"),
           cacertfile: Path.join(certs, "ca.pem")}
        )

      port = ClientAPI.Listener.port(listener)
      request = "GET /v2/unknown HTTP/1.1\r\nHost: relay.test\r\n\r\n"
      assert {:ok, socket} = connect_postgres_device(port, certs)
      groups = "GET /v2/groups HTTP/1.1\r\nHost: relay.test\r\nHarklight-Features: shared_messages,groups\r\n\r\n"
      assert {200, _, body} = postgres_device_request(socket, groups)
      assert {:ok, %{"groups" => [%{"name" => "Listener Group"}]}} = JSON.decode_line(body <> "\n")
      assert {404, _, _} = postgres_device_request(socket, request)

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [key])

      assert {401, %{"connection" => "close"}, body} = postgres_device_request(socket, request)
      assert {:ok, %{"error" => "unauthorized"}} = JSON.decode_line(body <> "\n")
      assert {:error, :closed} = :ssl.recv(socket, 0, 3_000)

      case connect_postgres_device(port, certs) do
        {:error, reason} ->
          refute reason == :timeout

        {:ok, socket} ->
          # TLS 1.3 can report a late server alert on the first read.
          _ = :ssl.send(socket, request)
          assert {:error, reason} = :ssl.recv(socket, 0, 3_000)
          refute reason == :timeout
          :ssl.close(socket)
      end
    end

    test "PostgreSQL Agent sends reach HTTPS streams and resume from Last-Event-ID" do
      alias AttentionServer.{ClientAPIFeedClient, JSON, TLSFixtures}

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      seed_postgres_message_account(certs, "postgres-device-stream", "a1", "a2")

      port = start_postgres_message_listener(certs)
      {conn, feed} = port |> ClientAPIFeedClient.connect(certs, "a1") |> ClientAPIFeedClient.open_feed()
      {conn, %{status: 200} = feed} = ClientAPIFeedClient.await_open(conn, feed)

      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      op = "12345678-1234-4234-8234-123456789ab1"
      {sender, %{"message" => %{"item_id" => first}}} = postgres_message_send(sender, op, "First")
      {conn, _feed, events} = ClientAPIFeedClient.changes_through(conn, feed, 2)
      assert %{event: "item", id: saved, data: %{"item_id" => ^first}} = List.last(events)
      Mint.HTTP.close(conn)

      {sender, %{"message" => %{"item_id" => ^first}}} = postgres_message_send(sender, op, "First")
      {sender, %{"message" => %{"item_id" => second}}} =
        postgres_message_send(sender, "12345678-1234-4234-8234-123456789ab2", "Second")
      assert first != second

      {conn, feed} =
        port
        |> ClientAPIFeedClient.connect(certs, "a1")
        |> ClientAPIFeedClient.open_feed("?after=0", [{"last-event-id", Integer.to_string(saved)}])

      {conn, _feed, events} = ClientAPIFeedClient.changes_through(conn, feed, saved + 2)
      assert Enum.all?(events, &(&1.id > saved))
      assert %{event: "item", data: %{"item_id" => ^second}} = List.last(events)
      Mint.HTTP.close(conn)

      {sender, 200, %{"rev" => 1, "more" => true, "changes" => [change]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?limit=1")
      assert %{"rev" => 1, "data" => %{"item_id" => ^first, "rev" => 1}} = change

      {sender, 200, %{"rev" => 2, "more" => false, "changes" => [change]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?after=0", [{"last-event-id", "1"}])
      assert %{"rev" => 2, "data" => %{"item_id" => ^second, "rev" => 2}} = change

      reader = ClientAPIFeedClient.connect(port, certs, "a1")
      {reader, 200, %{"items" => items}} = postgres_json_request(reader, "GET", "/v2/inbox")
      assert Enum.sort(Enum.map(items, & &1["item_id"])) == Enum.sort([first, second])
      Mint.HTTP.close(reader)

      results =
        for {key, text} <- [
              {"12345678-1234-4234-8234-123456789ab3", "First contender"},
              {"12345678-1234-4234-8234-123456789ab4", "Second contender"}
            ] do
          Task.async(fn ->
            reader = ClientAPIFeedClient.connect(port, certs, "a1")
            headers = [{"idempotency-key", key}, {"content-type", "application/json"}]
            body = JSON.encode!(%{"request_revision" => 1, "comment" => text})
            {reader, status, reply} = postgres_json_request(reader, "POST", "/v2/items/#{second}/answer", headers, body)
            Mint.HTTP.close(reader)
            {status, reply}
          end)
        end
        |> Task.await_many()

      assert [{200, _}, {409, %{"error" => "already_answered"}}] = Enum.sort_by(results, &elem(&1, 0))

      {sender, 200, %{"rev" => 3, "changes" => [change]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?after=2")
      assert %{"rev" => 3, "data" => %{"item_id" => ^second, "terminal" => %{"state" => "answered"}}} = change
      Mint.HTTP.close(sender)
    end

    test "a PostgreSQL stream reads a committed change after a missed wake-up" do
      alias AttentionServer.{ClientAPIFeedClient, TLSFixtures}

      Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)
      on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-feed-missed-wake"
      seed_postgres_message_account(certs, person, "a1", "a2")
      port = start_postgres_message_listener(certs)

      trace = make_ref()
      test = self()
      :ok = :telemetry.attach(trace, Repo.config()[:telemetry_prefix] ++ [:query],
        fn _event, _measurements, %{query: query} = metadata, {test, trace} ->
          sql = query |> String.trim() |> String.upcase()
          send(test, {trace, self(), sql})

          if String.contains?(sql, "CERTIFICATE.*") do
            {:ok, %{rows: [[at_head? | _]]}} = metadata.result
            send(test, {trace, self(), {:heartbeat_probe, at_head?}})
          end
        end, {test, trace})
      on_exit(fn -> :telemetry.detach(trace) end)

      {reader, feed} = port |> ClientAPIFeedClient.connect(certs, "a1") |> ClientAPIFeedClient.open_feed()
      {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)

      {stream, full_page} = feed_transaction(trace)
      assert length(full_page) == 9

      {reader, feed, [%{event: "heartbeat"}]} = ClientAPIFeedClient.events(reader, feed, 1)
      assert_receive {^trace, ^stream, idle_statement}, 1_000
      assert idle_statement =~ "CERTIFICATE.*"
      assert_receive {^trace, ^stream, {:heartbeat_probe, true}}, 1_000
      refute_received {^trace, ^stream, "BEGIN"}

      # The request can disappear after committing but before waking its subscribers.
      scope = {person, ""}
      assert {:ok, 1} = Transaction.run([scope], fn heads ->
        Transaction.append(heads, scope, [
          %{kind: "counts", resource_id: "counts", session_handle: nil,
            created_at_ms: 1, first_seen_at_ms: nil}
        ])
      end)

      {reader, _feed, [%{event: "counts", id: 1}]} =
        ClientAPIFeedClient.changes_through(reader, feed, 1)
      assert_receive {^trace, ^stream, {:heartbeat_probe, false}}, 1_000
      {^stream, pending_page} = feed_transaction(trace, stream)
      assert length(pending_page) == 10
      assert Enum.any?(pending_page, &String.contains?(&1, "WITH BOUNDS AS"))
      :ok = :telemetry.detach(trace)
      Mint.HTTP.close(reader)
    end

    test "a change committed by another Server wakes this Server's HTTPS stream through PostgreSQL" do
      alias AttentionServer.{ClientAPIFeedClient, TLSFixtures}
      alias AttentionServer.Repository.Postgres.{Wake, WakeListener}

      # A heartbeat recheck cannot account for any delivery in this test.
      Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 60_000)
      on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)

      database = Ecto.Repo.Supervisor.parse_url(System.fetch_env!("HARKLIGHT_POSTGRES_TEST_URL"))
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-cross-server-wake"
      seed_postgres_message_account(certs, person, "a1", "a2")
      port = start_postgres_message_listener(certs)
      start_supervised!({WakeListener, database}, id: :wake_listener)
      first_listener = await_wake_listener(nil)

      observer = start_supervised!({Postgrex.Notifications, database}, id: :observer)
      {:ok, _} = Postgrex.Notifications.listen(observer, Wake.channel())

      {reader, feed} = port |> ClientAPIFeedClient.connect(certs, "a1") |> ClientAPIFeedClient.open_feed()
      {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)

      # A real send publishes its committed feed heads, marked as this Server's.
      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      {sender, %{"message" => %{"item_id" => item}}} =
        postgres_message_send(sender, "12345678-1234-4234-8234-1234567c0001", "Cross-Server")
      {reader, feed, events} = ClientAPIFeedClient.changes_through(reader, feed, 2)
      assert %{event: "item", id: item_rev, data: %{"item_id" => ^item}} = List.last(events)
      assert_receive {:notification, ^observer, _, _, payload}, 2_000
      own = Wake.origin()
      assert %{"o" => ^own, "h" => entries} = :json.decode(payload)
      assert [person, "", item_rev] in entries
      assert Enum.any?(entries, &match?([^person, origin, _] when origin != "", &1))
      assert Wake.decode(payload) == :own
      :ok = stop_supervised!(:observer)

      # Another Server commits and publishes; this Server sends no local wake.
      rev = other_server_commit(person)
      {reader, feed, elapsed} = timed_change(reader, feed, rev)
      assert elapsed < 2_000

      # A change committed while the listener is away arrives when it listens again.
      stop_supervised!(:wake_listener)
      gap = other_server_commit(person)
      start_supervised!({WakeListener, database}, id: :wake_listener)
      {reader, feed, elapsed} = timed_change(reader, feed, gap)
      assert elapsed < 2_000

      # A dropped listener connection reconnects and keeps delivering.
      listener = await_wake_listener(nil)
      assert listener != first_listener
      assert {:ok, %{rows: [[true]]}} =
               Transaction.query("SELECT pg_terminate_backend($1)", [listener])
      await_wake_listener(listener)
      after_drop = other_server_commit(person)
      {reader, _feed, elapsed} = timed_change(reader, feed, after_drop)
      assert elapsed < 2_000
      Mint.HTTP.close(reader)

      # The saved position still replays everything after it.
      {reader, feed} =
        port
        |> ClientAPIFeedClient.connect(certs, "a1")
        |> ClientAPIFeedClient.open_feed("?after=0", [{"last-event-id", Integer.to_string(item_rev)}])
      {reader, _feed, replay} = ClientAPIFeedClient.changes_through(reader, feed, after_drop)
      assert Enum.all?(replay, &(&1.id > item_rev))
      assert %{event: "counts", id: ^after_drop} = List.last(replay)
      Mint.HTTP.close(reader)
      Mint.HTTP.close(sender)
    end

    defp other_server_commit(person) do
      alias AttentionServer.Repository.Postgres.Wake

      scope = {person, ""}

      assert {:ok, rev} =
               Transaction.run([scope], fn heads ->
                 with {:ok, rev} <-
                        Transaction.append(heads, scope, [
                          %{kind: "counts", resource_id: "counts", session_handle: nil,
                            created_at_ms: 1, first_seen_at_ms: nil}
                        ]),
                      :ok <- Wake.publish(%{person => rev}, "another-server") do
                   {:ok, rev}
                 end
               end)

      rev
    end

    defp timed_change(reader, feed, rev) do
      started = System.monotonic_time(:millisecond)
      {reader, feed, events} = AttentionServer.ClientAPIFeedClient.changes_through(reader, feed, rev)
      assert %{id: ^rev} = List.last(events)
      {reader, feed, System.monotonic_time(:millisecond) - started}
    end

    # The backend PID of the listening connection, once it differs from `previous`.
    defp await_wake_listener(previous, attempts \\ 100) do
      channel = AttentionServer.Repository.Postgres.Wake.channel()

      {:ok, %{rows: rows}} =
        Transaction.query(
          "SELECT pid FROM pg_stat_activity WHERE query = $1 AND pid <> pg_backend_pid()",
          [~s(LISTEN "#{channel}")]
        )

      case Enum.map(rows, &hd/1) -- [previous] do
        [pid] -> pid
        _ when attempts > 0 -> Process.sleep(50); await_wake_listener(previous, attempts - 1)
        other -> flunk("wake listener not listening: #{inspect(other)}")
      end
    end

    test "an idle PostgreSQL device heartbeat rechecks account, readiness, authority and retention" do
      alias AttentionServer.{ClientAPIFeedClient, DeviceIdentity, TLSFixtures}
      alias AttentionServer.Store.AuthSchema

      Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)
      on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-feed-idle-checks"
      seed_postgres_message_account(certs, person, "a1", "a2")
      port = start_postgres_message_listener(certs)

      for {reason, invalidate, params, restore} <- [
            {"account_paused", "UPDATE harklight.people SET delivery_state = 'STOPPED' WHERE id=$1",
             [person], "UPDATE harklight.people SET delivery_state = NULL WHERE id=$1"},
            {"storage_unavailable", "DELETE FROM harklight.compatibility_facts WHERE family='client_rank_state' AND address=$1",
             [Attributes.key(person)], "INSERT INTO harklight.compatibility_facts VALUES ('client_rank_state', $1, $2)"},
            {"revoked", "UPDATE harklight.principals SET revoked = true WHERE person_id=$1",
             [person], "UPDATE harklight.principals SET revoked = false WHERE person_id=$1"},
            {"cursor_expired", "INSERT INTO harklight.stream_heads (person_id, origin_key, head, floor) VALUES ($1, '', 1, 1)",
             [person], "DELETE FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=''"}
          ] do
        {reader, feed} = port |> ClientAPIFeedClient.connect(certs, "a1") |> ClientAPIFeedClient.open_feed()
        {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)

        assert {:ok, _} = Transaction.query(invalidate, params)
        {reader, _feed, closing} = ClientAPIFeedClient.until_closing(reader, feed)
        assert %{event: "closing", data: %{"reason" => ^reason}} = closing
        refute Map.has_key?(closing, :id)
        Mint.HTTP.close(reader)

        restore_params = if reason == "storage_unavailable", do: params ++ [Attributes.encode(true)], else: params
        assert {:ok, _} = Transaction.query(restore, restore_params)
      end

      {:ok, key} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, "a1"))
      with_pg_auth_generation(AuthSchema.supported_generation(), fn ->
        put_certificate_fact("harklight_migration_roster", key, [key, person, "legacy"])

        try do
          {reader, feed} = port |> ClientAPIFeedClient.connect(certs, "a1") |> ClientAPIFeedClient.open_feed()
          {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)
          {reader, feed, [%{event: "heartbeat"}, %{event: "heartbeat"}]} =
            ClientAPIFeedClient.events(reader, feed, 2)

          put_certificate_fact("harklight_migration_roster", key, [key, person, "activated"])
          {reader, _feed, closing} = ClientAPIFeedClient.until_closing(reader, feed)
          assert %{event: "closing", data: %{"reason" => "revoked"}} = closing
          refute Map.has_key?(closing, :id)
          Mint.HTTP.close(reader)
        after
          assert {:ok, _} = Transaction.query(
            "DELETE FROM harklight.compatibility_facts WHERE family='harklight_migration_roster' AND address=$1",
            [Attributes.key(key)]
          )
        end
      end)
    end

    defp feed_transaction(trace, expected_stream \\ nil) do
      assert_receive {^trace, stream, statement} when is_nil(expected_stream) or expected_stream == stream, 1_000

      case statement do
        "BEGIN" -> {stream, feed_statements(trace, stream, [statement])}
        _ -> feed_transaction(trace, expected_stream)
      end
    end

    defp feed_statements(trace, stream, acc) do
      assert_receive {^trace, ^stream, statement}, 1_000

      case statement do
        "COMMIT" -> Enum.reverse([statement | acc])
        _ -> feed_statements(trace, stream, [statement | acc])
      end
    end

    test "an exhausted PostgreSQL pool closes an open stream without advancing its saved position" do
      alias AttentionServer.{ClientAPIFeedClient, TLSFixtures}

      Application.put_env(:attention_server, :client_api_feed_heartbeat_ms, 100)
      on_exit(fn -> Application.delete_env(:attention_server, :client_api_feed_heartbeat_ms) end)
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      seed_postgres_message_account(certs, "postgres-feed-pool-pressure", "a1", "a2")
      port = start_postgres_message_listener(certs)

      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      {sender, _} =
        postgres_message_send(sender, "12345678-1234-4234-8234-123456789ba1", "Saved item")
      reader = ClientAPIFeedClient.connect(port, certs, "a1", :http1)
      {reader, 200, %{"rev" => saved}} = postgres_json_request(reader, "GET", "/v2/inbox")
      headers = [{"last-event-id", Integer.to_string(saved)}]
      {reader, feed} = ClientAPIFeedClient.open_feed(reader, "?after=0", headers)
      {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)

      test = self()
      holders =
        for _ <- 1..4 do
          Task.async(fn ->
            Repo.checkout(fn ->
              send(test, {:held, self()})
              receive do
                :release -> :ok
              end
            end)
          end)
        end

      try do
        for %Task{pid: pid} <- holders, do: assert_receive({:held, ^pid}, 1_000)
        assert {:error, :storage_unavailable} = Transaction.snapshot(fn -> {:ok, :ready} end)
        {reader, _feed, closing} = ClientAPIFeedClient.until_closing(reader, feed)
        assert %{event: "closing", data: %{"reason" => "storage_unavailable"}} = closing
        assert is_nil(closing[:id])
        Mint.HTTP.close(reader)
      after
        for %Task{pid: pid} <- holders, do: send(pid, :release)
        Task.await_many(holders)
      end

      {sender, %{"message" => %{"item_id" => later}}} =
        postgres_message_send(sender, "12345678-1234-4234-8234-123456789ba2", "Offline item")
      {reader, feed} =
        port |> ClientAPIFeedClient.connect(certs, "a1", :http1) |> ClientAPIFeedClient.open_feed("?after=0", headers)
      {reader, _feed, changes} = ClientAPIFeedClient.changes_through(reader, feed, saved + 2)
      assert %{id: id, event: "item", data: %{"item_id" => ^later}} = List.last(changes)
      assert id > saved
      Mint.HTTP.close(reader)
      Mint.HTTP.close(sender)
    end

    test "a blocked send holds only its feed and cannot be skipped by a saved cursor" do
      alias AttentionServer.{ClientAPIFeedClient, TLSFixtures}

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      seed_postgres_message_account(certs, "postgres-send-order-blocked", "a1", "a2")
      seed_postgres_message_account(certs, "postgres-send-order-independent", "b1", "unknown")
      port = start_postgres_message_listener(certs)

      send_request = fn device, key, title ->
        conn = ClientAPIFeedClient.connect(port, certs, device)
        {conn, %{"message" => %{"item_id" => item}}} = postgres_message_send(conn, key, title)
        Mint.HTTP.close(conn)
        item
      end

      send_request.("a2", "12345678-1234-4234-8234-123456789ac1", "Saved")
      reader = ClientAPIFeedClient.connect(port, certs, "a1")
      {reader, 200, %{"rev" => saved}} = postgres_json_request(reader, "GET", "/v2/inbox")

      # Block the second accepted message after its lower feed revisions have
      # been written in the transaction, before anything becomes visible.
      assert {:ok, _} =
               Transaction.query(
                 """
                 CREATE FUNCTION harklight.fixture_pause_send() RETURNS trigger LANGUAGE plpgsql AS $$
                 BEGIN
                   IF NEW.person_id='postgres-send-order-blocked' AND NEW.accepted_position=2 THEN
                     PERFORM pg_advisory_xact_lock(845921, 4);
                   END IF;
                   RETURN NEW;
                 END$$
                 """,
                 []
               )

      assert {:ok, _} =
               Transaction.query(
                 "CREATE TRIGGER fixture_pause_send BEFORE INSERT ON harklight.messages FOR EACH ROW EXECUTE FUNCTION harklight.fixture_pause_send()",
                 []
               )

      on_exit(fn ->
        Transaction.query("DROP TRIGGER fixture_pause_send ON harklight.messages", [])
        Transaction.query("DROP FUNCTION harklight.fixture_pause_send()", [])
      end)

      owner = self()

      gate =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            assert {:ok, _} = Transaction.query("SELECT pg_advisory_xact_lock(845921, 4)", [])
            send(owner, :gate_locked)

            receive do
              :commit -> {:ok, :released}
            after
              5_000 -> {:error, :test_gate_timeout}
            end
          end)
        end)

      assert_receive :gate_locked, 2_000

      lower = Task.async(fn ->
        send_request.("a2", "12345678-1234-4234-8234-123456789ac2", "Lower")
      end)

      assert_pg_lock_wait("advisory",
        "AND classid=845921 AND objid=4")

      higher = Task.async(fn ->
        send_request.("a2", "12345678-1234-4234-8234-123456789ac3", "Higher")
      end)

      assert_pg_lock_wait("transactionid", "")

      independent = Task.async(fn ->
        send_request.("unknown", "12345678-1234-4234-8234-123456789ac4", "Independent")
      end)

      assert "i1" = Task.await(independent)
      assert nil == Task.yield(lower, 0)
      assert nil == Task.yield(higher, 0)

      {reader, 200, %{"changes" => [], "rev" => ^saved}} =
        ClientAPIFeedClient.batch(reader, "", [{"last-event-id", Integer.to_string(saved)}])

      send(gate.pid, :commit)
      assert {:ok, :released} = Task.await(gate)
      assert "i2" = Task.await(lower)
      assert "i3" = Task.await(higher)

      {reader, 200, %{"changes" => changes}} =
        ClientAPIFeedClient.batch(reader, "", [{"last-event-id", Integer.to_string(saved)}])

      assert ["i2", "i3"] =
        for %{"kind" => "item", "data" => %{"item_id" => item}} <- changes, item in ["i2", "i3"], do: item

      positions = Enum.map(changes, & &1["rev"])
      assert positions == Enum.sort(Enum.uniq(positions))
      assert Enum.all?(positions, &(&1 > saved))
      Mint.HTTP.close(reader)
    end

    test "Agent feed resumes through advisories created for fresh personal sends" do
      alias AttentionServer.{ClientAPIFeedClient, JSON, TLSFixtures}

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-fresh-advisories"
      seed_postgres_message_account(certs, person, "a1", "a2")
      put_bulk_seen_preparation(person)
      port = start_postgres_message_listener(certs)
      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      headers = [{"content-type", "application/json"}]

      requests = [
        {"12345678-1234-4234-8234-123456789ad1", %{}},
        {"12345678-1234-4234-8234-123456789ad2", %{"session" => "12345678-1234-4234-8234-123456789abc"}}
      ]

      # Legacy Agents can send an untyped Seen action with their own caption.
      # Its normalized FYI uses the marker path, since its descriptor differs
      # from the canonical typed FYI acknowledgment.
      seen = AttentionServer.Message.seen_descriptor()
      [action] = seen["actions"]
      answer_ui = Map.put(seen, "actions", [Map.put(action, "label", "Noted")])

      {items, sender} =
        Enum.map_reduce(requests, sender, fn {key, session}, sender ->
          body = Map.merge(session, %{
            "sender" => "app:fixture",
            "message" => %{"title" => "Advisory fixture", "created_at" => 1, "answer_ui" => answer_ui}
          })

          {sender, 200, %{"message" => %{"item_id" => item}}} =
            postgres_json_request(sender, "POST", "/v2/agent/messages",
              [{"idempotency-key", key} | headers], JSON.encode!(body))

          {item, sender}
        end)

      {sender, 200, %{"rev" => saved}} = postgres_json_request(sender, "GET", "/v2/agent/changes")
      assert saved == 2
      Mint.HTTP.close(sender)

      # Advance only product time. Both ordinary FYIs can now bounce when a
      # released client acknowledges them, through the existing bulk route.
      previous = Application.get_env(:attention_server, :test_clock_offset_ms)
      Application.put_env(:attention_server, :test_clock_offset_ms, (previous || 0) + 8 * 86_400_000)
      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:attention_server, :test_clock_offset_ms)
        else
          Application.put_env(:attention_server, :test_clock_offset_ms, previous)
        end
      end)

      reader = ClientAPIFeedClient.connect(port, certs, "a1")
      snapshot = %{"items" => Enum.map(items, &%{"item_id" => &1, "request_revision" => 1})}
      {reader, 200, %{"results" => results}} =
        postgres_json_request(reader, "POST", "/v2/items/acknowledge", headers, JSON.encode!(snapshot))
      assert Enum.map(results, & &1["outcome"]) == ["marked", "marked"]
      Mint.HTTP.close(reader)

      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      {sender, first_rev, first} = postgres_next_advisory(sender, saved)
      {sender, second_rev, second} = postgres_next_advisory(sender, first_rev)
      assert [first, second] == items

      {sender, %{"message" => %{"item_id" => later}}} =
        postgres_message_send(sender, "12345678-1234-4234-8234-123456789ad3", "After advisories")

      {sender, 200, %{"rev" => later_rev, "changes" => [change]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes",
          [{"last-event-id", Integer.to_string(second_rev)}])
      assert later_rev == second_rev + 1
      assert %{"rev" => ^later_rev, "kind" => "message", "data" => %{"item_id" => ^later,
        "rev" => ^later_rev}} = change
      Mint.HTTP.close(sender)
    end

    defp postgres_next_advisory(sender, saved) do
      {sender, 200, %{"rev" => rev, "changes" => [message, change]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?limit=2",
          [{"last-event-id", Integer.to_string(saved)}])

      assert rev == saved + 2
      assert %{"rev" => message_rev, "kind" => "message", "data" => %{"rev" => message_rev}} = message
      assert message_rev == rev - 1
      assert %{"rev" => ^rev, "kind" => "advisory", "data" => %{"item_id" => item,
        "advisory" => %{"advisory_type" => "unseen_interval_elapsed", "decided_at_rev" => decided}}} = change

      assert decided <= rev
      {sender, rev, item}
    end

    test "PostgreSQL personal and group Progress sends snapshot the active step" do
      alias AttentionServer.{ClientAPI, ClientAPIFeedClient, JSON, TLSFixtures}
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-step-sender"
      member = "postgres-step-member"
      seed_postgres_message_account(certs, person, "a1", "a2")
      seed_postgres_message_account(certs, member, "b1", "unknown")
      group = seed_postgres_group(person, member)
      listener = start_supervised!({ClientAPI.Listener,
        repository: :postgres, deployment_mode: :self_hosted, shared_messages: true, groups: true,
        certfile: Path.join(certs, "server.pem"), keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")})
      sender = ClientAPIFeedClient.connect(ClientAPI.Listener.port(listener), certs, "a2")
      segment = %{"visit_at" => "2026-12-25T12:00:00Z", "reported_percent" => 20}
      body = %{"sender" => "app:fixture", "progress_plan" => %{"current_step" => "Import"},
        "message" => %{"title" => "Progress snapshot", "created_at" => 1, "message_type" => "progress",
          "answer_ui" => AttentionServer.Message.seen_descriptor(),
          "progress" => %{"percent" => 20, "segments" => [segment]}}}
      sender = Enum.reduce([{nil, "12345678-1234-4234-8234-123456789bb1"},
        {%{"kind" => "group", "name" => group}, "12345678-1234-4234-8234-123456789bb2"}], sender, fn {recipients, key}, conn ->
        content = if recipients, do: Map.put(body, "recipients", recipients), else: body
        headers = [{"content-type", "application/json"}, {"harklight-features", "shared_messages,groups"},
          {"idempotency-key", key}]
        {conn, 200, %{"message" => %{"item_id" => id, "message" => acknowledgment}}} =
          postgres_json_request(conn, "POST", "/v2/agent/messages", headers, JSON.encode!(content))
        assert acknowledgment["progress"]["segments"] == [segment]
        {conn, message} = if recipients do
          # Preview has no HTTP sender-summary route for shared IDs yet.
          assert {:ok, origin} = AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, "a2"))
          assert {:ok, %{"message" => %{"message" => message}}} = Transaction.snapshot(fn ->
            AttentionServer.Repository.Postgres.GroupAgent.message({person, origin}, id, true)
          end)
          {conn, message}
        else
          {conn, 200, %{"message" => %{"message" => message}}} =
            postgres_json_request(conn, "GET", "/v2/agent/messages/" <> id,
              [{"harklight-features", "shared_messages,groups"}])
          {conn, message}
        end
        assert message["progress"]["segments"] ==
          [Map.merge(segment, %{"step" => "Import", "plan_revision" => 1})]
        conn
      end)
      Mint.HTTP.close(sender)
    end

    test "a PostgreSQL group send reaches member streams and one member's answer wins" do
      alias AttentionServer.{ClientAPI, ClientAPIFeedClient, JSON, TLSFixtures}
      alias AttentionServer.Migration.SharedCountsBackfill
      alias AttentionServer.Repository.Postgres.SharedCounts

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      sender_person = "postgres-group-sender"
      member = "postgres-group-member"
      seed_postgres_message_account(certs, sender_person, "a1", "a2")
      seed_postgres_message_account(certs, member, "b1", "unknown")
      group = seed_postgres_group(sender_person, member)
      assert {:ok, :published} = SharedCountsBackfill.backfill_person(sender_person)

      listener = start_supervised!({ClientAPI.Listener,
        repository: :postgres, deployment_mode: :self_hosted, shared_messages: true, groups: true,
        certfile: Path.join(certs, "server.pem"), keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")})
      port = ClientAPI.Listener.port(listener)

      features = [{"harklight-features", "shared_messages,groups"}]
      json_headers = [{"content-type", "application/json"} | features]
      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      {sender, 200, %{"features" => %{"groups" => true, "shared_messages" => true}}} =
        postgres_json_request(sender, "GET", "/v2/me")
      {sender, 200, %{"rev" => 0, "continuation" => agent_token, "next_page" => baseline}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline", features)
      {sender, 200, %{"changes" => [], "rev" => 0}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?page=#{baseline}", features)

      {first, first_feed, _} = postgres_group_stream(port, certs, "a1", features)
      {second, second_feed, member_token} = postgres_group_stream(port, certs, "b1", features)
      body = JSON.encode!(%{
        "sender" => "app:fixture", "session" => "12345678-1234-4234-8234-123456789abc",
        "recipients" => %{"kind" => "group", "name" => group},
        "message" => %{"title" => "First group send", "created_at" => 1, "message_type" => "request",
          "answer_ui" => %{"schema" => "attention-client.actions/1",
            "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}
      })
      key = [{"idempotency-key", "12345678-1234-4234-8234-123456789ae1"} | json_headers]
      {sender, 200, %{"message" => %{"item_id" => shared_id}, "recipients" => %{"kind" => "group"}} = sent} =
        postgres_json_request(sender, "POST", "/v2/agent/messages", key, body)
      {sender, 200, ^sent} = postgres_json_request(sender, "POST", "/v2/agent/messages", key, body)

      {first, first_feed, first_item, _} = postgres_group_delivery(first, first_feed, 2, shared_id, 1)
      {second, _second_feed, second_item, saved} = postgres_group_delivery(second, second_feed, 2, shared_id, 1)
      assert first_item != second_item
      Mint.HTTP.close(second)

      # Capture a backfill before a live send, then try to publish it once the
      # send has advanced the same person's count revision.
      assert {:ok, {_old, _revisions, _buckets} = stale} =
        Transaction.snapshot(fn -> SharedCounts.capture(member) end)

      {later_ids, {sender, first, _first_feed}} =
        Enum.map_reduce(2..5, {sender, first, first_feed}, fn count, {sender, first, first_feed} ->
          key = "12345678-1234-4234-8234-12345678000#{count}"
          {sender, 200, %{"message" => %{"item_id" => later}}} =
            postgres_json_request(sender, "POST", "/v2/agent/messages",
              [{"idempotency-key", key} | json_headers], body)
          assert later != shared_id
          {first, first_feed, _, _} = postgres_group_delivery(first, first_feed, count * 2, later, count)
          if count == 2 do
            assert {:ok, :retry} = SharedCounts.publish(member, stale)
            assert {:ok, :published} = SharedCountsBackfill.backfill_person(member)
          end
          {later, {sender, first, first_feed}}
        end)
      Mint.HTTP.close(first)

      second = ClientAPIFeedClient.connect(port, certs, "b1")
      read_headers = [{"last-event-id", Integer.to_string(saved)}, {"harklight-continuation", member_token} | features]
      {second, second_feed} = ClientAPIFeedClient.open_feed(second, "?after=0", read_headers)
      {second, _feed, events} = ClientAPIFeedClient.changes_through(second, second_feed, 10)
      assert for(%{event: "item", data: %{"shared" => %{"shared_id" => id}}} <- events, do: id) == later_ids
      assert [%{id: 10, data: %{"unresolved" => 5}}] = Enum.filter(events, &(&1.event == "counts"))
      assert Enum.map(events, & &1.id) == [3, 5, 7, 9, 10]
      Mint.HTTP.close(second)

      assert {:ok, :ready} = Transaction.snapshot(fn -> SharedCounts.capture(sender_person) end)
      assert {:ok, _} = Transaction.query(
        "DELETE FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
        [SharedCounts.family(), Attributes.key(sender_person)]
      )
      assert {:ok, {nil, _revisions, _buckets} = before_answer} =
        Transaction.snapshot(fn -> SharedCounts.capture(sender_person) end)

      results =
        for {cert, item, key} <- [
              {"a1", first_item, "12345678-1234-4234-8234-123456789ae3"},
              {"b1", second_item, "12345678-1234-4234-8234-123456789ae4"}
            ] do
          Task.async(fn ->
            reader = ClientAPIFeedClient.connect(port, certs, cert)
            answer = JSON.encode!(%{"request_revision" => 1, "comment" => cert})
            {reader, status, response} = postgres_json_request(reader, "POST", "/v2/items/#{item}/answer",
              [{"idempotency-key", key} | json_headers], answer)
            Mint.HTTP.close(reader)
            {status, response}
          end)
        end
        |> Task.await_many()
        |> Enum.sort_by(&elem(&1, 0))

      assert [{200, %{"item" => %{"terminal" => %{"state" => "answered"}}}},
              {409, %{"error" => "already_answered"}}] = results

      assert {:ok, :retry} = SharedCounts.publish(sender_person, before_answer)
      assert {:ok, :published} = SharedCountsBackfill.backfill_person(sender_person)
      for person <- [sender_person, member] do
        assert {:ok, :ready} = Transaction.snapshot(fn -> SharedCounts.capture(person) end)
        assert {:ok, 4} = Transaction.snapshot(fn ->
          SharedCounts.scan(person, true, MapSet.new(["fixture"]))
        end)
      end

      second = ClientAPIFeedClient.connect(port, certs, "b1")
      {second, 200, %{"counts" => %{"unresolved" => 0}}} =
        postgres_json_request(second, "GET", "/v2/inbox", [{"harklight-features", "shared_messages"}])
      {second, 200, %{"counts" => %{"unresolved" => 4}, "rev" => 12}} =
        postgres_json_request(second, "GET", "/v2/inbox", features)
      {second, second_feed} = ClientAPIFeedClient.open_feed(second, "?after=10",
        [{"harklight-continuation", member_token} | features])
      {second, _feed, _, 12} = postgres_group_delivery(second, second_feed, 12, shared_id, 4)
      Mint.HTTP.close(second)

      agent_headers = [{"harklight-continuation", agent_token} | features]
      {sender, 200, %{"changes" => changes, "rev" => rev}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes", agent_headers)
      assert [%{"kind" => "answer", "data" => %{"item_id" => ^shared_id}}] =
        Enum.filter(changes, &(&1["kind"] == "answer"))
      assert Enum.all?(changes, fn change -> change["rev"] <= rev and
        Map.get(change["data"], "rev", change["rev"]) <= rev end)

      {sender, 200, %{"next_page" => answer_page, "rev" => ^rev}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline", features)
      {sender, 200, %{"rev" => ^rev, "changes" => [answer]}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?page=#{answer_page}", features)
      assert %{"kind" => "answer", "data" => %{"item_id" => ^shared_id}} = answer

      {:ok, base} = JSON.decode_line(body <> "\n")
      fyi = %{"title" => "Group FYI", "created_at" => 1, "message_type" => "fyi",
              "answer_ui" => AttentionServer.Message.seen_descriptor()}
      headers = [{"idempotency-key", "12345678-1234-4234-8234-123456789ae5"} | json_headers]
      {sender, 200, %{"message" => %{"item_id" => fyi_id}}} =
        postgres_json_request(sender, "POST", "/v2/agent/messages", headers,
          JSON.encode!(%{base | "message" => fyi}))

      reader = ClientAPIFeedClient.connect(port, certs, "a1")
      {reader, 200, %{"items" => inbox, "counts" => %{"unresolved" => 4}}} =
        postgres_json_request(reader, "GET", "/v2/inbox", features)
      assert %{"item_id" => fyi_item} = Enum.find(inbox, &(get_in(&1, ["shared", "shared_id"]) == fyi_id))
      snapshot = JSON.encode!(%{"items" => [%{"item_id" => fyi_item, "request_revision" => 1}]})
      {reader, 200, %{"results" => [%{"outcome" => "marked"}]}} =
        postgres_json_request(reader, "POST", "/v2/items/acknowledge", json_headers, snapshot)
      {reader, 200, %{"counts" => %{"unresolved" => 4}}} =
        postgres_json_request(reader, "GET", "/v2/inbox", features)
      Mint.HTTP.close(reader)

      for person <- [sender_person, member] do
        assert {:ok, :ready} = Transaction.snapshot(fn -> SharedCounts.capture(person) end)
        assert {:ok, 4} = Transaction.snapshot(fn ->
          SharedCounts.read(person, true, MapSet.new(["fixture"]))
        end)
      end

      {sender, 200, %{"changes" => changes}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?after=#{rev}", agent_headers)
      assert [%{"kind" => "seen", "data" => %{"item_id" => ^fyi_id}}] =
        Enum.filter(changes, &(&1["kind"] == "seen"))

      negotiated = [{"harklight-api-version", "2026-12-12"} | agent_headers]
      {sender, 200, %{"changes" => changes}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?after=#{rev}", negotiated)
      assert [%{"kind" => "acknowledged", "data" => %{"item_id" => ^fyi_id}}] =
        Enum.filter(changes, &(&1["kind"] == "acknowledged"))

      # A binary without maintained counts still advances the existing stamp.
      # The old summary must become ineligible until the next verified backfill.
      scope = {member, ""}
      assert {:ok, _} = Transaction.run([scope], fn heads ->
        Transaction.append(heads, scope, [
          %{kind: "counts", resource_id: "group-counts", session_handle: nil,
            created_at_ms: 1, first_seen_at_ms: nil}
        ])
      end)
      assert {:ok, {_old, _revisions, _buckets}} =
        Transaction.snapshot(fn -> SharedCounts.capture(member) end)
      reader = ClientAPIFeedClient.connect(port, certs, "b1")
      {reader, 200, %{"counts" => %{"unresolved" => 4}}} =
        postgres_json_request(reader, "GET", "/v2/inbox", features)
      Mint.HTTP.close(reader)
      assert {:ok, :published} = SharedCountsBackfill.backfill_person(member)
      Mint.HTTP.close(sender)
    end

    test "a PostgreSQL Agent replays personal and group answers through one shared baseline" do
      alias AttentionServer.{ClientAPI, ClientAPIFeedClient, JSON, TLSFixtures}

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "postgres-mixed-sender"
      member = "postgres-mixed-member"
      seed_postgres_message_account(certs, person, "a1", "a2")
      seed_postgres_message_account(certs, member, "b1", "unknown")
      group = seed_postgres_group(person, member)

      listener = start_supervised!({ClientAPI.Listener,
        repository: :postgres, deployment_mode: :self_hosted, shared_messages: true, groups: true,
        certfile: Path.join(certs, "server.pem"), keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")})
      port = ClientAPI.Listener.port(listener)

      features = [{"harklight-features", "shared_messages,groups"}]
      json_headers = [{"content-type", "application/json"} | features]
      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      {sender, %{"message" => %{"item_id" => personal}}} =
        postgres_message_send(sender, "12345678-1234-4234-8234-123456789af1", "Personal", nil)

      reader = ClientAPIFeedClient.connect(port, certs, "a1")
      comment = JSON.encode!(%{"request_revision" => 1, "comment" => "Personal answer"})
      {reader, 200, _} = postgres_json_request(reader, "POST", "/v2/items/#{personal}/answer",
        [{"idempotency-key", "12345678-1234-4234-8234-123456789af2"} | json_headers], comment)
      Mint.HTTP.close(reader)

      {sender, 200, %{"continuation" => token, "next_page" => page, "rev" => saved}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline", features)
      {sender, 200, %{"rev" => ^saved, "changes" => [personal_answer]} = baseline} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?page=#{page}", features)
      assert %{"kind" => "message", "rev" => ^saved, "data" => %{"item_id" => ^personal,
        "terminal" => %{"state" => "answered", "answer" => "Personal answer"}}} = personal_answer
      refute Map.has_key?(baseline, "next_page")

      body = JSON.encode!(%{
        "sender" => "app:fixture", "session" => "12345678-1234-4234-8234-123456789abc",
        "recipients" => %{"kind" => "group", "name" => group},
        "message" => %{"title" => "Group after personal", "created_at" => 1, "message_type" => "request",
          "answer_ui" => %{"schema" => "attention-client.actions/1",
            "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}
      })
      {sender, 200, %{"message" => %{"item_id" => shared}}} =
        postgres_json_request(sender, "POST", "/v2/agent/messages",
          [{"idempotency-key", "12345678-1234-4234-8234-123456789af3"} | json_headers], body)
      headers = [{"harklight-continuation", token} | features]
      {sender, 200, %{"rev" => group_position, "changes" => [group_message]}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes?after=#{saved}", headers)
      assert %{"kind" => "message", "rev" => ^group_position, "data" => %{"item_id" => ^shared}} =
        group_message
      assert group_position > saved
      Mint.HTTP.close(sender)

      reader = ClientAPIFeedClient.connect(port, certs, "b1")
      {reader, 200, %{"items" => [%{"item_id" => item, "shared" => %{"shared_id" => ^shared}}]}} =
        postgres_json_request(reader, "GET", "/v2/inbox", features)
      {reader, 200, _} = postgres_json_request(reader, "POST", "/v2/items/#{item}/answer",
        [{"idempotency-key", "12345678-1234-4234-8234-123456789af4"} | json_headers],
        JSON.encode!(%{"request_revision" => 1, "comment" => "Group answer"}))
      Mint.HTTP.close(reader)

      sender = ClientAPIFeedClient.connect(port, certs, "a2")
      headers = [{"last-event-id", Integer.to_string(group_position)} | headers]
      {sender, 200, %{"rev" => head, "changes" => changes}} =
        postgres_json_request(sender, "GET", "/v2/agent/changes", headers)
      assert [%{"kind" => "answer", "data" => %{"item_id" => ^shared}}] =
        Enum.filter(changes, &(&1["kind"] == "answer"))
      assert Enum.all?(changes, &(&1["rev"] > group_position and &1["rev"] <= head))

      {sender, 200, %{"rev" => ^head, "next_page" => first}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline", features)
      {sender, 200, %{"rev" => ^head, "changes" => [^personal_answer], "next_page" => second}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?page=#{first}&limit=1", features)
      {sender, 200, %{"rev" => ^head, "changes" => [answer]} = last} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?page=#{second}&limit=1", features)
      assert %{"kind" => "answer", "data" => %{"item_id" => ^shared}} = answer
      refute Map.has_key?(last, "next_page")

      session = "session=12345678-1234-4234-8234-123456789abc"
      {sender, 200, %{"rev" => ^head, "next_page" => page}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?#{session}", features)
      {sender, 200, %{"rev" => ^head, "changes" => [^answer]}} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline?#{session}&page=#{page}", features)

      # Imported chat remains outside this baseline, even with a supported answer.
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.stream_resource_revisions (person_id, origin_key, resource_kind, resource_id, revision)
        SELECT person_id, origin_key, 'entry', 'entry:1', head
        FROM harklight.stream_heads WHERE person_id=$1 AND origin_key<>''
        """, [person])
      {sender, 503, %{"error" => "storage_unavailable"} = failure} =
        postgres_json_request(sender, "GET", "/v2/agent/delivery-baseline", features)
      refute Map.has_key?(failure, "continuation")
      Mint.HTTP.close(sender)
    end

    defp seed_postgres_group(sender, member) do
      group_id = "group-#{sender}"
      name = "Fixture group for #{sender}"
      assert {:ok, %{rows: [[org]]}} = Transaction.query("SELECT instance_id FROM harklight.server_identity", [])
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.organizations (id) VALUES ($1) ON CONFLICT DO NOTHING", [org])
      for person <- [sender, member] do
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.organization_members VALUES ($1,$2)", [org, person])
        put_certificate_fact("shared_read_access", person, true)
      end
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.groups (id,organization_id,manager_id,name)
        VALUES ($1,$2,$3,$4)
        """, [group_id, org, sender, name])
      for person <- [sender, member] do
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.group_members (group_id,person_id) VALUES ($1,$2)", [group_id, person])
      end
      name
    end

    defp postgres_group_stream(port, certs, name, features) do
      alias AttentionServer.ClientAPIFeedClient
      reader = ClientAPIFeedClient.connect(port, certs, name)
      {reader, 200, %{"rev" => rev, "continuation" => token}} =
        postgres_json_request(reader, "GET", "/v2/inbox", features)
      {reader, feed} = ClientAPIFeedClient.open_feed(reader, "?after=#{rev}",
        [{"harklight-continuation", token} | features])
      {reader, %{status: 200} = feed} = ClientAPIFeedClient.await_open(reader, feed)
      {reader, feed, token}
    end

    defp postgres_group_delivery(reader, feed, through, id, count) do
      {reader, feed, events} = AttentionServer.ClientAPIFeedClient.changes_through(reader, feed, through)
      assert [%{event: "item", data: %{"item_id" => item, "shared" => %{"shared_id" => ^id}}}] =
        Enum.filter(events, &(&1.event == "item"))
      assert [%{event: "counts", data: %{"unresolved" => ^count}}] = Enum.filter(events, &(&1.event == "counts"))
      {reader, feed, item, List.last(events).id}
    end

    defp assert_pg_lock_wait(kind, predicate, attempts \\ 100)

    defp assert_pg_lock_wait(kind, _predicate, 0), do: flunk("no PostgreSQL #{kind} lock wait")

    defp assert_pg_lock_wait(kind, predicate, attempts) do
      sql = "SELECT EXISTS(SELECT 1 FROM pg_locks WHERE locktype = $1 AND NOT granted #{predicate})"

      case Transaction.query(sql, [kind]) do
        {:ok, %{rows: [[true]]}} -> :ok
        {:ok, %{rows: [[false]]}} ->
          Process.sleep(10)
          assert_pg_lock_wait(kind, predicate, attempts - 1)
      end
    end

    defp seed_postgres_message_account(certs, person, reader_name, agent_name) do
      alias AttentionServer.{DeviceIdentity, TLSFixtures}
      alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks}

      assert {:ok, key} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, reader_name))
      assert {:ok, agent} = DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(certs, agent_name))
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      for device <- [key, agent] do
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.principals (key,person_id,kind,revision) VALUES ($1,$2,'device',1)",
                   [device, person]
                 )
      end

      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.sender_grants (principal_key,pattern) VALUES ($1,'app:fixture')", [agent]
      )

      for {family, address, body} <- [
            {"client_rank_state", person, true},
            {InboxRanks.state_family(), person, true},
            {InboxCounts.family(), person, 0},
            {"device_subscription_heads", {person, key}, 1},
            {"device_subscription_senders", {person, key, 1, "app:fixture"}, true}
          ] do
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
                   [family, Attributes.key(address), Attributes.encode(body)]
                 )
      end
    end

    defp start_postgres_message_listener(certs) do
      alias AttentionServer.ClientAPI

      listener =
        start_supervised!(
          {ClientAPI.Listener,
           repository: :postgres,
           deployment_mode: :self_hosted,
           certfile: Path.join(certs, "server.pem"),
           keyfile: Path.join(certs, "server.key"),
           cacertfile: Path.join(certs, "ca.pem")}
        )

      ClientAPI.Listener.port(listener)
    end

    defp postgres_message_send(sender, key, title, session \\ "12345678-1234-4234-8234-123456789abc") do
      alias AttentionServer.{ClientAPIFeedClient, JSON}

      payload = %{
        "sender" => "app:fixture",
        "message" => %{"title" => title, "created_at" => 1, "message_type" => "request",
          "answer_ui" => %{"schema" => "attention-client.actions/1",
            "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}
      }
      body = JSON.encode!(if session, do: Map.put(payload, "session", session), else: payload)
      assert {:ok, sender, ref} =
               Mint.HTTP.request(sender, "POST", "/v2/agent/messages",
                 [{"content-type", "application/json"}, {"idempotency-key", key}], body)
      {sender, response} = ClientAPIFeedClient.collect(sender, ref)
      assert {:ok, payload} = JSON.decode_line(response.body <> "\n")
      assert response.status == 200, inspect(payload)
      {sender, payload}
    end

    defp postgres_json_request(conn, method, path, headers \\ [], body \\ nil) do
      assert {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
      {conn, response} = AttentionServer.ClientAPIFeedClient.collect(conn, ref)
      assert {:ok, payload} = AttentionServer.JSON.decode_line(response.body <> "\n")
      {conn, response.status, payload}
    end

    defp postgres_device_request(socket, request) do
      assert :ok = :ssl.setopts(socket, packet: :http_bin)
      assert :ok = :ssl.send(socket, request)
      assert {:ok, {:http_response, {1, 1}, status, _}} = :ssl.recv(socket, 0, 3_000)
      headers = postgres_device_headers(socket, %{})
      retained = Map.take(headers, ["connection"])
      assert :ok = :ssl.setopts(socket, packet: :raw)
      assert {:ok, body} = :ssl.recv(socket, String.to_integer(headers["content-length"]), 3_000)
      {status, retained, body}
    end

    defp postgres_device_headers(socket, headers) do
      case :ssl.recv(socket, 0, 3_000) do
        {:ok, {:http_header, _, name, _, value}} ->
          postgres_device_headers(socket, Map.put(headers, String.downcase(to_string(name)), value))

        {:ok, :http_eoh} ->
          headers
      end
    end

    defp connect_postgres_device(port, certs) do
      :ssl.connect(
        {127, 0, 0, 1},
        port,
        [
          versions: [:"tlsv1.3"],
          verify: :verify_peer,
          cacertfile: Path.join(certs, "ca.pem") |> String.to_charlist(),
          certfile: Path.join(certs, "postgres-device.pem") |> String.to_charlist(),
          keyfile: Path.join(certs, "postgres-device.key") |> String.to_charlist(),
          server_name_indication: ~c"relay.test",
          active: false,
          mode: :binary
        ],
        3_000
      )
    end

    test "shared bulk Seen commits the FORMAT32 event, recipient state, and scoped stream changes" do
      alias AttentionServer.{ChangeLog, Engine, SharedMessages}
      alias AttentionServer.Repository.Postgres.{SharedSeen, Streams}

      person = "shared-seen-recipient"
      sender = "shared-seen-sender"
      origin = "synthetic-shared-seen-origin"
      org = "synthetic-shared-seen-organization"
      id = "shared_synthetic-bulk-seen"
      item = "shared_synthetic-bulk-seen-recipient"
      at = 500
      revision = 2
      record = %{
        id: id, sender_person: sender, sender_key: origin, sender_id: "app:synthetic",
        organization_id: org, revision: revision, message: %{"message_type" => "fyi"}
      }
      recipient = %{item_id: item, seen_revision: nil}
      assert {:ok, expected, event_id} = SharedMessages.seen(Engine.new(), record, person, recipient, revision, at)
      expected_recipient = expected.shared_recipients[{id, person}]
      expected_event = expected.shared_seen[event_id]

      for id <- [person, sender] do
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [id])
      end

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.organizations (id) VALUES ($1)", [org])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.organization_members VALUES ($1, $2)", [org, person])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id, kind, revision, accepted_at_ms, attributes)
        VALUES ($1, $2, $3, 'app:synthetic', $1, 'shared', $4, 1, $5)
        """, [id, sender, origin, revision, Attributes.encode(record)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, NULL, $4)",
        [id, person, item, Attributes.encode(recipient)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, NULL, $4)",
        [id, sender, item, Attributes.encode(Map.put(recipient, :frozen, %{revision: revision}))])
      put_certificate_fact("shared_read_access", person, true)
      put_certificate_fact("shared_read_access", sender, true)
      flags = %{shared_messages: true, groups: true}
      support = %{shared?: true, groups?: false}
      assert {:ok, %{rows: [[initial_person, initial_agent]]}} = Transaction.query("""
        SELECT coalesce((SELECT head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=''),1),
               coalesce((SELECT head FROM harklight.stream_heads WHERE person_id=$2 AND origin_key=$3),1)
        """, [person, sender, origin])

      assert {:ok, :ineligible} = Transaction.run([], fn _ -> SharedSeen.mark(sender, item, revision, support, flags, at) end)
      assert {:ok, :stale} = Transaction.run([], fn _ -> SharedSeen.mark(person, item, 1, support, flags, at) end)
      assert {:ok, :marked} = Transaction.run([], fn _ -> SharedSeen.mark(person, item, revision, support, flags, at) end)
      assert {:ok, :already_acknowledged} = Transaction.run([], fn _ -> SharedSeen.mark(person, item, revision, support, flags, at + 1) end)

      assert {:ok, %{rows: [[^revision, actual]]}} = Transaction.query(
        "SELECT seen_revision, attributes FROM harklight.message_recipients WHERE message_id=$1 AND person_id=$2",
        [id, person])
      assert {:ok, ^expected_recipient} = Attributes.decode(actual)
      assert {:ok, %{rows: [[actual]]}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='shared_seen' AND address=$1",
        [Attributes.key({:row, :shared_seen, event_id})])
      assert {:ok, ^expected_event} = Attributes.decode(actual)

      item_resource = ChangeLog.shared_item_resource(id)
      assert {:ok, [%{kind: "item", resource_id: ^item_resource},
                    %{kind: "counts", resource_id: "shared-counts"}], false, person_head} =
               Streams.person_page(person, initial_person, 20)
      assert person_head == initial_person + 2
      seen_resource = "shared-seen:" <> event_id
      assert {:ok, [%{kind: "shared_seen", resource_id: ^seen_resource}], false, agent_head} =
               Streams.agent_page({sender, origin}, initial_agent, 20, nil, true)
      assert agent_head == initial_agent + 1
    end

    test "ordinary bulk Seen refuses Progress and marks a legacy FYI's substantive revision" do
      alias AttentionServer.{BounceDecision, ChangeLog, Engine, JSON, Message}
      alias AttentionServer.ClientAPI.BulkSeen
      alias AttentionServer.Repository.Postgres.{OrdinarySeen, Streams}

      person = "ordinary-bulk-seen-recipient"
      item = "i1"
      id = "ordinary-bulk-seen"
      origin = "ordinary-bulk-seen-origin"
      device = "ordinary-bulk-seen-device"
      actor = %{kind: :device, person: person, key: device}
      op = "1b56657d-418c-406b-a32b-e33ac9f026f8"
      sender = "app:synthetic"
      key = {person, sender, id}
      at = 500
      message = %{}
      record = %{message: message, revision: 2, terminal: nil, origin: origin, accepted_at: 1}
      assert BulkSeen.operation(record) == :seen
      state = %{current_substantive_revision: 1, raw_to_substantive: %{1 => 1, 2 => 1},
                revisions: %{1 => %{qualified: false, accepted_at_ms: 1,
                  selection: %{"decision" => "pending", "due_at_ms" => at}}}}
      route = {person, origin, nil}
      waiting_item = {key, 1}
      sibling_item = {{person, sender, "another-item"}, 1}
      waiting = MapSet.new([waiting_item, sibling_item])
      engine = %Engine{messages: %{key => record}, bounce_revisions: %{key => state},
                       bounce_waiting_routes: %{route => waiting}}
      assert {:ok, opened, 1} = BounceDecision.open_at(engine, key, record, 2, at)
      expected_times = opened.messages[key]["bounce_opened_at"]
      expected_state = opened.bounce_revisions[key]
      expected_waiting = MapSet.new([sibling_item])
      assert get_in(expected_state, [:revisions, 1, :selection, "reason"]) == "not_qualified"
      assert opened.bounce_waiting_routes[route] == expected_waiting
      opened_key = {person, sender, id, 1}
      assert MapSet.member?(opened.opened_revisions, opened_key)

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
        [origin, person])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms, attributes)
        VALUES ($1, $2, $3, $4, $1, 2, 1, $5)
        """, [id, person, origin, sender, Attributes.encode(%{})])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_revisions VALUES ($1, 2, 1, $2)", [id, Attributes.encode(message)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, NULL, $4)",
        [id, person, item, Attributes.encode(%{visible: true, substantive_revision: 1})])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', 4)", [person])

      run = fn revision, now ->
        Transaction.run([], fn _ -> OrdinarySeen.mark(person, item, revision, actor, op, now) end)
      end
      put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, key}, state)
      put_certificate_fact("bounce_waiting_routes", {:row, :bounce_waiting_routes, route}, waiting)
      put_certificate_fact("ordinary_entry_view_state", {person, item}, true)
      receipt_key = Attributes.key({:row, :receipts, {person, device, op}})
      for type <- ["fyi", "progress"], percent <- [50, 100] do
        progress = %{"message_type" => type, "answer_ui" => Message.seen_descriptor(),
                     "progress" => %{"percent" => percent}}
        assert {:ok, _} = Transaction.query(
          "UPDATE harklight.message_revisions SET body = $2 WHERE message_id = $1",
          [id, Attributes.encode(progress)])
        assert :ineligible = BulkSeen.eligible(%{record | message: progress}, 2)
        assert {:ok, :ineligible} =
          Transaction.run([], fn _ -> OrdinarySeen.apply(actor, item, 2, op, at) end)
      end
      assert {:ok, _} = Transaction.query(
        "UPDATE harklight.message_revisions SET body = $2 WHERE message_id = $1",
        [id, Attributes.encode(message)])
      assert {:ok, :stale} = run.(1, at)
      qualifying = put_in(state.revisions[1].qualified, true)
      deferred_record = put_in(record.message, %{"message_type" => "fyi"})
      deferred_engine = %{
        engine | messages: %{key => deferred_record}, bounce_revisions: %{key => qualifying}
      }
      assert {:ok, deferred, 1} =
        BounceDecision.open_at(deferred_engine, key, deferred_record, 2, at)
      assert BounceDecision.pending_selection?(deferred.bounce_revisions[key])
      assert {:error, :deferred_fixture} =
        Transaction.run([], fn _ ->
          put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, key}, qualifying)
          assert {:ok, _} = Transaction.query(
            "UPDATE harklight.message_revisions SET body = $2 WHERE message_id = $1",
            [id, Attributes.encode(deferred_record.message)])
          assert {:ok, :marked} = OrdinarySeen.mark(person, item, 2, actor, op, at)
          for {family, scope, value} <- [
                {:bounce_revisions, key, deferred.bounce_revisions[key]},
                {:bounce_waiting_routes, route, expected_waiting}
              ] do
            assert {:ok, %{rows: [[body]]}} = Transaction.query(
              "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
              [Atom.to_string(family), Attributes.key({:row, family, scope})])
            assert {:ok, ^value} = Attributes.decode(body)
          end
          assert {:ok, [%{kind: "message"}], false, 1} = Streams.agent_page({person, origin}, 0, 20, nil, true)
          {:error, :deferred_fixture}
        end)
      assert {:ok, [], false, 4} = Streams.person_page(person, 4, 20)
      assert {:ok, %{rows: []}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1",
        [receipt_key])
      assert {:error, :rollback_fixture} =
        Transaction.run([], fn _ ->
          assert {:ok, :marked} = OrdinarySeen.mark(person, item, 2, actor, op, at)
          {:error, :rollback_fixture}
        end)

      assert {:ok, %{rows: [[nil]]}} = Transaction.query(
        "SELECT seen_revision FROM harklight.message_recipients WHERE message_id = $1 AND person_id = $2",
        [id, person])
      assert {:ok, [], false, 4} = Streams.person_page(person, 4, 20)
      assert {:ok, [], false, 0} = Streams.agent_page({person, origin}, 0, 20, nil, true)

      assert {:ok, :marked} = run.(2, at)
      assert {:ok, :already_acknowledged} = run.(2, at + 1)

      assert {:ok, %{rows: [[nil, attrs, 1]]}} = Transaction.query("""
        SELECT message.terminal, message.attributes, recipient.seen_revision
        FROM harklight.messages AS message JOIN harklight.message_recipients AS recipient
          ON message.id = recipient.message_id
        WHERE message.id = $1 AND recipient.person_id = $2
        """, [id, person])
      assert {:ok, %{"bounce_opened_at" => ^expected_times}} = Attributes.decode(attrs)
      assert {:ok, %{rows: [[body]]}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='opened_revisions' AND address=$1",
        [Attributes.key({:member, :opened_revisions, opened_key})])
      assert {:ok, true} = Attributes.decode(body)
      for {family, scope, value} <- [
            {:bounce_revisions, key, expected_state},
            {:bounce_waiting_routes, route, expected_waiting}
          ] do
        assert {:ok, %{rows: [[body]]}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
          [Atom.to_string(family), Attributes.key({:row, family, scope})])
        assert {:ok, ^value} = Attributes.decode(body)
      end

      assert {:ok, %{rows: [[receipt]]}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1",
        [receipt_key])
      assert {:ok, %{semantic: semantic, reply: reply}} = Attributes.decode(receipt)
      assert {:ok, %{"type" => "message_open", "sender_id" => ^sender,
                     "message_id" => ^id, "request_revision" => 2}} =
        JSON.decode_line(semantic <> "\n")
      assert reply == %{"opened" => true, "op_id" => op, "sender_id" => sender,
                        "message_id" => id, "request_revision" => 2}
      resource = ChangeLog.item_resource(key)
      assert {:ok, [%{kind: "item", resource_id: ^resource, rev: 5}], false, 5} =
               Streams.person_page(person, 4, 20)
      assert {:ok, [%{kind: "message", resource_id: ^resource, rev: 1}], false, 1} =
               Streams.agent_page({person, origin}, 0, 20, nil, true)
    end

    test "ordinary Seen writers take stream locks in ascending account and origin tuple order across connections" do
      alias AttentionServer.{ChangeLog, Engine, JSON, Message, Placement}
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{
        AgentMessage, BulkSeen, InboxCounts, InboxRanks, LegacyAdvisories, OrdinarySeen, Streams
      }

      person = "seen-advisory-lock-order"
      origin = person <> "-origin"
      device = person <> "-device"
      sender = "app:synthetic"
      handle = "75f55f81-f2cf-4745-ae07-1417c9c591da"
      scope = {person, origin}
      session = {person, origin, handle}
      marker = person <> "-marker"
      answer = person <> "-answer"
      marker_key = {person, sender, marker}
      answer_key = {person, sender, answer}
      marker_op = "75f55f81-f2cf-4745-ae07-1417c9c591d1"
      answer_op = "75f55f81-f2cf-4745-ae07-1417c9c591d2"
      accepted = 1_794_900_000_000
      at = accepted + 86_400_000
      actor = %{kind: :device, person: person, key: device}
      item_advisory_id = "75f55f81-f2cf-4745-ae07-1417c9c591d3"
      notice = %{
        "advisory_id" => item_advisory_id,
        "advisory_type" => "soft_bounce",
        "delivered" => true,
        "request_revision" => 2,
        "decided_at_rev" => 5
      }
      retained_id = "ce58e07f-a971-4277-9651-bbacdb850361"
      retained = Map.merge(notice, %{
        "kind" => "advisory", "session_handle" => handle, "advisory_seq" => 1,
        "sender_id" => sender, "message_id" => answer, "advisory_id" => retained_id
      })

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.principals (key, person_id, kind, revision)
        VALUES ($1,$2,'device',1), ($3,$2,'device',1)
        """, [origin, person, device])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.sender_grants VALUES ($1,$2)", [device, sender])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.origin_sessions VALUES ($1,$2,$3,$4)",
        [person, origin, handle, Attributes.encode(%{gone: false,
          support: %{"advisory_v1" => true, "unsupported_reason" => nil}})])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.allocation_highs VALUES
          ($1,'','','accepted',2), ($1,$2,'','origin_feed',1), ($1,$2,$3,'advisory_feed',1)
        """, [person, origin, handle])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.advisory_feed_entries VALUES ($1,$2,$3,1,$4)",
        [person, origin, handle, Attributes.encode(retained)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.advisory_feed_receipts VALUES ($1,$2,$3,$4)",
        [person, origin, handle, retained_id])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.origin_feed_entries VALUES ($1,$2,$3,1,$4)",
        [person, origin, handle, Attributes.encode(%{"kind" => "revision", "author" => "origin",
          "session_handle" => handle, "sender_id" => sender, "message_id" => marker})])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.stream_heads (person_id, origin_key, head, seed_revision)
        VALUES ($1,'',4,4), ($1,$2,5,5)
        """, [person, origin])
      put_certificate_fact("advisory_feeds", {:advisory, session, :high}, 1)

      records =
        Map.new([{marker, 1, %{"message_type" => "fyi"}, %{}},
                 {answer, 2, %{"message_type" => "fyi", "answer_ui" => Message.seen_descriptor(), "mementos" => ["topline:pg", "", "topline:pg"]},
                  %{"item_advisories" => %{notice["advisory_id"] => notice}}}],
          fn {id, seq, message, attrs} ->
            assert {:ok, _} = Transaction.query("""
              INSERT INTO harklight.messages (id,person_id,origin_key,sender_id,message_id,
                revision,accepted_at_ms,accepted_position,attributes,session_handle)
              VALUES ($1,$2,$3,$4,$1,2,$5,$6,$7,$8)
              """, [id, person, origin, sender, accepted, seq, Attributes.encode(attrs), handle])
            assert {:ok, _} = Transaction.query("""
              INSERT INTO harklight.message_revisions VALUES ($1,1,$2,$3), ($1,2,$2,$3)
              """, [id, accepted, Attributes.encode(message)])
            assert {:ok, _} = Transaction.query(
              "INSERT INTO harklight.message_recipients VALUES ($1,$2,$3,NULL,$4)",
              [id, person, "i#{seq}", Attributes.encode(%{visible: true, substantive_revision: 2})])

            record = %{accepted_seq: seq, message: message, revision: 2, terminal: nil,
              origin: origin, session_handle: handle}
            {{person, sender, id}, Map.merge(record, attrs)}
          end)

      state = %{current_substantive_revision: 2, raw_to_substantive: %{1 => 1, 2 => 2},
        revisions: %{1 => %{qualified: false, accepted_at_ms: accepted, selection: nil},
          2 => %{qualified: true, accepted_at_ms: accepted, selection: %{
            "decision" => "pending", "due_at_ms" => at,
            "level_name" => "normal", "bounce_after_days" => 1}}}}
      put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, marker_key}, state)
      put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, answer_key},
        put_in(state.revisions[2].selection, nil))
      put_certificate_fact("ordinary_entry_view_state", {person, "i1"}, true)
      put_certificate_fact("ordinary_entry_view_state", {person, "i2"}, true)
      put_certificate_fact("ordinary_revision_files", {person, "i2", 2}, [])
      put_certificate_fact(InboxCounts.family(), person, 2)
      put_certificate_fact("client_rank_state", person, [person])
      put_certificate_fact(InboxRanks.state_family(), person, true)

      engine = %Engine{messages: records}
      {items, replies} = Placement.ranking_projection(engine, person)
      view = Placement.baseline_view(items)
      {shown, _} = Placement.client_view(engine, person, view, view.entries, replies)
      for {item, rank} <- Resources.ranks(engine, person, shown) do
        row = [person, item, rank["key"], JSON.encode!(rank)]
        put_certificate_fact("client_ranks", {person, item}, row)
        put_certificate_fact("client_rank_keys", {person, item}, [person, item, rank["key"]])
        assert {:ok, {family, address, body}} = InboxRanks.ordered_fact(row)
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.compatibility_facts VALUES ($1,$2,$3)", [family, address, body])
      end

      assert {:ok, %{"message" => %{"advisories" => notices}}} =
        Transaction.snapshot(fn -> AgentMessage.read(scope, "i2", :self_hosted) end)
      assert {:ok, %{"message" => %{"message" => %{"mementos" => ["topline:pg", "", "topline:pg"]}}}} =
        Transaction.snapshot(fn -> AgentMessage.read(scope, "i2", :self_hosted) end)
      assert [^retained_id, ^item_advisory_id] = Enum.map(notices, & &1["advisory_id"])
      assert Enum.all?(notices, &match?(%{"moot" => false, "delivered" => true}, &1))
      put_bulk_seen_preparation(person)
      assert AttentionServer.Migration.PrepareBulkSeen.available?(person)

      # Incomplete session coverage keeps the existing refusal, before any writes.
      assert {:error, :coverage_fixture} = Transaction.run([], fn _ ->
        assert {:ok, _} = Transaction.query("""
          UPDATE harklight.allocation_highs SET high=2
          WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'
          """, [person, origin, handle])
        assert {:error, :advisory_projection_unavailable} =
          OrdinarySeen.answer(person, "i2", 2, Map.put(actor, :id, device), answer_op, at)
        {:error, :coverage_fixture}
      end)

      parent = self()
      release = make_ref()
      mark_task = Task.async(fn ->
        Transaction.run([], fn _ ->
          assert {:ok, %{rows: [[pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
          assert {:ok, :marked} = OrdinarySeen.mark(person, "i1", 2, actor, marker_op, at)
          send(parent, {:marker_appended, pid})
          receive do
            ^release -> {:ok, :marked}
          after
            4_000 -> {:error, :marker_release_timeout}
          end
        end)
      end)
      assert_receive {:marker_appended, marker_pid}, 2_000
      answer_task = Task.async(fn ->
        Repo.checkout(fn ->
          assert {:ok, %{rows: [[pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
          send(parent, {:answer_connection, pid})
          BulkSeen.run_row(actor, {:certificate, :self_hosted}, "i2", 2, %{}, %{}, answer_op, at)
        end)
      end)

      try do
        assert_receive {:answer_connection, answer_pid}, 2_000
        refute answer_pid == marker_pid
        await_lock_wait("harklight.stream_heads", 100)
        assert {:ok, %{rows: [[true, false]]}} = Transaction.query("""
          SELECT $2 = ANY(pg_blocking_pids($1)),
                 EXISTS (SELECT 1 FROM pg_locks WHERE pid=$1 AND relation IN
                   ('harklight.advisory_feed_entries'::regclass, 'harklight.allocation_highs'::regclass)
                   AND (locktype = 'tuple' OR mode IN ('RowExclusiveLock', 'ShareUpdateExclusiveLock',
                     'ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock')))
          """, [answer_pid, marker_pid])
      after
        send(mark_task.pid, release)
      end

      assert {:ok, :marked} = Task.await(mark_task)
      assert :marked = Task.await(answer_task)
      assert {:ok, %{"unresolved" => 0}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
      assert {:ok, {[{"i2", _}], false}} =
        Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
      moot_notices = Enum.map(notices, &Map.put(&1, "moot", true))
      assert {:ok, %{"message" => %{"terminal" => %{"state" => "answered"}, "advisories" => ^moot_notices}}} =
        Transaction.snapshot(fn -> AgentMessage.read(scope, "i2", :self_hosted) end)
      assert {:ok, %{advisory_feeds: %{^session => %{high: 2, entries: %{2 => legacy}}}}} =
        Transaction.snapshot(fn -> LegacyAdvisories.facts(session, marker_key) end)
      assert legacy["message_id"] == marker
      assert legacy["decided_at_rev"] == 5
      assert {:ok, locator_address, _} =
        AttentionServer.Repository.Postgres.LegacyAdvisoryEntry.locator(session, 2, legacy)
      assert {:ok, %{rows: [[coverage, locator]]}} =
        Transaction.query("""
        SELECT coverage.body, locator.body FROM harklight.compatibility_facts AS coverage
        CROSS JOIN harklight.compatibility_facts AS locator
        WHERE coverage.family='runtime_legacy_advisory_coverage' AND coverage.address=$1
          AND locator.family='runtime_legacy_advisory_positions' AND locator.address=$2
        """, [Attributes.key(session), locator_address])
      assert {:ok, {0, 2}} = Attributes.decode(coverage)
      assert {:ok, {^session, ^sender, ^marker, 2}} = Attributes.decode(locator)
      assert {:ok, [%{kind: "message"}, %{kind: "advisory"}, %{kind: "message", resource_id: resource} | updates], false, 10} =
        Streams.agent_page(scope, 5, 10, handle, false)
      assert resource == ChangeLog.item_resource(answer_key)
      assert Enum.map(updates, &{&1.kind, &1.resource_id}) |> Enum.sort() ==
               [{"advisory", "advisory:" <> retained_id},
                {"advisory", "item-advisory:" <> item_advisory_id <> ":" <> resource}]
    end

    test "an unindexed large advisory session refuses rows beyond its declared high" do
      alias AttentionServer.Repository.Postgres.{LegacyAdvisories, LegacyAdvisoryIndex}

      person = "legacy-advisory-high-fixture"
      origin = person <> "-origin"
      handle = "2cc72429-6960-46ac-8dd7-79666adaad49"
      sender = "app:synthetic"
      scope = {person, origin, handle}
      target = {person, sender, "target"}
      entries = for position <- 1..259 do
        %{"kind" => "advisory", "session_handle" => handle, "advisory_seq" => position,
          "advisory_id" => "notice-#{position}", "sender_id" => sender,
          "message_id" => if(position == 258, do: "target", else: "other"),
          "request_revision" => 1}
      end
      entry = Enum.at(entries, 257)

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.principals (key,person_id,kind,revision) VALUES ($1,$2,'device',1)", [origin, person])
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.allocation_highs VALUES ($1,$2,$3,'advisory_feed',257)", Tuple.to_list(scope))
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.advisory_feed_entries
        SELECT $1,$2,$3,ordinality,body FROM unnest($4::jsonb[]) WITH ORDINALITY AS entries(body, ordinality)
        """, Tuple.to_list(scope) ++ [Enum.map(Enum.take(entries, 258), &Attributes.encode/1)])

      read = fn -> Transaction.snapshot(fn -> LegacyAdvisories.facts(scope, target) end) end
      assert {:error, :advisory_positions_unavailable} = read.()

      assert {:ok, _} = Transaction.query("""
        UPDATE harklight.allocation_highs SET high=258
        WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'
        """, Tuple.to_list(scope))
      assert {:ok, %{advisory_feeds: %{^scope => %{high: 258, entries: %{258 => ^entry}}}}} = read.()

      assert {:error, :advisory_positions_unavailable} = Transaction.run([{person, ""}, {person, origin}], fn _ ->
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.advisory_feed_entries VALUES ($1,$2,$3,259,$4)",
          Tuple.to_list(scope) ++ [Attributes.encode(List.last(entries))])
        LegacyAdvisoryIndex.append(scope, 257, entry)
      end)
      assert {:ok, %{advisory_feeds: %{^scope => %{high: 258, entries: %{258 => ^entry}}}}} = read.()
    end

    test "due ordinary Seen preserves soft-bounce visibility and atomically removes a full bounce" do
      alias AttentionServer.{AgentChangeLog, BounceDecision, ChangeLog, Engine, JSON, Placement}
      alias AttentionServer.AgentAPI.Advisories
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{AgentMessage, InboxCounts, InboxRanks, Items, OrdinarySeen, Streams}

      op = "654bc9d5-d5f6-4429-b8b5-a3196aefbb33"
      message = %{"message_type" => "fyi"}

      for {label, earlier_open?, legacy?} <- [{"soft", true, false}, {"full", false, false}, {"legacy", false, true}] do
        accepted = if legacy?, do: 1_794_900_000_000, else: 1_795_000_000_000
        at = accepted + 86_400_000
        person = "seen-deadline-#{label}"
        origin = "seen-deadline-origin-#{label}"
        device = "seen-deadline-device-#{label}"
        id = "seen-deadline-item-#{label}"
        sender = "app:synthetic"
        key = {person, sender, id}
        item = "i1"
        handle = if legacy?, do: "4f9966fa-a087-4ff7-9f0b-0adbd8bddacf"
        route = {person, origin, handle}
        support = %{"advisory_v1" => true, "unsupported_reason" => nil}
        session = %{gone: false, support: support}
        origin_revision = %{"kind" => "revision", "author" => "origin", "session_handle" => handle,
                            "sender_id" => sender, "message_id" => id}
        actor = %{kind: :device, person: person, key: device}
        record = %{message: message, origin: origin, session_handle: handle, revision: 2, terminal: nil,
                   accepted_seq: 1, accepted_at: accepted}
        state = %{current_substantive_revision: 2, raw_to_substantive: %{1 => 1, 2 => 2},
          revisions: %{
            1 => %{qualified: false, accepted_at_ms: accepted, selection: nil},
            2 => %{qualified: true, accepted_at_ms: accepted,
                   selection: %{"decision" => "pending", "due_at_ms" => at,
                                "level_name" => "normal", "bounce_after_days" => 1}}
          }}
        prior_open = Tuple.append(key, 1)
        opened = if earlier_open?, do: MapSet.new([prior_open]), else: MapSet.new()
        engine = %Engine{
          messages: %{key => record}, bounce_revisions: %{key => state}, opened_revisions: opened,
          persons: %{person => 1}, events: %{{person, 1} => %{key: key}}
        }
        engine =
          if legacy? do
            %{engine | devices: %{origin => %{person: person, revoked: false}},
              origin_sessions: %{route => session},
              origin_feeds: %{{person, origin} => %{high: 7, entries: %{7 => origin_revision}, delivery_acks: %{}}},
              advisory_feeds: %{route => %{high: 3, entries: %{}, receipts: MapSet.new()}}}
          else
            engine
          end
          |> Engine.rebuild_route_b_index()
          |> BounceDecision.rebuild_indexes()
        assert {:ok, decision, 2} = BounceDecision.open_at(engine, key, record, 2, at)
        decided = decision.messages[key]
        expected_notice =
          if legacy?, do: decision.advisory_feeds[route].entries[4], else: hd(Map.values(decided["item_advisories"]))
        prior_legacy =
          if legacy? do
            first = Map.merge(expected_notice, %{
              "advisory_id" => "aef10a0b-a575-46b9-a7fd-177793372690",
              "advisory_seq" => 1,
              "request_revision" => 1
            })

            %{
              1 => first,
              2 => Map.merge(first, %{"advisory_seq" => 2, "message_id" => "other-item",
                                      "advisory_id" => "a29a8a49-e3d0-4cee-92be-e4f20ac0a4f1"}),
              3 => Map.merge(first, %{"advisory_seq" => 3, "sender_id" => "app:other",
                                      "advisory_id" => "4e367d03-caeb-44aa-83dd-95126cdfe2d4"})
            }
          else
            %{}
          end
        assert BounceDecision.fully_bounced?(decided) == not earlier_open?

        assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.principals (key, person_id, kind, revision)
          VALUES ($1, $2, $4, 1), ($3, $2, 'device', 1)
          """, [origin, person, device, if(legacy?, do: "device", else: "agent")])
        if legacy? do
          assert {:ok, _} = Transaction.query("""
            INSERT INTO harklight.origin_sessions VALUES ($1,$2,$3,$4)
            """, [person, origin, handle, Attributes.encode(session)])
          assert {:ok, _} = Transaction.query("""
            INSERT INTO harklight.allocation_highs VALUES
              ($1,$2,'','origin_feed',7), ($1,$2,$3,'advisory_feed',3)
            """, [person, origin, handle])
          assert {:ok, _} = Transaction.query("""
            INSERT INTO harklight.origin_feed_entries VALUES ($1,$2,$3,7,$4)
            """, [person, origin, handle, Attributes.encode(origin_revision)])
          put_certificate_fact("advisory_feeds", {:advisory, route, :high}, 3)
          for {position, entry} <- prior_legacy do
            assert {:ok, _} = Transaction.query("""
              INSERT INTO harklight.advisory_feed_entries VALUES ($1,$2,$3,$4,$5)
              """, [person, origin, handle, position, Attributes.encode(entry)])
          end
          assert {:ok, _} = Transaction.query("""
            INSERT INTO harklight.advisory_feed_receipts VALUES ($1,$2,$3,$4)
            """, [person, origin, handle, prior_legacy[1]["advisory_id"]])
        end
        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id,
                                         revision, accepted_at_ms, accepted_position, attributes, session_handle)
          VALUES ($1,$2,$3,$4,$1,2,$5,1,$6,$7)
          """, [id, person, origin, sender, accepted, Attributes.encode(%{}), handle])
        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.message_revisions VALUES ($1,1,$2,$3),($1,2,$2,$3)
          """, [id, accepted, Attributes.encode(message)])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.message_recipients VALUES ($1,$2,$3,$4,$5)",
          [id, person, item, if(earlier_open?, do: 1),
           Attributes.encode(%{visible: true, substantive_revision: 2})])
        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.stream_heads (person_id, origin_key, head)
          VALUES ($1,'',8),($1,$2,12)
          """, [person, origin])
        put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, key}, state)
        put_certificate_fact("ordinary_entry_view_state", {person, item}, true)
        put_certificate_fact("ordinary_revision_files", {person, item, 2}, [])
        put_certificate_fact(InboxCounts.family(), person, 1)
        if earlier_open?, do:
          put_certificate_fact("opened_revisions", {:member, :opened_revisions, prior_open}, true)

        {items, replies} = Placement.ranking_projection(engine, person)
        entries = Placement.place("baseline", items, [], nil)
        {view, _} = Placement.client_view(engine, person, %{algorithm: "baseline", basis: "selected"},
          entries, replies)
        rank = Resources.ranks(engine, person, view)[item]
        rank_key = rank["key"]
        rank_row = [person, item, rank_key, JSON.encode!(rank)]

        run = fn -> Transaction.run([], fn _ -> OrdinarySeen.mark(person, item, 2, actor, op, at) end) end

        unless earlier_open? do
          assert {:error, :discussion_fixture} =
            Transaction.run([], fn _ ->
              discussion = %{kind: :conversation, key: key,
                payload: %{"kind" => "discussion", "author" => "person", "request_revision" => 2}}
              assert {:ok, _} = Transaction.query(
                "INSERT INTO harklight.conversations (id,message_id) VALUES ($1,$1)", [id])
              assert {:ok, _} = Transaction.query("""
                INSERT INTO harklight.conversation_entries (id,conversation_id,position,request_revision,kind,body)
                VALUES ('1',$1,1,2,'discussion',$2)
                """, [id, Attributes.encode(discussion)])
              assert {:ok, :marked} = OrdinarySeen.mark(person, item, 2, actor, op, at)
              assert {:ok, %{rows: [[encoded]]}} = Transaction.query("""
                SELECT body FROM harklight.compatibility_facts WHERE family='bounce_revisions' AND address=$1
                """, [Attributes.key({:row, :bounce_revisions, key})])
              assert {:ok, context_state} = Attributes.decode(encoded)
              assert get_in(context_state, [:revisions, 2, :selection, "reason"]) == "person_discussion"
              assert {:ok, [%{kind: "item"}], false, 9} = Streams.person_page(person, 8, 20)
              {:error, :discussion_fixture}
            end)

          put_certificate_fact("client_rank_state", person, [person])
          assert {:error, :rank_projection_unavailable} = run.()
          assert {:ok, %{rows: [[true]]}} = Transaction.query("""
            SELECT NOT EXISTS (SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1)
            """, [Attributes.key({:row, :receipts, {person, device, op}})])
          assert {:ok, [], false, 8} = Streams.person_page(person, 8, 20)
          assert {:ok, [], false, 12} = Streams.agent_page({person, origin}, 12, 20, nil, true)
          if legacy? do
            prior_high = Attributes.encode(3)
            assert {:ok, %{rows: [[3, false, ^prior_high, false]]}} = Transaction.query("""
              SELECT high,
                EXISTS (SELECT 1 FROM harklight.advisory_feed_entries
                  WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND position=4),
                (SELECT body FROM harklight.compatibility_facts
                  WHERE family='advisory_feeds' AND address=$4),
                EXISTS (SELECT 1 FROM harklight.compatibility_facts
                  WHERE family='advisory_feeds' AND address=$5)
              FROM harklight.allocation_highs
              WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'
              """, [person, origin, handle, Attributes.key({:advisory, route, :high}),
                Attributes.key({:advisory, route, {:entry, 4}})])

            assert {:error, :unmatched_origin_fixture} =
              Transaction.run([], fn _ ->
                other_revision = Map.put(origin_revision, "message_id", "another-item")
                assert {:ok, _} = Transaction.query("""
                  UPDATE harklight.origin_feed_entries SET body=$3
                  WHERE person_id=$1 AND origin_key=$2 AND position=7
                  """, [person, origin, Attributes.encode(other_revision)])
                assert {:ok, :marked} = OrdinarySeen.mark(person, item, 2, actor, op, at)
                assert {:ok, [%{kind: "item"}], false, 9} = Streams.person_page(person, 8, 20)
                assert {:ok, [%{kind: "message"}], false, 13} =
                  Streams.agent_page({person, origin}, 12, 20, nil, true)
                {:error, :unmatched_origin_fixture}
              end)
          end
        end

        put_certificate_fact("client_rank_state", person, [person])
        put_certificate_fact(InboxRanks.state_family(), person, true)
        put_certificate_fact("client_ranks", {person, item}, rank_row)
        put_certificate_fact("client_rank_keys", {person, item}, [person, item, rank_key])
        assert {:ok, {family, address, body}} = InboxRanks.ordered_fact(rank_row)
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
          [family, address, body])

        assert {:ok, :marked} = run.()
        assert {:ok, %{rows: [[2, attrs, visibility]]}} = Transaction.query("""
          SELECT recipient.seen_revision, message.attributes, recipient.attributes
          FROM harklight.message_recipients AS recipient JOIN harklight.messages AS message
            ON message.id=recipient.message_id WHERE recipient.person_id=$1 AND message.id=$2
          """, [person, id])
        assert {:ok, %{visible: ^earlier_open?}} = Attributes.decode(visibility)
        assert {:ok, stored} = Attributes.decode(attrs)
        assert stored["full_bounced_at_ms"] == decided["full_bounced_at_ms"]
        assert stored["bounce_opened_at"] == %{2 => at}
        advisory =
          if legacy? do
            assert {:ok, %{rows: [[4, encoded]]}} = Transaction.query("""
              SELECT position, body FROM harklight.advisory_feed_entries
              WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND position=4
              """, [person, origin, handle])
            assert {:ok, notice} = Attributes.decode(encoded)
            for {part, value} <- [{:high, 4}, {{:entry, 4}, notice}] do
              assert {:ok, %{rows: [[body]]}} = Transaction.query("""
                SELECT body FROM harklight.compatibility_facts WHERE family='advisory_feeds' AND address=$1
                """, [Attributes.key({:advisory, route, part})])
              assert {:ok, ^value} = Attributes.decode(body)
            end
            assert {:ok, %{rows: [["advisory_feed", 4], ["origin_feed", 7]]}} =
              Transaction.query("SELECT kind, high FROM harklight.allocation_highs WHERE person_id=$1 ORDER BY kind", [person])
            notice
          else
            hd(Map.values(stored["item_advisories"]))
          end
        assert advisory["decided_at_rev"] == 12
        assert Map.drop(advisory, ["advisory_id", "decided_at_rev"]) ==
          Map.delete(expected_notice, "advisory_id")

        assert {:ok, client_changes, false, _} = Streams.person_page(person, 8, 20)
        expected_kinds = if earlier_open?, do: ["item"], else: ["item_removed", "counts"]
        assert Enum.map(client_changes, & &1.kind) == expected_kinds
        assert {:ok, agent_changes, false, 14} = Streams.agent_page({person, origin}, 12, 20, nil, true)
        advisory_resource = if legacy?, do: "advisory:" <> advisory["advisory_id"],
          else: AgentChangeLog.item_advisory_resource(key, advisory["advisory_id"])
        assert Enum.map(agent_changes, & &1.resource_id) == [ChangeLog.item_resource(key), advisory_resource]
        expected_count = if earlier_open?, do: 1, else: 0
        assert {:ok, %{"unresolved" => ^expected_count}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
        expected_page = if earlier_open?, do: [{item, rank_key}], else: []
        assert {:ok, {^expected_page, false}} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
        agent_read = Transaction.snapshot(fn -> AgentMessage.read({person, origin}, item, :self_hosted) end)
        if legacy? do
          assert {:ok, %{"message" => %{"advisories" => [first, current] = advisories}}} = agent_read
          assert first["delivered"] and first["moot"]
          refute current["delivered"] or current["moot"]
          source = %{
            decision
            | advisory_feeds: %{route => %{
                high: 4,
                entries: Map.put(prior_legacy, 4, advisory),
                receipts: MapSet.new([prior_legacy[1]["advisory_id"]])
              }},
              route_b_index: %{decision.route_b_index | agent_feed?: true}
          }
          assert advisories == Advisories.for_message(Engine.rebuild_route_b_index(source), {person, origin}, key)
          assert {:error, :not_found} =
            Transaction.snapshot(fn -> AgentMessage.read({person, device}, item, :self_hosted) end)

          assert {:error, :large_advisory_fixture} =
            Transaction.run([], fn _ ->
              assert {:ok, _} = Transaction.query("""
                UPDATE harklight.allocation_highs SET high=257
                WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'
                """, [person, origin, handle])
              assert {:error, :storage_unavailable} = AgentMessage.read({person, origin}, item, :self_hosted)
              {:error, :large_advisory_fixture}
            end)
        else
          assert {:ok, %{"message" => %{"advisories" => [%{"moot" => false, "decided_at_rev" => 12}]}}} = agent_read
        end

        expected_retry = if earlier_open?, do: :already_acknowledged, else: :ineligible
        assert {:ok, ^expected_retry} = run.()
        if not earlier_open?, do: assert({:error, :not_found} = Items.recipient_revision(person, item, 2))
      end
    end

    test "typed bulk Seen matches baseline and verified fallback thread and chat ranks" do
      alias AttentionServer.{ChangeLog, Engine, JSON, Message, Placement}
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Migration.ImportAnswers
      alias AttentionServer.Repository.Postgres.{BaselineRanks, InboxCounts, InboxRanks, OrdinarySeen, Streams}

      person = "typed-seen-recipient"
      device = "typed-seen-device"
      origin = "typed-seen-origin"
      item = "i4"
      id = "typed-seen-answer"
      key = {person, "app:synthetic", id}
      handle = "typed-seen-session"
      op = "a5a1a83b-52d1-4154-a3a8-9e08ccdbf4d4"
      actor = %{person: person, kind: :device, key: device, id: "test-device"}
      at = 5_000

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.principals (key, person_id, kind, revision)
        VALUES ($1, $2, 'agent', 1), ($3, $2, 'device', 1)
        """, [origin, person, device])

      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.origin_sessions (person_id, origin_key, handle)
        VALUES ($1, $2, $3)
        """, [person, origin, handle])

      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.allocation_highs (person_id, origin_key, session_handle, kind, high)
        VALUES ($1, '', '', 'accepted', 6), ($1, $2, '', 'origin_feed', 8)
        """, [person, origin])

      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.messages
          (id, person_id, origin_key, sender_id, message_id, session_handle,
           revision, accepted_at_ms, accepted_position, attributes)
        VALUES ($1, $2, $3, $4, $1, $5, 1, 10, 4, $6)
        """, [id, person, origin, elem(key, 1), handle, Attributes.encode(%{})])

      message = %{"message_type" => "fyi", "answer_ui" => Message.seen_descriptor(),
                  "thread" => "synthetic-thread"}
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_revisions VALUES ($1, 1, 10, $2)", [id, Attributes.encode(message)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, NULL, $4)",
        [id, person, item, Attributes.encode(%{visible: true, substantive_revision: 1})])

      put_certificate_fact(InboxCounts.family(), person, 1)
      binding = %{active: true, pending_high: 0, pending_conversation_high: 0,
                  next_at: nil, deadline_at: nil, state: "idle"}
      push_key = {:row, :push_bindings, {person, device}}
      put_certificate_fact("push_bindings", push_key, binding)

      fact = fn family, address ->
        assert {:ok, %{rows: rows}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family = $1 AND address = $2",
          [family, Attributes.key(address)])

        case rows do
          [[body]] -> Attributes.decode(body)
          [] -> :missing
        end
      end

      assert {:error, :rank_projection_unavailable} =
        Transaction.run([], fn _ ->
          OrdinarySeen.answer(person, item, 1, actor, op, at, fn row, terminal, entry, ^at ->
            assert row.key == key
            assert %{state: "answered", seq: 7, answer_present: true, at: ^at,
                     actor: ^device, op_id: ^op, answer_path: "choice",
                     answer: %{"acknowledgment" => "seen"}} = terminal
            assert %{"kind" => "terminal", "terminal_seq" => 7, "channel" => "reply",
                     "event_id" => "9", "feed_seq" => 9, "request_revision" => 1} = entry

            assert {:ok, %{rows: [[answer]]}} = Transaction.query(
              "SELECT body FROM harklight.answers WHERE id = $1", [ImportAnswers.id(id, 1)])
            assert {:ok, %{item_id: ^item, terminal: ^terminal}} = Attributes.decode(answer)
            assert {:ok, %{kind: :lifecycle, key: ^key, payload: %{
              "event_id" => "9", "request_revision" => 1}}} = fact.("events", {:row, :events, {person, 7}})
            assert {:ok, ^entry} = fact.("origin_feeds", {:origin_feed, {person, origin}, {:entry, 9}})
            assert {:ok, %{reply: %{"seq" => 7}}} = fact.("receipts", {:row, :receipts, {person, device, op}})
            assert {:ok, %{pending_high: 7, deadline_at: ^at, next_at: ^at, state: "queued"}} =
              fact.("push_bindings", push_key)
            assert {:ok, %{"unresolved" => 0}} = InboxCounts.read(person)
            resource = ChangeLog.item_resource(key)
            assert {:ok, [%{kind: "item", resource_id: ^resource}, %{kind: "counts"},
                         %{kind: "settings"}], false, 4} = Streams.person_page(person, 1, 20)
            assert {:ok, [%{kind: "message", resource_id: ^resource, session: ^handle}],
                    false, 1} = Streams.agent_page({person, origin}, 0, 20, nil, true)
            {:error, :rank_projection_unavailable}
          end)
        end)

      assert {:ok, %{rows: [[6], [8]]}} = Transaction.query(
        "SELECT high FROM harklight.allocation_highs WHERE person_id = $1 ORDER BY high", [person])
      assert {:ok, %{rows: [[nil]]}} = Transaction.query(
        "SELECT terminal FROM harklight.messages WHERE id = $1", [id])
      assert {:ok, %{rows: []}} = Transaction.query(
        "SELECT id FROM harklight.answers WHERE message_id = $1", [id])
      assert :missing = fact.("events", {:row, :events, {person, 7}})
      assert :missing = fact.("origin_feeds", {:origin_feed, {person, origin}, {:entry, 9}})
      assert :missing = fact.("receipts", {:row, :receipts, {person, device, op}})
      assert {:ok, ^binding} = fact.("push_bindings", push_key)
      assert {:ok, 1} = fact.(InboxCounts.family(), person)
      assert {:ok, %{rows: []}} = Transaction.query(
        "SELECT head FROM harklight.stream_heads WHERE person_id = $1", [person])

      assert {:ok, _} = Transaction.query(
        "UPDATE harklight.messages SET free_order = 4 WHERE id = $1", [id])

      records = for {position, thread} <- [{2, "synthetic-thread"}, {3, "other-thread"}], into: %{} do
        sibling = "typed-seen-#{position}"
        sibling_message = Map.put(message, "thread", thread)
        sibling_message = if position == 3, do: Map.put(sibling_message, "urgency", "high"), else: sibling_message
        sibling_key = {person, elem(key, 1), sibling}
        sibling_record = %{accepted_seq: position, free_order: position, revision: 1,
                           terminal: nil, message: sibling_message}

        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.messages
            (id, person_id, origin_key, sender_id, message_id, revision,
             accepted_at_ms, accepted_position, free_order, attributes)
          VALUES ($1, $2, $3, $4, $1, 1, 10, $5, $5, $6)
          """, [sibling, person, origin, elem(key, 1), position, Attributes.encode(%{})])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.message_revisions VALUES ($1, 1, 10, $2)",
          [sibling, Attributes.encode(sibling_message)])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, NULL, $4)",
          [sibling, person, Resources.item_id(sibling_record),
           Attributes.encode(%{visible: true, substantive_revision: 1})])
        {sibling_key, sibling_record}
      end

      reply = %{kind: :conversation, key: key, free_order: 9,
                payload: %{"kind" => "reply", "author" => "origin", "text" => "test reply",
                           "request_revision" => 1}}
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.conversations (id, message_id) VALUES ($1, $1)", [id])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.conversation_entries (id, conversation_id, position, request_revision, kind, body)
        VALUES ('11', $1, 11, 1, 'reply', $2)
        """, [id, Attributes.encode(reply)])

      messages = Map.put(records, key, %{accepted_seq: 4, free_order: 4, revision: 1,
                                       terminal: nil, message: message})
      events = Map.new(messages, fn {key, record} -> {{person, record.accepted_seq}, %{key: key}} end)
      before = Engine.rebuild_route_b_index(%Engine{
        messages: messages, persons: %{person => 6}, events: events,
        conversation_events: %{{person, 11} => reply}
      })
      source_rank = fn engine, prior, algorithm, basis ->
        {items, replies} = Placement.ranking_projection(engine, person)
        entries = Placement.place("baseline", items, [], nil)
        {view, _} = Placement.client_view(engine, person, %{algorithm: algorithm, basis: basis}, entries, replies)
        Resources.ranks(engine, person, view, prior)
      end

      prior = source_rank.(before, %{}, "baseline", "selected")
      keys = Resources.rank_unit_keys(prior)
      assert Enum.sort_by(Map.keys(keys), &keys[&1]) == ~w(ri4 i4 i2 i3)

      put_certificate_fact(InboxCounts.family(), person, 3)
      put_certificate_fact("client_rank_state", person, [person])
      put_certificate_fact(InboxRanks.state_family(), person, true)

      for {item_id, rank} <- prior do
        source = [person, item_id, rank["key"], JSON.encode!(rank)]
        put_certificate_fact("client_ranks", {person, item_id}, source)
        assert {:ok, {family, address, encoded}} = InboxRanks.ordered_fact(source)
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)",
          [family, address, encoded])
      end

      for {unit, rank_key} <- keys do
        put_certificate_fact("client_rank_keys", {person, unit}, [person, unit, rank_key])
      end

      answer = fn -> Transaction.run([], fn _ -> OrdinarySeen.answer(person, item, 1, actor, op, at) end) end
      assert {:ok, _} = Transaction.query(
        "UPDATE harklight.people SET settings = $2 WHERE id = $1",
        [person, Attributes.encode(%{algorithm_choices: "jev-set"})])
      assert {:error, :rank_projection_unavailable} = answer.()
      fallback_answer = fn basis ->
        OrdinarySeen.answer(person, item, 1, actor, op, at, fn row, terminal, entry, now ->
          BaselineRanks.refresh(row, terminal, entry, now, basis)
        end)
      end
      verified_answer = fn ->
        OrdinarySeen.answer(person, item, 1, actor, op, at, &BaselineRanks.refresh_verified/4)
      end
      assert {:error, :rank_projection_unavailable} = Transaction.run([], fn _ -> verified_answer.() end)

      assert {:ok, %{rows: [[source_digest]]}} = Transaction.query(
        "SELECT source_sha256 FROM harklight.import_state WHERE singleton", [])
      for {source, basis} <- [
            {:crypto.hash(:sha256, "foreign fixture"), "jev_fallback"},
            {source_digest, "jev_selected"},
            {source_digest, "jev_fallback"}
          ] do
        assert {:error, :rank_projection_unavailable} = Transaction.run([], fn _ ->
          put_certificate_fact(InboxRanks.basis_family(), person, [source, 6, basis])
          verified_answer.()
        end)
      end

      fallback = source_rank.(before, keys, "jev-set", "fallback")
      refute fallback == prior
      for basis <- [nil, :jev_selected, :jev_fallback] do
        assert {:error, :rank_projection_unavailable} =
          Transaction.run([], fn _ -> fallback_answer.(basis) end)
      end
      assert {:ok, %{rows: [[nil]]}} = Transaction.query(
        "SELECT terminal FROM harklight.messages WHERE id = $1", [id])
      assert :missing = fact.(InboxRanks.basis_family(), person)
      assert :missing = fact.("receipts", {:row, :receipts, {person, device, op}})
      assert {:ok, 3} = fact.(InboxCounts.family(), person)
      assert {:ok, [], false, 0} = Streams.person_page(person, 0, 20)
      assert {:ok, [], false, 0} = Streams.agent_page({person, origin}, 0, 20, nil, true)

      assert {:error, :fallback_fixture} = Transaction.run([], fn _ ->
        scope = {person, ""}
        assert {:ok, head} = Transaction.lock_stream(scope, 1)
        assert :ok = InboxRanks.replace(person, before, prior, fallback, head, at)
        assert {:ok, start_head} = Transaction.lock_stream(scope, 1)
        put_certificate_fact(InboxRanks.basis_family(), person, [source_digest, 6, "jev_fallback"])
        assert {:ok, :marked} = verified_answer.()
        assert {:ok, %{rows: [[encoded]]}} = Transaction.query(
          "SELECT terminal FROM harklight.messages WHERE id = $1", [id])
        assert {:ok, terminal} = Attributes.decode(encoded)
        resolved = Engine.put_message(before, key, %{before.messages[key] | terminal: terminal})
        fallback_keys = Resources.rank_unit_keys(fallback)
        expected = source_rank.(resolved, fallback_keys, "jev-set", "fallback")
        expected_keys = Resources.rank_unit_keys(expected)
        assert expected["i4"]["section"] == "resolved"
        assert is_map(expected["i4"]["_reply"])

        for {item_id, rank} <- expected do
          stored = [person, item_id, rank["key"], JSON.encode!(rank)]
          assert {:ok, ^stored} = fact.("client_ranks", {person, item_id})
        end
        for {unit, rank_key} <- expected_keys do
          assert {:ok, [^person, ^unit, ^rank_key]} = fact.("client_rank_keys", {person, unit})
        end

        order = expected |> Enum.map(fn {item_id, rank} -> {item_id, rank["key"]} end) |> Enum.sort_by(&elem(&1, 1))
        assert {:ok, {^order, false}} = InboxRanks.page(person, nil, 10)
        stamped = for {item_id, rank} <- expected, rank != fallback[item_id] do
          {:ok, changed_key} = Resources.person_item_key(resolved, person, item_id)
          ChangeLog.item_resource(changed_key)
        end
        assert {:ok, changes, false, final_head} = Streams.person_page(person, start_head, 20)
        assert Enum.map(changes, & &1.resource_id) == ["counts", "settings"] ++ Enum.sort(stamped)
        assert final_head == start_head + 3 + length(stamped)
        {:error, :fallback_fixture}
      end)

      assert {:ok, _} = Transaction.query(
        "UPDATE harklight.people SET settings = $2 WHERE id = $1",
        [person, Attributes.encode(%{algorithm_choices: "baseline"})])

      assert {:ok, :marked} = answer.()
      assert {:ok, :already_acknowledged} = answer.()
      assert {:ok, %{rows: [[encoded_terminal]]}} = Transaction.query(
        "SELECT terminal FROM harklight.messages WHERE id = $1", [id])
      assert {:ok, terminal} = Attributes.decode(encoded_terminal)
      resolved = Engine.put_message(before, key, %{before.messages[key] | terminal: terminal})
      expected = source_rank.(resolved, keys, "baseline", "selected")
      expected_units = Resources.rank_unit_keys(expected)
      assert Enum.sort_by(Map.keys(expected_units), &expected_units[&1]) == ~w(ri4 i3 i2 i4)
      assert expected["i4"]["section"] == "resolved"
      assert expected["i4"]["_reply"] == prior["i4"]["_reply"]

      for {item_id, rank} <- expected do
        stored = [person, item_id, rank["key"], JSON.encode!(rank)]
        assert {:ok, ^stored} = fact.("client_ranks", {person, item_id})
      end
      for {unit, rank_key} <- expected_units do
        stored = [person, unit, rank_key]
        assert {:ok, ^stored} = fact.("client_rank_keys", {person, unit})
      end

      ordered = for item_id <- ~w(i3 i2 i4), do: {item_id, expected_units[item_id]}
      assert {:ok, {^ordered, false}} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)

      stamped = for {item_id, rank} <- expected, rank != prior[item_id] do
        {:ok, changed_key} = Resources.person_item_key(resolved, person, item_id)
        ChangeLog.item_resource(changed_key)
      end
      assert {:ok, changes, false, head} = Streams.person_page(person, 1, 20)
      assert Enum.map(changes, & &1.resource_id) == ["counts", "settings"] ++ Enum.sort(stamped)
      assert head == 4 + length(stamped)
    end

    test "due defaults match FORMAT32 for Seen, no-comment and certificate comment commands" do
      alias AttentionServer.{ChangeLog, DeviceIdentity, Engine, Message, TLSFixtures}
      alias AttentionServer.ClientAPI.BulkSeen
      alias AttentionServer.Migration.ImportAnswers
      alias AttentionServer.Repository.Postgres.{Certificates, InboxCounts, OrdinarySeen, SeenAnswer, Streams}

      at = 500
      handle = "4f9966fa-a087-4ff7-9f0b-0adbd8bddacf"
      op = "5ec69f15-ad3b-4e00-9dff-7c52f2920db1"
      answer = %{"acknowledgment" => "seen"}
      comment = "Synthetic certificate comment after the deadline"
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      certificate = TLSFixtures.certificate_der!(certs, "a2")
      assert {:ok, legacy_device} = DeviceIdentity.from_certificate(certificate)

      for kind <- [:seen, :answer, :no_comment, :certificate_comment] do
        person = "seen-default-person-#{kind}"
        origin = "seen-default-origin-#{kind}"
        device = if kind == :no_comment, do: legacy_device, else: "seen-default-reader-#{kind}"
        id = "seen-default-item-#{kind}"
        sender = "app:synthetic"
        key = {person, sender, id}
        item = "i1"
        descriptor = Message.seen_descriptor()
        legacy_descriptor = Map.update!(descriptor, "actions", fn [seen] ->
          [Map.put(seen, "label", "Acknowledge")]
        end)
        message =
          if kind == :seen,
            do: %{"answer_ui" => legacy_descriptor},
            else: %{"message_type" => "fyi", "answer_ui" => descriptor}
        message = Map.put(message, "default", %{"at" => at, "value" => answer})
        actor = %{person: person, key: device, kind: :device}
        record = %{message: message, origin: origin, accepted_seq: 1, accepted_at: 10,
                   session_handle: handle, revision: 1, terminal: nil}
        assert BulkSeen.operation(record) == if(kind == :seen, do: :seen, else: :answer)
        assert BulkSeen.eligible(record, 1) == :eligible
        assert Engine.due_default?(record, at)
        engine = Engine.rebuild_route_b_index(%Engine{
          persons: %{person => 1}, devices: %{device => %{person: person, revoked: false}},
          messages: %{key => record}, events: %{{person, 1} => %{key: key, kind: :delivery}}
        })
        frame = %{"sender_id" => sender, "message_id" => id, "request_revision" => 1, "op_id" => op}
        command = case kind do
          :seen -> Map.put(frame, "type", "message_open")
          :answer -> Map.merge(frame, %{"type" => "answer", "answer" => answer, "answer_path" => "choice"})
          :no_comment -> %{"type" => "answer_no_comment", "request_id" => id, "request_revision" => 2}
          :certificate_comment ->
            Map.merge(frame, %{"type" => "answer", "answer" => comment, "answer_path" => "comment"})
        end
        {expected, reply} = Engine.request_command(engine, device, command, at)
        {outcome, second_result} =
          case kind do
            :seen ->
              assert BulkSeen.outcome(reply) == :marked
              {:marked, {:ok, :ineligible}}

            :answer ->
              assert BulkSeen.outcome(reply) == :ineligible
              {:ineligible, {:ok, :ineligible}}

            :no_comment ->
              assert {:error, "closed", nil, projection} = reply
              {{:closed, projection}, {:ok, :not_due}}

            :certificate_comment ->
              assert {:error, "closed", nil, projection} = reply
              {{:closed, projection}, {:error, :unsupported}}
          end
        expected_terminal = expected.messages[key].terminal
        assert %{actor_kind: :server, actor: nil, op_id: nil, by: "default", seq: 2} =
          expected_terminal
        expected_lifecycle = expected.events[{person, 2}]
        expected_receipt = expected.receipts[{person, device, op}]
        expected_seen = if kind == :seen, do: 1
        %{high: 1, entries: %{1 => expected_entry}} = expected.origin_feeds[{person, origin}]

        seed_due_default_target(key, item, device, record)
        if kind == :certificate_comment do
          assert {:ok, _} = Transaction.query(
            "INSERT INTO harklight.sender_grants VALUES ($1, $2)", [device, sender])
          assert {:ok, ^person, :device} = Certificates.resolve(device, :self_hosted)
        end

        run = fn ->
          Transaction.run([], fn _ ->
            case kind do
              :no_comment -> SeenAnswer.sweep_no_comment_default(item, actor, command, at)
              :certificate_comment ->
                SeenAnswer.apply_certificate_comment(actor, :self_hosted, item, 1, comment, op, at)
              _ -> OrdinarySeen.apply(actor, item, 1, op, at)
            end
          end)
        end
        assert {:error, :rank_projection_unavailable} = run.()
        assert {:ok, %{rows: [[nil, nil]]}} = Transaction.query("""
          SELECT message.terminal, recipient.seen_revision
          FROM harklight.messages AS message JOIN harklight.message_recipients AS recipient ON message.id=recipient.message_id
          WHERE message.id=$1
          """, [id])
        assert {:ok, [], false, 4} = Streams.person_page(person, 4, 20)

        rank = seed_due_default_rank(engine, person, item)

        if kind == :no_comment do
          ranks = due_default_ranks(expected, person, item, rank)

          verify_retained_default_capture(certificate, actor, item, at, %{
            outcome: outcome,
            terminal: expected_terminal,
            entry: expected_entry,
            resource: ChangeLog.item_resource(key),
            ranks: ranks,
            origin: origin
          })
        end

        engine_receipts = fn ->
          Transaction.query("SELECT address, body FROM harklight.compatibility_facts WHERE family='receipts' ORDER BY address", [])
        end
        receipts_before = engine_receipts.()
        assert {:ok, ^outcome} = run.()
        assert ^second_result = run.()
        if kind in [:no_comment, :certificate_comment] do
          assert {:ok, %{rows: []}} = Transaction.query("""
            SELECT 1 FROM harklight.operation_receipts WHERE person_id=$1
            """, [person])
          assert match?({:ok, _}, receipts_before)
          assert engine_receipts.() == receipts_before
        end
        assert {:ok, %{rows: [[body, ^expected_seen]]}} = Transaction.query("""
          SELECT message.terminal, recipient.seen_revision
          FROM harklight.messages AS message JOIN harklight.message_recipients AS recipient ON message.id=recipient.message_id
          WHERE message.id=$1
          """, [id])
        assert {:ok, ^expected_terminal} = Attributes.decode(body)
        assert {:ok, %{rows: [[answer_body]]}} = Transaction.query(
          "SELECT body FROM harklight.answers WHERE id=$1", [ImportAnswers.id(id, 1)])
        assert {:ok, %{item_id: ^item, terminal: ^expected_terminal}} = Attributes.decode(answer_body)
        assert {:ok, %{rows: [[2]]}} = Transaction.query("""
          SELECT high FROM harklight.allocation_highs
          WHERE person_id=$1 AND origin_key='' AND session_handle='' AND kind='accepted'
          """, [person])
        for {family, address, expected_fact} <- [
              {"events", {:row, :events, {person, 2}}, expected_lifecycle},
              {"receipts", {:row, :receipts, {person, device, op}}, expected_receipt},
              {"origin_feeds", {:origin_feed, {person, origin}, {:entry, 1}}, expected_entry}
            ] do
          assert {:ok, %{rows: rows}} = Transaction.query(
            "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
            [family, Attributes.key(address)])
          if is_nil(expected_fact) do
            assert rows == []
          else
            assert [[body]] = rows
            assert {:ok, ^expected_fact} = Attributes.decode(body)
          end
        end
        assert {:ok, %{"unresolved" => 0}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
        resource = ChangeLog.item_resource(key)
        assert {:ok, [%{kind: "counts", rev: 6}, %{kind: "item", rev: 7, resource_id: ^resource}],
                false, 7} = Streams.person_page(person, 4, 20)
        assert {:ok, [%{kind: "message", resource_id: ^resource, rev: 1}], false, 1} =
          Streams.agent_page({person, origin}, 0, 20, nil, true)
      end
    end

    test "legacy certificate replays a committed retained default Answer on a separate connection" do
      alias AttentionServer.{ChangeLog, DeviceIdentity, Engine, JSON, Message, TLSFixtures}
      alias AttentionServer.ClientAPI.{Auth, Errors, Idempotency, Writes}
      alias AttentionServer.Migration.ImportAnswers
      alias AttentionServer.Repository.Postgres.SeenAnswer
      alias AttentionServer.Store.AuthSchema

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      certificate = TLSFixtures.certificate_der!(certs, "a2")
      assert {:ok, device} = DeviceIdentity.from_certificate(certificate)

      person = "committed-retained-default-person"
      origin = "committed-retained-default-origin"
      sender = "app:synthetic"
      external = "committed-retained-default-item"
      target = {person, sender, external}
      item = "i1"
      at = 500
      key = "84fd40db-3766-4a03-ac7a-08266a19673d"
      value = %{"acknowledgment" => "seen"}
      message = %{"message_type" => "fyi", "answer_ui" => Message.seen_descriptor(),
                  "default" => %{"at" => at, "value" => value}}
      record = %{message: message, origin: origin, accepted_seq: 1, accepted_at: 10,
                 session_handle: "cec01816-e79f-4717-98e6-b18bd8d4b099", revision: 1, terminal: nil}
      engine = Engine.rebuild_route_b_index(%Engine{
        persons: %{person => 1}, devices: %{device => %{person: person, revoked: false}},
        messages: %{target => record}, events: %{{person, 1} => %{key: target, kind: :delivery}}
      })
      command = %{"type" => "answer_no_comment", "request_id" => external, "request_revision" => 1}
      assert {settled, {:error, "closed", nil, closed}} = Engine.request_command(engine, device, command, at)
      assert %{actor_kind: :server, actor: nil, op_id: nil, by: "default", answer: ^value, seq: 2} =
        terminal = settled.messages[target].terminal
      assert %{high: 1, entries: %{1 => entry}} = settled.origin_feeds[{person, origin}]

      seed_due_default_target(target, item, device, record)
      rank = seed_due_default_rank(engine, person, item)
      expected = %{origin: origin, terminal: terminal, entry: entry, resource: ChangeLog.item_resource(target),
                   ranks: due_default_ranks(settled, person, item, rank)}

      digest_for = fn revision ->
        Idempotency.digest("POST", ["items", item, "answer"], %{"request_revision" => revision})
      end
      hex_digest = digest_for.(1)
      digest = Base.decode16!(hex_digest, case: :lower)
      changed_digest = Base.decode16!(digest_for.(2), case: :lower)
      request_id = "committed-default-request"
      original_body = %{"error" => "already_answered", "retryable" => false, "request_id" => request_id}
      original = JSON.encode!(original_body)
      send_attempt = make_ref()
      observer = self()

      conn =
        Plug.Test.conn(:post, "/v2/items/#{item}/answer")
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
        |> Plug.Conn.assign(:client_api_request_id, request_id)
        |> Plug.Conn.put_resp_header("request-id", request_id)
        |> Plug.Conn.register_before_send(fn attempted ->
          send(observer, {send_attempt, attempted.status, Repo.in_transaction?()})
          attempted
        end)

      no_projection = fn _ -> flunk("an original response must not be reprojected") end
      config = [name: nil, pool_size: 1, url: System.fetch_env!("HARKLIGHT_POSTGRES_TEST_URL")]
      reader_repo = start_supervised!({Repo, config}, id: :retained_default_reader)

      with_pg_auth_generation(AuthSchema.supported_generation(), fn ->
        put_certificate_fact("harklight_migration_roster", device, [device, person, "legacy"])

        try do
          assert {:ok, {writer_pid, principal, {409, ^original_body, false}}} = Transaction.run([], fn _ ->
            assert {:ok, %{rows: [[pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
            assert {:ok, %{person: ^person, key: ^device, kind: :device} = principal} =
              Auth.device(conn, {:postgres, :self_hosted})
            assert {:ok, %{key: ^target, record: %{terminal: nil} = open}, :retained} =
              SeenAnswer.lock_certificate_target(principal, :self_hosted, item)
            assert {:ok, nil} = Operations.lookup_person_client(person, key, digest, at, no_projection)
            assert {:ok, ^command} = Writes.recipient_answer_frame(open, key, sender, external, 1, :no_comment)

            write = fn ->
              assert {:ok, {:closed, ^closed}} = SeenAnswer.sweep_no_comment_default(item, principal, command, at)
              {status, body} = Errors.error_response(conn, "already_answered")
              {:ok, status, body}
            end

            with {:ok, result} <- Operations.execute_native_client({person, key}, digest, at, write, no_projection),
                 do: {:ok, {pid, principal, result}}
          end)

          refute_receive {^send_attempt, _, _}, 0
          assert %{status: 409, resp_body: ^original} = first = Writes.respond(conn, {:ok, 409, original_body, false})
          assert_receive {^send_attempt, 409, false}, 0
          assert [] = Plug.Conn.get_resp_header(first, "idempotent-replayed")
          assert [^request_id] = Plug.Conn.get_resp_header(first, "request-id")
          previous = Repo.put_dynamic_repo(reader_repo)

          try do
            committed = retained_default_snapshot(person)
            expires = at + Idempotency.retention_ms()
            retry_request_id = "retry-committed-default-request"
            replay_conn =
              conn
              |> Plug.Conn.assign(:client_api_request_id, retry_request_id)
              |> Plug.Conn.put_resp_header("request-id", retry_request_id)

            assert {:ok, [expiration_replay, later_replay]} = Transaction.run([], fn _ ->
              assert {:ok, %{rows: [[reader_pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
              refute reader_pid == writer_pid
              assert {:ok, ^principal} = Auth.device(replay_conn, {:postgres, :self_hosted})
              assert {:ok, %{key: ^target, record: %{terminal: ^terminal}}, :retained} =
                SeenAnswer.lock_certificate_target(principal, :self_hosted, item)
              assert_due_default_projection(person, external, item, expected)
              assert {:ok, %{rows: [[answer]]}} = Transaction.query(
                "SELECT body FROM harklight.answers WHERE id=$1", [ImportAnswers.id(external, 1)])
              assert {:ok, %{item_id: ^item, terminal: ^terminal}} = Attributes.decode(answer)

              assert {:ok, %{rows: [["harklight_app_receipts", ^digest, 409, stored, ^at, nil, true]]}} =
                Transaction.query("""
                  SELECT namespace,digest,status,response,created_at_ms,expires_at_ms,original_response
                  FROM harklight.operation_receipts WHERE person_id=$1 AND origin_key='' AND operation_key=$2
                  """, [person, key])
              assert {:ok, ^original_body} = Attributes.decode(stored)
              assert {:ok, %{rows: [[raw]]}} = Transaction.query(
                "SELECT body FROM harklight.compatibility_facts WHERE family='harklight_app_receipts' AND address=$1",
                [Attributes.key({person, key})])
              assert {:ok, [^person, ^key, ^hex_digest, 409, ^original, ^at, 1]} = Attributes.decode(raw)
              assert {:ok, %{rows: []}} = Transaction.query(
                "SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1",
                [Attributes.key({:row, :receipts, {person, device, key}})])

              replies =
                for retry_at <- [expires, expires + 1] do
                  assert {:ok, {409, {:encoded_json, ^original}, true} = result} =
                    Operations.lookup_person_client(person, key, digest, retry_at, no_projection)
                  result
                end

              assert {:error, :idempotency_conflict} =
                Operations.lookup_person_client(person, key, changed_digest, expires + 1, no_projection)
              {:ok, replies}
            end)

            refute_receive {^send_attempt, _, _}, 0
            for {status, body, replayed?} <- [expiration_replay, later_replay] do
              assert %{status: 409, resp_body: ^original} = replay =
                Writes.respond(replay_conn, {:ok, status, body, replayed?})
              assert_receive {^send_attempt, 409, false}, 0
              assert ["true"] = Plug.Conn.get_resp_header(replay, "idempotent-replayed")
              assert [^retry_request_id] = Plug.Conn.get_resp_header(replay, "request-id")
            end
            refute_receive {^send_attempt, _, _}, 0
            assert retained_default_snapshot(person) == committed

            assert {:ok, %{num_rows: 1}} = Transaction.query(
              "UPDATE harklight.principals SET revoked=true WHERE person_id=$1 AND key=$2", [person, device])
            assert {:error, :unauthorized} = Auth.device(replay_conn, {:postgres, :self_hosted})
            assert {:error, :unauthorized} = Transaction.run([], fn _ ->
              with {:ok, _, :retained} <- SeenAnswer.lock_certificate_target(principal, :self_hosted, item) do
                flunk("a revoked certificate must be refused before receipt lookup")
              end
            end)
            assert retained_default_snapshot(person) == committed
          after
            Repo.put_dynamic_repo(previous)
          end
        after
          assert {:ok, %{num_rows: 1}} = Transaction.query(
            "DELETE FROM harklight.compatibility_facts WHERE family='harklight_migration_roster' AND address=$1",
            [Attributes.key(device)])
        end
      end)
    end

    test "retained Answer capture commits verified text or rolls back the Answer" do
      alias AttentionServer.{DeviceIdentity, Engine, JSON, TLSFixtures}
      alias AttentionServer.ClientAPI.{Auth, Errors, Idempotency, Projection, Writes}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.{Certificates, LargeText, OrdinarySeen, SeenAnswer, Settings}
      alias AttentionServer.Store.AuthSchema

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      certificate = TLSFixtures.certificate_der!(certs, "a2")
      assert {:ok, device} = DeviceIdentity.from_certificate(certificate)

      person = "retained-success-person"
      origin = "retained-success-origin"
      sender = "app:synthetic"
      external = "retained-success-item"
      target = {person, sender, external}
      item = "i1"
      key = "2c80c33a-40a7-4cf0-be62-7007e591e320"
      at = 500
      chunk_size = LargeText.chunk_bytes()
      text = :binary.copy("x", chunk_size - 1) <> "💡\"\\\n"
      <<first::binary-size(chunk_size), last::binary>> = text
      hash = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      assert {:ok, ref} = LargeText.reference(hash, byte_size(text))
      assert :ok = LargeText.stage(ref)
      assert :ok = LargeText.put_chunk(ref, 0, first)
      assert :ok = LargeText.put_chunk(ref, 1, last)
      assert :ok = LargeText.complete(ref)
      assert {:ok, missing_ref} = LargeText.reference(String.duplicate("a", 64), ref.size)

      message = %{"message_id" => external, "sender_id" => sender, "title" => "Retained Answer", "body" => ref}
      record = %{message: message, origin: origin, accepted_seq: 1, accepted_at: 10,
                 session_handle: "95d328ef-cafc-4967-af96-9c1dc018681f", revision: 1, terminal: nil}
      engine = Engine.rebuild_route_b_index(%Engine{
        persons: %{person => 1}, devices: %{device => %{person: person, revoked: false}},
        messages: %{target => record}, events: %{{person, 1} => %{key: target, kind: :delivery}}
      })
      seed_due_default_target(target, item, device, record)
      seed_due_default_rank(engine, person, item)

      attrs = Attributes.encode(%{visible: true, substantive_revision: 1, origin_result: nil})
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "UPDATE harklight.message_recipients SET attributes=$2 WHERE message_id=$1", [external, attrs])
      chat = Attributes.encode(%{chat_started: false, latest_origin_reply_seq: nil, unread_replies: 0})
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "INSERT INTO harklight.conversations (id,message_id,attributes) VALUES ($1,$1,$2)", [external, chat])
      put_certificate_fact("ordinary_item_availability", {person, item}, {"listening", nil})
      put_certificate_fact("ordinary_item_files", {person, item, 1}, [])
      put_certificate_fact("device_subscription_heads", {person, device}, 1)
      put_certificate_fact("device_subscription_senders", {person, device, 1, sender}, true)

      digest_for = fn item_id ->
        Idempotency.digest("POST", ["items", item_id, "answer"], %{"request_revision" => 1})
      end
      hex_digest = digest_for.(item)
      digest = Base.decode16!(hex_digest, case: :lower)
      conn = Plug.Test.conn(:post, "/v2/items/#{item}/answer")
             |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
      no_projection = fn _ -> flunk("original response replay must not reproject the item") end
      path = ["item", "message", "body"]
      wrong_file_digest = :crypto.hash(:sha256, "wrong retained JSON digest")

      execute_original = fn actor, item_id, operation_key, operation_at, write ->
        with {:ok, :retained} <- Certificates.lock_recipient_device(actor, :self_hosted),
             :ok <- Settings.lock_client_write(person) do
          request_digest = Base.decode16!(digest_for.(item_id), case: :lower)
          Operations.execute_native_client(
            {person, operation_key}, request_digest, operation_at, write, no_projection)
        end
      end

      run = fn capture_ref, file_digest_override ->
        Transaction.run([], fn _ ->
          assert {:ok, %{rows: [[pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
          assert {:ok, %{person: ^person, key: ^device, kind: :device} = actor} =
            Auth.device(conn, {:postgres, :self_hosted})
          write = fn ->
            assert {:ok, %{key: ^target, record: open}} =
              OrdinarySeen.lock_no_comment_target(person, item, external)
            assert {:ok, command} = Writes.recipient_answer_frame(open, key, sender, external, 1, :no_comment)
            assert {:ok, %{"terminal_kind" => "no_comment"}} =
              SeenAnswer.persist_no_comment(item, actor, command, at)
            assert {:ok, %{"rev" => head, "item" => %{
              "item_id" => ^item, "rev" => revision, "request_revision" => 1, "as" => "message",
              "message" => %{"body" => ^ref}, "terminal" => %{"answer" => %{"kind" => "no_comment"}}
            }} = current} = RecipientItems.item(:postgres, actor, item)
            assert head >= revision and revision > 4

            capture = fn ->
              Errors.with_streamed_json(conn, put_in(current, path, capture_ref), fn file, digest ->
                with {:ok, stored} <- LargeText.store_file(file, file_digest_override || digest) do
                  raw = File.read!(file)
                  assert digest == :crypto.hash(:sha256, raw)
                  assert stored.sha256 == Base.encode16(digest, case: :lower)
                  assert stored.size == byte_size(raw)
                  assert raw == JSON.encode!(AttentionServer.ApiVersions.reply(conn, put_in(current, path, text)))
                  {:ok, stored, file}
                end
              end)
            end

            with {:ok, stored, file} <- Projection.capture(capture) do
              refute File.exists?(Path.dirname(file))
              {:ok, 200, {:encoded_json_ref, stored}}
            end
          end

          with {:ok, {200, {:encoded_json_ref, stored}, false}} <-
                 execute_original.(actor, item, key, at, write) do
            {:ok, {pid, stored}}
          end
        end)
      end

      config = [name: nil, pool_size: 1, url: System.fetch_env!("HARKLIGHT_POSTGRES_TEST_URL")]
      reader = start_supervised!({Repo, config}, id: :retained_success_reader)

      with_pg_auth_generation(AuthSchema.supported_generation(), fn ->
        put_certificate_fact("harklight_migration_roster", device, [device, person, "legacy"])

        try do
          before = retained_default_snapshot(person)
          assert {:error, %Projection{key: {:item, ^item}}} = run.(missing_ref, nil)
          assert retained_default_snapshot(person) == before

          assert {:error, :large_text_checksum_mismatch} = run.(ref, wrong_file_digest)
          assert retained_default_snapshot(person) == before
          assert {:ok, %{rows: [[false, false]]}} = Transaction.query("""
            SELECT EXISTS (SELECT 1 FROM harklight.large_texts WHERE sha256=$1),
                   EXISTS (SELECT 1 FROM harklight.large_text_chunks WHERE sha256=$1)
            """, [wrong_file_digest])

          assert {:ok, {writer_pid, storage_ref}} = run.(ref, nil)
          refute Repo.in_transaction?()
          assert %{status: 200} = initial =
            Writes.respond(conn, {:ok, 200, {:encoded_json_ref, storage_ref}, false})
          assert [] = Plug.Conn.get_resp_header(initial, "idempotent-replayed")
          previous = Repo.put_dynamic_repo(reader)

          try do
            committed = retained_default_snapshot(person)
            replay_at = at + Idempotency.retention_ms() + 1
            no_write = fn -> flunk("retained replay must not attempt a fresh target write") end
            assert {:ok, {actor, replay_ref, expected}} = Transaction.run([], fn _ ->
              assert {:ok, %{rows: [[reader_pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
              refute reader_pid == writer_pid
              assert {:ok, %{person: ^person, key: ^device, kind: :device} = actor} =
                Auth.device(conn, {:postgres, :self_hosted})
              assert {:ok, %{rows: [["harklight_app_receipts", ^digest, 200, nil, true, body]]}} =
                Transaction.query("""
                  SELECT namespace,digest,status,expires_at_ms,original_response,response
                  FROM harklight.operation_receipts WHERE person_id=$1 AND origin_key='' AND operation_key=$2
                  """, [person, key])
              assert {:ok, {:encoded_json_ref, ^storage_ref}} = Attributes.decode(body)
              assert {:ok, %{rows: [[raw]]}} = Transaction.query(
                "SELECT body FROM harklight.compatibility_facts WHERE family='harklight_app_receipts' AND address=$1",
                [Attributes.key({person, key})])
              assert {:ok, [^person, ^key, ^hex_digest, 200, ^storage_ref, ^at, 1]} = Attributes.decode(raw)
              assert {:ok, {200, {:encoded_json_ref, ^storage_ref = replay_ref}, true}} =
                execute_original.(actor, item, key, replay_at, no_write)
              assert {:ok, %{"item" => %{"terminal" => %{"answer" => %{"kind" => "no_comment"}}}} = current} =
                RecipientItems.item(:postgres, actor, item)
              {:ok, {actor, replay_ref, JSON.encode!(AttentionServer.ApiVersions.reply(conn, put_in(current, path, text)))}}
            end)
            assert [json_first, json_last] = Enum.to_list(LargeText.raw_stream(replay_ref))
            assert byte_size(json_first) == chunk_size
            assert json_first <> json_last == expected
            assert initial.resp_body == expected
            refute Repo.in_transaction?()
            assert %{status: 200, resp_body: ^expected} = replay =
              Writes.respond(conn, {:ok, 200, {:encoded_json_ref, replay_ref}, true})
            assert ["true"] = Plug.Conn.get_resp_header(replay, "idempotent-replayed")
            assert ["application/json; charset=utf-8"] = Plug.Conn.get_resp_header(replay, "content-type")

            missing_item = "i99"
            target_attempt = make_ref()
            missing_write = fn ->
              send(self(), target_attempt)
              OrdinarySeen.lock_target(person, missing_item)
            end

            assert {:error, :idempotency_conflict} = Transaction.run([], fn _ ->
              execute_original.(actor, missing_item, key, replay_at, missing_write)
            end)
            refute_receive ^target_attempt, 0

            fresh_key = "17e16e67-263a-4577-bde9-ca6cca008c48"
            assert {:error, :not_found} = Transaction.run([], fn _ ->
              execute_original.(actor, missing_item, fresh_key, replay_at, missing_write)
            end)
            assert_receive ^target_attempt, 0

            assert {:error, :unauthorized} = Transaction.run([], fn _ ->
              assert {:ok, %{num_rows: 1}} = Transaction.query(
                "UPDATE harklight.principals SET revoked=true WHERE key=$1", [device])
              execute_original.(actor, missing_item, key, replay_at, no_write)
            end)

            assert {:error, :receipt_unavailable} = Transaction.run([], fn _ ->
              assert {:ok, :retained} = Certificates.lock_recipient_device(actor, :self_hosted)
              assert :ok = Settings.lock_client_write(person)
              # Even a verified reference to the Item text cannot stand in
              # for the captured response recorded by the receipt.
              substitute = Attributes.encode([person, key, hex_digest, 200, ref, at, 1])
              assert {:ok, %{num_rows: 1}} = Transaction.query(
                "UPDATE harklight.compatibility_facts SET body=$2 WHERE family='harklight_app_receipts' AND address=$1",
                [Attributes.key({person, key}), substitute])
              Operations.lookup_person_client(person, key, digest, replay_at, no_projection)
            end)

            # Keep the manifest and chunk length valid so only verification
            # of the complete encoded response detects the damaged bytes.
            assert {:error, :restore_test_chunk} = Transaction.run([], fn _ ->
              hash = Base.decode16!(replay_ref.sha256, case: :lower)
              assert {:ok, %{num_rows: 1}} = Transaction.query("""
                UPDATE harklight.large_text_chunks
                SET bytes=set_byte(bytes, 0, (get_byte(bytes, 0) + 1) % 256)
                WHERE sha256=$1 AND chunk_number=1
                """, [hash])

              send_attempt = make_ref()
              observer = self()

              damaged =
                conn
                |> Plug.Conn.assign(:client_api_request_id, "damaged-receipt")
                |> Plug.Conn.register_before_send(fn attempted ->
                  send(observer, {send_attempt, attempted.status})
                  attempted
                end)

              assert %{status: 500, resp_body: error_body} = response =
                Writes.respond(damaged, {:ok, 200, {:encoded_json_ref, replay_ref}, true})
              assert_receive {^send_attempt, 500}, 0
              refute_receive {^send_attempt, _status}, 0
              assert [] = Plug.Conn.get_resp_header(response, "idempotent-replayed")
              assert {:ok, %{"error" => "internal_error", "request_id" => "damaged-receipt",
                             "retryable" => false}} = JSON.decode_line(error_body <> "\n")
              {:error, :restore_test_chunk}
            end)

            assert Enum.to_list(LargeText.raw_stream(replay_ref)) == [json_first, json_last]
            assert retained_default_snapshot(person) == committed
          after
            Repo.put_dynamic_repo(previous)
          end
        after
          assert {:ok, %{num_rows: 1}} = Transaction.query(
            "DELETE FROM harklight.compatibility_facts WHERE family='harklight_migration_roster' AND address=$1",
            [Attributes.key(device)])
        end
      end)
    end

    defp seed_due_default_target({person, sender, id}, item, device, record) do
      alias AttentionServer.Repository.Postgres.InboxCounts

      %{origin: origin, session_handle: handle, message: message} = record
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.principals (key, person_id, kind, revision)
        VALUES ($1,$2,'agent',1),($3,$2,'device',1)
        """, [origin, person, device])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.origin_sessions (person_id,origin_key,handle) VALUES ($1,$2,$3)",
        [person, origin, handle])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.messages (id,person_id,origin_key,sender_id,message_id,session_handle,
                                       revision,accepted_at_ms,accepted_position,attributes)
        VALUES ($1,$2,$3,$4,$1,$5,1,10,1,$6)
        """, [id, person, origin, sender, handle, Attributes.encode(%{})])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_revisions VALUES ($1,1,10,$2)", [id, Attributes.encode(message)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1,$2,$3,NULL,$4)",
        [id, person, item, Attributes.encode(%{visible: true, substantive_revision: 1})])
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.allocation_highs (person_id,origin_key,session_handle,kind,high)
        VALUES ($1,'','','accepted',1)
        """, [person])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.stream_heads (person_id,origin_key,head) VALUES ($1,'',4)", [person])
      put_certificate_fact(InboxCounts.family(), person, 1)
      put_certificate_fact("client_rank_state", person, [person])
    end

    defp seed_due_default_rank(engine, person, item) do
      alias AttentionServer.{JSON, Placement}
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.InboxRanks

      {items, replies} = Placement.ranking_projection(engine, person)
      entries = Placement.place("baseline", items, [], nil)
      {view, _} = Placement.client_view(engine, person, %{algorithm: "baseline", basis: "selected"}, entries, replies)
      rank = Resources.ranks(engine, person, view)[item]
      rank_row = [person, item, rank["key"], JSON.encode!(rank)]
      put_certificate_fact(InboxRanks.state_family(), person, true)
      put_certificate_fact("client_ranks", {person, item}, rank_row)
      put_certificate_fact("client_rank_keys", {person, item}, [person, item, rank["key"]])
      assert {:ok, {family, address, body}} = InboxRanks.ordered_fact(rank_row)
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
        [family, address, body])
      rank
    end

    defp due_default_ranks(engine, person, item, prior_rank) do
      alias AttentionServer.Placement
      alias AttentionServer.ClientAPI.Resources

      {items, replies} = Placement.ranking_projection(engine, person)
      view = Placement.baseline_view(items)
      {visible, _} = Placement.client_view(engine, person, view, view.entries, replies)
      Resources.ranks(engine, person, visible, Resources.rank_unit_keys(%{item => prior_rank}))
    end

    defp retained_default_snapshot(person) do
      assert {:ok, snapshot} = Transaction.snapshot(fn ->
        rows =
          for table <- ~w(people messages message_recipients answers allocation_highs origin_feed_entries
                          stream_heads stream_changes stream_resource_revisions operation_receipts jobs) do
            column = if table == "people", do: "id", else: "person_id"
            assert {:ok, %{rows: rows}} = Transaction.query(
              "SELECT to_jsonb(row) FROM harklight.#{table} AS row WHERE #{column}=$1 ORDER BY 1", [person])
            rows
          end

        assert {:ok, %{rows: facts}} = Transaction.query(
          "SELECT family,address,body FROM harklight.compatibility_facts ORDER BY family,address", [])
        {:ok, {rows, facts}}
      end)
      snapshot
    end

    defp verify_retained_default_capture(certificate, actor, item, at, expected) do
      alias AttentionServer.JSON
      alias AttentionServer.ClientAPI.{Auth, Errors, Idempotency, Writes}
      alias AttentionServer.Repository.Postgres.SeenAnswer
      alias AttentionServer.Store.AuthSchema

      %{person: person, key: device} = actor
      key = "3ea27a82-8dcc-4b3a-84fa-f5f149c301fb"
      revision = 1
      digest =
        Idempotency.digest("POST", ["items", item, "answer"], %{"request_revision" => revision})
        |> Base.decode16!(case: :lower)

      request_id = "original-default-request"
      original_body = %{"error" => "already_answered", "retryable" => false, "request_id" => request_id}
      original = JSON.encode!(original_body)
      send_attempt = make_ref()
      observer = self()

      conn =
        Plug.Test.conn(:post, "/v2/items/#{item}/answer")
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})
        |> Plug.Conn.assign(:client_api_request_id, request_id)
        |> Plug.Conn.register_before_send(fn attempted ->
          send(observer, {send_attempt, attempted.status})
          attempted
        end)

      body_address = Base.encode16(Attributes.key({person, key}), case: :lower)
      no_projection = fn _ -> flunk("an original response must not be reprojected") end
      before = retained_default_snapshot(person)

      run = fn fail? ->
        Transaction.run([], fn _ ->
          # Keep this fixture's legacy enrollment local to each rollback.
          put_certificate_fact("harklight_auth_schema", 1, [1, AuthSchema.supported_generation(), 0])
          put_certificate_fact("harklight_migration_roster", device, [device, person, "legacy"])
          assert {:ok, %{person: ^person, key: ^device, kind: :device} = principal} =
            Auth.device(conn, {:postgres, :self_hosted})
          assert {:ok, %{key: {^person, sender, external}, record: %{terminal: nil} = record}, :retained} =
            SeenAnswer.lock_certificate_target(principal, :self_hosted, item)
          assert {:ok, nil} = Operations.lookup_person_client(person, key, digest, at, no_projection)
          assert {:ok, %{"type" => "answer_no_comment", "request_revision" => ^revision} = command} =
            Writes.recipient_answer_frame(record, key, sender, external, revision, :no_comment)

          if fail? do
            assert {:ok, _} = Transaction.query("""
              ALTER TABLE harklight.compatibility_facts ADD CONSTRAINT refuse_retained_answer_body
              CHECK (family <> 'harklight_app_receipts' OR address <> decode('#{body_address}', 'hex')) NOT VALID
              """, [])
          end

          write = fn ->
            assert {:ok, expected.outcome} == SeenAnswer.sweep_no_comment_default(item, principal, command, at)
            assert_due_default_projection(person, external, item, expected)

            assert {409, ^original_body} = Errors.error_response(conn, "already_answered")
            {:ok, 409, original_body}
          end

          # Reuse the retained storage primitive inside this certificate fixture.
          case Operations.execute_native_client({person, key}, digest, at, write, no_projection) do
            {:ok, {409, ^original_body, false}} ->
              assert {:ok, {409, {:encoded_json, ^original}, true}} =
                Operations.execute_native_client({person, key}, digest, at,
                  fn -> flunk("replay must not settle the default again") end, no_projection)
              assert {:ok, %{rows: [["harklight_app_receipts", 409, true, nil]]}} = Transaction.query("""
                SELECT namespace,status,original_response,expires_at_ms FROM harklight.operation_receipts
                WHERE person_id=$1 AND operation_key=$2
                """, [person, key])
              assert {:ok, %{rows: []}} = Transaction.query(
                "SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1",
                [Attributes.key({:row, :receipts, {person, device, key}})])
              {:error, :rollback_retained_answer_control}

            {:error, _} = error -> error
          end
        end)
      end

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation, constraint: "refuse_retained_answer_body"}}} =
        run.(true)
      refute_receive {^send_attempt, _status}, 0
      assert retained_default_snapshot(person) == before
      assert {:error, :rollback_retained_answer_control} = run.(false)
      refute_receive {^send_attempt, _status}, 0
      assert retained_default_snapshot(person) == before
    end

    defp assert_due_default_projection(person, external, item, expected) do
      alias AttentionServer.JSON
      alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks, Streams}

      %{origin: origin, resource: resource, terminal: terminal, entry: entry, ranks: ranks} = expected
      assert {:ok, %{rows: [[stored]]}} = Transaction.query(
        "SELECT terminal FROM harklight.messages WHERE person_id=$1 AND message_id=$2", [person, external])
      assert {:ok, ^terminal} = Attributes.decode(stored)
      assert {:ok, %{rows: [[stored]]}} = Transaction.query(
        "SELECT body FROM harklight.origin_feed_entries WHERE person_id=$1 AND origin_key=$2 AND position=1",
        [person, origin])
      assert {:ok, ^entry} = Attributes.decode(stored)
      assert {:ok, %{"unresolved" => 0}} = InboxCounts.read(person)
      assert :ok = InboxRanks.verify_order(&Transaction.query/2, person, ranks)
      expected_rank =
        for {^item, rank} <- ranks, do: [Attributes.encode([person, item, rank["key"], JSON.encode!(rank)])]
      assert {:ok, %{rows: ^expected_rank}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='client_ranks' AND address=$1",
        [Attributes.key({person, item})])
      assert {:ok, [%{kind: "counts"}, %{kind: "item", resource_id: ^resource}], false, 7} =
        Streams.person_page(person, 4, 20)
      assert {:ok, [%{kind: "message", resource_id: ^resource}], false, 1} =
        Streams.agent_page({person, origin}, 0, 20, nil, true)
    end

    @tag :tmp_dir
    test "routed Bulk Seen and staged Answer recheck PostgreSQL device authority", %{tmp_dir: dir} do
      alias AttentionServer.{BrowserAuth, DeviceIdentity, DeviceProof, JSON, Relay, TLSFixtures}
      alias AttentionServer.ClientAPI.{Auth, Resources, Router}
      alias AttentionServer.Repository.Postgres.{BulkSeen, Identities, SeenAnswer}
      alias AttentionServer.Store.AuthSchema

      certificates = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certificates) end)
      der = TLSFixtures.certificate_der!(certificates, "a1")
      assert {:ok, device} = DeviceIdentity.from_certificate(der)
      person = "seen-http-account"
      origin = "seen-http-origin"
      native = "seen-http-native"
      sender = "app:synthetic"
      relay = start_supervised!({Relay, [store_path: Path.join(dir, "seen.sqlite3")]})
      assert :ok = Relay.setup_person(relay, person)
      for key <- [device, origin], do: assert(:ok = Relay.setup_device(relay, person, key))
      assert :ok = Relay.setup_sender(relay, origin, sender)
      assert :ok = Relay.setup_sender(relay, device, sender)

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      for key <- [device, origin, native] do
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
          [key, person])
      end
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.sender_grants VALUES ($1,$2)", [device, sender])

      for index <- 1..2 do
        id = "seen-http-#{index}"
        key = {person, sender, id}
        send = %{"v" => 1, "type" => "forward",
                 "op_id" => "a27778ae-25bb-4c79-a39a-f05d1516fbd#{index}",
                 "message" => %{"sender_id" => sender, "message_id" => id, "created_at" => 1,
                                "title" => "Synthetic Seen fixture"}}
        assert {:ok, wire} = Relay.request_line(relay, origin, JSON.encode!(send) <> "\n")
        assert {:ok, %{"type" => "ok"}} = JSON.decode_line(wire)

        engine = :sys.get_state(relay).store.engine
        record = Map.fetch!(engine.messages, key)
        attributes = Map.take(record, [:revision_accepted_at, :revisions, :files_by_revision])
        assert {:ok, _} = Transaction.query("""
          INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id,
                                          revision, accepted_at_ms, accepted_position, attributes)
          VALUES ($1,$2,$3,$4,$1,1,$5,$6,$7)
          """, [id, person, origin, sender, record.accepted_at, record.accepted_seq,
                 Attributes.encode(attributes)])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.message_revisions VALUES ($1,1,$2,$3)",
          [id, record.accepted_at, Attributes.encode(record.message)])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.message_recipients VALUES ($1,$2,$3,NULL,$4)",
          [id, person, Resources.item_id(record), Attributes.encode(%{visible: true, substantive_revision: 1})])

        if bounce = engine.bounce_revisions[key] do
          put_certificate_fact("bounce_revisions", {:row, :bounce_revisions, key}, bounce)
        end
      end

      bearer = BrowserAuth.new_secret()
      hash = bearer |> DeviceProof.digest() |> Base.decode16!(case: :lower)
      put_certificate_fact("client_rank_state", person, [person])
      put_certificate_fact(AttentionServer.Repository.Postgres.InboxRanks.state_family(), person, true)
      put_bulk_seen_preparation(person)
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.auth_sessions
          (token_hash, person_id, principal_key, kind, principal_revision, attributes)
        VALUES ($1,$2,$3,'native',1,$4)
        """, [hash, person, native, Attributes.encode(%{pending: true})])

      row = fn item, revision -> %{"item_id" => item, "request_revision" => revision} end
      request = fn items ->
        Plug.Test.conn(:post, "/v2/items/seen", JSON.encode!(%{"items" => items}))
        |> Plug.Conn.put_req_header("content-type", "application/json")
      end
      certificate = fn items ->
        request.(items)
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})
        |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
      end
      bearer_request = fn items ->
        request.(items) |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
      end
      flags = %{shared_messages: false, groups: false}
      certificate_auth = {:certificate, :self_hosted}
      old = Router.init(relay: relay, auth: :device)
      postgres = Router.init(relay: nil, repository: :postgres, auth: :device, deployment_mode: :self_hosted)
      web = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, nil},
        deployment_mode: :self_hosted)
      capability = %{shared?: false, groups?: false}
      op = "11d1330f-d551-4e38-b0c1-8169df661da3"

      with_pg_auth_generation(AuthSchema.supported_generation(), fn ->
        malformed = [row.("i1", 1), row.("i2", 0)]
        for opts <- [old, postgres] do
          response = Router.call(certificate.(malformed), opts)
          assert %{status: 400, resp_body: validation} = response
          assert {:ok, %{"error" => "invalid_field", "field" => "items", "retryable" => false}} =
            JSON.decode_line(validation <> "\n")
        end
        assert %{status: 401} = Router.call(request.([]), postgres)
        assert %{status: 403, assigns: %{client_api_error: "forbidden"}} =
          Router.call(bearer_request.([row.("i2", 1)]), web)

        mixed = [row.("i1", 2), row.("shared_missing", 1), row.("i" <> <<0>> <> "absent", 1),
                 row.("i1", 1), row.("i1", 1)]
        assert %{status: 200, resp_body: outcomes} = Router.call(certificate.(mixed), old)
        assert %{status: 200, resp_body: ^outcomes} = Router.call(certificate.(mixed), postgres)
        assert {:ok, %{"results" => results}} = JSON.decode_line(outcomes <> "\n")
        assert Enum.map(results, & &1["outcome"]) == ~w(stale ineligible ineligible marked already_seen)

        assert {:ok, admitted} = Auth.device(certificate.([]), {:postgres, :self_hosted})
        answer_target = fn actor, item ->
          Transaction.run([], fn _ -> SeenAnswer.lock_certificate_target(actor, :self_hosted, item) end)
        end

        assert {:error, :transaction_required} =
          SeenAnswer.lock_certificate_target(admitted, :self_hosted, "i2")
        assert {:error, :unauthorized} = answer_target.(%{admitted | person: "synthetic-two"}, "i2")
        assert {:error, :not_found} = answer_target.(admitted, "i" <> <<0>> <> "absent")

        assert {:error, :authority_fixture} = Transaction.run([], fn _ ->
          assert {:ok, %{key: {^person, ^sender, "seen-http-2"}}, :recent} =
            SeenAnswer.lock_certificate_target(admitted, :self_hosted, "i2")

          assert_row_locked = fn sql, id ->
            check = Task.async(fn ->
              Transaction.run([], fn _ -> Transaction.query(sql, [id]) end)
            end)

            assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
              Task.await(check)
          end

          assert_row_locked.("SELECT key FROM harklight.principals WHERE key=$1 FOR UPDATE NOWAIT", device)
          assert_row_locked.("SELECT id FROM harklight.people WHERE id=$1 FOR SHARE NOWAIT", person)

          for phase <- ["legacy", "pending"] do
            put_certificate_fact("harklight_migration_roster", device, [device, person, phase])
            assert {:ok, %{item: "i2"}, :retained} =
              SeenAnswer.lock_certificate_target(admitted, :self_hosted, "i2")
            assert {:error, :unauthorized} =
              SeenAnswer.lock_certificate_target(admitted, :saas, "i2")
          end

          put_certificate_fact("harklight_migration_roster", device, [device, person, "activated"])
          assert {:error, :unauthorized} =
            SeenAnswer.lock_certificate_target(admitted, :self_hosted, "i2")
          {:error, :authority_fixture}
        end)
        assert {:ok, _} = Transaction.query(
          "UPDATE harklight.people SET delivery_state='STOPPED' WHERE id=$1", [person])
        assert %{status: 403, assigns: %{client_api_error: "account_paused"}} =
          Router.call(certificate.([row.("i2", 1)]), postgres)
        assert :ineligible = BulkSeen.run_row(admitted, certificate_auth, "i2", 1, capability, flags, op, 5)
        assert {:error, :account_paused} = answer_target.(admitted, "i2")

        assert {:ok, _} = Transaction.query(
          "UPDATE harklight.people SET delivery_state='RESTORED' WHERE id=$1", [person])
        assert {:ok, _} = Transaction.query(
          "UPDATE harklight.principals SET revoked=true WHERE key=$1", [device])
        assert :ineligible = BulkSeen.run_row(admitted, certificate_auth, "i2", 1, capability, flags, op, 5)
        assert {:error, :unauthorized} = answer_target.(admitted, "i2")
        assert %{status: 401} = rejected = Router.call(certificate.([row.("i2", 1)]), postgres)
        assert Plug.Conn.get_resp_header(rejected, "connection") == ["close"]

        update_session = fn pending ->
          assert {:ok, _} = Transaction.query(
            "UPDATE harklight.auth_sessions SET attributes=$2 WHERE token_hash=$1",
            [hash, Attributes.encode(%{pending: pending})])
        end
        update_session.(false)
        assert {:ok, admitted_native} = Auth.web(bearer_request.([]), Identities, :postgres)
        update_session.(true)
        assert :ineligible = BulkSeen.run_row(admitted_native, :web, "i2", 1, capability, flags, op, 5)
        update_session.(false)
        assert %{status: 200, resp_body: response} = Router.call(bearer_request.([row.("i2", 1)]), web)
        assert {:ok, %{"results" => [%{"outcome" => "marked"}]}} = JSON.decode_line(response <> "\n")

        me = Plug.Test.conn(:get, "/v2/me") |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
        assert %{status: 200, resp_body: body} = Router.call(me, web)
        assert {:ok, %{"features" => %{"bulk_seen" => true}}} = JSON.decode_line(body <> "\n")
      end)
    end

    test "inbox rank pages require completed projection and seek within one person's bytewise order" do
      alias AttentionServer.JSON
      alias AttentionServer.Repository.Postgres.InboxRanks

      person = "rank-fixture"
      other = "rank-fixture-neighbor"
      unready = "rank-fixture-unready"

      for {owner, item, key} <- [{person, "i9", "1a"}, {other, "i7", "1A"}, {unready, "i8", "1A"},
                                {person, "i3", "1A"}, {person, "i4", "1Ab"}] do
        assert {:ok, {family, address, body}} = InboxRanks.ordered_fact(
          [owner, item, key, JSON.encode!(%{"key" => key})]
        )
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
          [family, address, body]
        )
      end

      assert {:error, :transaction_required} = InboxRanks.page(person, nil, 1)
      assert {:error, :storage_unavailable} =
               Transaction.snapshot(fn -> InboxRanks.page(person, nil, 1) end)

      for owner <- [person, other, "rank-fixture-empty"] do
        assert {:ok, {family, address, body}} = InboxRanks.ready_fact([owner])
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)",
          [family, address, body]
        )
      end

      assert {:ok, {[{"i3", "1A"}, {"i4", "1Ab"}], true}} =
               Transaction.snapshot(fn -> InboxRanks.page(person, nil, 2) end)
      assert {:ok, {[{"i9", "1a"}], false}} =
               Transaction.snapshot(fn -> InboxRanks.page(person, "1Ab", 2) end)
      assert {:ok, {[{"i7", "1A"}], false}} =
               Transaction.snapshot(fn -> InboxRanks.page(other, nil, 2) end)
      assert {:ok, {[], false}} =
               Transaction.snapshot(fn -> InboxRanks.page("rank-fixture-empty", nil, 2) end)
      assert {:error, :storage_unavailable} =
               Transaction.snapshot(fn -> InboxRanks.page(unready, nil, 2) end)
    end

    test "group projection scopes pending invitations and rosters to the viewer's organizations" do
      alias AttentionServer.Repository.Postgres.GroupList

      statements = [
        {"INSERT INTO harklight.people (id, profile) VALUES ('group-viewer', '{}'), ('group-hosted', '{}'), ('group-manager', $1)",
         [Attributes.encode(%{"display_name" => "Example manager", "handle" => "manager"})]},
        {"INSERT INTO harklight.hosted_accounts (external_ref, person_id, attributes) VALUES ('group-fixture', 'group-hosted', $1)",
         [Attributes.encode(%{label: "Example hosted member"})]},
        {"INSERT INTO harklight.organizations (id, hosted_ref) VALUES ('group-org', NULL), ('group-hosted-org', 'example'), ('group-other-org', NULL)", []},
        {"INSERT INTO harklight.organization_members VALUES ('group-org', 'group-viewer'), ('group-hosted-org', 'group-viewer'), ('group-hosted-org', 'group-hosted')", []},
        {"""
         INSERT INTO harklight.groups (id, organization_id, manager_id, name, hosted_ref) VALUES
           ('active-hosted', 'group-hosted-org', NULL, 'Planning', 'example-hosted'),
           ('managed', 'group-org', 'group-viewer', 'Managed', NULL),
           ('pending-local', 'group-org', 'group-manager', 'Review', NULL),
           ('accepted-local', 'group-org', 'group-manager', 'Accepted', NULL),
           ('outside', 'group-other-org', 'group-manager', 'Outside', NULL)
         """, []},
        {"""
         INSERT INTO harklight.group_members (group_id, person_id, muted) VALUES
           ('active-hosted', 'group-viewer', true),
           ('active-hosted', 'group-hosted', false),
           ('pending-local', 'group-manager', false)
         """, []},
        {"""
         INSERT INTO harklight.group_invitations (id, group_id, person_id, state) VALUES
           ('pending', 'pending-local', 'group-viewer', 'pending'),
           ('accepted', 'accepted-local', 'group-viewer', 'accepted'),
           ('outside', 'outside', 'group-viewer', 'pending')
         """, []},
        {"INSERT INTO harklight.stream_heads (person_id, origin_key, head, floor) VALUES ('group-viewer', '', 65, 62)", []}
      ]

      for {sql, params} <- statements, do: assert({:ok, _} = Transaction.query(sql, params))

      flags = %{shared_messages: true, groups: true}
      assert {:ok, {65, groups}} = Transaction.snapshot(fn -> GroupList.read("group-viewer", flags) end)
      assert [hosted, managed, pending] = Enum.sort_by(groups, & &1.id)
      assert %{id: "active-hosted", visible?: true, muted: true, manager: nil,
        invitation: nil, members: [hosted_member, viewer]} = hosted
      assert hosted_member == %{"id" => "group-hosted", "kind" => "person",
        "display_name" => "Example hosted member", "handle" => nil}
      assert viewer == %{"id" => "group-viewer", "kind" => "person",
        "display_name" => "Harklight person", "handle" => nil}

      assert %{id: "managed", visible?: true, muted: nil, manager: ^viewer,
        invitation: nil, members: []} = managed
      assert %{id: "pending-local", visible?: false, muted: nil, members: [],
        invitation: "pending", manager: manager} = pending
      assert manager == %{"id" => "group-manager", "kind" => "person",
        "display_name" => "Example manager", "handle" => "manager"}
      assert {:error, :not_found} = Transaction.snapshot(fn -> GroupList.read("group-manager", flags) end)
      assert {:error, :not_found} = GroupList.read("group-viewer", %{flags | groups: false})
    end

    test "shared large text verifies actual multi-chunk bytes before bounded reads" do
      alias AttentionServer.Repository.Postgres.LargeText

      chunk = LargeText.chunk_bytes()
      parts = [:binary.copy("a", chunk), :binary.copy("b", chunk), "final UTF-8 text ☃"]
      [first, middle, last] = parts
      hash = :crypto.hash(:sha256, parts) |> Base.encode16(case: :lower)
      size = 2 * chunk + byte_size(last)
      assert size > 2 * 1024 * 1024
      assert {:ok, ref} = LargeText.reference(hash, size)
      assert {:ok, wrong_size} = LargeText.reference(hash, size + 1)

      assert :ok = LargeText.stage(ref)
      assert {:error, :large_text_conflict} = LargeText.stage(wrong_size)
      assert :ok = LargeText.put_chunk(ref, 0, first)
      assert :ok = LargeText.put_chunk(ref, 0, first)
      assert {:error, :large_text_conflict} = LargeText.put_chunk(ref, 0, middle)
      assert {:error, :invalid_large_text_chunk} = LargeText.put_chunk(ref, 1, last)
      assert {:error, :not_found} = LargeText.read_chunk(ref, 0)
      assert {:error, :incomplete_large_text} = LargeText.complete(ref)
      assert :ok = LargeText.put_chunk(ref, 1, middle)
      assert :ok = LargeText.put_chunk(ref, 2, last)
      assert :ok = LargeText.complete(ref)
      assert :ok = LargeText.complete(ref)
      assert :ok = LargeText.stage(ref)
      assert :ok = LargeText.put_chunk(ref, 2, last)

      observer = self()
      query = fn query, [_, ^size, number, true] = params ->
        send(observer, {:chunk_query, number})
        Transaction.query(query, params)
      end

      assert {:ok, ^middle} = LargeText.read_chunk(ref, 1, query)
      assert_receive {:chunk_query, 1}
      refute_received {:chunk_query, _}
      assert {:ok, ^last} = LargeText.read_chunk(ref, 2)
      assert {:error, :not_found} = LargeText.read_chunk(ref, 3)
      assert {:error, :not_found} = LargeText.read_chunk(wrong_size, 0)
    end

    test "matching length with the wrong digest remains unpublished" do
      alias AttentionServer.Repository.Postgres.LargeText

      hash = :crypto.hash(:sha256, "expected") |> Base.encode16(case: :lower)
      assert {:ok, ref} = LargeText.reference(hash, 8)
      assert :ok = LargeText.stage(ref)
      assert :ok = LargeText.put_chunk(ref, 0, "replaced")
      assert {:error, :large_text_checksum_mismatch} = LargeText.complete(ref)
      assert {:error, :not_found} = LargeText.read_chunk(ref, 0)
    end

    @tag :tmp_dir
    test "authorized ordinary history streams PostgreSQL text with FORMAT32 wire bytes", %{tmp_dir: dir} do
      alias AttentionServer.{JSON, LargeData}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.LargeText

      size = LargeText.chunk_bytes()
      # Split multibyte UTF-8 across both database chunk boundaries.
      parts = [
        :binary.copy("a", size - 1) <> <<0xF0>>,
        <<0x9F, 0x92, 0xA1>> <> :binary.copy("b", size - 4) <> <<0xC3>>,
        <<0xA9, 0x22, 0x5C, 0x0A, 0x09, 0x01>>
      ]

      digest = :crypto.hash(:sha256, parts)
      length = IO.iodata_length(parts)
      assert length > 2 * 1024 * 1024
      hex = Base.encode16(digest, case: :lower)
      assert {:ok, reference} = LargeText.reference(hex, length)
      assert :ok = LargeText.stage(reference)

      for {part, index} <- Enum.with_index(parts) do
        assert :ok = LargeText.put_chunk(reference, index, part)
      end

      person = "synthetic-large-text-person"
      origin = "synthetic-large-text-origin"
      body = %{"title" => "Historical text", "body" => reference}
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [origin, person]
               )

      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms, accepted_position)
                 VALUES ('large-text-item', $1, $2, 'app:fixture', 'historical', 1, 20, 9)
                 """,
                 [person, origin]
               )

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_revisions VALUES ('large-text-item', 1, 20, $1)",
                 [Attributes.encode(body)]
               )

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_recipients (message_id, person_id, item_id) VALUES ('large-text-item', $1, 'i9')",
                 [person]
               )

      assert {:error, :not_found} = RecipientItems.fetch(:postgres, "another-person", "i9")
      assert {:ok, {^person, "app:fixture", "historical"}, %{message: ^body}} =
               RecipientItems.fetch(:postgres, person, "i9")

      wire = %{"message" => body}
      assert_raise ArgumentError, "large text unavailable", fn ->
        wire |> JSON.encode_stream() |> Stream.run()
      end

      assert :ok = LargeText.complete(reference)
      path = Path.join(dir, "format32-body")
      File.write!(path, parts)
      source = %LargeData.Ref{id: hex, sha256: hex, size: length, path: path}
      legacy_wire = %{"message" => %{body | "body" => source}}
      assert streamed_signature(wire) == streamed_signature(legacy_wire)

      # Synthetic out-of-band corruption keeps the length and publication
      # marker, but must abort encoding before it closes the JSON string.
      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.large_text_chunks SET bytes = $2 WHERE sha256 = $1 AND chunk_number = 2",
                 [digest, <<0xA9, 0x22, 0x5C, 0x0A, 0x09, 0x02>>]
               )

      assert_raise ArgumentError, "large text checksum mismatch", fn ->
        wire |> JSON.encode_stream() |> Stream.run()
      end
    end

    defp streamed_signature(wire) do
      {hash, length} =
        wire
        |> AttentionServer.JSON.encode_stream()
        |> Enum.reduce({:crypto.hash_init(:sha256), 0}, fn segment, {hash, length} ->
          assert byte_size(segment) <= 6 * 64 * 1024
          {:crypto.hash_update(hash, segment), length + byte_size(segment)}
        end)

      {:crypto.hash_final(hash), length}
    end

    @tag :tmp_dir
    test "isolated HTTP sends two retained messages sharing one FORMAT32 large value", %{tmp_dir: dir} do
      alias AttentionServer.{BrowserAuth, JSON, LargeData, Relay}
      alias AttentionServer.ClientAPI.Reads
      alias AttentionServer.Repository.Postgres.LargeText

      {relay, _browser, _backend, cookie, principal} = browser_fixture(dir)
      person = principal.person
      origin = "synthetic-transport-origin"
      assert :ok = Relay.setup_device(relay, person, origin)
      assert :ok = Relay.setup_sender(relay, origin, "app:fixture")
      chunk = LargeText.chunk_bytes()
      text = :binary.copy("x", chunk - 1) <> "💡" <> :binary.copy("y", chunk) <> "\"\\\n"
      assert byte_size(text) > 2 * 1024 * 1024

      source =
        for number <- [1, 2] do
          id = "retained-text-#{number}"
          frame = %{
            "v" => 1,
            "type" => "forward",
            "op_id" => "00000000-0000-4000-8000-00000000081#{number}",
            "session_handle" => "10000000-0000-4000-8000-000000000081",
            "message" => %{
              "sender_id" => "app:fixture",
              "message_id" => id,
              "created_at" => 1,
              "title" => "Historical #{number}",
              "body" => text
            }
          }

          assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(frame) <> "\n")
          assert {:ok, %{"type" => "ok", "seq" => ^number}} = JSON.decode_line(reply)
          item = "i#{number}"
          assert {:ok, %{"item" => %{"message" => %{"body" => %LargeData.Ref{}} = message}}} =
                   Reads.item(relay, principal, item)
          {id, item, number, message}
        end

      [{_, _, _, %{"body" => source_ref}}, {_, _, _, %{"body" => shared_ref}}] = source
      assert source_ref == shared_ref
      assert :ok = LargeData.verify(source_ref)
      assert {:ok, ref} = LargeText.reference(source_ref.sha256, source_ref.size)
      assert :ok = LargeText.stage(ref)
      for {bytes, ordinal} <- source_ref.path |> File.stream!([], chunk) |> Enum.with_index() do
        assert :ok = LargeText.put_chunk(ref, ordinal, bytes)
      end
      assert :ok = LargeText.complete(ref)

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [origin, person]
               )

      for {id, item, number, message} <- source do
        assert {:ok, _} =
                 Transaction.query(
                   """
                   INSERT INTO harklight.messages
                     (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms, accepted_position)
                   VALUES ($1, $2, $3, 'app:fixture', $1, 1, 1, $4)
                   """,
                   [id, person, origin, number]
                 )
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.message_revisions VALUES ($1, 1, 1, $2)",
                   [id, Attributes.encode(%{message | "body" => ref})]
                 )
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.message_recipients (message_id, person_id, item_id) VALUES ($1, $2, $3)",
                   [id, person, item]
                 )
      end

      other_cookie = "synthetic-other-valid-session"
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ('transport-other')", [])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ('transport-other-owner', 'transport-other', 'owner', 1)",
                 []
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.auth_sessions
                   (token_hash, person_id, principal_key, kind, principal_revision)
                 VALUES ($1, 'transport-other', 'transport-other-owner', 'browser', 1)
                 """,
                 [BrowserAuth.hash(other_cookie)]
               )

      assert {:ok, _} = Application.ensure_all_started(:inets)
      listener = start_supervised!({Bandit, plug: {LargeTextTransportFixture, self()}, ip: {127, 0, 0, 1}, port: 0})
      assert {:ok, {_, port}} = ThousandIsland.listener_info(listener)
      spools = Path.join(System.tmp_dir!(), "harklight-json-response-*")
      existing_spools = Path.wildcard(spools)
      for {_, item, _, message} <- source do
        assert {200, headers, body} = request_retained_text(port, item, cookie)
        assert {~c"content-type", ~c"application/json; charset=utf-8"} in headers
        assert :crypto.hash(:sha256, body) ==
                 :crypto.hash(:sha256, JSON.encode!(%{"message" => message}))
      end
      assert {404, _, denied} = request_retained_text(port, "i1", other_cookie)
      assert {:ok, %{"error" => "not_found"}} = JSON.decode_line(denied <> "\n")

      digest = Base.decode16!(ref.sha256, case: :lower)
      assert {:ok, _} =
               Transaction.query("DELETE FROM harklight.large_text_chunks WHERE sha256 = $1 AND chunk_number = 2", [digest])
      assert {500, _, error} = request_retained_text(port, "i1", cookie)
      assert {:ok, %{"error" => "internal_error"}} = JSON.decode_line(error <> "\n")
      assert Path.wildcard(spools) == existing_spools
    end

    defp request_retained_text(port, item, cookie) do
      url = String.to_charlist("http://127.0.0.1:#{port}/v2/items/#{item}")
      headers = [{~c"cookie", String.to_charlist("__Host-harklight=" <> cookie)}]
      assert {:ok, {{_, status, _}, headers, body}} =
               :httpc.request(:get, {url, headers}, [timeout: 15_000], [body_format: :binary])
      assert_receive :large_text_response_finished, 2_000
      {status, headers, body}
    end

    @tag :tmp_dir
    test "ordinary PostgreSQL revision preserves historical body, file refs, head and ETag", %{tmp_dir: dir} do
      alias AttentionServer.{JSON, LargeData, Relay}
      alias AttentionServer.ClientAPI.{Resources, Router}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.LargeText

      {relay, _browser, backend, cookie, principal} = browser_fixture(dir, shared_messages: true, groups: true)
      %{person: person, key: owner} = principal
      assert :ok = Relay.replace_hosted_organization(relay, "revision-fixture-org", [person])
      origin = "synthetic-revision-origin"
      assert :ok = Relay.setup_device(relay, person, origin)
      assert :ok = Relay.setup_sender(relay, origin, "app:fixture")

      long = :binary.copy("x", 2 * 1024 * 1024 + 1) <> " 💡"
      message = %{"sender_id" => "app:fixture", "message_id" => "history", "created_at" => 1, "title" => "First", "body" => long, "mementos" => ["topline:history", "", "topline:history"]}
      first = %{
        "type" => "forward",
        "op_id" => "00000000-0000-4000-8000-000000000091",
        "session_handle" => "10000000-0000-4000-8000-000000000091",
        "message" => message,
        "files" => [%{"name" => "history.bin", "data_base64" => Base.encode64(<<0, 255>>)}]
      }
      later = %{
        "type" => "conversation_revise",
        "op_id" => "00000000-0000-4000-8000-000000000092",
        "sender_id" => "app:fixture",
        "message_id" => "history",
        "base_revision" => 1,
        "message" => %{message | "title" => "Second", "body" => "Current"}
      }

      for frame <- [first, later] do
        assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(Map.put(frame, "v", 1)) <> "\n")
        assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      end

      path = "/v2/items/i1/revisions/1"
      opts = Router.init(relay: relay, auth: {:browser, backend, nil})
      request = browser_request(:get, path, cookie)
      assert %{status: 200, resp_body: expected} = original = Router.call(request, opts)
      assert [etag] = Plug.Conn.get_resp_header(original, "etag")
      assert {:ok, %{"rev" => head, "revision" => %{"files" => files}}} = JSON.decode_line(expected <> "\n")
      assert [%{"file_id" => "fi1.1.0", "name" => "history.bin", "size" => 2}] = files

      engine = :sys.get_state(relay).store.engine
      key = {person, "app:fixture", "history"}
      record = Map.fetch!(engine.messages, key)
      assert record.revision == 2
      assert %LargeData.Ref{} = ref = record.revisions[1]["body"]
      assert Resources.revision_file_refs(1, 1, record.files_by_revision[1], engine.uploads) == files
      assert {:ok, pg_ref} = LargeText.reference(ref.sha256, ref.size)
      assert :ok = LargeText.stage(pg_ref)
      for {bytes, ordinal} <- ref.path |> File.stream!([], LargeText.chunk_bytes()) |> Enum.with_index() do
        assert :ok = LargeText.put_chunk(pg_ref, ordinal, bytes)
      end
      assert :ok = LargeText.complete(pg_ref)

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [origin, person]
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms, accepted_position)
                 VALUES ('revision-item', $1, $2, 'app:fixture', 'history', 2, 1, 1)
                 """,
                 [person, origin]
               )

      for {revision, body} <- [{1, %{record.revisions[1] | "body" => pg_ref}}, {2, record.revisions[2]}] do
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.message_revisions VALUES ('revision-item', $1, 1, $2)",
                   [revision, Attributes.encode(body)]
                 )
      end

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_recipients (message_id, person_id, item_id, attributes) VALUES ('revision-item', $1, 'i1', $2)",
                 [person, Attributes.encode(%{visible: true})]
               )
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)", [person, head])

      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil})
      read = &Router.call(&1, postgres)
      enabled = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil},
        shared_messages: true, groups: true)
      group_disabled = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil},
        shared_messages: true)

      assert %{status: 503} = read.(request)
      address = Attributes.key({person, "i1", 1})
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.compatibility_facts VALUES ('ordinary_revision_files', $1, $2)", [
                 address, Attributes.encode(files)
               ])

      assert %{status: 200, resp_body: actual} = response = read.(request)
      assert :crypto.hash(:sha256, actual) == :crypto.hash(:sha256, expected)
      refute actual =~ "mementos"
      assert {:ok, %{"revision" => %{"message" => %{"mementos" => ["topline:history", "", "topline:history"]}}}} =
        Transaction.snapshot(fn -> AttentionServer.Repository.Postgres.Items.recipient_revision(person, "i1", 1, true) end)
      assert [^etag] = Plug.Conn.get_resp_header(response, "etag")
      assert ["private, no-cache"] = Plug.Conn.get_resp_header(response, "cache-control")
      conditional = Plug.Conn.put_req_header(request, "if-none-match", "W/" <> etag)
      assert %{status: 304, resp_body: ""} = read.(conditional)
      for n <- ["x", "0", "3", "9223372036854775808"] do
        assert %{status: 404} = read.(browser_request(:get, "/v2/items/i1/revisions/#{n}", cookie))
      end
      assert {:error, :not_found} = RecipientItems.revision(:postgres, "other-person", "i1", 1)
      assert %{status: 503} = read.(browser_request(:get, "/v2/items/i1/revisions/2", cookie))
      assert %{status: 404} = read.(browser_request(:get, "/v2/items/i1", cookie))
      assert %{status: 404} = read.(browser_request(:get, "/v2/items/shared_fixture/revisions/1", cookie))
      assert %{status: 400, assigns: %{client_api_error: "invalid_field"}} =
               read.(Plug.Conn.put_req_header(request, "harklight-features", "invalid"))
      assert %{status: 400, assigns: %{client_api_error: "unsupported"}} =
               read.(Plug.Conn.put_req_header(request, "harklight-features", "shared_messages"))

      shared = Plug.Conn.put_req_header(request, "harklight-features", "shared_messages")
      groups = Plug.Conn.put_req_header(request, "harklight-features", "shared_messages, groups")
      assert %{status: 400, assigns: %{client_api_error: "unsupported"}} = Router.call(groups, group_disabled)
      assert %{status: 503} = Router.call(shared, enabled)
      put_certificate_fact("shared_read_access", person, false)
      assert %{status: 400, assigns: %{client_api_error: "unsupported"}} = Router.call(shared, enabled)
      put_certificate_fact("shared_read_access", person, true)

      for conn <- [request, shared, groups] do
        assert %{status: 200, resp_body: ^expected} = source = Router.call(conn, opts)
        assert %{status: 200, resp_body: ^expected} = target = Router.call(conn, enabled)
        assert [^etag] = Plug.Conn.get_resp_header(source, "etag")
        assert [^etag] = Plug.Conn.get_resp_header(target, "etag")
        cached = Plug.Conn.put_req_header(conn, "if-none-match", etag)
        assert %{status: 304, resp_body: ""} = Router.call(cached, opts)
        assert %{status: 304, resp_body: ""} = Router.call(cached, enabled)
      end

      assert {:ok, _} = Transaction.query(
        """
        INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id, kind, revision, accepted_at_ms)
        VALUES ('history', $1, $2, 'app:fixture', 'history', 'shared', 1, 1)
        """, [person, origin])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_revisions VALUES ('history', 1, 1, $1)",
        [Attributes.encode(%{"title" => "Shared history"})])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ('history', $1, 'i99', NULL, $2)",
        [person, Attributes.encode(%{visible: true})])
      assert {:error, :not_found} = RecipientItems.fetch(:postgres, person, "i99")
      assert {:error, :not_found} = RecipientItems.revision(:postgres, person, "i99", 1)
      assert %{status: 404} = read.(browser_request(:get, "/v2/items/i99/revisions/1", cookie))

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.message_recipients SET attributes = $2 WHERE person_id = $1", [
                 person, Attributes.encode(%{visible: false})
               ])
      assert %{status: 404} = read.(conditional)
      assert {:ok, _} = Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [owner])
      assert %{status: 401} = read.(conditional)
    end

    @tag :tmp_dir
    test "a FORMAT32 browser cookie keeps its principal after projection to PostgreSQL", %{tmp_dir: dir} do
      alias AttentionServer.DashboardBrowserSession
      alias AttentionServer.JSON
      alias AttentionServer.ClientAPI.{Auth, Router}
      alias AttentionServer.Repository.{CommittedRead, Postgres.Identities}

      {relay, browser, backend, cookie, principal} = browser_fixture(dir)
      %{person: person, key: key, owner_revision: revision, session_id: hash} = principal
      conn = browser_request(:get, "/v2/me", cookie)

      assert {:ok, ^principal} = Auth.web(conn, Identities, :postgres)
      # Exercise the browser authentication seam in the real router. Both
      # requests still use the FORMAT32 relay for the /me projection.
      sqlite_opts = Router.init(relay: relay, auth: {:browser, backend, nil})
      postgres_opts = Router.init(relay: relay, auth: {:browser, Identities, nil})
      assert %{status: 200, resp_body: body} = Router.call(conn, sqlite_opts)
      assert %{status: 200, resp_body: ^body} = Router.call(conn, postgres_opts)

      postgres_web = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, nil},
        deployment_mode: :saas)
      assert %{status: 200, resp_body: postgres_body} = Router.call(conn, postgres_web)
      assert {:ok, %{"features" => features}} = JSON.decode_line(postgres_body <> "\n")
      refute Map.has_key?(features, "bulk_seen")

      bulk = browser_request(:post, "/v2/items/seen", cookie)
      assert %{status: 403, assigns: %{client_api_error: "forbidden"}} = Router.call(bulk, postgres_web)

      assert {:ok, ^person, ^revision} = CommittedRead.execute(:postgres, {:owner_identity, key})
      assert {:ok, ^revision} = CommittedRead.execute(:postgres, {:owner_revision, person, key})
      assert {:error, :forbidden} =
               CommittedRead.execute(:postgres, {:owner_revision, "other-person", key})

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revision = revision + 1 WHERE key = $1", [key])
      assert {:error, :unauthorized} = Auth.web(conn, Identities, :postgres)
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revision = $2, revoked = true WHERE key = $1", [
                 key,
                 revision
               ])
      assert {:error, :forbidden} = CommittedRead.execute(:postgres, {:owner_identity, key})
      assert {:error, :unauthorized} = Auth.web(conn, Identities, :postgres)
      assert %{status: 401} = Router.call(conn, postgres_opts)
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = false WHERE key = $1", [key])

      assert :ok = DashboardBrowserSession.end_session(browser, cookie)
      assert {:ok, _} = Transaction.query("DELETE FROM harklight.auth_sessions WHERE token_hash = $1", [hash])
      assert {:error, :unauthorized} = Auth.web(conn, backend, relay)
      assert {:error, :unauthorized} = Auth.web(conn, Identities, :postgres)
    end

    test "PostgreSQL owner lookup honors a self-hosted lock and a hosted billing pause" do
      alias AttentionServer.BrowserAuth
      alias AttentionServer.ClientAPI.Router
      alias AttentionServer.Repository.CommittedRead
      alias AttentionServer.Repository.Postgres.Identities

      person = "postgres-owner-lock-fixture"
      key = "postgres-owner-lock-key"
      cookie = "synthetic-owner-lock-cookie"
      stage_browser_principal(%{person: person, key: key, owner_revision: 1, session_id: BrowserAuth.hash(cookie)})
      opts = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, nil},
        deployment_mode: :self_hosted)
      request = browser_request(:get, "/v2/settings", cookie)

      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.people SET delivery_state = 'STOPPED' WHERE id = $1",
                 [person]
               )

      assert {:error, :forbidden} = CommittedRead.execute(:postgres, {:owner_identity, key})
      assert {:error, :forbidden} = CommittedRead.execute(:postgres, {:owner_revision, person, key})
      assert %{status: 403, assigns: %{client_api_error: "account_paused"}} = Router.call(request, opts)

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.people SET delivery_state = 'RESTORED' WHERE id = $1", [
                 person
               ])

      assert {:ok, ^person, 1} = CommittedRead.execute(:postgres, {:owner_identity, key})
      assert %{status: 200} = Router.call(request, opts)

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.hosted_accounts (external_ref, person_id) VALUES ('postgres-owner-lock-hosted', $1)",
                 [person]
               )

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.people SET delivery_state = 'STOPPED' WHERE id = $1", [
                 person
               ])

      assert {:ok, ^person, 1} = CommittedRead.execute(:postgres, {:owner_identity, key})
    end

    @tag :tmp_dir
    test "the isolated PostgreSQL router serves the same browser settings and ETag", %{tmp_dir: dir} do
      alias AttentionServer.{JSON, Relay}
      alias AttentionServer.ClientAPI.{Router, Writes}
      alias AttentionServer.Repository.Postgres.{Attributes, Identities}

      {relay, _browser, backend, cookie, principal} = browser_fixture(dir)
      %{person: person, key: key} = principal
      sqlite = Router.init(relay: relay, auth: {:browser, backend, nil})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, nil})
      conn = browser_request(:get, "/v2/settings", cookie)

      assert %{status: 200, resp_body: initial} = original = Router.call(conn, sqlite)
      assert %{status: 200, resp_body: ^initial} = Router.call(conn, postgres)
      assert [tag] = Plug.Conn.get_resp_header(original, "etag")

      # A request that names an account is answered only with that account's session.
      own = Plug.Test.conn(:get, "/v2/settings")
        |> Plug.Conn.put_req_header("cookie", "__Host-harklight-a-#{person}=" <> cookie)

      for path_conn <- [conn, own], opts <- [sqlite, postgres] do
        named = &Plug.Conn.put_req_header(path_conn, "harklight-account", &1)
        assert %{status: 200, resp_body: ^initial} = Router.call(named.(person), opts)
        assert %{status: 401} = Router.call(named.("synthetic-other"), opts)
      end

      assert %{status: 401} = Router.call(own, postgres)

      assert {:ok, 200, _, false} = Writes.alerts(relay, principal, "all", tag)
      assert %{status: 200, resp_body: body} = updated = Router.call(conn, sqlite)
      assert {:ok, %{"rev" => head, "settings" => %{"rev" => rev, "alerts" => "all"}}} =
               JSON.decode_line(body <> "\n")
      assert [updated_tag] = Plug.Conn.get_resp_header(updated, "etag")
      observer = self()

      writer =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            assert {:ok, _} =
                     Transaction.query("UPDATE harklight.people SET settings = $2 WHERE id = $1", [
                       person,
                       Attributes.encode(%{alert_choices: "all"})
                     ])
            assert {:ok, _} =
                     Transaction.query(
                       "INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)",
                       [person, head]
                     )
            assert {:ok, _} =
                     Transaction.query(
                       """
                       INSERT INTO harklight.stream_resource_revisions
                         (person_id, origin_key, resource_kind, resource_id, revision)
                       VALUES ($1, '', 'settings', 'settings', $2)
                       """,
                       [person, rev]
                     )

            send(observer, :settings_staged)
            receive do: (:commit_settings -> {:ok, :committed})
          end)
        end)

      assert_receive :settings_staged, 2_000
      assert %{status: 200, resp_body: ^initial} = Router.call(conn, postgres)
      send(writer.pid, :commit_settings)
      assert {:ok, :committed} = Task.await(writer)
      assert %{status: 200, resp_body: ^body} = pg_response = Router.call(conn, postgres)
      assert [^updated_tag] = Plug.Conn.get_resp_header(pg_response, "etag")
      conditional = Plug.Conn.put_req_header(conn, "if-none-match", updated_tag)
      assert %{status: 304, resp_body: ""} = Router.call(conditional, sqlite)
      assert %{status: 304, resp_body: ""} = Router.call(conditional, postgres)

      assert {:ok, _} = Relay.hosted_delivery_state(relay, person, "STOPPED")
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.people SET delivery_state = 'STOPPED' WHERE id = $1", [person])
      assert %{status: 403, assigns: %{client_api_error: "account_paused"}} = Router.call(conn, sqlite)
      assert %{status: 403, assigns: %{client_api_error: "account_paused"}} = Router.call(conn, postgres)

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [key])
      assert %{status: 401} = Router.call(conn, postgres)
      assert %{status: 401} = Router.call(Plug.Test.conn(:get, "/v2/settings"), postgres)
      assert %{status: 404} = Router.call(browser_request(:get, "/v2/inbox", cookie), postgres)
      assert %{status: 401} = Router.call(browser_request(:put, "/v2/settings/priority-levels", cookie), postgres)
      assert %{status: 404} = Router.call(browser_request(:put, "/v2/devices/me/push", cookie), postgres)
    end

    @tag :tmp_dir
    test "browser alerts writes preserve FORMAT32 preconditions, replay, and committed projection", %{tmp_dir: dir} do
      alias AttentionServer.JSON
      alias AttentionServer.ClientAPI.{Idempotency, Router}
      alias AttentionServer.Repository.Postgres.{Attributes, Identities}
      alias Exqlite.Sqlite3

      {relay, _browser, backend, cookie, principal} = browser_fixture(dir)
      origin = "https://account.example.test"
      sqlite = Router.init(relay: relay, auth: {:browser, backend, origin})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, origin})
      settings_conn = browser_request(:get, "/v2/settings", cookie)
      key = "00000000-0000-4000-8000-000000000099"
      assert %{status: 200} = initial = Router.call(settings_conn, sqlite)
      assert [tag] = Plug.Conn.get_resp_header(initial, "etag")

      for opts <- [sqlite, postgres] do
        assert %{status: 412, assigns: %{client_api_error: "precondition_failed"}} =
                 cookie |> alerts_request("all", ~s("stale"), key, origin) |> Router.call(opts)
        assert %{status: 400, assigns: %{client_api_error: "invalid_field"}} =
                 cookie |> alerts_request("invalid", tag, key, origin) |> Router.call(opts)
      end

      assert %{status: 200, resp_body: accepted} =
               cookie |> alerts_request("all", tag, key, origin) |> Router.call(sqlite)
      assert %{status: 200, resp_body: ^accepted} = pg =
               cookie |> alerts_request("all", tag, key, origin) |> Router.call(postgres)
      assert [] = Plug.Conn.get_resp_header(pg, "idempotent-replayed")
      assert {:ok, %{"rev" => 1, "settings" => %{"alerts" => "all"}}} = JSON.decode_line(accepted <> "\n")

      assert %{status: 409, assigns: %{client_api_error: "idempotency_conflict"}} =
               cookie |> alerts_request("important", "*", key, origin) |> Router.call(postgres)
      assert %{status: 200, resp_body: current} =
               cookie |> alerts_request("important", "*", nil, origin) |> Router.call(sqlite)
      assert %{status: 200, resp_body: ^current} =
               cookie |> alerts_request("important", "*", nil, origin) |> Router.call(postgres)

      for opts <- [sqlite, postgres] do
        assert %{status: 200, resp_body: ^current} = replayed =
                 cookie |> alerts_request("all", tag, key, origin) |> Router.call(opts)
        assert ["true"] = Plug.Conn.get_resp_header(replayed, "idempotent-replayed")
        assert %{status: 403} =
                 cookie |> alerts_request("all", "*", nil, "https://another.example.test") |> Router.call(opts)
      end

      assert {:ok, %{rows: [[2, 2]]}} =
               Transaction.query(
                 """
                 SELECT head, revision FROM harklight.stream_heads AS stream
                 JOIN harklight.stream_resource_revisions AS resource USING (person_id, origin_key)
                 WHERE person_id = $1 AND origin_key = '' AND resource_id = 'settings'
                 """,
                 [principal.person]
               )

      # A retained app receipt can reserve the same person-wide key. Its
      # original response takes precedence over a browser's recent marker.
      assert {:ok, original_body} = JSON.decode_line(accepted <> "\n")
      digest = Idempotency.digest("PUT", ["settings", "alerts"], %{"alerts" => "all", "if_match" => tag})
      {:ok, db} = Sqlite3.open(Path.join(dir, "relay.sqlite3"))
      assert :ok = Idempotency.save_retained(db, principal.person, key, digest, 200, original_body)
      :ok = Sqlite3.close(db)
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.operation_receipts
                   (person_id, origin_key, namespace, operation_key, digest, status, response,
                    created_at_ms, original_response)
                 VALUES ($1, '', 'harklight_app_receipts', $2, $3, 200, $4, 1, true)
                 """,
                 [principal.person, key, Base.decode16!(digest, case: :lower), Attributes.encode(original_body)]
               )
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ('harklight_app_receipts', $1, $2)",
                 [
                   Attributes.key({principal.person, key}),
                   Attributes.encode([principal.person, key, digest, 200, accepted, 1, 1])
                 ]
               )
      for opts <- [sqlite, postgres] do
        assert %{status: 200, resp_body: ^accepted} = replayed =
                 cookie |> alerts_request("all", tag, key, origin) |> Router.call(opts)
        assert ["true"] = Plug.Conn.get_resp_header(replayed, "idempotent-replayed")
      end
    end

    @tag :tmp_dir
    test "staged browser settings feed matches FORMAT32 cursor and wire behavior", %{tmp_dir: dir} do
      alias AttentionServer.{ChangeLog, JSON}
      alias AttentionServer.ClientAPI.{Context, Feed, Router}
      alias AttentionServer.Repository.Postgres.{Identities, Streams}

      {relay, _, backend, cookie, principal} = browser_fixture(dir)
      origin = "https://account.example.test"
      sqlite = Router.init(relay: relay, auth: {:browser, backend, origin})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, origin})
      ctx = %Context{relay: nil, request_id: nil, principal: nil}
      read = &Feed.postgres_changes(&1, ctx)
      scope = {principal.person, ""}
      commit = alerts_request(cookie, "all", "*", nil, origin)
      assert %{status: 200, resp_body: body} = Router.call(commit, sqlite)
      assert %{status: 200, resp_body: ^body} = Router.call(commit, postgres)
      assert {:ok, %{"rev" => head}} = JSON.decode_line(body <> "\n")
      assert head > 0

      store = :sys.get_state(relay).store
      assert :ok = ChangeLog.ranks_available(store, principal.person)
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.compatibility_facts VALUES ('client_rank_state', $1, $2)",
        [Attributes.key(principal.person), Attributes.encode([principal.person])]
      )

      batch = browser_request(:get, "/v2/changes?after=#{head + 1}&limit=1", cookie)
      fetch = Plug.Conn.put_req_header(batch, "last-event-id", "0")
      assert %{status: 200, resp_body: changes} = Router.call(fetch, sqlite)
      assert %{status: 200, resp_body: ^changes} = read.(fetch)
      assert {:ok, %{"rev" => ^head, "more" => false, "changes" => [
        %{"rev" => ^head, "kind" => "settings", "data" => %{"alerts" => "all", "rev" => ^head}}
      ]}} = JSON.decode_line(changes <> "\n")

      huge = browser_request(:get, "/v2/changes?after=9223372036854775808", cookie)
      invalid = Plug.Conn.put_req_header(batch, "last-event-id", "invalid")
      for request <- [batch, huge], run <- [&Router.call(&1, sqlite), read] do
        assert %{status: 410, assigns: %{client_api_error: "cursor_expired"}} = run.(request)
      end
      for run <- [&Router.call(&1, sqlite), read] do
        assert %{status: 400, resp_body: error} = run.(invalid)
        assert {:ok, %{"field" => "last_event_id", "error" => "invalid_field"}} = JSON.decode_line(error <> "\n")
      end

      assert %{status: 401} = read.(Plug.Test.conn(:get, "/v2/changes"))
      assert %{status: 404} = Router.call(fetch, postgres)
      assert %{status: 404} = read.(Plug.Conn.put_req_header(fetch, "accept", "text/event-stream"))

      cutoff = System.system_time(:millisecond) + 1_000
      assert {:ok, 1} = ChangeLog.prune(store, cutoff)
      assert {:ok, ^head} = Streams.prune(scope, cutoff)
      after_floor = browser_request(:get, "/v2/changes?after=#{head}", cookie)
      assert %{status: 200, resp_body: empty} = Router.call(after_floor, sqlite)
      assert %{status: 200, resp_body: ^empty} = read.(after_floor)
      assert {:ok, %{"rev" => ^head, "changes" => [], "more" => false}} = JSON.decode_line(empty <> "\n")
      assert %{status: 410} = Router.call(fetch, sqlite)
      assert %{status: 410} = read.(fetch)

      next = head + 1
      assert {:ok, ^next} = Transaction.run([scope], &Transaction.append(&1, scope, [change("item:synthetic")]))
      assert %{status: 503, resp_body: error} = read.(after_floor)
      assert {:ok, %{"error" => "storage_unavailable"} = unavailable} = JSON.decode_line(error <> "\n")
      refute Map.has_key?(unavailable, "rev")
      assert {:ok, [%{rev: ^next}], false, ^next} = Streams.person_page(principal.person, head, 1)
    end

    @tag :tmp_dir
    test "failed final receipt update rolls back browser alerts and its stream append", %{tmp_dir: dir} do
      alias AttentionServer.ClientAPI.Router
      alias AttentionServer.Repository.Postgres.{Attributes, Identities}

      {_relay, _browser, _backend, cookie, principal} = browser_fixture(dir)
      origin = "https://account.example.test"
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, origin})
      settings = browser_request(:get, "/v2/settings", cookie)
      uuid = "00000000-0000-4000-8000-000000000098"
      assert %{status: 200, resp_body: initial} = Router.call(settings, postgres)

      assert {:ok, _} =
               Transaction.query(
                 """
                 ALTER TABLE harklight.operation_receipts ADD CONSTRAINT fixture_alert_receipt
                 CHECK (operation_key <> '00000000-0000-4000-8000-000000000098' OR status <> 200)
                 """,
                 []
               )

      assert %{status: 503} =
               cookie |> alerts_request("all", "*", uuid, origin) |> Router.call(postgres)
      assert %{status: 200, resp_body: ^initial} = Router.call(settings, postgres)
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT head FROM harklight.stream_heads WHERE person_id = $1", [principal.person])
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT status FROM harklight.operation_receipts WHERE operation_key = $1", [uuid])
      actor = AttentionServer.ClientAPI.Writes.browser_actor_key(principal.person, principal.session_id)
      address = Attributes.key({:row, :receipts, {principal.person, actor, uuid}})
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT body FROM harklight.compatibility_facts WHERE address = $1", [address])

      assert {:ok, _} =
               Transaction.query("ALTER TABLE harklight.operation_receipts DROP CONSTRAINT fixture_alert_receipt", [])
      assert %{status: 200} =
               cookie |> alerts_request("all", "*", uuid, origin) |> Router.call(postgres)
    end

    @tag :tmp_dir
    test "native bearer settings keep FORMAT32 authority, retained bytes and rollback", %{tmp_dir: dir} do
      alias AttentionServer.{BrowserAuth, DeviceProof, JSON, Relay, Store.AuthSchema}
      alias AttentionServer.ClientAPI.{Auth, Idempotency, Router, Writes}
      alias AttentionServer.Repository.Command
      alias AttentionServer.Store.RecordTable
      alias Exqlite.Sqlite3

      person = "synthetic-native-alerts"
      other = "synthetic-native-alerts-other"
      active = "synthetic-alerts-active"
      pending = "synthetic-alerts-pending"
      outside = "synthetic-alerts-outside"
      path = Path.join(dir, "relay.sqlite3")
      opts = [store_path: path, push_enabled: true]
      relay = start_supervised!({Relay, opts})

      for account <- [person, other] do
        assert :ok = Relay.setup_person(relay, account)
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [account])
      end

      devices = [{person, active, false}, {person, pending, true}, {other, outside, false}]

      for {account, device, _} <- devices do
        assert :ok = Relay.setup_device(relay, account, device)
        assert {:ok, _} = Transaction.query(
          "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
          [device, account]
        )
      end

      stop_supervised!(Relay)
      {:ok, db} = Sqlite3.open(path)
      assert {:ok, _} = AuthSchema.initialize(db)

      headers =
        Map.new(devices, fn {account, device, pending?} ->
          bearer = BrowserAuth.new_secret()
          hash = bearer |> DeviceProof.digest() |> Base.decode16!(case: :lower)
          put_certificate_session(db, account, device, hash, pending?)
          {device, "Bearer " <> bearer}
        end)

      :ok = Sqlite3.close(db)
      relay = start_supervised!({Relay, opts})
      origin = "https://account.example.test"
      sqlite = Router.init(relay: relay, auth: {:browser, nil, origin})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, origin})
      native = Plug.Test.conn(:get, "/v2/settings") |> Plug.Conn.put_req_header("authorization", headers[active])
      assert {:ok, principal} = Auth.web(native, nil, relay)
      assert {:ok, 200, _, false} = Writes.push(relay, principal, String.duplicate("b", 64), "production", 1)
      store = :sys.get_state(relay).store
      binding = Map.fetch!(store.engine.push_bindings, {person, active})
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.compatibility_facts VALUES ('push_bindings', $1, $2)",
        [Attributes.key({:row, :push_bindings, {person, active}}), Attributes.encode(binding)]
      )

      assert %{status: 200, resp_body: initial} = initial_response = Router.call(native, sqlite)
      assert {:ok, %{"rev" => head, "settings" => %{"rev" => rev, "push" => %{"revision" => 1}}}} =
               JSON.decode_line(initial <> "\n")
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)", [person, head]
      )
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.stream_resource_revisions VALUES ($1, '', 'settings', 'settings', $2, NULL)", [person, rev]
      )
      assert %{status: 200, resp_body: ^initial} = Router.call(native, postgres)
      assert [tag] = Plug.Conn.get_resp_header(initial_response, "etag")

      key = "00000000-0000-4000-8000-000000000083"
      failed_key = "00000000-0000-4000-8000-000000000084"
      write = fn device, value, match, key -> native_alerts_request(headers[device], value, match, key) end

      for router <- [sqlite, postgres] do
        assert %{status: 403, assigns: %{client_api_error: "forbidden"}} =
                 Router.call(write.(pending, "all", "*", key), router)
        assert %{status: 412} = Router.call(write.(active, "all", ~s("stale"), key), router)
      end

      assert {:error, :unauthorized} =
               Command.execute(:postgres, %{principal | person: other}, {:alerts, "all", "*"}, key, 100)
      assert {:error, :forbidden} =
               Command.execute(:postgres, %{principal | key: pending, session_id: native_session_hash(headers[pending]), pending: false},
                 {:alerts, "all", "*"}, key, 100)

      request = write.(active, "all", tag, key) |> Plug.Conn.put_req_header("origin", "https://other.example.test")
      assert %{status: 200, resp_body: accepted} = Router.call(request, sqlite)
      assert %{status: 200, resp_body: ^accepted} = committed = Router.call(request, postgres)
      assert [] = Plug.Conn.get_resp_header(committed, "idempotent-replayed")
      assert {:ok, %{"settings" => %{"alerts" => "all", "push" => %{"revision" => 1}}}} = JSON.decode_line(accepted <> "\n")
      assert {:ok, %{body: ^accepted, original_response: true}} = Idempotency.lookup_retained(store.db, person, key)
      assert {:ok, %{rows: [["harklight_app_receipts", true, nil]]}} = Transaction.query(
        "SELECT namespace, original_response, expires_at_ms FROM harklight.operation_receipts WHERE person_id = $1 AND operation_key = $2",
        [person, key]
      )

      assert %{status: 200, resp_body: current} = Router.call(write.(active, "important", "*", nil), sqlite)
      assert %{status: 200, resp_body: ^current} = Router.call(write.(active, "important", "*", nil), postgres)

      compact_key = "00000000-0000-4000-8000-000000000085"
      evidence = %{"settings" => true}
      digest = Idempotency.digest("PUT", ["settings", "alerts"], %{"alerts" => "all", "if_match" => tag})
      assert :ok = Idempotency.save(store, person, compact_key, digest, 200, evidence)
      assert {:ok, _} = Transaction.query("""
      INSERT INTO harklight.operation_receipts
        (person_id, origin_key, namespace, operation_key, digest, status, response, created_at_ms, expires_at_ms, original_response)
      VALUES ($1, '', 'client_idempotency', $2, $3, 200, $4, $5, $6, false)
      """, [person, compact_key, Base.decode16!(digest, case: :lower), Attributes.encode(evidence), 1,
        System.system_time(:millisecond) + Idempotency.retention_ms()])

      for router <- [sqlite, postgres] do
        assert %{status: 200, resp_body: ^accepted} = replay = Router.call(request, router)
        assert ["true"] = Plug.Conn.get_resp_header(replay, "idempotent-replayed")
        assert %{status: 200, resp_body: ^current} = compact = Router.call(write.(active, "all", tag, compact_key), router)
        assert ["true"] = Plug.Conn.get_resp_header(compact, "idempotent-replayed")
        assert %{status: 409} = Router.call(write.(active, "important", "*", key), router)
        assert %{status: 200, resp_body: body} = Router.call(write.(outside, "important", "*", key), router)
        assert {:ok, %{"settings" => %{"alerts" => "important", "push" => %{"state" => "unconfigured"}}}} =
                 JSON.decode_line(body <> "\n")
      end

      {:ok, failure_db} = Sqlite3.open(path)
      assert :ok = Sqlite3.execute(failure_db, """
      CREATE TRIGGER reject_native_alert_receipt BEFORE INSERT ON harklight_app_receipts
      WHEN NEW.idempotency_key = '#{failed_key}'
      BEGIN SELECT RAISE(ABORT, 'fixture_failure'); END
      """)
      assert {:ok, _} = Transaction.query("""
      ALTER TABLE harklight.operation_receipts ADD CONSTRAINT reject_native_alert_receipt
      CHECK (operation_key <> '#{failed_key}' OR status <> 200)
      """, [])

      failure = write.(active, "all", "*", failed_key)
      for router <- [sqlite, postgres] do
        assert %{status: 503} = Router.call(failure, router)
        assert %{status: 200, resp_body: ^current} = Router.call(native, router)
      end

      assert {:ok, []} = RecordTable.select(failure_db, "SELECT status FROM harklight_app_receipts WHERE idempotency_key = ?", [failed_key])
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT status FROM harklight.operation_receipts WHERE operation_key = $1", [failed_key])
      assert {:ok, %{rows: []}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE address IN ($1, $2)",
        [Attributes.key({person, failed_key}), Attributes.key({:row, :receipts, {person, active, failed_key}})]
      )
      assert {:ok, changes} = RecordTable.select(failure_db, """
      SELECT rev, kind, resource_id FROM client_changes WHERE person_id = ? AND rev > ? ORDER BY rev
      """, [person, head])
      # Two commits advance the head twice and coalesce the resource feed.
      assert changes == [[head + 2, "settings", "settings"]]
      assert {:ok, %{rows: ^changes}} = Transaction.query("""
      SELECT revision, resource_kind, resource_id FROM harklight.stream_changes
      WHERE person_id = $1 AND origin_key = '' AND revision > $2 ORDER BY revision
      """, [person, head])

      assert :ok = Sqlite3.execute(failure_db, "DROP TRIGGER reject_native_alert_receipt")
      assert :ok = Sqlite3.close(failure_db)
      assert {:ok, _} = Transaction.query("ALTER TABLE harklight.operation_receipts DROP CONSTRAINT reject_native_alert_receipt", [])
      assert %{status: 200, resp_body: retried} = Router.call(failure, sqlite)
      assert %{status: 200, resp_body: ^retried} = Router.call(failure, postgres)

      assert %{status: 200} = settings = Router.call(native, sqlite)
      assert [level_tag] = Plug.Conn.get_resp_header(settings, "etag")
      levels = [%{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil}]
      put_levels = fn device, rows, match, key ->
        native_settings_request(headers[device], "priority-levels", %{"levels" => rows}, match, key)
        |> Plug.Conn.put_req_header("origin", "https://other.example.test")
      end
      level_key = "00000000-0000-4000-8000-000000000086"
      level_request = put_levels.(active, levels, level_tag, level_key)

      for router <- [sqlite, postgres] do
        assert %{status: 403} = Router.call(put_levels.(pending, levels, "*", level_key), router)
        assert %{status: 412} = Router.call(put_levels.(active, levels, ~s("stale"), level_key), router)
        assert %{status: 400, assigns: %{client_api_error: "invalid_field"}} =
                 Router.call(put_levels.(active, [], level_tag, nil), router)
      end

      assert %{status: 200, resp_body: leveled} = Router.call(level_request, sqlite)
      assert %{status: 200, resp_body: ^leveled} = Router.call(level_request, postgres)
      assert {:ok, %{"settings" => %{"priority_levels" => ^levels, "push" => %{"revision" => 1}}}} =
               JSON.decode_line(leveled <> "\n")

      for router <- [sqlite, postgres] do
        assert %{status: 200} = Router.call(write.(active, "important", "*", nil), router)
        assert %{status: 200, resp_body: ^leveled} = replay = Router.call(level_request, router)
        assert ["true"] = Plug.Conn.get_resp_header(replay, "idempotent-replayed")
        assert %{status: 409} = Router.call(put_levels.(active, levels, "*", level_key), router)
      end

      assert :ok = Relay.revoke_device(relay, active)
      assert {:ok, _} = Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [active])
      for router <- [sqlite, postgres], denied <- [request, level_request] do
        assert %{status: 401} = Router.call(denied, router)
      end
      assert {:error, :unauthorized} = Command.execute(:postgres, principal, {:alerts, "all", "*"}, key, 100)
    end

    defp native_alerts_request(header, value, if_match, key) do
      native_settings_request(header, "alerts", %{"alerts" => value}, if_match, key)
    end

    defp native_settings_request(header, route, body, if_match, key) do
      conn =
        Plug.Test.conn(:put, "/v2/settings/" <> route, AttentionServer.JSON.encode!(body))
        |> Plug.Conn.put_req_header("authorization", header)
        |> Plug.Conn.put_req_header("if-match", if_match)

      if key, do: Plug.Conn.put_req_header(conn, "idempotency-key", key), else: conn
    end

    defp native_session_hash("Bearer " <> bearer), do: AttentionServer.DeviceProof.digest(bearer)

    @tag :tmp_dir
    test "owner level saves preserve generation boundaries and roll back with their audit", %{tmp_dir: dir} do
      alias AttentionServer.Relay
      alias AttentionServer.Repository.Postgres.Attributes

      {relay, _browser, _backend, _cookie, owner} = browser_fixture(dir)
      %{person: person, key: key} = owner
      {reader, head, accepted, conversations} = seed_level_history(relay, owner)

      assert Relay.dashboard_levels(:postgres, person, key) == Relay.dashboard_levels(relay, person, key)

      rows = [
        %{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil},
        %{"name" => "Follow up", "lower_bound" => 0.6, "bounce_after_days" => 1.5}
      ]

      for backend <- [relay, :postgres] do
        assert {:error, :forbidden} = Relay.save_dashboard_levels(backend, "synthetic-other", key, rows)
        assert {:error, :forbidden} = Relay.save_dashboard_levels(backend, person, reader, [])
        assert {:error, :invalid_levels} = Relay.save_dashboard_levels(backend, person, key, [])
      end

      # The dashboard owner operation still works for a paused Hosted account.
      assert {:ok, _} = Relay.hosted_delivery_state(relay, person, "STOPPED")
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.people SET delivery_state = 'STOPPED' WHERE id = $1", [person])

      assert {:ok, %{"levels" => ^rows}} = Relay.save_dashboard_levels(relay, person, key, rows)
      assert {:ok, %{"levels" => ^rows}} = Relay.save_dashboard_levels(:postgres, person, key, rows)
      {configuration, revision} = owner_settings_snapshot(person)
      assert revision == head + 1
      assert %{after_delivery_seq: ^accepted, after_conversation_seq: ^conversations, configured_at_ms: first_time} =
               configuration
      original = :sys.get_state(relay).store.engine.bounce_levels[person]
      assert Map.delete(configuration, :configured_at_ms) == Map.delete(original, :configured_at_ms)
      assert {:ok, %{"levels" => ^rows}} = Relay.save_dashboard_levels(:postgres, person, key, rows)
      assert {^configuration, ^revision} = owner_settings_snapshot(person)

      audit = Attributes.key({person, revision})
      assert {:ok, %{rows: [[encoded]]}} =
               Transaction.query(
                 "SELECT body FROM harklight.compatibility_facts WHERE family = 'runtime_audit' AND address = $1",
                 [audit]
               )
      assert {:ok, %{actor_id: ^key, person_id: ^person, action: "dashboard_levels", at_ms: ^first_time}} =
               Attributes.decode(encoded)

      changed = put_in(rows, [Access.at(1), "name"], "Follow up soon")
      conflict = Attributes.key({person, revision + 1})
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.compatibility_facts VALUES ('runtime_audit', $1, '{}')", [conflict])
      assert {:error, :storage_unavailable} = Relay.save_dashboard_levels(:postgres, person, key, changed)
      assert {^configuration, ^revision} = owner_settings_snapshot(person)
      assert {:ok, _} =
               Transaction.query("DELETE FROM harklight.compatibility_facts WHERE family = 'runtime_audit' AND address = $1", [conflict])

      assert {:ok, %{"levels" => ^changed}} = Relay.save_dashboard_levels(relay, person, key, changed)
      assert {:ok, %{"levels" => ^changed}} = Relay.save_dashboard_levels(:postgres, person, key, changed)
      assert {%{configured_at_ms: ^first_time, after_delivery_seq: ^accepted, after_conversation_seq: ^conversations}, next} =
               owner_settings_snapshot(person)
      assert next == revision + 1

      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [key])
      assert {:error, :forbidden} = Relay.save_dashboard_levels(:postgres, person, key, changed)
      assert {:error, :forbidden} = Relay.dashboard_levels(:postgres, person, key)
    end

    @tag :tmp_dir
    test "browser priority levels preserve FORMAT32 settings, generations and receipts", %{tmp_dir: dir} do
      alias AttentionServer.ClientAPI.{Router, Writes}
      alias AttentionServer.Repository.Postgres.{Attributes, Identities}

      {relay, _browser, backend, cookie, principal} = browser_fixture(dir)
      %{person: person, session_id: session} = principal
      {_reader, head, accepted, conversations} = seed_level_history(relay, principal)
      origin = "https://account.example.test"
      sqlite = Router.init(relay: relay, auth: {:browser, backend, origin})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, origin})
      settings = browser_request(:get, "/v2/settings", cookie)
      rows = [
        %{"name" => "Routine", "lower_bound" => 0, "bounce_after_days" => nil},
        %{"name" => "Follow up", "lower_bound" => 0.6, "bounce_after_days" => 1.5}
      ]

      first = "00000000-0000-4000-8000-000000000096"
      second = "00000000-0000-4000-8000-000000000097"
      put = fn target, levels, tag, key ->
        settings_request(cookie, "priority-levels", %{"levels" => levels}, tag, key, origin)
        |> Router.call(target)
      end

      assert %{status: 200, resp_body: initial} = response = Router.call(settings, sqlite)
      assert [tag] = Plug.Conn.get_resp_header(response, "etag")
      assert %{status: 200, resp_body: ^initial} = response = Router.call(settings, postgres)
      assert [^tag] = Plug.Conn.get_resp_header(response, "etag")

      for target <- [sqlite, postgres] do
        assert %{status: 412} = put.(target, [], ~s("stale"), first)
        assert %{status: 400, assigns: %{client_api_error: "invalid_field"}} = put.(target, [], tag, first)
        assert %{status: 403} =
                 settings_request(cookie, "priority-levels", %{"levels" => rows}, tag, first, "https://other.example.test")
                 |> Router.call(target)
      end

      assert %{status: 200, resp_body: body} = put.(sqlite, rows, tag, first)
      assert %{status: 200, resp_body: ^body} = response = put.(postgres, rows, tag, first)
      assert [] = Plug.Conn.get_resp_header(response, "idempotent-replayed")
      {configuration, revision} = owner_settings_snapshot(person)
      assert revision == head + 1
      assert %{after_delivery_seq: ^accepted, after_conversation_seq: ^conversations} = configuration
      assert %{} = format32 = :sys.get_state(relay).store.engine.bounce_levels[person]
      assert Map.delete(configuration, :configured_at_ms) == Map.delete(format32, :configured_at_ms)

      actor = Writes.browser_actor_key(person, session)
      receipt_address = Attributes.key({:row, :receipts, {person, actor, first}})
      assert {:ok, %{rows: [[receipt]]}} =
               Transaction.query("SELECT body FROM harklight.compatibility_facts WHERE family = 'receipts' AND address = $1", [receipt_address])
      assert {:ok, domain_receipt} = Attributes.decode(receipt)
      assert domain_receipt == :sys.get_state(relay).store.engine.receipts[{person, actor, first}]

      assert %{status: 200, resp_body: ^body} = put.(postgres, rows, "*", nil)
      assert {^configuration, ^revision} = owner_settings_snapshot(person)

      changed = put_in(rows, [Access.at(1), "name"], "Follow up soon")
      assert %{status: 409} = put.(postgres, changed, "*", first)
      assert {:ok, _} =
               Transaction.query(
                 """
                 ALTER TABLE harklight.operation_receipts ADD CONSTRAINT fixture_level_receipt
                 CHECK (operation_key <> '00000000-0000-4000-8000-000000000097' OR status <> 200)
                 """,
                 []
               )
      assert %{status: 503} = put.(postgres, changed, "*", second)
      assert {^configuration, ^revision} = owner_settings_snapshot(person)
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT status FROM harklight.operation_receipts WHERE person_id = $1 AND operation_key = $2", [person, second])
      second_address = Attributes.key({:row, :receipts, {person, actor, second}})
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT body FROM harklight.compatibility_facts WHERE family = 'receipts' AND address = $1", [second_address])
      assert {:ok, _} = Transaction.query("ALTER TABLE harklight.operation_receipts DROP CONSTRAINT fixture_level_receipt", [])

      assert %{status: 200, resp_body: current} = put.(sqlite, changed, "*", second)
      assert %{status: 200, resp_body: ^current} = put.(postgres, changed, "*", second)
      {updated, next_revision} = owner_settings_snapshot(person)
      assert next_revision == revision + 1
      assert Map.delete(updated, :levels) == Map.delete(configuration, :levels)

      for target <- [sqlite, postgres] do
        assert %{status: 200, resp_body: ^current} = response = put.(target, rows, tag, first)
        assert ["true"] = Plug.Conn.get_resp_header(response, "idempotent-replayed")
      end
    end

    defp seed_level_history(relay, %{person: person} = owner) do
      alias AttentionServer.{JSON, Relay}
      alias AttentionServer.ClientAPI.{Reads, Writes}

      origin = "synthetic-level-origin"
      reader = "synthetic-level-reader"
      assert :ok = Relay.setup_device(relay, person, origin)
      assert :ok = Relay.setup_device(relay, person, reader)
      assert :ok = Relay.setup_sender(relay, origin, "app:fixture")
      message = %{"title" => "Fixture settings history", "created_at" => 10, "sender_id" => "app:fixture", "message_id" => "levels"}
      frame = %{
        "v" => 1, "type" => "forward", "op_id" => "00000000-0000-4000-8000-000000000012",
        "session_handle" => "10000000-0000-4000-8000-000000000001", "message" => message
      }
      assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(frame) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      assert {:ok, %{"items" => [%{"item_id" => item}]}} = Reads.inbox(relay, reader)
      assert {:ok, 200, _, false} =
               Writes.reply(relay, reader, item, "Fixture reply", [], "00000000-0000-4000-8000-000000000013")

      engine = :sys.get_state(relay).store.engine
      accepted = Map.fetch!(engine.persons, person)
      conversations = Map.fetch!(engine.conversation_highs, person)
      assert accepted > 0 and conversations > 0
      assert {:ok, %{"rev" => head}} = Reads.settings(relay, owner)
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)",
                 [person, head]
               )
      for {kind, high} <- [{"accepted", accepted}, {"conversation", conversations}] do
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.allocation_highs VALUES ($1, '', '', $2, $3)",
                   [person, kind, high]
                 )
      end

      {reader, head, accepted, conversations}
    end

    defp owner_settings_snapshot(person) do
      alias AttentionServer.Repository.Postgres.Attributes

      assert {:ok, %{rows: [[attributes, revision]]}} =
               Transaction.query(
                 """
                 SELECT person.settings, stream.head
                 FROM harklight.people AS person JOIN harklight.stream_heads AS stream ON person.id = stream.person_id
                 WHERE person.id = $1 AND stream.origin_key = ''
                 """,
                 [person]
               )
      assert {:ok, %{bounce_levels: levels}} = Attributes.decode(attributes)
      {levels, revision}
    end

    defp alerts_request(cookie, value, if_match, key, origin) do
      settings_request(cookie, "alerts", %{"alerts" => value}, if_match, key, origin)
    end

    defp settings_request(cookie, route, body, if_match, key, origin) do
      conn =
        Plug.Test.conn(:put, "/v2/settings/" <> route, AttentionServer.JSON.encode!(body))
        |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
        |> Plug.Conn.put_req_header("origin", origin)
        |> Plug.Conn.put_req_header("if-match", if_match)

      if key, do: Plug.Conn.put_req_header(conn, "idempotency-key", key), else: conn
    end

    @tag :tmp_dir
    test "shared revision reads preserve group capability and frozen FORMAT32 bytes", %{tmp_dir: dir} do
      alias AttentionServer.{ChangeLog, JSON, Relay, SharedMessages, TLSFixtures}
      alias AttentionServer.ClientAPI.{Auth, Context, Router, SharedReads}
      alias AttentionServer.Repository.Postgres.LargeText

      {relay, _, backend, cookie, viewer} = browser_fixture(dir, shared_messages: true, groups: true)
      person = viewer.person
      assert {:ok, sender} = Relay.hosted_account_create(relay, "shared-revision-sender")
      assert {:ok, remaining} = Relay.hosted_account_create(relay, "shared-revision-remaining")
      assert {:ok, grant} = Relay.hosted_browser_grant(relay, sender, "outside-revision", "google")
      assert {:ok, %{cookie: outside}} = Relay.redeem_hosted_browser_grant(relay, grant, "outside-revision")
      assert {:ok, outsider} = Auth.web(browser_request(:get, "/v2/me", outside), backend, relay)
      stage_browser_principal(outsider)

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      der = TLSFixtures.certificate_der!(certs, "a1")
      assert {:ok, origin} = Relay.setup_device_certificate(relay, sender, der)
      assert :ok = Relay.setup_sender(relay, origin, "app:shared-fixture")
      viewer_der = TLSFixtures.certificate_der!(certs, "a2")
      assert {:ok, viewer_device} = Relay.setup_device_certificate(relay, person, viewer_der)
      assert :ok = Relay.setup_sender(relay, viewer_device, "app:shared-fixture")

      for {key, account} <- [{viewer_device, person}, {origin, sender}] do
        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                   [key, account]
                 )

        assert {:ok, _} =
                 Transaction.query(
                   "INSERT INTO harklight.sender_grants (principal_key, pattern) VALUES ($1, 'app:shared-fixture')",
                   [key]
                 )
      end
      org = "synthetic-revision-org"
      group_ref = {org, "synthetic-history-group"}
      assert :ok = Relay.replace_hosted_organization(relay, org, [sender, person, remaining])
      assert {:ok, %{group_id: group}} = Relay.replace_hosted_group(relay, group_ref, "History", [person, remaining], 1)

      legacy = Router.init(relay: relay, auth: {:browser, backend, nil})
      device = Router.init(relay: relay, auth: :device)
      features = "shared_messages, groups"
      device_conn = fn method, path, body, key ->
        Plug.Test.conn(method, path, body)
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})
        |> Plug.Conn.put_req_header("harklight-features", features)
        |> Plug.Conn.put_req_header("idempotency-key", key)
      end

      attachment = "fixture attachment"
      upload = device_conn.(:post, "/v2/files", attachment, "00000000-0000-4000-8000-000000000061")
      upload =
        upload
        |> Plug.Conn.put_req_header("content-type", "text/plain")
        |> Plug.Conn.put_req_header("content-length", Integer.to_string(byte_size(attachment)))
        |> Plug.Conn.put_req_header("content-disposition", "attachment; filename*=UTF-8''retained.txt")
      assert %{status: 201, resp_body: staged} = Router.call(upload, device)
      assert {:ok, %{"file_id" => file_id}} = JSON.decode_line(staged <> "\n")

      chunk = LargeText.chunk_bytes()
      text = :binary.copy("x", chunk - 1) <> "💡" <> "\"\\\n"
      content = %{"sender" => "app:shared-fixture", "file_ids" => [file_id],
        "message" => %{"title" => "Retained revision", "body" => text, "created_at" => 1},
        "recipients" => %{"kind" => "group", "group_id" => group}}
      send = device_conn.(:post, "/v2/agent/messages", JSON.encode!(content), "00000000-0000-4000-8000-000000000062")
      sent = Router.call(send, device)
      assert sent.status == 200, sent.resp_body
      state = :sys.get_state(relay)
      [id] = Map.keys(state.store.engine.shared_messages)
      assert :ok = Relay.replace_hosted_organization(relay, org, [sender, remaining])
      revise = %{"message" => %{"title" => "Current revision", "created_at" => 2}, "file_ids" => []}
      revised = device_conn.(:put, "/v2/agent/messages/" <> id, JSON.encode!(revise), "00000000-0000-4000-8000-000000000063")
      revision_response = Router.call(Plug.Conn.put_req_header(revised, "if-match", "1"), device)
      assert revision_response.status == 200, revision_response.resp_body
      assert :ok = Relay.delete_hosted_group(relay, group_ref)

      store = :sys.get_state(relay).store
      record = store.engine.shared_messages[id]
      assert %{group_id: ^group, revision: 2} = record
      refute Map.has_key?(store.engine.groups, group)
      recipient = store.engine.shared_recipients[{id, person}]
      assert %{item_id: item, frozen: %{revision: 1}} = recipient
      original = SharedMessages.historical_record(record, 1)
      assert [%{"name" => "retained.txt"}] = original.files
      assert {:ok, head} = ChangeLog.head(store, person)
      resource = ChangeLog.shared_item_resource(id)
      assert {:ok, rev} = ChangeLog.rev(store, person, resource)

      digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      assert {:ok, ref} = LargeText.reference(digest, byte_size(text))
      assert :ok = LargeText.stage(ref)
      <<first::binary-size(chunk), last::binary>> = text
      assert :ok = LargeText.put_chunk(ref, 0, first)
      assert :ok = LargeText.put_chunk(ref, 1, last)
      assert :ok = LargeText.complete(ref)

      assert {:ok, _} = Transaction.query("""
      INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id, kind, revision, accepted_at_ms, attributes)
      VALUES ($1, $2, $3, 'app:shared-fixture', $1, 'shared', 2, $4, $5)
      """, [id, sender, origin, record["created_at_ms"], Attributes.encode(record)])
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.message_recipients VALUES ($1, $2, $3, $4, $5)",
        [id, person, item, recipient.seen_revision, Attributes.encode(recipient)]
      )
      for {revision, body} <- [{1, Map.put(original.message, "body", ref)}, {2, record.message}] do
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.message_revisions VALUES ($1, $2, NULL, $3)",
          [id, revision, Attributes.encode(body)])
      end
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)", [person, head])
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.stream_resource_revisions VALUES ($1, '', 'item', $2, $3, NULL)", [person, resource, rev])
      for target <- [person, sender] do
        readable? = MapSet.size(SharedMessages.organizations(store.engine, target)) > 0 or
          SharedMessages.retained_history?(store.engine, target)
        assert readable?
        put_certificate_fact("shared_read_access", target, readable?)
      end
      put_certificate_fact("shared_revision_scope", {person, item}, %{group?: true, frozen_revision: recipient.frozen.revision})

      enabled = %{shared_messages: true, groups: true}
      read = fn cookie, revision, capability ->
        conn = browser_request(:get, "/v2/items/#{item}/revisions/#{revision}", cookie)
        conn = if capability, do: Plug.Conn.put_req_header(conn, "harklight-features", capability), else: conn
        ctx = %Context{relay: nil, request_id: nil, principal: nil, params: %{item_id: item, n: revision}}
        {conn, ctx}
      end
      {conn, ctx} = read.(cookie, "1", features)
      assert SharedReads.get_postgres_revision(conn, ctx, enabled).status == 503
      put_certificate_fact("shared_revision_files", {id, 1}, ["invalid descriptor"])
      assert SharedReads.get_postgres_revision(conn, ctx, enabled).status == 503
      put_certificate_fact("shared_revision_files", {id, 1}, original.files)
      expected = Router.call(conn, legacy)
      actual = SharedReads.get_postgres_revision(conn, ctx, enabled)
      assert expected.status == 200
      assert actual.status == 200
      assert actual.resp_body == expected.resp_body, "shared revision JSON differs from FORMAT32"
      assert {:ok, %{"revision" => %{"files" => [%{"name" => "retained.txt"}], "message" => %{"body" => ^text}}}} =
               JSON.decode_line(actual.resp_body <> "\n")
      assert [tag] = Plug.Conn.get_resp_header(expected, "etag")
      assert [^tag] = Plug.Conn.get_resp_header(actual, "etag")
      conditional = Plug.Conn.put_req_header(conn, "if-none-match", tag)
      assert %{status: 304, resp_body: ""} = SharedReads.get_postgres_revision(conditional, ctx, enabled)

      for {session, revision, capability} <- [
            {cookie, "2", features}, {cookie, "1", "shared_messages"}, {cookie, "1", nil},
            {outside, "1", features}, {cookie, "9223372036854775808", features}
          ] do
        {request, scope} = read.(session, revision, capability)
        assert Router.call(request, legacy).status == 404
        assert SharedReads.get_postgres_revision(request, scope, enabled).status == 404
      end
      assert %{status: 400, assigns: %{client_api_error: "unsupported"}} =
               SharedReads.get_postgres_revision(conn, ctx, %{enabled | groups: false})
      assert Router.call(conn, Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil})).status == 404

      postgres_device =
        Router.init(relay: nil, repository: :postgres, auth: :device, deployment_mode: :saas,
          shared_messages: true, groups: true)

      request = fn certificate, revision, capability ->
        conn =
          Plug.Test.conn(:get, "/v2/items/#{item}/revisions/#{revision}")
          |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate})

        if capability, do: Plug.Conn.put_req_header(conn, "harklight-features", capability), else: conn
      end

      for {certificate, revision, capability, status} <- [
            {viewer_der, "1", features, 200},
            {viewer_der, "2", features, 404},
            {viewer_der, "1", "shared_messages", 404},
            {viewer_der, "1", nil, 404},
            {viewer_der, "1", "groups", 400},
            {viewer_der, "invalid", features, 404},
            {der, "invalid", features, 404}
          ] do
        conn = request.(certificate, revision, capability)
        source = Router.call(conn, device)
        candidate = Router.call(conn, postgres_device)

        assert source.status == status
        assert candidate.status == status

        if status == 200 do
          assert_item_response_parity(source, candidate)
          assert [etag] = Plug.Conn.get_resp_header(source, "etag")
          conditional = Plug.Conn.put_req_header(conn, "if-none-match", etag)
          assert %{status: 304, resp_body: ""} = Router.call(conditional, device)
          assert %{status: 304, resp_body: ""} = Router.call(conditional, postgres_device)
        else
          assert source.assigns.client_api_error == candidate.assigns.client_api_error
        end
      end

      assert %{status: 401} = Router.call(Plug.Test.conn(:get, "/v2/items/#{item}/revisions/1"), postgres_device)
    end

    defp browser_fixture(dir, extra \\ []) do
      alias AttentionServer.{DashboardBackend, DashboardBrowserSession, Relay, Store.AuthSchema}
      alias AttentionServer.ClientAPI.Auth
      alias Exqlite.Sqlite3

      path = Path.join(dir, "relay.sqlite3")
      opts = Keyword.merge([
        store_path: path,
        deployment_mode: :saas,
        dashboard_origin: "https://account.example.test"
      ], extra)

      {:ok, relay} = Relay.start_link(opts)
      {:ok, person} = Relay.hosted_account_create(relay, "browser-fixture")
      :ok = GenServer.stop(relay)

      {:ok, db} = Sqlite3.open(path)
      assert {:ok, _} = AuthSchema.initialize(db)
      :ok = Sqlite3.close(db)

      relay = start_supervised!({Relay, opts})
      browser = start_supervised!({DashboardBrowserSession, relay: relay})
      backend = {DashboardBackend, %DashboardBackend{relay: relay, sessions: browser}}
      assert {:ok, grant} = Relay.hosted_browser_grant(relay, person, "fixture-browser", "google")
      assert {:ok, %{cookie: cookie}} = Relay.redeem_hosted_browser_grant(relay, grant, "fixture-browser")
      conn = browser_request(:get, "/v2/me", cookie)

      assert {:ok, %{person: ^person} = principal} =
               Auth.web(conn, backend, relay)
      stage_browser_principal(principal)

      {relay, browser, backend, cookie, principal}
    end

    defp stage_browser_principal(%{person: person, key: key, owner_revision: revision, session_id: hash}) do
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'owner', $3)",
                 [key, person, revision]
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.auth_sessions
                   (token_hash, person_id, principal_key, kind, principal_revision)
                 VALUES ($1, $2, $3, 'browser', $4)
                 """,
                 [hash, person, key, revision]
               )

    end

    defp browser_request(method, path, cookie) do
      method
      |> Plug.Test.conn(path)
      |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
    end

    test "committed pages preserve person and Agent position and retention contracts" do
      alias AttentionServer.Repository.Postgres.Streams

      person = "synthetic-page"
      scope = {person, ""}
      agent = {person, "synthetic-agent"}

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      a = %{change("item-one") | session_handle: "session-one", created_at_ms: 10}
      b = %{change("shared-message:two") | session_handle: "session-two", created_at_ms: 20}
      c = %{change("item-three") | session_handle: "session-one", created_at_ms: 30}

      assert {:ok, 3} =
               Transaction.run([scope, agent], fn heads ->
                 with {:ok, 2} <- Transaction.append(heads, scope, [a, c]) do
                   Transaction.append(heads, agent, [a, b, c])
                 end
               end)

      assert {:ok, [%{rev: 1}], true, 1} = Streams.person_page(person, 0, 1)
      assert {:ok, [%{rev: 2}], false, 2} = Streams.person_page(person, 1, 10)
      assert {:ok, [], false, 2} = Streams.person_page(person, 2, 10)
      assert {:error, :cursor_expired} = Streams.person_page(person, 3, 10)
      assert {:ok, [%{rev: 1}, %{rev: 3}], false, 3} = Streams.agent_page(agent, 0, 10, nil, false)
      assert {:ok, [%{rev: 2}], false, 3} = Streams.agent_page(agent, 0, 10, "session-two", true)
      assert {:ok, [], false, 3} = Streams.agent_page(agent, 0, 10, "absent", true)

      assert {:ok, 1} = Streams.prune(scope, 20)
      assert {:ok, 2} = Streams.prune(agent, 30)
      assert {:error, :cursor_expired} = Streams.person_page(person, 0, 10)
      assert {:error, :cursor_expired} = Streams.agent_page(agent, 1, 10, nil, true)
      assert {:ok, [%{rev: 3}], false, 3} = Streams.agent_page(agent, 2, 10, nil, true)
    end

    test "append waits for retention to release the stream head and keeps the imported high" do
      alias AttentionServer.Repository.Postgres.Streams

      person = "synthetic-retention"
      scope = {person, ""}
      observer = self()

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, 1} = Transaction.run([scope], &Transaction.append(&1, scope, [change("old")]))

      # An imported high can be beyond every retained change.
      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.stream_heads SET head = 9 WHERE person_id = $1 AND origin_key = ''",
                 [person]
               )

      blocker =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            assert {:ok, %{rows: [[1]]}} =
                     Transaction.query(
                       """
                       SELECT revision FROM harklight.stream_changes
                       WHERE person_id = $1 AND origin_key = '' AND revision = 1 FOR UPDATE
                       """,
                       [person]
                     )

            send(observer, :row_locked)
            receive do: (:release_row -> {:ok, :released})
          end)
        end)

      assert_receive :row_locked, 2_000

      head_blocker =
        Task.async(fn ->
          Transaction.run([scope], fn _ ->
            send(observer, :head_locked)
            receive do: (:release_head -> {:ok, :released})
          end)
        end)

      assert_receive :head_locked, 2_000
      prune = Task.async(fn -> Streams.prune(scope, 50) end)
      await_lock_wait("SELECT head FROM harklight.stream_heads", 100)
      send(head_blocker.pid, :release_head)
      assert {:ok, :released} = Task.await(head_blocker)
      await_lock_wait("DELETE FROM harklight.stream_changes", 100)

      new_change = %{change("new") | created_at_ms: 100}

      append =
        Task.async(fn ->
          Transaction.run([scope], &Transaction.append(&1, scope, [new_change]))
        end)

      await_lock_wait("SELECT head FROM harklight.stream_heads", 100)

      assert {:ok, [%{rev: 1}], false, 1} = Streams.person_page(person, 0, 10)
      assert {:ok, [], false, 8} = Streams.person_page(person, 8, 10)

      send(blocker.pid, :release_row)
      assert {:ok, :released} = Task.await(blocker)
      assert {:ok, 1} = Task.await(prune)
      assert {:ok, 10} = Task.await(append)
      assert {:ok, 1} = Streams.prune(scope, 50)
      assert {:error, :cursor_expired} = Streams.person_page(person, 0, 10)
      assert {:ok, [%{rev: 10}], false, 10} = Streams.person_page(person, 8, 10)
      assert {:error, :cursor_expired} = Streams.person_page(person, 11, 10)
    end

    test "person item removals replace the prior feed row under the same revision key" do
      alias AttentionServer.Repository.Postgres.Streams

      person = "synthetic-item-removed"
      scope = {person, ""}
      id = AttentionServer.ChangeLog.item_resource({person, "app:fixture", "removed"})
      original = change(id)
      removed = %{original | kind: "item_removed", created_at_ms: 2}
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, 1} = Transaction.run([scope], &Transaction.append(&1, scope, [original]))
      assert {:ok, 2} = Transaction.run([scope], &Transaction.append(&1, scope, [removed]))
      assert {:ok, [%{rev: 2, kind: "item_removed", resource_id: ^id}], false, 2} =
               Streams.person_page(person, 0, 10)
      assert {:ok, %{rows: [["item", 2]]}} =
               Transaction.query(
                 "SELECT resource_kind, revision FROM harklight.stream_resource_revisions WHERE person_id = $1",
                 [person]
               )
    end

    @tag :tmp_dir
    test "PostgreSQL certificate authority follows FORMAT32 migration and sender rules", %{tmp_dir: dir} do
      alias AttentionServer.{DeviceIdentity, JSON, Relay, TLSFixtures}
      alias AttentionServer.ClientAPI.{Auth, Router}
      alias AttentionServer.Store.{AuthSchema, RecordTable}
      alias Exqlite.Sqlite3

      on_exit(restore_pg_auth_generation())

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      person = "synthetic-cert-account"
      agent_id = "00000000-0000-4000-8000-000000000001"
      sender_pattern = "app:synthetic"
      path = Path.join(dir, "certificates.sqlite3")
      flags_path = Path.join(dir, "feature-flags.json")
      File.write!(flags_path, ~s({"priority_level_editing":true}))
      opts = [store_path: path, agent_fixture_mode: true, feature_flags_path: flags_path, upload_cap: 2048,
        dashboard_origin: "https://example.test"]
      relay = start_supervised!({Relay, opts})
      assert :ok = Relay.setup_person(relay, person)
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      credentials =
        for {name, kind} <- [{"a1", :device}, {"a2", :device}, {"b1", :device}, {"unknown", :agent}],
            into: %{} do
          der = TLSFixtures.certificate_der!(certs, name)
          assert {:ok, key} = DeviceIdentity.from_certificate(der)

          result =
            case kind do
              :device -> Relay.setup_device(relay, person, key)
              :agent -> Relay.setup_agent_fixture(relay, person, agent_id, key, [sender_pattern])
            end

          assert :ok = result

          assert {:ok, _} =
                   Transaction.query(
                     "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, $3, 1)",
                     [key, person, to_string(kind)]
                   )

          conn =
            Plug.Test.conn(:get, "/v2/me")
            |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: der})

          {name, {key, conn}}
        end

      {legacy, _} = credentials["a1"]
      {pending, _} = credentials["a2"]
      {sender, _} = credentials["b1"]
      {agent, _} = credentials["unknown"]

      check = fn relay, mode, expected ->
        current = Router.init(relay: relay, auth: :device)
        postgres = Router.init(relay: nil, repository: :postgres, auth: :device,
          deployment_mode: mode, feature_flags_path: flags_path, upload_cap: 2048)

        for {name, kind} <- expected do
          {key, conn} = Map.fetch!(credentials, name)
          actual = Auth.device(conn, relay)

          case kind do
            :denied -> assert {:error, :unauthorized} = actual
            kind -> assert {:ok, %{key: ^key, person: ^person, kind: ^kind}} = actual
          end

          assert Auth.device(conn, {:postgres, mode}) == actual

          cause = if name == "unknown", do: :not_enrolled_or_revoked, else: :certificate_disabled_by_migration
          old = assert_auth_log(if(kind == :denied, do: cause), fn -> Router.call(conn, current) end)
          log = ExUnit.CaptureLog.capture_log(fn ->
            new = Router.call(conn, postgres)
            send(self(), {:certificate_response, new})
          end)
          assert_receive {:certificate_response, new}
          assert old.status == new.status

          lines =
            log
            |> String.split("\n")
            |> Enum.filter(&String.contains?(&1, "event=harklight_failure operation=client_api_auth"))

          if kind == :denied do
            assert [line] = lines
            assert line =~ "cause=#{cause} outcome=unauthorized"
            assert line =~ "device_key_fingerprint=#{String.slice(key, 0, 12)}"
            assert line =~ "request_id=#{new.assigns.client_api_request_id}"
            refute line =~ key
          else
            assert lines == []
          end

          if new.status == 200 do
            assert {:ok, expected} = JSON.decode_line(old.resp_body <> "\n")
            assert {:ok, observed} = JSON.decode_line(new.resp_body <> "\n")
            assert observed["features"]["bulk_seen"] == true
            assert observed["features"]["progress_dismissal"] == true
            # Feedback and intent follow the separate PostgreSQL agent rollout.
            assert observed["features"]["feedback"] == false
            assert observed["features"]["intent"] == false
            expected = expected |> put_in(["features", "feedback"], false) |> put_in(["features", "intent"], false)
            # The PostgreSQL store reports no company-lock marker; the SQLite stores do.
            expected = update_in(expected, ["account"], &Map.delete(&1, "company_locked"))
            # This unit fixture creates two independent server identities.
            assert Map.delete(expected, "server") == Map.delete(observed, "server")
            assert observed["server"] == %{"id" => "fixture"}
          end
        end
      end

      admitted = [{"a1", :device}, {"a2", :device}, {"b1", :device}, {"unknown", :denied}]
      check.(relay, :self_hosted, admitted)

      File.write!(flags_path, ~s({"server_matched_push_routing":true}))
      check.(relay, :self_hosted, admitted)
      stop_supervised!(Relay)

      {:ok, db} = Sqlite3.open(path)
      assert {:ok, %{minimum_generation: generation}} = AuthSchema.initialize(db)
      put_certificate_fact("harklight_auth_schema", 1, [1, generation, 0])

      for {key, phase} <- [{legacy, "legacy"}, {pending, "pending"}] do
        row = [key, person, phase]
        assert :ok = RecordTable.run(db, "INSERT INTO harklight_migration_roster VALUES (?, ?, ?)", row)
        put_certificate_fact("harklight_migration_roster", key, row)
      end
      put_certificate_session(db, person, pending, :binary.copy(<<41>>, 32), true)

      :ok = Sqlite3.close(db)
      relay = start_supervised!({Relay, opts})
      check.(relay, :self_hosted, [{"b1", :denied}])
      {_, legacy_conn} = credentials["a1"]
      grant_request = %{legacy_conn | method: "POST", path_info: ["v2", "auth", "migration-grants"],
        request_path: "/v2/auth/migration-grants"}
      assert %{status: 200} = assert_auth_log(nil, fn ->
        Router.call(grant_request, Router.init(relay: relay, auth: :device))
      end)

      assert :ok = Relay.setup_sender(relay, sender, sender_pattern)
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.sender_grants VALUES ($1, $2)", [
                 sender,
                 sender_pattern
               ])
      check.(relay, :self_hosted, admitted)
      stop_supervised!(Relay)

      relay = start_supervised!({Relay, Keyword.put(opts, :deployment_mode, :saas)})
      check.(relay, :saas, [{"a1", :denied}, {"a2", :denied}, {"b1", :device}, {"unknown", :denied}])
      stop_supervised!(Relay)

      {:ok, db} = Sqlite3.open(path)
      put_certificate_session(db, person, sender, :binary.copy(<<42>>, 32), false)
      assert :ok = RecordTable.run(db, "UPDATE harklight_migration_roster SET phase = 'activated' WHERE device_id = ?", [pending])
      put_certificate_fact("harklight_migration_roster", pending, [pending, person, "activated"])
      :ok = Sqlite3.close(db)

      relay = start_supervised!({Relay, opts})
      check.(relay, :self_hosted, [{"a1", :device}, {"a2", :denied}, {"b1", :denied}, {"unknown", :denied}])
      stop_supervised!(Relay)

      {:ok, db} = Sqlite3.open(path)
      assert :ok = RecordTable.run(db, "UPDATE harklight_auth_schema SET device_certificates_disabled = 1", [])
      put_certificate_fact("harklight_auth_schema", 1, [1, generation, 1])
      :ok = Sqlite3.close(db)

      relay = start_supervised!({Relay, opts})
      check.(relay, :self_hosted, [{"a1", :denied}, {"unknown", :denied}])
      assert :ok = Relay.revoke_agent_fixture(relay, agent)
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [agent])
      check.(relay, :self_hosted, [{"unknown", :denied}])
    end

    defp put_certificate_session(db, person, device, hash, pending?) do
      alias AttentionServer.NativeSignIn
      alias AttentionServer.Repository.Postgres.Attributes

      assert :ok =
               NativeSignIn.add_session(db, Base.encode16(hash, case: :lower), device, person, "fixture-proof", 10, pending?)
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.auth_sessions
                   (token_hash, person_id, principal_key, kind, principal_revision, attributes)
                 VALUES ($1, $2, $3, 'native', 1, $4)
                 """,
                 [hash, person, device, Attributes.encode(%{pending: pending?})]
               )
    end

    defp put_bulk_seen_preparation(person) do
      assert {:ok, %{rows: [[import_id, source, digest]]}} = Transaction.query(
        "SELECT import_id, source_sha256, manifest_sha256 FROM harklight.import_state WHERE singleton", [])
      put_certificate_fact(AttentionServer.Migration.PrepareBulkSeen.family(), person,
        {{import_id, source, digest}, %{"outcome" => "verified", "order_changed" => false}})
    end

    defp put_certificate_fact(family, key, row) do
      alias AttentionServer.Repository.Postgres.Attributes

      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)
                 ON CONFLICT (family, address) DO UPDATE SET body = excluded.body
                 """,
                 [family, Attributes.key(key), Attributes.encode(row)]
               )
    end

    @tag :tmp_dir
    test "instance prioritization preserves FORMAT32 settings and rolls back on audit failure", %{tmp_dir: dir} do
      alias AttentionServer.{DeviceIdentity, Relay, TLSFixtures}
      alias AttentionServer.Repository.Postgres.{Attributes, InstanceSettings}

      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      certificate = TLSFixtures.certificate_der!(certs, "a1")
      assert {:ok, key} = DeviceIdentity.from_certificate(certificate)
      opts = [store_path: Path.join(dir, "instance.sqlite3")]
      relay = start_supervised!({Relay, opts})
      assert {:ok, person} = Relay.operator_bootstrap(relay, certificate)
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.people (id, settings) VALUES ($1, $2)", [
                 person, Attributes.encode(%{alert_choices: "all"})
               ])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'owner', 1)",
                 [key, person]
               )

      authority = %{person: person, key: key, configured_owner_person: person, deployment_mode: :self_hosted}
      other = %{authority | configured_owner_person: "another-person"}
      compare = fn auth, {algorithm, endpoint, model} = values, expected ->
        assert Relay.save_dashboard_prioritization(
                 relay, auth.person, auth.key, auth.configured_owner_person, algorithm, endpoint, model
               ) == expected
        assert InstanceSettings.save(auth, values, 100) == expected
      end

      compare.(other, {"unknown", nil, nil}, {:error, :unknown_algorithm})
      compare.(other, {"baseline", nil, nil}, {:error, :forbidden})
      compare.(%{authority | key: "wrong-owner"}, {"baseline", "", ""}, {:error, :forbidden})
      compare.(authority, {"baseline", "http://fixture.example.test", "fixture"}, {:error, :invalid_endpoint})
      compare.(authority, {"baseline", "", nil}, {:error, :invalid_model})

      endpoint = "https://fixture.example.test/compose"
      model = "fixture-model"
      assert {:ok, expected} =
               Relay.save_dashboard_prioritization(relay, person, key, person, "jev-set", " " <> endpoint, model <> " ")
      durable = Map.take(expected, [:person_id, :algorithm_id, :endpoint, :model])
      assert durable == %{person_id: person, algorithm_id: "jev-set", endpoint: endpoint, model: model}
      assert {:ok, ^durable} = InstanceSettings.save(authority, {"jev-set", " " <> endpoint, model <> " "}, 100)
      {attrs, scalars, audits} = instance_settings_snapshot(person)
      assert attrs == %{algorithm_choices: "jev-set", alert_choices: "all"}
      assert scalars == %{"jev_endpoint" => endpoint, "jev_model" => model}
      assert {:ok, ^durable} = InstanceSettings.save(authority, {"jev-set", endpoint, model}, 101)
      assert {^attrs, ^scalars, ^audits} = instance_settings_snapshot(person)

      assert {:ok, _} =
               Transaction.query(
                 "ALTER TABLE harklight.compatibility_facts ADD CONSTRAINT fixture_audit CHECK (family <> 'runtime_audit') NOT VALID",
                 []
               )
      try do
        assert {:error, :storage_unavailable} = InstanceSettings.save(authority, {"baseline", "", ""}, 102)
        assert {^attrs, ^scalars, ^audits} = instance_settings_snapshot(person)
      after
        assert {:ok, _} =
                 Transaction.query("ALTER TABLE harklight.compatibility_facts DROP CONSTRAINT fixture_audit", [])
      end

      assert {:ok, cleared} = Relay.save_dashboard_prioritization(relay, person, key, person, "baseline", "", "")
      assert {:ok, persisted} = InstanceSettings.save(authority, {"baseline", "", ""}, 103)
      assert persisted == Map.take(cleared, [:person_id, :algorithm_id, :endpoint, :model])
      assert {%{algorithm_choices: "baseline", alert_choices: "all"}, %{"jev_endpoint" => nil, "jev_model" => nil}, count} =
               instance_settings_snapshot(person)
      assert count == audits + 1
      assert {:ok, %{rows: []}} =
               Transaction.query("SELECT head FROM harklight.stream_heads WHERE person_id = $1", [person])

      stop_supervised!(Relay)
      relay = start_supervised!({Relay, Keyword.put(opts, :deployment_mode, :saas)})
      assert {:error, :forbidden} = Relay.save_dashboard_prioritization(relay, person, key, person, "baseline", "", "")
      assert {:error, :forbidden} = InstanceSettings.save(%{authority | deployment_mode: :saas}, {"baseline", "", ""}, 104)
    end

    defp instance_settings_snapshot(person) do
      alias AttentionServer.Repository.Postgres.Attributes

      assert {:ok, %{rows: [[encoded]]}} =
               Transaction.query("SELECT settings FROM harklight.people WHERE id = $1", [person])
      assert {:ok, attrs} = Attributes.decode(encoded)
      assert {:ok, %{rows: rows}} =
               Transaction.query("SELECT family, body FROM harklight.compatibility_facts WHERE family IN ('jev_endpoint', 'jev_model')", [])
      facts = Map.new(rows, fn [family, body] ->
        assert {:ok, value} = Attributes.decode(body)
        {family, value}
      end)
      assert {:ok, %{rows: [[count]]}} =
               Transaction.query("SELECT count(*) FROM harklight.compatibility_facts WHERE family = 'runtime_audit'", [])
      {attrs, facts, count}
    end

    test "unrelated streams commit independently and same-stream revisions follow commit order" do
      observer = self()
      scope = {"synthetic-one", ""}
      unrelated = {"synthetic-two", ""}

      first =
        Task.async(fn ->
          Transaction.run([scope], fn heads ->
            with {:ok, 1} <- Transaction.append(heads, scope, [change("first")]) do
              send(observer, :first_appended)
              receive do
                :commit_first -> {:ok, 1}
              after
                4_000 -> {:error, :test_timeout}
              end
            end
          end)
        end)

      assert_receive :first_appended, 2_000

      second =
        Task.async(fn ->
          Transaction.run([scope], &Transaction.append(&1, scope, [change("second")]))
        end)

      assert {:ok, 1} =
               Transaction.run([unrelated], &Transaction.append(&1, unrelated, [change("third")]))

      assert {:ok, %{rows: []}} =
               Transaction.query(
                 "SELECT revision FROM harklight.stream_changes WHERE person_id = $1",
                 [elem(scope, 0)]
               )

      send(first.pid, :commit_first)
      assert {:ok, 1} = Task.await(first)
      assert {:ok, 2} = Task.await(second)

      assert {:ok, %{rows: [[1, "first"], [2, "second"]]}} =
               Transaction.query(
                 """
                 SELECT revision, resource_id FROM harklight.stream_changes
                 WHERE person_id = $1 ORDER BY revision
                 """,
                 [elem(scope, 0)]
               )
    end

    test "ordinary item facts are scoped to the recipient or enrolled origin" do
      alias AttentionServer.Repository.{AgentItems, RecipientItems}
      alias AttentionServer.Repository.Postgres.Attributes

      person = "synthetic-item-owner"
      origin = "synthetic-item-origin"
      body = %{"title" => "Synthetic item"}
      facts = Attributes.encode(%{field_warnings: []})

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [origin, person]
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms,
                    accepted_position, free_order, attributes)
                 VALUES ('fixture-item', $1, $2, 'app:test', 'fixture-message', 1, 20, 7, 8, $3)
                 """,
                 [person, origin, facts]
               )
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_revisions VALUES ('fixture-item', 1, 20, $1)",
                 [Attributes.encode(body)]
               )
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_recipients (message_id, person_id, item_id) VALUES ('fixture-item', $1, 'i7')",
                 [person]
               )

      assert {:ok, {^person, "app:test", "fixture-message"} = key,
              %{message: ^body, revision: 1, accepted_seq: 7, free_order: 8} = record} =
               RecipientItems.fetch(:postgres, person, "i7")

      assert {:ok, ^key, ^record} = AgentItems.owned_item(:postgres, {person, origin}, "i7")
      assert {:error, :not_found} = AgentItems.owned_item(:postgres, {person, "other"}, "i7")
      assert {:error, :not_found} = RecipientItems.fetch(:postgres, "other", "i7")

      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.messages SET attributes = $1 WHERE id = 'fixture-item'",
                 [Attributes.encode(%{"full_bounced_at_ms" => 99})]
               )

      assert {:error, :not_found} = RecipientItems.fetch(:postgres, person, "i7")
      assert {:ok, ^key, _} = AgentItems.owned_item(:postgres, {person, origin}, "i7")
    end

    @tag :tmp_dir
    test "bounded ordinary summary facts match retained FORMAT32 ranks and chat", %{tmp_dir: dir} do
      alias AttentionServer.{ChangeLog, JSON, Relay}
      alias AttentionServer.ClientAPI.{Reads, Writes}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Store.RecordTable

      {relay, _browser, _backend, _cookie, principal} = browser_fixture(dir)
      person = principal.person
      origin = "synthetic-summary-origin"
      handle = "10000000-0000-4000-8000-000000000085"
      key = {person, "app:fixture", "summary"}
      assert :ok = Relay.setup_device(relay, person, origin)
      assert :ok = Relay.setup_sender(relay, origin, "app:fixture")
      forward = %{
        "v" => 1, "type" => "forward", "op_id" => "00000000-0000-4000-8000-000000000051",
        "session_handle" => handle,
        "message" => %{"sender_id" => "app:fixture", "message_id" => "summary", "created_at" => 1, "title" => "Summary"}
      }

      assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(forward) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      assert {:ok, 200, _, false} =
               Writes.reply(relay, principal, "i1", "Synthetic discussion", [], "00000000-0000-4000-8000-000000000052")

      state = :sys.get_state(relay)
      entries = state.store.engine.origin_feeds[{person, origin}].entries
      turn = Enum.find_value(entries, fn
        {seq, %{"kind" => "discussion", "author" => "person"}} -> seq
        _ -> nil
      end)
      assert is_integer(turn)
      agent_reply = %{
        "v" => 1, "type" => "conversation_reply", "op_id" => "00000000-0000-4000-8000-000000000053",
        "sender_id" => "app:fixture", "message_id" => "summary", "request_revision" => 1,
        "in_reply_to" => turn, "text" => "Synthetic response"
      }
      assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(agent_reply) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      assert {:ok, 200, _, false} = Writes.acknowledge(relay, principal, "i1", "00000000-0000-4000-8000-000000000054")

      assert {:ok, %{"rev" => head, "item" => item}} = Reads.item(relay, principal, "i1")
      assert %{"acknowledged" => true, "chat" => %{"started" => true, "unread_replies" => 1}} = item
      state = :sys.get_state(relay)
      assert {:ok, [[rank_key, rank_json]]} =
               RecordTable.select(state.store.db, "SELECT rank_key, rank_json FROM client_ranks WHERE person_id = ? AND item_id = 'i1'", [person])
      assert {:ok, rank} = JSON.decode_line(rank_json <> "\n")

      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [origin, person]
               )
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.origin_sessions (person_id, origin_key, handle) VALUES ($1, $2, $3)", [
                 person, origin, handle
               ])
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, session_handle, sender_id, message_id, revision, accepted_at_ms, accepted_position)
                 VALUES ('summary-item', $1, $2, $3, 'app:fixture', 'summary', 1, 1, 1)
                 """,
                 [person, origin, handle]
               )
      attrs = Attributes.encode(%{visible: true, substantive_revision: 1})
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.message_recipients (message_id, person_id, item_id, seen_revision, attributes)
                 VALUES ('summary-item', $1, 'i1', 1, $2)
                 """,
                 [person, attrs]
               )
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.stream_heads (person_id, origin_key, head, seed_revision) VALUES ($1, '', $2, 1)", [
                 person, head
               ])
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.stream_resource_revisions VALUES ($1, '', 'item', $2, $3, NULL)", [
                 person, ChangeLog.item_resource(key), item["rev"]
               ])
      put_summary_fact("client_rank_state", person, [person])
      put_summary_fact("client_ranks", {person, "i1"}, [person, "i1", rank_key, rank_json])

      read = fn p -> Transaction.snapshot(fn -> RecipientItems.summary_facts(:postgres, p, "i1") end) end
      assert {:error, :transaction_required} = RecipientItems.summary_facts(:postgres, person, "i1")
      assert {:error, :not_found} = read.("other-person")
      assert {:ok, %{rank: ^rank, head: ^head, chat: :unprojected, availability: :unprojected, acknowledged: true}} = read.(person)

      summary = state.store.engine.route_b_index.conversation_summary_by_item[key]
      chat_attrs = Attributes.encode(%{
        chat_started: summary.chat_started, latest_origin_reply_seq: summary.latest_origin_reply_seq, unread_replies: 1
      })
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.conversations VALUES ('summary-item', 'summary-item', $1)", [chat_attrs])
      stamp = item["availability"]["last_detached_at_ms"]
      put_summary_fact("item_availability", {:row, :item_availability, key}, {item["availability"]["state"], stamp})

      assert {:ok, actual} = read.(person)
      assert actual.resource_revision == item["rev"]
      assert Map.drop(actual.rank, ["_reply", "_thread"]) == item["rank"]
      assert actual.chat == item["chat"]
      assert actual.availability == item["availability"]

      assert {:ok, _} = Transaction.query("UPDATE harklight.messages SET revision = 2 WHERE id = 'summary-item'", [])
      assert {:ok, %{request_revision: 2, acknowledged: true}} = read.(person)
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.message_recipients SET attributes = $1 WHERE message_id = 'summary-item'", [
                 Attributes.encode(%{visible: true, substantive_revision: 2})
               ])
      assert {:ok, %{request_revision: 2, acknowledged: false}} = read.(person)

      assert {:ok, _} =
               Transaction.query("DELETE FROM harklight.compatibility_facts WHERE family = 'client_rank_state' AND address = $1", [
                 Attributes.key(person)
               ])
      assert {:error, :storage_unavailable} = read.(person)
    end

    defp put_summary_fact(family, address, value) do
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.compatibility_facts VALUES ($1, $2, $3)", [
                 family, Attributes.key(address), Attributes.encode(value)
               ])
    end

    @tag :tmp_dir
    test "ordinary PostgreSQL item preserves the full FORMAT32 body and inherited UI/1 file IDs", %{tmp_dir: dir} do
      alias AttentionServer.{ChangeLog, JSON, Relay}
      alias AttentionServer.ClientAPI.{Context, Reads, Resources, Router, Writes}
      alias AttentionServer.Repository.Postgres.Identities
      alias AttentionServer.Store.RecordTable

      {relay, _browser, backend, cookie, principal} = browser_fixture(dir)
      person = principal.person
      origin = "synthetic-item-complete-origin"
      session = "10000000-0000-4000-8000-000000000092"
      key = {person, "app:fixture", "complete"}
      assert :ok = Relay.setup_device(relay, person, origin)
      assert :ok = Relay.setup_sender(relay, origin, "app:fixture")

      image = %{"kind" => "image", "x" => 0, "y" => 0, "width" => 100, "height" => 100, "file" => "plan.png"}
      action = %{"id" => "blue", "label" => "Blue", "kind" => "value", "value" => "blue", "illustration" => "plan"}
      screen = %{
        "schema" => "attention-client.ui/1",
        "requires" => ~w(scene/1 result/1 illustration/1 response/1 image/1),
        "illustrations" => [%{"id" => "plan", "label" => "Plan", "width" => 100, "height" => 100, "primitives" => [image]}],
        "inputs" => [%{"id" => "choice", "label" => "Choose", "kind" => "response", "actions" => [action]}],
        "open" => %{"kind" => "input", "id" => "choice", "layout" => "cards"},
        "resolved" => %{"kind" => "text", "text" => "Recorded", "style" => "body"},
        "submission" => %{"label" => "Send", "result" => %{"kind" => "input", "id" => "choice"}}
      }
      message = %{
        "sender_id" => "app:fixture", "message_id" => "complete", "created_at" => 1,
        "title" => "First", "message_type" => "request", "answer_ui" => screen
      }

      request = fn payload ->
        assert {:ok, reply} = Relay.request_line(relay, origin, JSON.encode!(Map.put(payload, "v", 1)) <> "\n")
        assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      end

      request.(%{
        "type" => "forward", "op_id" => "00000000-0000-4000-8000-000000000061",
        "session_handle" => session, "message" => message,
        "files" => Enum.map(["unused.png", "plan.png"], &%{"name" => &1, "data_base64" => "AAEC"})
      })
      request.(%{
        "type" => "conversation_revise", "op_id" => "00000000-0000-4000-8000-000000000062",
        "sender_id" => "app:fixture", "message_id" => "complete", "base_revision" => 1,
        "message" => %{message | "title" => "Current"},
        "files" => [%{"name" => "current.bin", "data_base64" => "AQI="}]
      })
      assert {:ok, 200, _, false} =
               Writes.answer(relay, principal, "i1", 2, {:result, %{"choice" => "blue"}}, "00000000-0000-4000-8000-000000000063")

      source_state = :sys.get_state(relay)
      terminal =
        source_state.store.engine.origin_feeds[{person, origin}].entries
        |> Map.values()
        |> Enum.find(&(&1["kind"] == "terminal"))
      assert %{"feed_seq" => terminal_seq} = terminal
      assert {:ok, _} =
               GenServer.call(relay, {:origin_ack2, origin, terminal_seq,
                 %{"op_id" => "00000000-0000-4000-8000-000000000064", "outcome" => "handed"}})
      request.(%{
        "type" => "conversation_result", "op_id" => "00000000-0000-4000-8000-000000000065",
        "sender_id" => "app:fixture", "message_id" => "complete", "in_reply_to" => terminal_seq, "status" => "applied"
      })

      path = "/v2/items/i1"
      conn = browser_request(:get, path, cookie)
      format32 = Router.init(relay: relay, auth: {:browser, backend, nil})
      assert %{status: 200, resp_body: expected} = response = Router.call(conn, format32)
      assert [tag] = Plug.Conn.get_resp_header(response, "etag")
      assert {:ok, %{"rev" => head, "item" => item}} = JSON.decode_line(expected <> "\n")
      assert %{
        "request_revision" => 2,
        "files" => [%{"file_id" => "fi1.2.0", "name" => "current.bin"}, %{"file_id" => "fi1.1.1", "name" => "plan.png"}],
        "terminal" => %{"answer" => %{"kind" => "result", "value" => %{"choice" => "blue"}}},
        "result" => %{"status" => "applied"}
      } = item

      state = :sys.get_state(relay)
      record = state.store.engine.messages[key]
      files = Resources.item_file_refs(record, state.store.engine.uploads)
      assert files == item["files"]
      assert {:ok, [[rank_key, rank_json]]} =
               RecordTable.select(state.store.db, "SELECT rank_key, rank_json FROM client_ranks WHERE person_id = ? AND item_id = 'i1'", [person])

      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)", [origin, person])
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.origin_sessions (person_id, origin_key, handle) VALUES ($1, $2, $3)", [person, origin, session])
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, session_handle, sender_id, message_id, revision,
                    accepted_at_ms, accepted_position, free_order, terminal)
                 VALUES ('complete-item', $1, $2, $3, 'app:fixture', 'complete', 2, $4, 1, $5, $6)
                 """,
                 [person, origin, session, record.accepted_at, Map.get(record, :free_order), Attributes.encode(record.terminal)]
               )
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.message_revisions VALUES ('complete-item', 2, $1, $2)", [
                 record.revision_accepted_at, Attributes.encode(record.message)
               ])

      bounce = state.store.engine.bounce_revisions[key]
      substantive = Map.get(bounce.raw_to_substantive, 2, bounce.current_substantive_revision)
      metadata = %{visible: true, substantive_revision: substantive, origin_result: record.origin_result}
      seen = if item["seen"], do: substantive
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.message_recipients VALUES ('complete-item', $1, 'i1', $2, $3)", [
                 person, seen, Attributes.encode(metadata)
               ])
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)", [person, head])
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.stream_resource_revisions VALUES ($1, '', 'item', $2, $3, NULL)", [
                 person, ChangeLog.item_resource(key), item["rev"]
               ])
      put_summary_fact("client_rank_state", person, [person])
      put_summary_fact("client_ranks", {person, "i1"}, [person, "i1", rank_key, rank_json])

      ctx = %Context{principal: nil, relay: nil, request_id: nil, params: %{item_id: "i1"}}
      assert %{status: 503} = Reads.get_postgres_item(conn, ctx)
      chat = %{
        chat_started: item["chat"]["started"],
        latest_origin_reply_seq: nil,
        unread_replies: item["chat"]["unread_replies"]
      }
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.conversations VALUES ('complete-item', 'complete-item', $1)", [Attributes.encode(chat)])
      availability = item["availability"]
      put_summary_fact("ordinary_item_availability", {person, "i1"}, {
        availability["state"], availability["last_detached_at_ms"]
      })
      assert %{status: 503} = Reads.get_postgres_item(conn, ctx)
      put_summary_fact("ordinary_item_files", {person, "i1", 2}, files)

      assert %{status: 200, resp_body: ^expected} = actual = Reads.get_postgres_item(conn, ctx)
      assert [^tag] = Plug.Conn.get_resp_header(actual, "etag")
      conditional = Plug.Conn.put_req_header(conn, "if-none-match", tag)
      assert %{status: 304, resp_body: ""} = Reads.get_postgres_item(conditional, ctx)
      pg = Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, nil})
      assert %{status: 404} = Router.call(conn, pg)

      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.messages (id, person_id, origin_key, sender_id, message_id, kind, revision, accepted_at_ms)
        VALUES ('complete', $1, $2, 'app:fixture', 'complete', 'shared', 2, 1)
        """, [person, origin])
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.message_revisions VALUES ('complete', 2, 1, $1)", [
                 Attributes.encode(record.message)
               ])
      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.message_recipients VALUES ('complete', $1, 'i99', $2, $3)", [
                 person, seen, Attributes.encode(metadata)
               ])
      snapshot = fn -> AttentionServer.Repository.RecipientItems.summary_facts(:postgres, person, "i99") end
      assert {:error, :not_found} = Transaction.snapshot(snapshot)
      assert {:error, :storage_unavailable} =
               AttentionServer.Repository.Postgres.Items.current_recipient(person, "i99", 2)
      assert %{status: 404} = Reads.get_postgres_item(conn, %{ctx | params: %{item_id: "i99"}})

      verify_native_ordinary_items(relay, dir, principal, key, record, ctx)
    end

    defp verify_native_ordinary_items(relay, dir, owner, key, record, ctx) do
      alias AttentionServer.{BrowserAuth, ChangeLog, DeviceIdentity, DeviceProof, JSON, Relay, TLSFixtures}
      alias AttentionServer.ClientAPI.{Reads, Resources, Router}
      alias AttentionServer.Store.AuthSchema
      alias Exqlite.Sqlite3

      person = owner.person
      native = "synthetic-item-native"
      other_person = "synthetic-other-item-account"
      other_device = "synthetic-other-item-native"
      certs = TLSFixtures.create!()
      on_exit(fn -> File.rm_rf!(certs) end)
      der = TLSFixtures.certificate_der!(certs, "a1")
      assert {:ok, certificate} = DeviceIdentity.from_certificate(der)
      outsider_der = TLSFixtures.certificate_der!(certs, "b1")
      assert {:ok, outsider_certificate} = DeviceIdentity.from_certificate(outsider_der)

      assert :ok = Relay.setup_person(relay, other_person)
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [other_person])
      for {p, device} <- [
            {person, native}, {person, certificate}, {other_person, other_device},
            {other_person, outsider_certificate}
          ] do
        assert :ok = Relay.setup_device(relay, p, device)
        assert {:ok, _} =
                 Transaction.query("INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)", [device, p])
      end
      for key <- [certificate, outsider_certificate] do
        assert :ok = Relay.setup_sender(relay, key, "app:fixture")
        assert {:ok, _} = Transaction.query("INSERT INTO harklight.sender_grants VALUES ($1, 'app:fixture')", [key])
      end
      subscribe = %{
        "v" => 1, "type" => "subscribe_remote", "op_id" => "00000000-0000-4000-8000-000000000066",
        "revision" => 1, "sender_ids" => ["app:fixture"]
      }
      assert {:ok, reply} = Relay.request_line(relay, native, JSON.encode!(subscribe) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      state = :sys.get_state(relay)
      assert %{revision: 1, senders: senders} = state.store.engine.subscriptions[{person, native}]
      assert MapSet.member?(senders, "app:fixture")
      files = Resources.revision_file_refs(1, 2, record.files_by_revision[2], state.store.engine.uploads)
      put_summary_fact("ordinary_revision_files", {person, "i1", 2}, files)
      stop_supervised!(Relay)

      path = Path.join(dir, "relay.sqlite3")
      {:ok, db} = Sqlite3.open(path)
      tokens =
        for {p, device, pending?} <- [{person, native, true}, {person, record.origin, false}, {other_person, other_device, false}],
            into: %{} do
          token = BrowserAuth.new_secret()
          hash = token |> DeviceProof.digest() |> Base.decode16!(case: :lower)
          put_certificate_session(db, p, device, hash, pending?)
          {device, token}
        end
      :ok = Sqlite3.close(db)
      relay = start_supervised!({Relay,
        store_path: path, deployment_mode: :saas, shared_messages: true, groups: true})
      ctx = %{ctx | shared_features: %{shared_messages: true, groups: true}}

      with_pg_auth_generation(AuthSchema.supported_generation(), fn ->
        legacy_web = Router.init(relay: relay, auth: {:browser, nil, nil})
        legacy_cert = Router.init(relay: relay, auth: :device)
        postgres_cert = Router.init(relay: nil, repository: :postgres, auth: :device,
          deployment_mode: :saas, shared_messages: true, groups: true)
        make_bearer = fn path, device ->
          Plug.Test.conn(:get, path)
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> Map.fetch!(tokens, device))
        end
        make_certificate = fn path, certificate_der ->
          Plug.Test.conn(:get, path)
          |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: certificate_der})
        end

        native_item = make_bearer.("/v2/items/i1", native)
        native_rev = make_bearer.("/v2/items/i1/revisions/2", native)
        rev_ctx = %{ctx | params: %{item_id: "i1", n: "2"}}
        certificate_item = make_certificate.("/v2/items/i1", der)
        certificate_rev = make_certificate.("/v2/items/i1/revisions/2", der)
        requests = [
          {native_item, legacy_web, &Reads.get_postgres_item(&1, ctx)},
          {native_rev, legacy_web, &Reads.get_postgres_revision(&1, rev_ctx, :web)},
          {certificate_item, legacy_cert, &Router.call(&1, postgres_cert)},
          {certificate_rev, legacy_cert, &Router.call(&1, postgres_cert)}
        ]

        put_certificate_fact("shared_read_access", person, false)

        for {request, legacy, read} <- requests,
            {features, error} <- [
              {"groups", "invalid_field"},
              {"shared_messages", "unsupported"},
              {"shared_messages,groups", "unsupported"}
            ] do
          conn = Plug.Conn.put_req_header(request, "harklight-features", features)
          assert %{status: 400, assigns: %{client_api_error: ^error}} = Router.call(conn, legacy)
          assert %{status: 400, assigns: %{client_api_error: ^error}} = read.(conn)
        end

        assert :ok = Relay.replace_hosted_organization(relay, "synthetic-native-item-org", [person])
        put_certificate_fact("shared_read_access", person, true)

        store = :sys.get_state(relay).store
        resource = ChangeLog.item_resource(key)
        assert {:ok, head} = ChangeLog.head(store, person)
        assert {:ok, rev} = ChangeLog.rev(store, person, resource)
        assert {:ok, _} =
                 Transaction.query("UPDATE harklight.stream_heads SET head = $2 WHERE person_id = $1 AND origin_key = ''", [person, head])
        assert {:ok, _} =
                 Transaction.query("""
                 UPDATE harklight.stream_resource_revisions SET revision = $3
                 WHERE person_id = $1 AND origin_key = '' AND resource_kind = 'item' AND resource_id = $2
                 """, [person, resource, rev])

        assert %{status: 503} = Reads.get_postgres_item(native_item, ctx)
        assert_item_response_parity(Router.call(native_rev, legacy_web), Reads.get_postgres_revision(native_rev, rev_ctx, :web))
        put_summary_fact("device_subscription_heads", {person, native}, 1)
        put_summary_fact("device_subscription_senders", {person, native, 1, "app:fixture"}, true)
        put_summary_fact("device_subscription_heads", {person, certificate}, 0)

        response = Reads.get_postgres_item(native_item, ctx)
        assert_item_response_parity(Router.call(native_item, legacy_web), response)
        assert {:ok, %{"item" => %{"as" => "message"}}} = JSON.decode_line(response.resp_body <> "\n")
        own = make_bearer.("/v2/items/i1", record.origin)
        response = Reads.get_postgres_item(own, ctx)
        assert_item_response_parity(Router.call(own, legacy_web), response)
        assert {:ok, %{"item" => own_item}} = JSON.decode_line(response.resp_body <> "\n")
        refute Map.has_key?(own_item, "as")

        response = Router.call(certificate_item, postgres_cert)
        assert_item_response_parity(Router.call(certificate_item, legacy_cert), response)
        assert {:ok, %{"item" => %{"as" => "knock"}}} = JSON.decode_line(response.resp_body <> "\n")
        assert_item_response_parity(Router.call(certificate_rev, legacy_cert), Router.call(certificate_rev, postgres_cert))

        for path <- ["/v2/items/i1", "/v2/items/i1/revisions/2"] do
          outsider = make_certificate.(path, outsider_der)
          assert %{status: 404} = Router.call(outsider, legacy_cert)
          assert %{status: 404} = Router.call(outsider, postgres_cert)
        end

        shared_paths = [
          "/v2/items/shared_unknown",
          "/v2/items/shared_unknown/revisions/1",
          "/v2/items/shared_unknown/entries"
        ]
        for path <- shared_paths do
          assert %{status: 404} = Router.call(make_certificate.(path, der), postgres_cert)
        end

        entry_request = make_certificate.("/v2/items/i1/entries", der)
        assert %{status: 503, assigns: %{client_api_error: "storage_unavailable"}} =
                 Router.call(entry_request, postgres_cert)

        assert %{status: 401} = denied = Router.call(Plug.Test.conn(:get, "/v2/items/i1"), postgres_cert)
        assert Plug.Conn.get_resp_header(denied, "connection") == ["close"]
        assert %{status: 404} =
                 Router.call(certificate_item, Router.init(relay: nil, repository: :postgres, auth: :device))
        for {request, legacy, read} <- requests, features <- ["shared_messages", "shared_messages,groups"] do
          conn = Plug.Conn.put_req_header(request, "harklight-features", features)
          source = Router.call(conn, legacy)
          assert_item_response_parity(source, read.(conn))
          assert [etag] = Plug.Conn.get_resp_header(source, "etag")
          cached = Plug.Conn.put_req_header(conn, "if-none-match", etag)
          assert %{status: 304, resp_body: ""} = Router.call(cached, legacy)
          assert %{status: 304, resp_body: ""} = read.(cached)
        end

        postgres_router = Router.init(repository: :postgres, relay: nil, auth: {:browser, nil, nil},
          shared_messages: true, groups: true)
        assert %{status: 404} = Router.call(native_rev, postgres_router)

        other = make_bearer.("/v2/items/i1", other_device)
        assert %{status: 404} = Router.call(other, legacy_web)
        assert %{status: 404} = Reads.get_postgres_item(other, ctx)
        other_rev = make_bearer.("/v2/items/i1/revisions/2", other_device)
        assert %{status: 404} = Router.call(other_rev, legacy_web)
        assert %{status: 404} = Reads.get_postgres_revision(other_rev, rev_ctx, :web)

        for device <- [native, certificate] do
          assert :ok = Relay.owner_revoke_device(relay, person, owner.key, device)
          assert {:ok, _} = Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [device])
        end
        assert %{status: 401} = Router.call(native_item, legacy_web)
        assert %{status: 401} = Reads.get_postgres_item(native_item, ctx)
        assert %{status: 401} = Router.call(certificate_rev, legacy_cert)
        assert %{status: 401} = Router.call(certificate_rev, postgres_cert)
      end)
    end

    defp assert_item_response_parity(legacy, postgres) do
      assert legacy.status == 200
      assert postgres.status == 200
      assert legacy.resp_body == postgres.resp_body
      assert Plug.Conn.get_resp_header(legacy, "etag") == Plug.Conn.get_resp_header(postgres, "etag")
    end

    defp with_pg_auth_generation(generation, test) do
      restore = restore_pg_auth_generation()

      try do
        put_certificate_fact("harklight_auth_schema", 1, [1, generation, 0])
        test.()
      after
        restore.()
      end
    end

    defp restore_pg_auth_generation do
      address = Attributes.key(1)

      assert {:ok, %{rows: rows}} =
               Transaction.query(
                 "SELECT body FROM harklight.compatibility_facts WHERE family = 'harklight_auth_schema' AND address = $1",
                 [address]
               )

      fn ->
        case rows do
          [] ->
            assert {:ok, _} =
                     Transaction.query(
                       "DELETE FROM harklight.compatibility_facts WHERE family = 'harklight_auth_schema' AND address = $1",
                       [address]
                     )

          [[body]] ->
            assert {:ok, _} =
                     Transaction.query(
                       "UPDATE harklight.compatibility_facts SET body = $2 WHERE family = 'harklight_auth_schema' AND address = $1",
                       [address, body]
                     )
        end
      end
    end

    test "an attachment is served only after its complete chunk sequence and digest verify" do
      alias AttentionServer.Repository.Postgres.Uploads

      person = "synthetic-upload-person"
      owner = "synthetic-upload-owner"
      ref = {person, owner, "synthetic-attachment"}
      full = :binary.copy(<<42>>, Uploads.chunk_bytes())
      tail = <<0, 1, 255>>
      size = byte_size(full) + byte_size(tail)
      digest = :crypto.hash(:sha256, [full, tail])

      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])
      assert {:error, :upload_cap_exceeded} =
               Uploads.begin_upload(
                 person, owner, "synthetic-attachment", size, digest, %{},
                 upload_limits(size - 1, size)
               )
      assert {:ok, "synthetic-attachment"} =
               Uploads.begin_upload(
                 person, owner, "synthetic-attachment", size, digest, %{}, upload_limits(size, size)
               )
      assert {:error, :not_found} = Uploads.read_chunk(person, "synthetic-attachment", 0)
      assert {:error, :invalid_chunk} = Uploads.put_chunk(ref, 0, tail)
      assert {:error, :not_found} =
               Uploads.put_chunk({person, "other-owner", "synthetic-attachment"}, 0, full)

      assert {:ok, :stored} = Uploads.put_chunk(ref, 0, full)
      assert {:ok, :stored} = Uploads.put_chunk(ref, 0, full)
      assert {:error, :upload_conflict} =
               Uploads.put_chunk(ref, 0, :binary.copy(<<43>>, byte_size(full)))
      assert {:error, :incomplete_upload} = Uploads.complete(ref, 10)
      assert {:ok, :stored} = Uploads.put_chunk(ref, 1, tail)
      assert {:ok, "synthetic-attachment"} = Uploads.complete(ref, 10)
      assert {:ok, "synthetic-attachment"} = Uploads.complete(ref, 11)
      assert {:ok, ^full} = Uploads.read_chunk(person, "synthetic-attachment", 0)
      assert {:ok, ^tail} = Uploads.read_chunk(person, "synthetic-attachment", 1)
      assert {:error, :not_found} = Uploads.read_chunk("other-person", "synthetic-attachment", 0)
      assert {:error, :upload_completed} = Uploads.put_chunk(ref, 1, tail)

      assert {:ok, "corrupt-attachment"} =
               Uploads.begin_upload(
                 person, owner, "corrupt-attachment", 3, digest, %{}, upload_limits(:none, size + 3)
               )
      corrupt = {person, owner, "corrupt-attachment"}
      assert {:ok, :stored} = Uploads.put_chunk(corrupt, 0, tail)
      assert {:error, :upload_digest_mismatch} = Uploads.complete(corrupt, 10)
      assert {:error, :not_found} = Uploads.read_chunk(person, "corrupt-attachment", 0)

      empty_digest = :crypto.hash(:sha256, <<>>)
      assert {:ok, "empty-attachment"} =
               Uploads.begin_upload(
                 person, owner, "empty-attachment", 0, empty_digest, %{}, upload_limits(:none, size + 3)
               )
      assert {:ok, "empty-attachment"} = Uploads.complete({person, owner, "empty-attachment"}, 10)
    end

    test "a committed upload reservation can be replayed after its response is lost" do
      alias AttentionServer.Repository.Postgres.Uploads

      person = "synthetic-upload-replay"
      owner = "synthetic-owner"
      id = "resumable-upload"
      bytes = <<1, 2, 3>>
      digest = :crypto.hash(:sha256, bytes)
      metadata = %{filename: "fixture.bin"}
      observer = self()
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people VALUES ($1)", [person])

      {writer, monitor} =
        spawn_monitor(fn ->
          result = Uploads.begin_upload(person, owner, id, 3, digest, metadata, upload_limits(3, 3))
          send(observer, {:reservation_committed, result})
          receive do: (:response_delivered -> :ok)
        end)

      assert_receive {:reservation_committed, {:ok, ^id}}, 2_000
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, 2_000

      assert {:ok, ^id} =
               Uploads.begin_upload(person, owner, id, 3, digest, metadata, upload_limits(2, 2))
      assert {:error, :upload_conflict} =
               Uploads.begin_upload(person, owner, id, 3, digest, %{}, upload_limits(3, 3))
      assert {:error, :upload_conflict} =
               Uploads.begin_upload(person, "other-owner", id, 3, digest, metadata, upload_limits(3, 3))
      assert {:ok, :stored} = Uploads.put_chunk({person, owner, id}, 0, bytes)
      assert {:ok, ^id} = Uploads.complete({person, owner, id}, 11)
      assert {:ok, ^bytes} = Uploads.read_chunk(person, id, 0)
    end

    test "parallel reservations share the account cap across upload owners" do
      alias AttentionServer.Repository.Postgres.Uploads

      person = "synthetic-upload-quota"
      bytes = <<1, 2, 3>>
      digest = :crypto.hash(:sha256, bytes)
      observer = self()
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people VALUES ($1)", [person])

      blocker =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            assert {:ok, %{num_rows: 1}} =
                     Transaction.query(
                       "SELECT id FROM harklight.people WHERE id = $1 FOR NO KEY UPDATE",
                       [person]
                     )

            send(observer, :account_locked)
            receive do: (:release_account -> {:ok, :released})
          end)
        end)

      assert_receive :account_locked, 2_000

      requests =
        for id <- ["quota-one", "quota-two"] do
          Task.async(fn ->
            Uploads.begin_upload(person, id, id, 3, digest, %{}, upload_limits(3, 5))
          end)
        end

      await_admission_waits(100)
      send(blocker.pid, :release_account)
      assert {:ok, :released} = Task.await(blocker)
      assert [{:error, :upload_cap_exceeded}, {:ok, winner}] =
               requests |> Enum.map(&Task.await/1) |> Enum.sort()

      assert {:ok, :stored} = Uploads.put_chunk({person, winner, winner}, 0, bytes)
      assert {:ok, 0} = Uploads.cleanup(person, 99)
      assert {:ok, 1} = Uploads.cleanup(person, 100)
      assert {:ok, %{rows: [[0]]}} =
               Transaction.query("SELECT count(*) FROM harklight.upload_chunks WHERE upload_id = $1", [winner])
      assert {:ok, "replacement"} =
               Uploads.begin_upload(person, "owner", "replacement", 3, digest, %{}, upload_limits(3, 5))
    end

    test "cleanup skips attachment links in flight and only retires expired orphans" do
      alias AttentionServer.Repository.Postgres.Uploads

      person = "synthetic-upload-cleanup"
      owner = "synthetic-upload-writer"
      target = {person, owner, "linked-upload"}
      orphan = {person, owner, "orphan-upload"}
      entry_only = {person, owner, "entry-only-upload"}
      message = "synthetic-attachment-message"
      observer = self()
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people VALUES ($1)", [person])
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 1)",
                 [owner, person]
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.messages
                   (id, person_id, origin_key, sender_id, message_id, revision, accepted_at_ms)
                 VALUES ($1, $2, $3, 'app:fixture', 'message', 1, 10)
                 """,
                 [message, person, owner]
               )
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.message_revisions VALUES ($1, 1, 10, '{}')",
                 [message]
               )

      for {_person, _owner, id} <- [target, orphan, entry_only] do
        assert {:ok, ^id} =
                 Uploads.begin_upload(
                   person, owner, id, 0, :crypto.hash(:sha256, <<>>), %{}, upload_limits(0, 0)
                 )
      end

      assert {:error, :transaction_required} = Uploads.link(target, message, 1, 0, %{})
      assert {:error, :incomplete_upload} =
               Transaction.run([], fn _ -> Uploads.link(target, message, 1, 0, %{}) end)
      assert {:ok, "linked-upload"} = Uploads.complete(target, 10)
      assert {:ok, "entry-only-upload"} = Uploads.complete(entry_only, 10)
      assert {:ok, _} = Transaction.query(
        "INSERT INTO harklight.conversations (id, message_id) VALUES ($1, $1)", [message]
      )
      assert {:ok, _} = Transaction.query(
        """
        INSERT INTO harklight.conversation_entries (id, conversation_id, position, request_revision, kind, body)
        VALUES ('first', $1, 1, 1, 'reply', '{}'), ('second', $1, 2, 1, 'reply', '{}')
        """, [message]
      )
      assert {:ok, _} = Transaction.query(
        """
        INSERT INTO harklight.conversation_entry_uploads (conversation_id, entry_id, ordinal, upload_id)
        VALUES ($1, 'first', 0, 'entry-only-upload'), ($1, 'second', 0, 'entry-only-upload')
        """, [message]
      )

      linker =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            assert {:ok, "linked-upload"} = Uploads.link(target, message, 1, 0, %{})
            send(observer, :attachment_linked)
            receive do: (:commit_link -> {:ok, :linked})
          end)
        end)

      assert_receive :attachment_linked, 2_000
      assert {:ok, 1} = Uploads.cleanup(person, 100)
      send(linker.pid, :commit_link)
      assert {:ok, :linked} = Task.await(linker)
      assert {:ok, 0} = Uploads.cleanup(person, 100)
      assert {:error, :not_found} =
               Transaction.run([], fn _ -> Uploads.link(orphan, message, 1, 1, %{}) end)
      assert {:ok, %{rows: [["linked-upload"]]}} =
               Transaction.query("SELECT upload_id FROM harklight.message_uploads WHERE message_id = $1", [message])
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "DELETE FROM harklight.conversation_entry_uploads WHERE conversation_id = $1 AND entry_id = 'first'", [message]
      )
      assert {:ok, 0} = Uploads.cleanup(person, 100)
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "DELETE FROM harklight.conversation_entry_uploads WHERE conversation_id = $1 AND entry_id = 'second'", [message]
      )
      assert {:ok, 1} = Uploads.cleanup(person, 100)
    end

    defp upload_limits(file, account) do
      %{file_limit: file, account_limit: account, expires_at_ms: 100}
    end

    defp await_admission_waits(0), do: flunk("both admissions did not reach the account lock")

    defp await_admission_waits(remaining) do
      assert {:ok, %{rows: [[count]]}} =
               Transaction.query(
                 """
                 SELECT count(*) FROM pg_stat_activity
                 WHERE wait_event_type = 'Lock'
                   AND query LIKE 'SELECT id FROM harklight.people%FOR NO KEY UPDATE'
                 """,
                 []
               )

      if count < 2 do
        Process.sleep(10)
        await_admission_waits(remaining - 1)
      end
    end

    test "reversed multi-stream inputs wait on the same first lock" do
      left = {"lock-a", ""}
      right = {"lock-b", ""}
      observer = self()

      assert {:ok, _} = Transaction.run([left, right], fn heads -> {:ok, heads} end)

      blocker =
        Task.async(fn ->
          Transaction.run([left], fn _heads ->
            send(observer, :left_locked)
            receive do: (:release_left -> {:ok, :released})
          end)
        end)

      assert_receive :left_locked, 2_000

      reversed =
        Task.async(fn ->
          Transaction.run([right, left], fn heads ->
            assert Map.keys(heads) |> Enum.sort() == [left, right]
            {:ok, :reversed}
          end)
        end)

      await_lock_wait("harklight.stream_heads", 100)

      # A caller using the original reverse order would already hold right.
      assert {:ok, :right_available} =
               Transaction.run([], fn _ ->
                 assert {:ok, %{rows: [[0]]}} =
                          Transaction.query(
                            """
                            SELECT head FROM harklight.stream_heads
                            WHERE person_id = $1 AND origin_key = $2 FOR UPDATE NOWAIT
                            """,
                            Tuple.to_list(right)
                          )

                 {:ok, :right_available}
               end)

      forward =
        Task.async(fn ->
          Transaction.run([left, right], fn heads ->
            assert Map.keys(heads) |> Enum.sort() == [left, right]
            {:ok, :forward}
          end)
        end)

      send(blocker.pid, :release_left)
      assert {:ok, :released} = Task.await(blocker)
      assert {:ok, :reversed} = Task.await(reversed)
      assert {:ok, :forward} = Task.await(forward)
    end

    defp await_lock_wait(statement, 0), do: flunk("request did not wait on #{statement}")

    defp await_lock_wait(statement, remaining) do
      assert {:ok, %{rows: [[waiting?]]}} =
               Transaction.query(
                 """
                 SELECT EXISTS (
                   SELECT 1 FROM pg_stat_activity
                   WHERE wait_event_type = 'Lock'
                     AND query LIKE $1
                 )
                 """,
                 ["%#{statement}%"]
               )

      unless waiting? do
        Process.sleep(10)
        await_lock_wait(statement, remaining - 1)
      end
    end

    @tag :tmp_dir
    test "FORMAT32 native bearers retain pending state and device authority in PostgreSQL", %{tmp_dir: dir} do
      alias AttentionServer.{BrowserAuth, DeviceProof, JSON, NativeSignIn, Relay, Store.AuthSchema}
      alias AttentionServer.ClientAPI.{Auth, Router, Writes}
      alias AttentionServer.Repository.Postgres.Attributes
      alias Exqlite.Sqlite3

      person = "synthetic-native-account"
      active = "synthetic-active-device"
      pending = "synthetic-pending-device"
      path = Path.join(dir, "native.sqlite3")
      opts = [store_path: path, push_enabled: true]
      relay = start_supervised!({Relay, opts})
      assert :ok = Relay.setup_person(relay, person)
      assert :ok = Relay.setup_device(relay, person, active)
      assert :ok = Relay.setup_device(relay, person, pending)
      stop_supervised!(Relay)

      {:ok, db} = Sqlite3.open(path)
      assert {:ok, _} = AuthSchema.initialize(db)
      assert {:ok, _} = Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [person])

      requests =
        for {device, pending?} <- [{active, false}, {pending, true}], into: %{} do
          bearer = BrowserAuth.new_secret()
          hash = DeviceProof.digest(bearer)
          assert :ok = NativeSignIn.add_session(db, hash, device, person, "synthetic-proof-key", 10, pending?)
          assert {:ok, _} =
                   Transaction.query(
                     "INSERT INTO harklight.principals (key, person_id, kind, revision) VALUES ($1, $2, 'device', 2)",
                     [device, person]
                   )
          assert {:ok, _} =
                   Transaction.query(
                     """
                     INSERT INTO harklight.auth_sessions
                       (token_hash, person_id, principal_key, kind, principal_revision, attributes)
                     VALUES ($1, $2, $3, 'native', 1, $4)
                     """,
                     [Base.decode16!(hash, case: :lower), person, device, Attributes.encode(%{pending: pending?})]
                   )

          {device, {"Bearer " <> bearer, hash, pending?}}
        end

      :ok = Sqlite3.close(db)
      relay = start_supervised!({Relay, opts})
      router = Router.init(relay: relay, auth: {:browser, nil, nil})
      postgres = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil})

      for {device, {header, hash, pending?}} <- requests do
        conn = Plug.Test.conn(:get, "/v2/me") |> Plug.Conn.put_req_header("authorization", header)
        assert {:ok, %{person: ^person, key: ^device, session_id: ^hash, pending: ^pending?} = principal} =
                 Auth.web(conn, nil, relay)
        assert {:ok, ^principal} = Auth.web(conn, nil, :postgres)
        assert %{status: 200} = Router.call(conn, router)

        settings = Plug.Test.conn(:get, "/v2/settings") |> Plug.Conn.put_req_header("authorization", header)
        assert %{status: 200, resp_body: body} = response =
          assert_auth_log(nil, fn -> Router.call(settings, router) end)
        assert %{status: 200, resp_body: ^body} = pg_response =
          assert_auth_log(nil, fn -> Router.call(settings, postgres) end)
        assert Plug.Conn.get_resp_header(response, "etag") == Plug.Conn.get_resp_header(pg_response, "etag")

        both = Plug.Test.put_req_cookie(conn, "__Host-harklight", "fixture-cookie")
        assert {:error, :unauthorized} = assert_auth_log(:native_session_invalid, fn -> Auth.web(both, nil, relay) end)
        assert {:error, :unauthorized} = assert_auth_log(:native_session_invalid, fn -> Auth.web(both, nil, :postgres) end)
        both_settings = Plug.Test.put_req_cookie(settings, "__Host-harklight", "fixture-cookie")
        for opts <- [router, postgres] do
          assert %{status: 401} = assert_auth_log(:native_session_invalid, fn -> Router.call(both_settings, opts) end)
        end
      end

      {pending_header, _, _} = Map.fetch!(requests, pending)
      pending_write =
        Plug.Test.conn(:put, "/v2/settings/alerts")
        |> Plug.Conn.put_req_header("authorization", pending_header)
      assert %{status: 403, assigns: %{client_api_error: "forbidden"}} = Router.call(pending_write, router)

      {active_header, old_hash, _} = Map.fetch!(requests, active)
      grant_request = Plug.Test.conn(:post, "/v2/auth/migration-grants")
        |> Plug.Conn.put_req_header("authorization", active_header)
      assert %{status: 401} = assert_auth_log(:certificate_required, fn -> Router.call(grant_request, router) end)

      old = Plug.Test.conn(:get, "/v2/me") |> Plug.Conn.put_req_header("authorization", active_header)
      assert {:ok, principal} = Auth.web(old, nil, relay)
      assert {:ok, 200, _, false} =
               Writes.push(relay, principal, String.duplicate("a", 64), "production", 1)

      settings = Plug.Test.conn(:get, "/v2/settings") |> Plug.Conn.put_req_header("authorization", active_header)
      assert %{status: 200, resp_body: body} = response = Router.call(settings, router)
      assert {:ok, %{"rev" => head, "settings" => %{"rev" => rev, "push" => %{"revision" => 1}}}} =
               JSON.decode_line(body <> "\n")
      binding = Map.fetch!(:sys.get_state(relay).store.engine.push_bindings, {person, active})
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ('push_bindings', $1, $2)",
                 [Attributes.key({:row, :push_bindings, {person, active}}), Attributes.encode(binding)]
               )
      assert {:ok, _} =
               Transaction.query(
                 "INSERT INTO harklight.stream_heads (person_id, origin_key, head) VALUES ($1, '', $2)",
                 [person, head]
               )
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.stream_resource_revisions
                   (person_id, origin_key, resource_kind, resource_id, revision)
                 VALUES ($1, '', 'settings', 'settings', $2)
                 """,
                 [person, rev]
               )
      assert %{status: 200, resp_body: ^body} = pg_response = Router.call(settings, postgres)
      assert Plug.Conn.get_resp_header(response, "etag") == Plug.Conn.get_resp_header(pg_response, "etag")

      assert :ok = Relay.revoke_device(relay, active)
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = true WHERE key = $1", [active])
      assert {:error, :unauthorized} = Auth.web(old, nil, relay)
      assert {:error, :unauthorized} = Auth.web(old, nil, :postgres)
      for opts <- [router, postgres] do
        assert %{status: 401} = assert_auth_log(:native_session_invalid, fn -> Router.call(settings, opts) end)
      end

      assert {:ok, _} =
               Transaction.query(
                 "UPDATE harklight.auth_sessions SET kind = 'browser' WHERE token_hash = $1",
                 [Base.decode16!(old_hash, case: :lower)]
               )
      assert {:ok, _} =
               Transaction.query("UPDATE harklight.principals SET revoked = false WHERE key = $1", [active])
      assert {:error, :unauthorized} = Auth.web(old, nil, :postgres)
    end

    test "known transaction aborts retry without carrying previous writes forward" do
      scope = {"retry-person", ""}
      attempt = make_ref()

      operation = "stable-operation"

      assert {:ok, {^operation, 1}} =
               Transaction.run([scope], fn heads ->
                 assert {:ok, 1} = Transaction.append(heads, scope, [change(operation)])

                 if Process.put(attempt, true) do
                   {:ok, {operation, 1}}
                 else
                   force_abort("40001")
                 end
               end)

      # Dispatch only after committed success. Both attempts return database
      # work to this caller, and no callback invokes the dispatch.
      dispatch = fn identity ->
        assert {:ok, %{rows: [[1]]}} =
                 Transaction.query(
                   "SELECT head FROM harklight.stream_heads WHERE person_id = $1",
                   [elem(scope, 0)]
                 )

        send(self(), {:dispatched, identity})
      end

      dispatch.(operation)
      assert_receive {:dispatched, ^operation}
      refute_received {:dispatched, _}

      exhaustion = make_ref()
      assert {:error, :storage_unavailable} =
               Transaction.run([scope], fn heads ->
                 Process.put(exhaustion, Process.get(exhaustion, 0) + 1)
                 assert {:ok, 2} = Transaction.append(heads, scope, [change("discard")])
                 force_abort("40P01")
               end)

      assert Process.delete(exhaustion) == 3
      refute_received {:dispatched, _}

      assert {:ok, %{rows: [[1, "stable-operation"]]}} =
               Transaction.query(
                 """
                 SELECT revision, resource_id FROM harklight.stream_changes
                 WHERE person_id = $1 ORDER BY revision
                 """,
                 [elem(scope, 0)]
               )
    end

    defp force_abort("40001") do
      Transaction.query("DO $$ BEGIN RAISE EXCEPTION USING ERRCODE = '40001'; END $$", [])
    end

    defp force_abort("40P01") do
      Transaction.query("DO $$ BEGIN RAISE EXCEPTION USING ERRCODE = '40P01'; END $$", [])
    end

    test "a retry keeps the exact original outcome and rollback releases the operation" do
      scope = {"receipt-person", ""}
      operation = {"receipt-person", "", "app", "fixture-operation"}
      body = %{"entry" => %{"id" => "e1", "rev" => 1}}

      assert {:error, :synthetic_failure} =
               Transaction.run([scope], fn heads ->
                 Operations.execute(operation, "digest", 1, nil, fn ->
                   assert {:ok, 1} = Transaction.append(heads, scope, [change("rolled-back")])
                   {:error, :synthetic_failure}
                 end)
               end)

      assert {:ok, {200, ^body, false}} =
               Transaction.run([scope], fn heads ->
                 Operations.execute(operation, "digest", 1, nil, fn ->
                   assert {:ok, 1} = Transaction.append(heads, scope, [change("accepted")])
                   {:ok, 200, body}
                 end)
               end)

      assert {:ok, {200, ^body, true}} =
               Transaction.run([scope], fn _heads ->
                 Operations.execute(operation, "digest", 2, nil, fn ->
                   flunk("retained operation ran again")
                 end)
               end)

      assert {:error, :idempotency_conflict} =
               Transaction.run([scope], fn _heads ->
                 Operations.execute(operation, "different", 2, nil, fn ->
                   flunk("conflicting operation ran")
                 end)
               end)
    end

    test "concurrent same-key requests replay the winner and a new key runs independently" do
      key = {"receipt-person", "", "app", "concurrent-operation"}
      observer = self()

      first =
        Task.async(fn ->
          Transaction.run([], fn _ ->
            Operations.execute(key, "same-digest", 1, nil, fn ->
              send(observer, :operation_reserved)
              receive do: (:finish_operation -> {:ok, 200, %{"result" => "first"}})
            end)
          end)
        end)

      assert_receive :operation_reserved, 2_000

      other =
        Task.async(fn ->
          send(observer, :second_started)

          Transaction.run([], fn _ ->
            Operations.execute(key, "same-digest", 2, nil, fn ->
              flunk("same key executed twice")
            end)
          end)
        end)

      assert_receive :second_started, 2_000
      await_lock_wait("harklight.operation_receipts", 100)
      send(first.pid, :finish_operation)
      assert {:ok, {200, %{"result" => "first"}, false}} = Task.await(first)
      assert {:ok, {200, %{"result" => "first"}, true}} = Task.await(other)

      assert {:ok, {200, %{"result" => "new"}, false}} =
               Transaction.run([], fn _ ->
                 Operations.execute(put_elem(key, 3, "different-operation"), "same-digest", 3, nil, fn ->
                   {:ok, 200, %{"result" => "new"}}
                 end)
               end)
    end

    test "a new database connection replays the exact result after the writer dies following COMMIT" do
      observer = self()
      key = {"lost-response-person", "", "app", "lost-response-operation"}
      scope = {"lost-response-person", ""}
      body = %{"entry" => %{"id" => "stable-entry", "rev" => 7}}

      assert {:ok, _} =
               Transaction.query("INSERT INTO harklight.people (id) VALUES ($1)", [elem(scope, 0)])

      {writer, monitor} =
        spawn_monitor(fn ->
          {:ok, {200, ^body, false}} =
            Transaction.run([scope], fn heads ->
              Operations.execute(key, "digest", 1, nil, fn ->
                assert {:ok, _} = Transaction.append(heads, scope, [change("lost-response")])
                {:ok, 200, body}
              end)
            end)

          send(observer, {:committed, self()})
          receive do: (:deliver_response -> send(observer, {:response, body}))
        end)

      assert_receive {:committed, ^writer}, 2_000
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}, 2_000
      refute_received {:response, _}

      config = [name: nil, pool_size: 1, url: System.fetch_env!("HARKLIGHT_POSTGRES_TEST_URL")]
      fresh = start_supervised!({Repo, config}, id: :fresh_retry_pool)
      previous = Repo.put_dynamic_repo(fresh)

      try do
        assert {:ok, {200, ^body, true}} =
                 Transaction.run([scope], fn _ ->
                   Operations.execute(key, "digest", 2, nil, fn ->
                     flunk("lost response replay repeated the write")
                   end)
                 end)

        assert {:ok, %{rows: [[1]]}} =
                 Transaction.query(
                   "SELECT count(*) FROM harklight.stream_changes WHERE person_id = $1 AND resource_id = $2",
                   [elem(scope, 0), "lost-response"]
                 )
      after
        Repo.put_dynamic_repo(previous)
      end
    end

    test "a stopped provider leaves its job recoverable after the lease expires" do
      insert_job("push", "synthetic-push", 10)

      assert {:ok, %{attempts: 1, body: %{item_id: "synthetic-item"}} = first} =
               Jobs.claim("push", 10, 20, "first-claim")

      assert {:ok, nil} = Jobs.claim("push", 19, 30, "unused-claim")
      assert {:ok, %{attempts: 2} = recovered} = Jobs.claim("push", 20, 30, "recovered")
      assert {:error, :claim_lost} = Jobs.complete(first, 21)
      assert {:ok, :recorded} = Jobs.retry_at(recovered, 21, 25)
      assert {:ok, nil} = Jobs.claim("push", 24, 40, "too-early")
      assert {:ok, %{attempts: 3} = final} = Jobs.claim("push", 25, 40, "final-claim")
      assert {:ok, :recorded} = Jobs.complete(final, 26)
      assert {:ok, nil} = Jobs.claim("push", 40, 50, "done")
    end

    test "a late provider success can complete the current claim before reclaim" do
      insert_job("push", "late-success", 10)

      assert {:ok, %{id: "late-success"} = claim} = Jobs.claim("push", 10, 20, "slow-provider")
      assert {:ok, :recorded} = Jobs.complete(claim, 20)
      assert {:ok, nil} = Jobs.claim("push", 20, 30, "no-redelivery")
      assert {{20, 1}, nil} = job_outcome("push", "late-success")
    end

    test "an expired final attempt is terminal and the next eligible job progresses" do
      insert_job("reminder", "expired-final", 10, 4)
      insert_job("reminder", "next-reminder", 20)

      assert {:ok, %{id: "expired-final", attempts: 5} = claim} =
               Jobs.claim("reminder", 10, 20, "final-attempt")

      assert {:ok, nil} = Jobs.claim("reminder", 19, 30, "before-expiry")

      assert {:ok, %{id: "next-reminder", attempts: 1} = next} =
               Jobs.claim("reminder", 20, 30, "other-job")

      assert {:error, :claim_lost} = Jobs.complete(claim, 21)
      assert {:ok, :recorded} = Jobs.complete(next, 21)
      assert {:ok, nil} = Jobs.claim("reminder", 40, 50, "no-reclaim")

      assert {{20, 5}, %{attempts: 5, at_ms: 20, reason: :lease_expired}} =
               job_outcome("reminder", "expired-final")
    end

    test "retrying a failed final attempt records terminal exhaustion" do
      insert_job("reminder", "failed-final", 10, 4)

      assert {:ok, %{id: "failed-final", attempts: 5} = claim} =
               Jobs.claim("reminder", 10, 20, "final-claim")

      assert {:ok, :exhausted} = Jobs.retry_at(claim, 12, 15)
      assert {:ok, nil} = Jobs.claim("reminder", 15, 20, "no-retry")

      assert {{12, 5}, %{attempts: 5, at_ms: 12, reason: :retry_exhausted}} =
               job_outcome("reminder", "failed-final")
    end

    defp insert_job(kind, id, ready_at_ms, attempts \\ 0) do
      assert {:ok, _} =
               Transaction.query(
                 """
                 INSERT INTO harklight.jobs (kind, id, person_id, ready_at_ms, attempts, body)
                 VALUES ($1, $2, 'receipt-person', $3, $4, $5)
                 """,
                 [kind, id, ready_at_ms, attempts, Attributes.encode(%{item_id: "synthetic-item"})]
               )
    end

    defp job_outcome(kind, id) do
      assert {:ok, %{rows: [[completed_at_ms, attempts, encoded]]}} =
               Transaction.query(
                 """
                 SELECT completed_at_ms, attempts, fact.body
                 FROM harklight.jobs
                 LEFT JOIN harklight.compatibility_facts AS fact
                   ON fact.family = 'job_exhaustion' AND fact.address = $3
                 WHERE kind = $1 AND id = $2 AND claim_token IS NULL AND claim_until_ms IS NULL
                 """,
                 [kind, id, Attributes.key({kind, id})]
               )

      {:ok, outcome} = if is_nil(encoded), do: {:ok, nil}, else: Attributes.decode(encoded)
      {{completed_at_ms, attempts}, outcome}
    end

    defp change(id) do
      %{kind: "item", resource_id: id, session_handle: nil, created_at_ms: 1, first_seen_at_ms: 1}
    end
  end
end
