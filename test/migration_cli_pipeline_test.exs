if System.get_env("HARKLIGHT_MIGRATION_TEST_URL") do
  Code.require_file("../scripts/compatibility/scenarios.exs", __DIR__)

  defmodule AttentionServer.Migration.CLIPipelineTest do
    use ExUnit.Case, async: false
    alias AttentionServer.{CompatibilityScenarios, JSON, Relay, TLSFixtures}
    alias AttentionServer.ClientAPI.Router
    alias AttentionServer.Migration.{CLI, ImportPipeline}
    alias AttentionServer.Repository.Postgres.Repo

    @selected_person "synthetic-selected-rank"
    @selected_http_person "synthetic-selected-seen"
    @selected_reader "synthetic-selected-reader"
    @selected_sender "app:fixture-selected"
    @selected_default_at 4_000_000_000_000
    @selected_jev_endpoint "https://fixture.example.test/compose"
    @selected_jev_model "fixture-model"
    @stale_selected_person "synthetic-stale-selected-rank"
    @unsupported_selected_person "synthetic-unsupported-selected-rank"
    @advisory_person "synthetic-legacy-advisory"
    @advisory_sender "app:fixture-legacy-advisory"

    @tag timeout: 600_000
    test "command path prepares an empty owned database, resumes and validates without activation" do
      root = Path.join(System.tmp_dir!(), "migration-cli-#{System.unique_integer([:positive])}")
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      schema_fixture = CompatibilityScenarios.fixture(Path.join(root, "source"))
      certs = Path.join(schema_fixture.root, "certs")
      extra_ders =
        for role <- [:progress, :hidden, :dismiss, :dismiss_peer, :dismiss_browser, :seen_sender,
                     :seen_recipient, :fallback, :legacy_advisory, :selected_seen],
            into: %{} do
          name = Atom.to_string(role)
          TLSFixtures.make_self_signed_client!(certs, name)
          {role, TLSFixtures.certificate_der!(certs, name)}
        end

      fixture = update_in(schema_fixture.ders, &Map.merge(&1, extra_ders))
      {:ok, relay} = CompatibilityScenarios.start(schema_fixture)
      {history, shared_profiles, group_views, device_views, hidden_item, hidden_key, seen_fixture,
       fallback, legacy_origin} = try do
        history = CompatibilityScenarios.run(relay, schema_fixture, file_reports: true)
        opts = Router.init(relay: relay, auth: :device)

        # Keep both original Schema 2 accounts intact, including the empty
        # account used to check cross-account refusal of person-local IDs.
        assert :ok = Relay.setup_person(relay, "synthetic-progress")
        assert {:ok, progress_key} =
                 Relay.setup_device_certificate(relay, "synthetic-progress", fixture.ders.progress)
        assert :ok = Relay.setup_sender(relay, progress_key, "app:compatibility")
        item = add_dismissed_progress(fixture, opts)
        history = Map.put(history, "progress_item", item)
        progress_path = "/v2/items/#{item}"
        progress = Router.call(device_conn(fixture, :progress, progress_path), opts)
        assert %{status: 200, body: %{"item" => %{"progress_dismissed" => true}}} = group_view(progress)
        device_views =
          source_inbox_views(fixture, opts, history)
          |> Map.merge(source_entry_views(fixture, opts, history))
          |> Map.merge(source_upload_views(fixture, opts, history["attachment"]))
          |> Map.merge(source_changes_views(fixture, opts, history))
          |> Map.merge(source_agent_message_views(fixture, opts, history))
          |> Map.put({:progress, progress_path, nil}, read_view(progress))

        shared_profiles =
          for role <- [:phone, :other], into: %{} do
            assert %{status: 200, resp_body: body} =
                     Router.call(device_conn(fixture, role, "/v2/me", "shared_messages,groups"), opts)

            assert {:ok, profile} = JSON.decode_line(body <> "\n")
            {role, profile}
          end

        group_views =
          for role <- [:phone, :other, nil],
              features <- [nil, "shared_messages", "groups", "shared_messages,groups"],
              into: %{} do
            conn = device_conn(fixture, role, "/v2/groups", features)
            {{role, features}, group_view(Router.call(conn, opts))}
          end

        assert %{status: 401} = group_views[{nil, "groups"}]
        assert %{status: 400, body: %{"field" => "features"}} = group_views[{:phone, "groups"}]
        assert %{status: 404} = group_views[{:phone, "shared_messages"}]
        assert :ok = Relay.setup_person(relay, "synthetic-hidden-entry")
        assert {:ok, hidden_key} =
                 Relay.setup_device_certificate(relay, "synthetic-hidden-entry", fixture.ders.hidden)
        assert :ok = Relay.setup_sender(relay, hidden_key, "app:compatibility")
        history = Map.put(history, "shared_dismissal", source_shared_dismissal(relay, fixture))
        history = Map.put(history, "browser_dismissal", source_browser_dismissal(relay, fixture))
        hidden_item = add_hidden_entry(fixture, opts)
        seen_fixture = seed_mixed_seen(fixture, relay, opts)
        fallback = seed_fallback_seen(fixture, relay)
        seed_selected_ranks(relay)
        seed_selected_seen(fixture, relay)
        assert :ok = Relay.setup_person(relay, @advisory_person)
        assert {:ok, legacy_origin} =
          Relay.setup_device_certificate(relay, @advisory_person, fixture.ders.legacy_advisory)
        assert :ok = Relay.setup_sender(relay, legacy_origin, @advisory_sender)
        {history, shared_profiles, group_views, device_views, hidden_item, hidden_key, seen_fixture,
         fallback, legacy_origin}
      after
        GenServer.stop(relay)
      end
      certs = Path.join(fixture.root, "certs")
      env_file = Path.join(root, "server.env")
      person = Path.join(root, "person-id")
      File.write!(person, hd(history["people"]) <> "\n")
      File.write!(env_file, Enum.map_join([
        {"CERTFILE", "server.pem"}, {"KEYFILE", "server.key"}, {"CACERTFILE", "ca.pem"}
      ], "\n", fn {key, name} -> "ATTENTION_SERVER_#{key}='#{Path.join(certs, name)}'" end))
      material = %{"server.env" => env_file, "person-id" => person,
        "owner/identity.pem" => Path.join(certs, "expired.pem"), "owner/identity.key" => Path.join(certs, "expired.key"),
        "tls/server.pem" => Path.join(certs, "server.pem"), "tls/server.key" => Path.join(certs, "server.key"),
        "tls/ca.pem" => Path.join(certs, "ca.pem"), "tls/ca.key" => Path.join(certs, "ca.key")}
      map = Path.join(root, "material-map.json")
      File.write!(map, JSON.encode!(material))
      source = Path.join(fixture.root, "relay.sqlite3")
      advisory = seed_legacy_advisory(source, legacy_origin)
      {hidden_entry, selected} = hide_retained_entry(source, hidden_item, hidden_key, fallback.person)
      advisory = verify_source_legacy_marker(source, advisory)
      original = File.read!(source)
      bundle = Path.join(root, "bundle")
      receipt = Path.join(root, "receipt.json")
      assert {:ok, %{"bundle_version" => 2}} = CLI.run(["export", "--source", source, "--output", bundle,
        "--supervisor", "synthetic fixture", "--stopped-evidence", "fixture Relay stopped", "--material-map", map])
      assert {:ok, _} = CLI.run(["verify", bundle])
      assert {:ok, manifest, sealed_digest} = AttentionServer.Migration.Bundle.verify(bundle)
      assert %{columns: ["person_id", "basis", "generation"], summary: %{count: count}} =
        manifest.data.tables["client_rank_basis"]
      assert count > 0
      assert {:error, :receipt_missing} = CLI.run(["validate", "--bundle", bundle, "--receipt", receipt])
      assert {:error, :invalid_arguments} = CLI.run(["import", "--bundle", bundle, "--bundle", bundle])
      uri = URI.parse(System.fetch_env!("HARKLIGHT_MIGRATION_TEST_URL"))
      assert uri.host in ["localhost", "127.0.0.1"]
      password = Path.join(root, "db-password")
      File.write!(password, "synthetic-cli-password")
      File.chmod!(password, 0o600)
      env = %{"HARKLIGHT_MIGRATOR_URL" => "postgres://harklight_migrator@127.0.0.1:#{uri.port}/migration_cli",
        "HARKLIGHT_MIGRATOR_PASSWORD_FILE" => password}
      previous = Map.new(Map.keys(env), &{&1, System.get_env(&1)})
      try do
        System.put_env(env)
        args = ["--bundle", bundle, "--receipt", receipt]
        assert {:ok, imported} = CLI.run(["import" | args])
        assert imported["command"] == "import" and imported["phase"] == "loading"
        assert imported["validation_sha256"] == nil
        assert {:ok, ^imported} = CLI.run(["import" | args])
        assert {:ok, %{"phase" => "loading"}} = CLI.run(["status", "--receipt", receipt])
        stable_digest = verify_optional_extensions(bundle, receipt, history, selected, fallback.person)
        assert Bitwise.band(File.stat!(receipt).mode, 0o777) == 0o600
        staged = Path.join([ImportPipeline.material_root(receipt), "files", "owner", "identity.key"])
        bytes = File.read!(staged)
        File.write!(staged, "synthetic corruption")
        assert {:error, :material_content_mismatch} = CLI.run(["validate" | args])
        assert {:ok, %{"phase" => "loading", "validation_sha256" => nil}} = CLI.run(["status", "--receipt", receipt])
        File.write!(staged, bytes)
        assert {:ok, validated} = CLI.run(["validate" | args])
        assert validated["command"] == "validate" and validated["phase"] == "validated"
        assert byte_size(validated["validation_sha256"]) == 64
        assert validated["validation_sha256"] == stable_digest
        assert validated["import_id"] == imported["import_id"]
        assert validated["material"] == imported["material"]
        # Independently check the installer's saved-report decoder against a
        # real complete importer report (including its deterministic ETF hash).
        saved_report = Path.join(root, "installer-validate.json")
        File.write!(saved_report, JSON.encode!(validated))
        assert {"", 0} = System.cmd("python3", ["-I", "scripts/postgres/validation-report.py", saved_report])
        assert {:ok, ^validated} = CLI.run(["validate" | args])
        assert {:ok, %{"phase" => "validated"}} = CLI.run(["status", "--receipt", receipt])
        assert {:ok, resumed} = CLI.run(["import" | args])
        assert resumed["phase"] == "validated" and resumed["validation_sha256"] == validated["validation_sha256"]
        assert resumed["material"] == validated["material"]
        assert {:ok, %{"migration_ready" => false}} = CLI.run(["capabilities"])
        assert {:error, :invalid_arguments} = CLI.run(["activate", "--receipt", receipt])
        repo_options = [hostname: "127.0.0.1", port: uri.port, username: "harklight_migrator",
          password: File.read!(password), database: "migration_cli"]
        start_supervised!({Repo, repo_options})
        assert :ok = verify_selected_freshness(bundle, receipt, stable_digest, source, selected)
        read_opts = Router.init(relay: nil, repository: :postgres, auth: :device,
          deployment_mode: :self_hosted, shared_messages: true, groups: true)
        verify_device_views(fixture, read_opts, device_views)
        browser = history["browser_dismissal"]
        browser_opts = stage_browser_dismissal_session(browser)
        for %{path: path, key: key, expected: expected} <- browser.cases do
          assert dismissal_replay(path, browser.cookie, browser.origin, key, browser_opts) == expected
        end

        progress_path = "/v2/items/#{history["progress_item"]}"
        {progress_after_preparation, reopened_browser} =
          reopened_preparation_views(fixture, progress_path, browser)
        verify_bulk_seen_preparation(fixture, args, stable_digest, repo_options)
        prepared_views = Map.replace!(device_views, {:progress, progress_path, nil}, progress_after_preparation)
        verify_device_reads(fixture, read_opts, history, shared_profiles, group_views, prepared_views)
        verify_browser_dismissal(reopened_browser, browser_opts)
        verify_rank_basis(hidden_entry, hd(history["people"]))
        verify_hidden_entry(hidden_entry)
        verify_mixed_seen(fixture, seen_fixture, fallback)
        verify_imported_legacy_marker(fixture, bundle, receipt, validated, advisory)
        {sibling, origin} = verify_selected_settings_change(selected, fallback)
        # Commit on distinct items only after stopped-history validation and parity.
        verify_committed_certificate_comment(sibling, origin)
        verify_committed_certificate_no_comment(origin)
      after
        Enum.each(previous, fn {key, value} ->
          if is_nil(value), do: System.delete_env(key), else: System.put_env(key, value)
        end)
      end
      assert File.read!(source) == original
      assert {:ok, ^manifest, ^sealed_digest} = AttentionServer.Migration.Bundle.verify(bundle)
      assert {:ok, _} = CLI.run(["verify", bundle])
    end

    defp verify_selected_settings_change(%{entries: entries}, fallback) do
      alias AttentionServer.{ChangeLog, Engine, Placement}
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{
        Attributes, BaselineRanks, EntryViews, InboxRanks, InstanceSettings, Items, OrdinarySeen,
        SelectedRankView, Streams, Transaction
      }

      person = @selected_person
      owner = "synthetic-selected-owner"
      key = {person, @selected_sender, "root"}
      authority = %{person: person, key: owner, configured_owner_person: person, deployment_mode: :self_hosted}
      assert {:ok, _} = Transaction.query("""
        INSERT INTO harklight.principals (key,person_id,kind,revision) VALUES ($1,$2,'owner',1)
        """, [owner, person])
      assert {:ok, {item, sibling, expected, origin, reply}} = with_selected_fixture_lock(fn _ ->
        assert {:ok, %{engine: engine, keys: keys, ranks: selected_ranks}} =
          BaselineRanks.verify_selected(&Transaction.query/2, person, entries)
        sibling = Resources.item_id(engine.messages[{person, @selected_sender, "sibling"}])
        assert JSON.encode!(selected_ranks[sibling]["score"]) == "0.75"
        {items, replies} = Placement.ranking_projection(engine, person)
        placement = Placement.fallback_view(items)
        {scored, [{^person, reply}]} = Engine.retain_reply_scores(engine, person, placement.entries)
        {shown, _} = Placement.client_view(scored, person, placement, placement.entries, replies)
        record = Map.fetch!(scored.messages, key)
        {:ok, {Resources.item_id(record), sibling, Resources.ranks(scored, person, shown, keys), record.origin, reply}}
      end)

      assert {:ok, %{rows: [[endpoint]]}} = Transaction.query("""
        SELECT body FROM harklight.compatibility_facts WHERE family='jev_endpoint' AND address=$1
        """, [Attributes.key({:field, :jev_endpoint})])
      assert {:ok, @selected_jev_endpoint} = Attributes.decode(endpoint)
      command = {"jev-set", "", @selected_jev_model}
      at = 2_000_000_000_000
      before = selected_seen_rows()
      person_head = postgres_head(person, "")
      agent_head = postgres_head(person, origin)
      assert {:ok, fallback_page} =
        Transaction.snapshot(fn -> InboxRanks.page(fallback.person, nil, 10) end)
      assert {:ok, [], false, fallback_head} =
        Streams.person_page(fallback.person, postgres_head(fallback.person, ""), 10)
      assert {:ok, [], false, fallback_agent_head} =
        Streams.agent_page({fallback.person, fallback.device},
          postgres_head(fallback.person, fallback.device), 10, nil, false)
      assert {:ok, %{revision: 0, entries: nil}} =
        Transaction.snapshot(fn -> SelectedRankView.state(fallback.person) end)

      assert {:ok, _} = Transaction.query("""
        ALTER TABLE harklight.compatibility_facts
        ADD CONSTRAINT fixture_rank_settings_audit CHECK (family <> 'runtime_audit') NOT VALID
        """, [])
      try do
        assert {:error, :storage_unavailable} = InstanceSettings.save(authority, command, at)
        assert selected_seen_rows() == before
      after
        assert {:ok, _} = Transaction.query("""
          ALTER TABLE harklight.compatibility_facts DROP CONSTRAINT fixture_rank_settings_audit
          """, [])
      end

      assert {:ok, %{algorithm_id: "jev-set", endpoint: "", model: @selected_jev_model}} =
        InstanceSettings.save(authority, command, at)
      resource = ChangeLog.entry_resource(reply)
      assert {:ok, changes, false, _} = Streams.person_page(person, person_head, 20)
      assert Enum.any?(changes, &match?(%{kind: "entry", resource_id: ^resource}, &1))
      assert {:ok, [%{kind: "entry", resource_id: ^resource}], false, _} =
        Streams.agent_page({person, origin}, agent_head, 20, nil, false)
      assert {:ok, %{revision: 1, entries: :jev_fallback}} =
        Transaction.snapshot(fn -> SelectedRankView.state(fallback.person) end)
      assert {:ok, ^fallback_page} =
        Transaction.snapshot(fn -> InboxRanks.page(fallback.person, nil, 10) end)
      assert {:ok, [], false, ^fallback_head} = Streams.person_page(fallback.person, fallback_head, 10)
      assert {:ok, [], false, ^fallback_agent_head} =
        Streams.agent_page({fallback.person, fallback.device}, fallback_agent_head, 10, nil, false)
      assert {:ok, %{revision: 0, entries: nil}} =
        Transaction.snapshot(fn -> SelectedRankView.state(@unsupported_selected_person) end)

      assert {:ok, :ok} = with_selected_fixture_lock(fn _ ->
        assert {:ok, %{entries: :jev_fallback, revision: 1}} = SelectedRankView.state(person)
        assert {:error, :rank_projection_unavailable} = SelectedRankView.read(person)
        assert {:ok, %{"entries" => public}} = EntryViews.page(person, item, nil, {:ok, 20})
        assert %{"priority" => priority} =
          Enum.find(public, &(&1["kind"] == "reply" and &1["author"] == "origin"))
        assert priority == %{"level" => "normal"}
        actual = selected_settings_ranks(person, Map.keys(expected))
        assert actual == Map.new(expected, fn {id, rank} -> {id, JSON.encode!(rank)} end)
        {:ok, :ok}
      end)

      actor = %{kind: :device, person: person, key: @selected_reader, id: @selected_reader}
      operation = "f71c2442-0532-4082-a360-c0f46610d080"
      assert {:ok, :marked} = Transaction.run([], fn _ ->
        OrdinarySeen.apply(actor, item, 1, operation, at + 1)
      end)
      assert {:ok, %{entries: :jev_fallback, revision: 1}} =
        with_selected_fixture_lock(fn _ -> SelectedRankView.state(person) end)
      assert {:ok, :checked} = Transaction.snapshot(fn ->
        ranks = selected_settings_ranks(person, [item, sibling])
        assert {:ok, %{"section" => "resolved"}} = JSON.decode_line(Map.fetch!(ranks, item) <> "\n")
        assert {:ok, %{"level" => "normal"} = sibling_rank} =
          JSON.decode_line(Map.fetch!(ranks, sibling) <> "\n")
        refute Map.has_key?(sibling_rank, "score")
        assert {:ok, {^person, @selected_sender, "sibling"}, %{terminal: nil}} =
          Items.recipient_item(person, sibling)
        {:ok, :checked}
      end)

      assert {:ok, %{algorithm_id: "baseline"}} =
        InstanceSettings.save(authority, {"baseline", "", @selected_jev_model}, at + 2)
      assert {:ok, %{algorithm_id: "jev-set"}} =
        InstanceSettings.save(authority, {"jev-set", "", @selected_jev_model}, at + 3)
      assert {:ok, %{entries: :jev_fallback, revision: 3}} =
        with_selected_fixture_lock(fn _ -> SelectedRankView.state(person) end)

      {sibling, origin}
    end

    defp verify_committed_certificate_comment(item, origin) do
      verify_committed_certificate_answer(item, origin, "sibling", {:comment, "Synthetic committed certificate answer"})
    end

    defp verify_committed_certificate_no_comment(origin) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.Repository.Postgres.{Attributes, LargeText, Transaction}

      assert {:ok, %{rows: [[item, message_id, body]]}} = Transaction.query("""
        SELECT recipient.item_id, message.id, revision.body
        FROM harklight.messages AS message
        JOIN harklight.message_recipients AS recipient
          ON recipient.person_id=message.person_id AND recipient.message_id=message.id
        JOIN harklight.message_revisions AS revision
          ON revision.message_id=message.id AND revision.revision=message.revision
        WHERE message.person_id=$1 AND message.sender_id=$2 AND message.message_id='outside'
          AND message.kind='ordinary' AND message.revision=1
        """, [@selected_person, @selected_sender])

      # Change only the disposable destination after stopped-history checks.
      # Split one UTF-8 character across chunks and include escaped JSON text.
      chunk_size = LargeText.chunk_bytes()
      text = :binary.copy("x", chunk_size - 1) <> "💡\"\\\n\t"
      <<first::binary-size(chunk_size), last::binary>> = text
      hash = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
      assert {:ok, ref} = LargeText.reference(hash, byte_size(text))
      assert :ok = LargeText.stage(ref)
      assert :ok = LargeText.put_chunk(ref, 0, first)
      assert :ok = LargeText.put_chunk(ref, 1, last)
      assert :ok = LargeText.complete(ref)
      assert {:ok, message} = Attributes.decode(body)
      assert {:ok, %{num_rows: 1}} = Transaction.query("""
        UPDATE harklight.message_revisions SET body=$2 WHERE message_id=$1 AND revision=1
        """, [message_id, Attributes.encode(Map.put(message, "body", ref))])

      {fresh, replay} = verify_committed_certificate_answer(item, origin, "outside", :no_comment)
      refute Repo.in_transaction?()

      resource = ChangeLog.item_resource({@selected_person, @selected_sender, "outside"})
      head = postgres_head(@selected_person, "")
      assert {:ok, %{rows: [[item_revision]]}} = Transaction.query("""
        SELECT revision FROM harklight.stream_resource_revisions
        WHERE person_id=$1 AND origin_key='' AND resource_kind='item' AND resource_id=$2
        """, [@selected_person, resource])
      assert {200, response, false} = fresh
      assert %{
        "rev" => ^head,
        "item" => %{
          "item_id" => ^item,
          "rev" => ^item_revision,
          "request_revision" => 1,
          "message" => %{"body" => ^ref}
        }
      } = response
      assert {200, ^response, true} = replay

      expected_json = response |> put_in(["item", "message", "body"], text) |> JSON.encode!()
      assert_streamed_answer_response(fresh, expected_json, [])
      assert_streamed_answer_response(replay, expected_json, ["true"])
    end

    defp assert_streamed_answer_response({status, body, replayed?}, expected_json, replay_header) do
      # Sent without the Router: apply the newest version as the Router would,
      # so the bytes keep the stored shape.
      conn = Plug.Test.conn(:post, "/fixture/answer")
        |> Plug.Conn.put_req_header("harklight-api-version", AttentionServer.ApiVersions.newest())
        |> AttentionServer.ApiVersions.resolve()
      conn = if replayed?, do: Plug.Conn.put_resp_header(conn, "idempotent-replayed", "true"), else: conn
      response = AttentionServer.ClientAPI.Errors.send_streamed_json(conn, status, body)

      assert %{status: 200, resp_body: ^expected_json} = response
      assert Plug.Conn.get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
      assert Plug.Conn.get_resp_header(response, "idempotent-replayed") == replay_header
    end

    defp verify_committed_certificate_answer(item, origin, external, intent) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.ClientAPI.Idempotency
      alias AttentionServer.Repository.Postgres.{Attributes, Items, SeenAnswer, Streams, Transaction}

      person = @selected_person
      reader = @selected_reader
      actor = %{kind: :device, person: person, key: reader}

      {key, at, body, original, changed, submit} =
        case intent do
          {:comment, text} ->
            key = "3cc06ae5-9182-4ee4-8769-17efbab3d5a4"
            write = fn target, comment, operation_key, at ->
              SeenAnswer.apply_certificate_comment(actor, :self_hosted, target, 1, comment, operation_key, at)
            end
            {key, 2_000_000_000_010, %{"request_revision" => 1, "comment" => text}, text,
             "Different committed intent", write}

          :no_comment ->
            key = "da9aced3-25b0-4c2e-b9fb-a0d3b6ff2901"
            write = fn target, revision, operation_key, at ->
              SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, target, revision, operation_key, at)
            end
            {key, 2_000_000_000_020, %{"request_revision" => 1}, 1, 2, write}
        end

      answer = fn target, value, operation_key, at ->
        Transaction.run([], fn _ -> submit.(target, value, operation_key, at) end)
      end

      digest = Idempotency.digest("POST", ["items", item, "answer"], body) |> Base.decode16!(case: :lower)
      target = {person, @selected_sender, external}
      assert {:ok, ^target, %{origin: ^origin, revision: 1, terminal: nil}} =
        Items.recipient_item(person, item)

      person_head = postgres_head(person, "")
      origin_head = postgres_head(person, origin)

      Repo.checkout(fn ->
        assert {:ok, %{rows: [[writer_pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
        assert {:ok, {200, response, false} = fresh} = answer.(item, original, key, at)

        observer = Task.async(fn ->
          Repo.checkout(fn ->
            assert {:ok, %{rows: [[reader_pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
            refute reader_pid == writer_pid

            assert {:ok, %{rows: [[^digest, 200, receipt, false]]}} = Transaction.query("""
              SELECT digest,status,response,original_response FROM harklight.operation_receipts
              WHERE person_id=$1 AND origin_key='' AND namespace='client_idempotency' AND operation_key=$2
              """, [person, key])
            assert {:ok, %{"item_id" => ^item}} = Attributes.decode(receipt)

            assert {:ok, ^target, %{terminal: %{state: "answered", actor: ^reader, seq: seq} = terminal}} =
              Items.recipient_item(person, item)
            assert {:ok, %{rows: [[body]]}} = Transaction.query("""
              SELECT body FROM harklight.origin_feed_entries WHERE person_id=$1 AND origin_key=$2
              ORDER BY position DESC LIMIT 1
              """, [person, origin])
            assert {:ok, %{"kind" => "terminal", "message_id" => ^external,
                           "terminal_seq" => ^seq} = entry} = Attributes.decode(body)

            case intent do
              {:comment, text} ->
                assert %{answer: ^text, op_id: ^key} = terminal
                assert %{"answer" => ^text} = entry

              :no_comment ->
                assert %{kind: "no_comment", answer: nil, answer_present: false, op_id: nil} = terminal
                assert %{"terminal_kind" => "no_comment", "has_answer" => false} = entry
                refute Map.has_key?(entry, "answer")
                assert {:ok, %{rows: []}} = Transaction.query("""
                  SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1
                  """, [Attributes.key({:row, :receipts, {person, reader, key}})])
            end

            assert {:ok, %{"section" => "resolved"}} =
              JSON.decode_line(Map.fetch!(selected_settings_ranks(person, [item]), item) <> "\n")

            resource = ChangeLog.item_resource(target)
            assert {:ok, person_changes, false, person_position} = Streams.person_page(person, person_head, 20)
            assert person_position > person_head
            assert Enum.any?(person_changes, &match?(%{kind: "item", resource_id: ^resource}, &1))
            assert {:ok, agent_changes, false, agent_position} =
              Streams.agent_page({person, origin}, origin_head, 20, nil, false)
            assert agent_position > origin_head
            assert Enum.any?(agent_changes, &match?(%{kind: "message", resource_id: ^resource}, &1))

            committed = selected_seen_rows()
            assert {:ok, {200, ^response, true} = replay} = answer.(item, original, key, at + 1)
            assert {:error, :idempotency_conflict} = answer.(item, changed, key, at + 1)

            unavailable = "i9223372036854775807"
            fresh_key = "93ad77ed-98eb-49cd-83a0-b1e8a2a5cc39"
            assert {:error, :not_found} = Items.recipient_item(person, unavailable)
            assert {:error, :idempotency_conflict} = answer.(unavailable, original, key, at + 1)
            assert {:error, :not_found} = answer.(unavailable, original, fresh_key, at + 1)
            assert selected_seen_rows() == committed

            assert {:error, :account_paused} = Transaction.run([], fn _ ->
              assert {:ok, %{num_rows: 1}} = Transaction.query(
                "UPDATE harklight.people SET delivery_state='STOPPED' WHERE id=$1", [person])
              submit.(unavailable, original, key, at + 2)
            end)

            assert {:ok, %{num_rows: 1}} = Transaction.query("""
              UPDATE harklight.principals SET revoked=true WHERE person_id=$1 AND key=$2
              """, [person, reader])
            try do
              assert {:error, :unauthorized} = answer.(item, original, key, at + 2)
              assert {:error, :unauthorized} = answer.(unavailable, original, key, at + 2)
              assert selected_seen_rows() == committed
            after
              assert {:ok, %{num_rows: 1}} = Transaction.query("""
                UPDATE harklight.principals SET revoked=false WHERE person_id=$1 AND key=$2
                """, [person, reader])
            end
            replay
          end)
        end)

        {fresh, Task.await(observer, 30_000)}
      end)
    end

    defp selected_settings_ranks(person, items) do
      alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

      addresses = Enum.map(items, &Attributes.key({person, &1}))
      assert {:ok, %{rows: rows}} = Transaction.query("""
        SELECT body FROM harklight.compatibility_facts
        WHERE family='client_ranks' AND address=ANY($1::bytea[])
        """, [addresses])
      Map.new(rows, fn [body] ->
        assert {:ok, [^person, item, _key, json]} = Attributes.decode(body)
        {item, json}
      end)
    end

    defp postgres_head(person, origin) do
      alias AttentionServer.Repository.Postgres.Transaction

      assert {:ok, %{rows: [[head]]}} = Transaction.query("""
        SELECT coalesce((SELECT head FROM harklight.stream_heads WHERE person_id=$1 AND origin_key=$2), 0)
        """, [person, origin])
      head
    end

    defp seed_legacy_advisory(path, origin) do
      alias AttentionServer.{BounceDecision, BouncePolicy, Engine, Message, Store}

      target = {@advisory_person, @advisory_sender, "legacy-advisory-target"}
      other = {@advisory_person, @advisory_sender, "legacy-advisory-retained"}
      target_scope = {@advisory_person, origin, "d375844f-188d-4b3a-87ff-93f9ea03b75a"}
      other_scope = {@advisory_person, origin, "d375844f-188d-4b3a-87ff-93f9ea03b75b"}
      accepted = 1_794_700_000_000
      assert {:ok, store} = Store.open_relay(path)

      try do
        # Keep the existing compatibility cursors across this stopped write.
        assert {:ok, store} = Store.enable_change_log(store)
        {engine, :ok, touched} = Engine.with_touches(store.engine, fn engine ->
          {:ok, levels} = BouncePolicy.normalize_levels([
            %{"name" => "Fixture", "lower_bound" => 0, "bounce_after_days" => 1}
          ])
          {:ok, engine, _} = BounceDecision.configure_levels(engine, @advisory_person, levels, accepted)

          forward = fn current, key, scope, suffix, at ->
            frame = %{
              "type" => "forward",
              "op_id" => "d375844f-188d-4b3a-87ff-93f9ea03b75#{suffix}",
              "session_handle" => elem(scope, 2),
              "route" => "other", "cli_version" => "synthetic",
              "advisory_v1" => true, "unsupported_reason" => nil,
              "message" => %{"sender_id" => @advisory_sender, "message_id" => elem(key, 2),
                "title" => "Synthetic advisory", "created_at" => 1, "message_type" => "fyi",
                "answer_ui" => Message.seen_descriptor()}
            }
            assert {next, {:ok, _}} = Engine.request_command(current, origin, frame, at)
            BounceDecision.record_scores(next, @advisory_person,
              [%{"sender_id" => @advisory_sender, "message_id" => elem(key, 2), "score" => 0.9}], at)
          end

          engine = forward.(engine, other, other_scope, "1", accepted)
          engine = BounceDecision.evaluate_before_open(engine, other, 1, accepted + 86_400_000)
          assert %{high: 1, entries: %{1 => retained}} = engine.advisory_feeds[other_scope]
          assert {:ok, engine, _} =
            BounceDecision.advisory_ack(engine, origin, elem(other_scope, 2), retained["advisory_id"])

          engine = forward.(engine, target, target_scope, "2", accepted + 90_000_000)
          record = Map.fetch!(engine.messages, target)
          # Model a retained FYI predating the canonical Seen control. The
          # fresh forward above uses the currently required descriptor.
          message = Map.delete(record.message, "answer_ui")
          engine = Engine.put_message(engine, target, %{record | message: message, revisions: %{1 => message}})
          origin_scope = {@advisory_person, origin}
          position = engine.origin_feeds[origin_scope].high
          assert %{"message_id" => "legacy-advisory-target"} = engine.origin_feeds[origin_scope].entries[position]

          engine =
            Engine.put_feed_fact(
              engine,
              {:origin_feed, origin_scope, {:entry, position}},
              Map.put(engine.origin_feeds[origin_scope].entries[position], "message", message)
            )

          engine =
            Engine.put_feed_fact(engine, {:advisory, target_scope, :high}, 0)

          {engine, :ok}
        end)

        assert {:ok, _} = Store.commit(store, {engine, touched},
          %{person: @advisory_person, actor: "fixture", action: "retained_advisory"})
      after
        Store.close(store)
      end

      %{target: target, other: other, scope: target_scope, other_scope: other_scope,
        op: "d375844f-188d-4b3a-87ff-93f9ea03b753"}
    end

    defp verify_source_legacy_marker(path, %{target: key, scope: scope, other_scope: other_scope} = fixture) do
      alias AttentionServer.{BounceDecision, Store}
      alias AttentionServer.ClientAPI.{BulkSeen, Resources}

      assert {:ok, engine} = Store.read_stopped_engine(path)
      assert %{revision: 1} = record = Map.fetch!(engine.messages, key)
      assert :eligible = BulkSeen.eligible(record, 1)
      assert :seen = BulkSeen.operation(record)
      assert %{revisions: %{1 => %{qualified: true, selection: %{"decision" => "pending", "due_at_ms" => at}}}} =
        engine.bounce_revisions[key]
      assert {:ok, decided, 1} = BounceDecision.open_at(engine, key, record, 1, at)
      assert BounceDecision.fully_bounced?(decided.messages[key])
      assert %{high: 1, entries: %{1 => appended}} = decided.advisory_feeds[scope]
      assert %{high: 1, entries: %{1 => retained}, receipts: receipts} = engine.advisory_feeds[other_scope]
      assert MapSet.member?(receipts, retained["advisory_id"])
      Map.merge(fixture, %{at: at, item: Resources.item_id(record),
        appended: appended, retained: %{entries: [retained], receipts: receipts}})
    end

    defp verify_imported_legacy_marker(fixture, bundle, receipt, validated, advisory) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.ClientAPI.Auth
      alias AttentionServer.Migration.{AdvisoryPositions, ImportReceipt, ImportSession, ImportStatus, Connection}
      alias AttentionServer.Repository.Postgres.{Attributes, InboxCounts, InboxRanks, OrdinarySeen, Streams, Transaction}

      %{target: {person, sender, message} = key, scope: {person, origin, handle} = scope,
        other: {person, sender, other_message}, other_scope: other_scope, item: item,
        op: op, at: at, retained: retained, appended: source_notice} = advisory
      assert {:ok, identity} = ImportReceipt.open(receipt, bundle)
      assert {:ok, options} = Connection.options(System.get_env())
      assert {:ok, %{kind: :device, person: ^person, key: ^origin} = actor} =
        Auth.device(device_conn(fixture, :legacy_advisory, "/v2/me"), {:postgres, :self_hosted})
      assert {:ok, :baseline} = Transaction.snapshot(fn -> InboxRanks.verified_basis(person) end)
      assert {:ok, {[{^item, _}], false} = ranks} =
        Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
      assert {:ok, %{"unresolved" => 1}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
      assert {:ok, %{rows: [[person_head, agent_head]]}} = Transaction.query("""
        SELECT person.head, agent.head FROM harklight.stream_heads AS person
        JOIN harklight.stream_heads AS agent USING (person_id)
        WHERE person.person_id=$1 AND person.origin_key='' AND agent.origin_key=$2
        """, [person, origin])

      Connection.with_options(options, fn reader ->
        assert {:ok, %{rows: [[reader_pid]]}} = ImportSession.query(reader, "SELECT pg_backend_pid()", [])
        assert {:ok, %{"phase" => "validated"} = status} = ImportStatus.read(reader, identity)
        assert status["validation_sha256"] == validated["validation_sha256"]
        sealed = sealed_advisory_rows(reader, identity)
        empty = %{entries: [], receipts: MapSet.new()}
        read_target = fn -> AdvisoryPositions.read_staged(reader, identity, scope, sender, message) end
        read_other = fn -> AdvisoryPositions.read_staged(reader, identity, other_scope, sender, other_message) end
        assert {:ok, ^empty} = read_target.()
        assert {:ok, ^retained} = read_other.()
        original = legacy_marker_rows(reader, scope, item, op)
        assert {0, nil, nil, _, nil} = original

        mark = fn ->
          assert {:ok, %{rows: [[writer_pid]]}} = Transaction.query("SELECT pg_backend_pid()", [])
          refute writer_pid == reader_pid
          assert {:ok, :marked} = OrdinarySeen.mark(person, item, 1, actor, op, at)
          assert {:ok, %{rows: [[1]]}} = Transaction.query("""
            SELECT high FROM harklight.allocation_highs
            WHERE person_id=$1 AND origin_key=$2 AND session_handle=$3 AND kind='advisory_feed'
            """, [person, origin, handle])
        end

        assert {:error, :synthetic_marker_rollback} = Transaction.run([], fn _ ->
          mark.()
          assert {:ok, ^empty} = read_target.()
          {:error, :synthetic_marker_rollback}
        end)
        assert {:ok, ^empty} = read_target.()
        assert {:ok, ^retained} = read_other.()
        assert original == legacy_marker_rows(reader, scope, item, op)
        assert {:ok, ^ranks} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
        assert {:ok, %{"unresolved" => 1}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
        assert {:ok, [], false, ^person_head} = Streams.person_page(person, person_head, 10)
        assert {:ok, [], false, ^agent_head} = Streams.agent_page({person, origin}, agent_head, 10, handle, false)

        assert {:ok, :marked} = Transaction.run([], fn _ ->
          mark.()
          assert {:ok, ^empty} = read_target.()
          {:ok, :marked}
        end)
        assert {:error, :advisory_positions_unavailable} = read_target.()
        assert {:ok, ^retained} = read_other.()
        assert {1, notice_body, 1, attrs_body, receipt_body} =
          legacy_marker_rows(reader, scope, item, op)
        assert {:ok, %{"advisory_id" => id, "decided_at_rev" => ^agent_head} = notice} =
          Attributes.decode(notice_body)
        assert Map.drop(notice, ["advisory_id", "decided_at_rev"]) ==
          Map.delete(source_notice, "advisory_id")
        assert {:ok, %{"full_bounced_at_ms" => ^at}} = Attributes.decode(attrs_body)
        assert {:ok, %{reply: %{"opened" => true}}} = Attributes.decode(receipt_body)
        assert {:ok, %{rows: [[^notice_body, selection_body]]}} = ImportSession.query(reader, """
          SELECT notice.body, selection.body FROM harklight.compatibility_facts AS notice
          CROSS JOIN harklight.compatibility_facts AS selection
          WHERE notice.family='advisory_feeds' AND notice.address=$1
            AND selection.family='bounce_revisions' AND selection.address=$2
          """, [Attributes.key({:advisory, scope, {:entry, 1}}),
                Attributes.key({:row, :bounce_revisions, key})])
        assert {:ok, %{revisions: %{1 => %{selection: %{"decision" => "bounced", "advisory_id" => ^id}}}}} =
          Attributes.decode(selection_body)
        assert {:ok, {[], false}} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
        assert {:ok, %{"unresolved" => 0}} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
        resource = ChangeLog.item_resource(key)
        assert {:ok, [%{kind: "item_removed", resource_id: ^resource}, %{kind: "counts"}], false, _} =
          Streams.person_page(person, person_head, 10)
        assert {:ok, [%{kind: "message", resource_id: ^resource}, %{kind: "advisory", resource_id: advisory_resource}], false, _} =
          Streams.agent_page({person, origin}, agent_head, 10, handle, false)
        assert advisory_resource == "advisory:" <> id
        assert sealed == sealed_advisory_rows(reader, identity)
        assert {:ok, ^status} = ImportStatus.read(reader, identity)
        assert {:error, :postgres_not_active} = Transaction.verify_ready()
      end)
    end

    defp legacy_marker_rows(db, {person, origin, handle}, item, op) do
      alias AttentionServer.Migration.ImportSession
      alias AttentionServer.Repository.Postgres.Attributes

      assert {:ok, %{rows: [row]}} = ImportSession.query(db, """
        SELECT allocation.high, entry.body, recipient.seen_revision, message.attributes, receipt.body
        FROM harklight.allocation_highs AS allocation
        JOIN harklight.message_recipients AS recipient ON recipient.person_id=$1 AND recipient.item_id=$4
        JOIN harklight.messages AS message ON message.id=recipient.message_id
        LEFT JOIN harklight.advisory_feed_entries AS entry
          ON entry.person_id=allocation.person_id AND entry.origin_key=allocation.origin_key
          AND entry.session_handle=allocation.session_handle AND entry.position=1
        LEFT JOIN harklight.compatibility_facts AS receipt ON receipt.family='receipts' AND receipt.address=$5
        WHERE allocation.person_id=$1 AND allocation.origin_key=$2 AND allocation.session_handle=$3
          AND allocation.kind='advisory_feed'
        """, [person, origin, handle, item, Attributes.key({:row, :receipts, {person, origin, op}})])
      List.to_tuple(row)
    end

    defp sealed_advisory_rows(db, identity) do
      alias AttentionServer.Migration.{AdvisoryPositions, ImportSession}

      assert {:ok, %{rows: facts}} = ImportSession.query(db, """
        SELECT family,address,body FROM harklight.compatibility_facts
        WHERE family=ANY($1) ORDER BY family,address
        """, [AdvisoryPositions.fact_families()])
      assert {:ok, %{rows: checkpoints}} = ImportSession.query(db, """
        SELECT family,last_ordinal,cumulative_sha256 FROM harklight.import_checkpoints
        WHERE import_id=$1 AND family=ANY($2) ORDER BY family
        """, [identity.id, AdvisoryPositions.checkpoint_families()])
      {facts, checkpoints}
    end

    defp seed_selected_ranks(relay) do
      person = @selected_person
      device = "synthetic-selected-device"
      reader = @selected_reader
      sender = @selected_sender
      for id <- [person, @stale_selected_person, @unsupported_selected_person] do
        assert :ok = Relay.setup_person(relay, id)
      end

      assert :ok = Relay.setup_device(relay, person, device)
      assert :ok = Relay.setup_device(relay, person, reader)
      assert :ok = Relay.setup_sender(relay, device, sender)
      assert :ok = Relay.setup_sender(relay, reader, sender)
      seed_selected_items(relay, device, reader, @selected_default_at)
    end

    defp seed_selected_items(relay, device, reader, default_at \\ nil) do
      sender = @selected_sender

      request = fn actor, frame, suffix ->
        frame =
          Map.merge(frame, %{"v" => 1, "op_id" => "b56d74ed-0747-445a-841e-d629c86ef18" <> suffix})

        assert {:ok, line} = Relay.request_line(relay, actor, JSON.encode!(frame) <> "\n")
        assert {:ok, %{"type" => "ok"} = reply} = JSON.decode_line(line)
        reply
      end

      for {id, at, thread} <- [{"root", 1, "selected"}, {"outside", 2, nil}, {"sibling", 3, "selected"}] do
        message = %{
          "sender_id" => sender, "message_id" => id, "title" => "Synthetic #{id}",
          "created_at" => at, "message_type" => "fyi",
          "answer_ui" => AttentionServer.Message.seen_descriptor()
        }
        message = if thread, do: Map.put(message, "thread", thread), else: message
        message =
          if id == "root" and default_at do
            %{"actions" => [%{"value" => value}]} = message["answer_ui"]
            Map.put(message, "default", %{"at" => default_at, "value" => value})
          else
            message
          end

        request.(device, %{
          "type" => "forward",
          "session_handle" => "b56d74ed-0747-445a-841e-d629c86ef189",
          "message" => message
        }, Integer.to_string(at))
      end

      item = %{"sender_id" => sender, "message_id" => "root", "request_revision" => 1}
      event = request.(reader, Map.merge(item, %{
        "type" => "discussion", "text" => "Synthetic question"
      }), "4")

      request.(device, Map.merge(item, %{
        "type" => "conversation_reply", "in_reply_to" => String.to_integer(event["event_id"]),
        "text" => "Synthetic reply"
      }), "5")
    end

    defp seed_selected_seen(fixture, relay) do
      assert :ok = Relay.setup_person(relay, @selected_http_person)
      assert {:ok, device} =
        Relay.setup_device_certificate(relay, @selected_http_person, fixture.ders.selected_seen)
      reader = "synthetic-selected-seen-reader"
      assert :ok = Relay.setup_device(relay, @selected_http_person, reader)
      assert :ok = Relay.setup_sender(relay, device, @selected_sender)
      seed_selected_items(relay, device, reader)
    end

    defp seed_mixed_seen(fixture, relay, opts) do
      alias AttentionServer.{Message, SharedMessages}
      alias AttentionServer.ClientAPI.Resources

      assert {:ok, sender} = Relay.hosted_account_create(relay, "synthetic-seen-sender")
      assert {:ok, recipient} = Relay.hosted_account_create(relay, "synthetic-seen-recipient")
      assert :ok = Relay.replace_hosted_organization(relay, "synthetic-seen-org", [sender, recipient])

      assert {:ok, origin} = Relay.setup_device_certificate(relay, sender, fixture.ders.seen_sender)
      assert {:ok, device} = Relay.setup_device_certificate(relay, recipient, fixture.ders.seen_recipient)
      assert :ok = Relay.setup_sender(relay, origin, "app:seen-fixture")
      assert :ok = Relay.setup_sender(relay, device, "app:seen-fixture")

      shared = for {name, suffix} <- [{"Retained shared", "6"}, {"Retryable shared", "7"}] do
        send = %{"sender" => "app:seen-fixture", "message" => %{"title" => name, "created_at" => 1},
                 "recipients" => %{"kind" => "people", "people" => [recipient]}}
        request = device_write(fixture, :seen_sender, "/v2/agent/messages", send, suffix)
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
        assert %{status: 200, body: %{"message" => %{"item_id" => id}}} =
          request |> Router.call(opts) |> group_view()
        engine = :sys.get_state(relay).store.engine
        row = Map.fetch!(engine.shared_recipients, {id, recipient})
        record = Map.fetch!(engine.shared_messages, id)
        {_, event} = SharedMessages.seen_facts(record, recipient, row, 1, 1, %{})
        %{id: id, item: row.item_id, event: event.id}
      end

      msg = %{"sender_id" => "app:seen-fixture", "message_id" => "typed-seen",
              "title" => "Retained typed FYI", "created_at" => 1, "message_type" => "fyi",
              "answer_ui" => Message.seen_descriptor()}
      command = %{"v" => 1, "type" => "forward", "op_id" => "644e413a-5bbb-4b98-8848-9e218d4d7128",
                  "session_handle" => "644e413a-5bbb-4b98-8848-9e218d4d7129", "message" => msg}
      assert {:ok, reply} = Relay.request_line(relay, device, JSON.encode!(command) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      key = {recipient, "app:seen-fixture", "typed-seen"}
      assert {:ok, ordinary_item} = Resources.item_id(:sys.get_state(relay).store.engine, key)
      %{recipient: recipient, device: device, ordinary_key: key,
        ordinary_item: ordinary_item, shared: shared}
    end

    defp seed_fallback_seen(fixture, relay) do
      alias AttentionServer.Message
      alias AttentionServer.ClientAPI.Resources

      person = "synthetic-fallback-seen"
      sender = "app:fixture-fallback"
      assert :ok = Relay.setup_person(relay, person)
      assert {:ok, device} = Relay.setup_device_certificate(relay, person, fixture.ders.fallback)
      assert :ok = Relay.setup_sender(relay, device, sender)

      for {id, urgency, suffix} <- [{"typed", "normal", "1"}, {"sibling", "high", "2"}] do
        message = %{"sender_id" => sender, "message_id" => id, "title" => id,
          "message_type" => "fyi", "created_at" => 1, "thread" => "fixture-thread",
          "urgency" => urgency, "answer_ui" => Message.seen_descriptor()}
        frame = %{"v" => 1, "type" => "forward", "message" => message,
          "op_id" => "b56d74ed-0747-445a-841e-d629c86ef17" <> suffix,
          "session_handle" => "b56d74ed-0747-445a-841e-d629c86ef173"}
        assert {:ok, reply} = Relay.request_line(relay, device, JSON.encode!(frame) <> "\n")
        assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
      end

      key = {person, sender, "typed"}
      assert {:ok, item} = Resources.item_id(:sys.get_state(relay).store.engine, key)
      %{person: person, device: device, key: key, item: item}
    end

    defp verify_mixed_seen(fixture, %{shared: [first, blocked]} = seen, fallback) do
      alias AttentionServer.Repository.Postgres.Transaction

      # Its history matches the verified export. Keep the source sealed
      # while applying the oracle batch to a disposable copy.
      copy = Path.join(Path.dirname(fixture.root), "bulk-seen-oracle")
      File.cp_r!(fixture.root, copy)
      {:ok, relay} = CompatibilityScenarios.start(%{fixture | root: copy})
      old = Router.init(relay: relay, auth: :device)
      postgres = Router.init(relay: nil, repository: :postgres, auth: :device,
        deployment_mode: :self_hosted, shared_messages: true, groups: true)
      request = fn ->
        items = for item <- [first.item, blocked.item, seen.ordinary_item, first.item, seen.ordinary_item],
          do: %{"item_id" => item, "request_revision" => 1}
        fixture
        |> device_write(:seen_recipient, "/v2/items/seen", %{"items" => items}, "a")
        |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
      end

      try do
        verify_imported_fallback_seen(relay, fixture, old, postgres, fallback)
        verify_retained_selected_seen(relay, fixture, old, postgres)
        install_source_seen_failure(relay, blocked.event)
        assert :ok = install_target_seen_failure(blocked.id)
        try do
          assert %{status: 200, resp_body: expected} = Router.call(request.(), old)
          assert %{status: 200, resp_body: ^expected} = Router.call(request.(), postgres)
          assert {:ok, %{"results" => rows}} = JSON.decode_line(expected <> "\n")
          assert Enum.map(rows, & &1["outcome"]) == ~w(marked retryable marked already_seen already_seen)
          verify_mixed_seen_state(relay, seen, false)
        after
          remove_source_seen_failure(relay)
          assert {:ok, _} = Transaction.query(
            "DROP TRIGGER IF EXISTS fixture_seen_failure ON harklight.message_recipients", [])
          assert {:ok, _} = Transaction.query("DROP FUNCTION IF EXISTS harklight.fixture_seen_failure()", [])
        end

        assert %{status: 200, resp_body: expected} = Router.call(request.(), old)
        assert %{status: 200, resp_body: ^expected} = Router.call(request.(), postgres)
        assert {:ok, %{"results" => rows}} = JSON.decode_line(expected <> "\n")
        assert Enum.map(rows, & &1["outcome"]) == ~w(already_seen marked already_seen already_seen already_seen)
        verify_mixed_seen_state(relay, seen, true)
        assert {:error, :postgres_not_active} = Transaction.verify_ready()
      after
        GenServer.stop(relay)
      end
    end

    defp verify_imported_fallback_seen(relay, fixture, router, postgres, fallback) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.ClientAPI.{Auth, Resources}
      alias AttentionServer.Repository.Postgres.{
        Attributes, BaselineRanks, InboxCounts, InboxRanks, OrdinarySeen, Streams, Transaction
      }

      %{person: person, device: origin, key: {person, sender, id} = key, item: item} = fallback
      source = :sys.get_state(relay)
      assert %{algorithm: "jev-set", basis: "fallback"} = source.priority_views[person]
      assert {:ok, old_ranks, false} = ChangeLog.rank_page(source.store, person, nil, 10)
      assert {:ok, head} = ChangeLog.head(source.store, person)
      old_order = Enum.map(old_ranks, fn {id, rank} -> {id, rank["key"]} end)

      request = device_write(fixture, :fallback, "/v2/items/seen",
        %{"items" => [%{"item_id" => item, "request_revision" => 1}]}, "b")
      assert %{status: 200, resp_body: response} = Router.call(request, router)
      assert {:ok, %{"results" => [%{"outcome" => "marked"}]}} = JSON.decode_line(response <> "\n")

      store = :sys.get_state(relay).store
      terminal = store.engine.messages[key].terminal
      assert %{state: "answered", actor_id: ^origin, answer: %{"acknowledgment" => "seen"}} = terminal
      assert {:ok, expected_ranks, false} = ChangeLog.rank_page(store, person, nil, 10)
      assert {:ok, expected_keys} = ChangeLog.rank_keys(store, person)
      expected_order = Enum.map(expected_ranks, fn {id, rank} -> {id, rank["key"]} end)
      assert Map.fetch!(Map.new(expected_ranks), item)["section"] == "resolved"
      expected_counts = Resources.counts(store.engine, person)
      %{high: high, entries: entries} = store.engine.origin_feeds[{person, origin}]
      entry = Map.fetch!(entries, high)
      receipt_key = {person, origin, terminal.op_id}
      receipt = Map.fetch!(store.engine.receipts, receipt_key)

      assert {:error, :fallback_seen_fixture} = Transaction.run([], fn _ ->
        assert {:ok, :jev_fallback} = InboxRanks.verified_basis(person)
        assert {:ok, {^old_order, false}} = InboxRanks.page(person, nil, 10)
        assert {:ok, [], false, ^head} = Streams.person_page(person, head, 20)
        assert {:ok, %{kind: :device, person: ^person, key: ^origin} = actor} =
          Auth.device(request, {:postgres, :self_hosted})
        actor = Map.put_new(actor, :id, origin)
        answer = fn ->
          OrdinarySeen.answer(person, item, 1, actor, terminal.op_id, terminal.at,
            &BaselineRanks.refresh_verified/4)
        end
        assert {:ok, :marked} = answer.()
        assert {:ok, :already_acknowledged} = answer.()
        assert {:ok, %{rows: [[encoded_terminal]]}} = Transaction.query("""
          SELECT terminal FROM harklight.messages
          WHERE person_id=$1 AND sender_id=$2 AND message_id=$3 AND kind='ordinary'
          """, [person, sender, id])
        assert {:ok, ^terminal} = Attributes.decode(encoded_terminal)
        assert {:ok, %{rows: [[encoded_receipt]]}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1",
          [Attributes.key({:row, :receipts, receipt_key})])
        assert {:ok, ^receipt} = Attributes.decode(encoded_receipt)
        assert {:ok, {^expected_order, false}} = InboxRanks.page(person, nil, 10)

        for {family, values} <- [{"client_ranks", expected_ranks}, {"client_rank_keys", expected_keys}],
            {unit, value} <- values do
          expected = case family do
            "client_ranks" -> [person, unit, value["key"], JSON.encode!(value)]
            "client_rank_keys" -> [person, unit, value]
          end
          assert {:ok, %{rows: [[body]]}} = Transaction.query(
            "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
            [family, Attributes.key({person, unit})])
          assert {:ok, ^expected} = Attributes.decode(body)
        end

        assert {:ok, ^expected_counts} = InboxCounts.read(person)
        assert {:ok, %{rows: [[body]]}} = Transaction.query("""
          SELECT body FROM harklight.origin_feed_entries
          WHERE person_id=$1 AND origin_key=$2 AND position=$3
          """, [person, origin, high])
        assert {:ok, ^entry} = Attributes.decode(body)
        {:error, :fallback_seen_fixture}
      end)

      assert {:ok, {^old_order, false}} =
        Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
      assert {:ok, [], false, ^head} = Streams.person_page(person, head, 20)
      assert {:ok, %{rows: [[nil]]}} = Transaction.query("""
        SELECT terminal FROM harklight.messages
        WHERE person_id=$1 AND sender_id=$2 AND message_id=$3 AND kind='ordinary'
        """, [person, sender, id])

      assert %{status: 200, body: %{"features" => %{"bulk_seen" => true}}} =
        fixture |> device_conn(:fallback, "/v2/me") |> Router.call(postgres) |> group_view()
      assert %{status: 200, resp_body: ^response} = Router.call(request, postgres)
      assert {:ok, {^expected_order, false}} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
      assert %{status: 200, resp_body: retry} = Router.call(request, router)
      assert {:ok, %{"results" => [%{"outcome" => "already_seen"}]}} = JSON.decode_line(retry <> "\n")
      assert %{status: 200, resp_body: ^retry} = Router.call(request, postgres)
    end

    defp verify_retained_selected_seen(relay, fixture, old, postgres) do
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{SelectedRankView, Transaction}

      person = @selected_http_person
      key = {person, @selected_sender, "root"}
      assert {:ok, item} = Resources.item_id(:sys.get_state(relay).store.engine, key)
      assert {:ok, %{revision: 1, entries: :jev_fallback}} =
        Transaction.snapshot(fn -> SelectedRankView.state(person) end)
      assert {:error, :rank_projection_unavailable} =
        Transaction.snapshot(fn -> SelectedRankView.read(@stale_selected_person) end)

      for router <- [old, postgres] do
        assert %{status: 200, body: %{"features" => %{"bulk_seen" => true}}} =
          fixture |> device_conn(:selected_seen, "/v2/me") |> Router.call(router) |> group_view()
      end

      request = device_write(fixture, :selected_seen, "/v2/items/seen",
        %{"items" => [%{"item_id" => item, "request_revision" => 1}]}, "c")

      for outcome <- ["marked", "already_seen"] do
        assert %{status: 200, resp_body: expected} = Router.call(request, old)
        assert {:ok, %{"results" => [%{"outcome" => ^outcome}]}} = JSON.decode_line(expected <> "\n")
        assert %{status: 200, resp_body: ^expected} = Router.call(request, postgres)
      end
    end

    defp verify_bulk_seen_preparation(fixture, args, stable_digest, repo_options) do
      alias AttentionServer.Migration.PrepareBulkSeen
      alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, InboxRanks, SelectedRankView, Transaction}

      person = @selected_http_person
      selected = @selected_person
      router = Router.init(relay: nil, repository: :postgres, auth: :device, deployment_mode: :self_hosted)
      me = fn -> fixture |> device_conn(:selected_seen, "/v2/me") |> Router.call(router) |> group_view() end
      assert %{status: 200, body: %{"features" => features}} = me.()
      refute Map.has_key?(features, "bulk_seen")
      assert {:error, :rank_projection_unavailable} =
        Transaction.snapshot(fn -> SelectedRankView.read(person) end)
      assert {:ok, {ranks, false}} = Transaction.snapshot(fn -> InboxRanks.page(person, nil, 10) end)
      assert {:ok, {selected_ranks, false}} = Transaction.snapshot(fn -> InboxRanks.page(selected, nil, 10) end)
      [{item, _} | _] = ranks
      request = device_write(fixture, :selected_seen, "/v2/items/seen",
        %{"items" => [%{"item_id" => item, "request_revision" => 1}]}, "d")
      assert %{status: 503, assigns: %{client_api_error: "retry_later"}} = Router.call(request, router)

      addresses =
        [Attributes.key(person), Attributes.key({:row, :reply_group_history, {person, @selected_sender, "root"}}) |
          Enum.flat_map(ranks, fn {id, _key} ->
            [Attributes.key({person, id}), Attributes.key({person, "r" <> id})]
          end)]

      snapshot = fn ->
        Transaction.snapshot(fn ->
          with {:ok, page} <- InboxRanks.page(person, nil, 10),
               {:ok, entries} <- EntryViews.page(person, item, nil, {:ok, 20}),
               {:ok, %{rows: [[stored]]}} <- Transaction.query("""
                 SELECT jsonb_build_object(
                   'facts', (SELECT jsonb_agg(to_jsonb(f) ORDER BY f.family, f.address)
                     FROM harklight.compatibility_facts f WHERE f.address=ANY($2::bytea[])),
                   'heads', (SELECT jsonb_agg(to_jsonb(h) ORDER BY h.origin_key)
                     FROM harklight.stream_heads h WHERE h.person_id=$1),
                   'changes', (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.origin_key, c.revision)
                     FROM harklight.stream_changes c WHERE c.person_id=$1),
                   'revisions', (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.origin_key, r.resource_kind, r.resource_id)
                     FROM harklight.stream_resource_revisions r WHERE r.person_id=$1)
                 )::text
                 """, [person, addresses]) do
            {:ok, {page, JSON.encode!(entries), stored}}
          end
        end)
      end
      assert {:ok, {_, before_entries, _} = before} = snapshot.()
      assert {:ok, %{"entries" => entries}} = JSON.decode_line(before_entries <> "\n")
      assert %{"priority" => %{"score" => score}} =
        Enum.find(entries, &(&1["kind"] == "reply" and &1["author"] == "origin"))
      assert JSON.encode!(score) == "0.75"
      address = Attributes.key(person) |> Base.encode16(case: :lower)
      assert {:ok, _} = Transaction.query("""
        ALTER TABLE harklight.compatibility_facts ADD CONSTRAINT fixture_prepare_refusal
        CHECK (family <> '#{PrepareBulkSeen.family()}' OR address <> decode('#{address}', 'hex')) NOT VALID
        """, [])
      try do
        assert {:ok, %{"report" => %{"bulk_seen_preparation" => accounts}}} = CLI.run(["prepare-bulk-seen" | args])
        assert %{"outcome" => "unavailable", "order_changed" => nil} = Enum.find(accounts, &(&1["account"] == person))
        assert {:ok, ^before} = snapshot.()
        assert %{status: 200, body: %{"features" => features}} = me.()
        refute Map.has_key?(features, "bulk_seen")
      after
        assert {:ok, _} = Transaction.query("""
          ALTER TABLE harklight.compatibility_facts DROP CONSTRAINT fixture_prepare_refusal
          """, [])
      end

      # Exercise the packaged CLI's connection setup without a named Repo.
      stop_supervised!(Repo)
      assert Process.whereis(Repo) == nil
      assert {:ok, %{"validation_sha256" => ^stable_digest,
        "report" => %{"bulk_seen_preparation" => accounts}} = report} = CLI.run(["prepare-bulk-seen" | args])
      start_supervised!({Repo, repo_options})
      assert {:ok, {{updated, false}, updated_entries, _} = after_prepare} = snapshot.()
      refute after_prepare == before
      assert {:ok, %{"entries" => entries}} = JSON.decode_line(updated_entries <> "\n")
      order_changed? = Enum.map(ranks, &elem(&1, 0)) != Enum.map(updated, &elem(&1, 0))
      assert %{"outcome" => "reconciled", "order_changed" => ^order_changed?} =
        Enum.find(accounts, &(&1["account"] == person))
      assert %{"outcome" => "verified", "order_changed" => false} =
        Enum.find(accounts, &(&1["account"] == selected))
      assert %{"priority" => %{"level" => "normal"} = priority} =
        Enum.find(entries, &(&1["kind"] == "reply" and &1["author"] == "origin"))
      refute Map.has_key?(priority, "score")
      assert {:ok, {^selected_ranks, false}} =
        Transaction.snapshot(fn -> InboxRanks.page(selected, nil, 10) end)
      assert {:ok, ^report} = CLI.run(["prepare-bulk-seen" | args])
      assert {:ok, ^after_prepare} = snapshot.()
      assert {:error, :import_rank_preparation_started} = CLI.run(["validate" | args])
      assert %{status: 200, body: %{"features" => %{"bulk_seen" => true}}} = me.()
    end

    defp verify_imported_selected_seen(source, %{generation: generation, head: head, entries: entries}, replacement) do
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{
        Attributes, BaselineRanks, InboxCounts, InboxRanks, OrdinarySeen, SelectedRankView, Transaction
      }

      person = @selected_person
      person_address = Attributes.key(person)
      key = {person, @selected_sender, "root"}
      operation = "b56d74ed-0747-445a-841e-d629c86ef186"
      original = selected_seen_oracle(source, key, operation, entries, "original")
      expected = selected_seen_oracle(source, key, operation, replacement, "replacement")
      assert original.before == expected.before
      assert original.terminal == expected.terminal
      refute original.order == expected.order
      refute original.ranks == expected.ranks
      actor = %{kind: :device, person: person, key: @selected_reader, id: @selected_reader}
      query = &Transaction.query/2

      assert {:ok, %{rows: [[source_digest, body]]}} = query.("""
        SELECT imported.source_sha256, selected.body
        FROM harklight.import_state AS imported
        JOIN harklight.compatibility_facts AS selected
          ON selected.family=$1 AND selected.address=$2
        WHERE imported.singleton AND imported.phase='validated'
        """, [SelectedRankView.scoped_family(), person_address])
      assert {:ok, [^source_digest, ^generation, payload]} = Attributes.decode(body)
      assert {:ok, ^head, _connection, ^entries} = SelectedRankView.decode_scoped_source(payload)

      assert {:ok, {^head, prior, keys, seed}} = with_selected_fixture_lock(fn ^head ->
        assert {:error, :rank_projection_unavailable} = InboxRanks.verified_basis(person)
        assert {:ok, %{revision: 0, entries: ^entries} = seed} = SelectedRankView.read(person)
        assert {:ok, %{ranks: prior, keys: keys}} =
          BaselineRanks.verify_selected(query, person, entries)
        {:ok, {head, prior, keys, seed}}
      end)

      try do
        assert {:ok, :ok} = with_selected_fixture_lock(fn ^head ->
          assert {:ok, %{ranks: ^prior, keys: ^keys}} =
            BaselineRanks.verify_selected(query, person, replacement)
          with :ok <- SelectedRankView.replace(seed, replacement), do: {:ok, :ok}
        end)

        assert {:ok, :ok} = with_selected_fixture_lock(fn ^head ->
          assert {:error, :rank_projection_unavailable} = SelectedRankView.replace(seed, entries)
          assert {:ok, %{revision: 1, entries: ^replacement}} = SelectedRankView.read(person)
          assert {:ok, %{ranks: ^prior, keys: ^keys}} =
            BaselineRanks.verify_selected(query, person, replacement)
          {:ok, :ok}
        end)

        state = selected_seen_rows()
        mark = fn revision ->
          project = fn %{key: ^key, id: message_id} = row, terminal, entry, at ->
            assert terminal == expected.terminal
            assert {:ok, %{rows: [[encoded]]}} =
              query.("SELECT terminal FROM harklight.messages WHERE id=$1", [message_id])
            assert {:ok, ^terminal} = Attributes.decode(encoded)

            case SelectedRankView.read(person) do
              {:ok, %{revision: ^revision}} -> BaselineRanks.refresh_current(row, terminal, entry, at)
              {:ok, _} -> {:error, :stale_selected_revision}
              error -> error
            end
          end
          OrdinarySeen.answer(person, expected.item, 1, actor, operation, expected.terminal.at, project)
        end

        assert {:error, :stale_selected_revision} = Transaction.run([], fn _ -> mark.(0) end)
        assert selected_seen_rows() == state
        verify_selected_cas_refusal(actor, expected.item, operation, expected.terminal.at, state)

        assert {:error, :selected_seen_fixture} = Transaction.run([], fn _ ->
          assert {:ok, :marked} = mark.(1)
          retained = expected.retained
          assert {:ok, %{revision: 2, entries: ^retained}} = SelectedRankView.read(person)
          assert {:ok, :already_acknowledged} = mark.(2)
          assert {:ok, %{keys: actual_keys, ranks: ranks}} =
            BaselineRanks.verify_selected(query, person, retained)
          assert JSON.encode!(ranks) == JSON.encode!(expected.ranks)
          assert actual_keys == Resources.rank_unit_keys(expected.ranks)
          assert {:ok, expected.counts} == InboxCounts.read(person)
          {:error, :selected_seen_fixture}
        end)

        verify_selected_bounce_reply_scores(key, expected.item, replacement, expected.terminal.at)
        verify_imported_explicit_answer(source, key, replacement, state, :comment)
        verify_imported_explicit_answer(source, key, replacement, state, :due_default)
        verify_imported_explicit_answer(source, key, replacement, state, :no_comment)
        verify_imported_explicit_answer(source, key, replacement, state, :no_comment_due_default)

        assert {:ok, :ok} = with_selected_fixture_lock(fn ^head ->
          assert {:ok, %{revision: 1, entries: ^replacement} = view} = SelectedRankView.read(person)
          assert selected_seen_rows() == state
          with :ok <- SelectedRankView.replace(view, nil), do: {:ok, :ok}
        end)
        assert {:error, :rank_projection_unavailable} = with_selected_fixture_lock(fn ^head ->
          SelectedRankView.read(person)
        end)
      after
        assert {:ok, _} = query.("""
          DELETE FROM harklight.compatibility_facts
          WHERE family='runtime_selected_rank_view' AND address=$1
          """, [person_address])
      end
    end

    defp verify_imported_explicit_answer(source, {person, sender, external} = key, entries, before, mode) do
      alias AttentionServer.ClientAPI.{Resources, Writes}
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.{
        AgentMessage, Attributes, BaselineRanks, InboxCounts, Operations, OrdinarySeen, SeenAnswer,
        SelectedRankView, Settings, Transaction
      }

      op = "b56d74ed-0747-445a-841e-d629c86ef188"
      text = "Synthetic explicit answer"
      answer = if mode in [:no_comment, :no_comment_due_default], do: mode, else: {mode, text}
      expected = selected_seen_oracle(source, key, op, entries, "explicit-#{mode}", answer)
      item = expected.item
      at = expected.terminal.at
      actor = %{kind: :device, person: person, key: @selected_reader, id: @selected_reader}

      comment = fn revision, text, at ->
        SeenAnswer.apply_certificate_comment(actor, :self_hosted, item, revision, text, op, at)
      end

      certificate_no_comment = fn revision, at ->
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, revision, op, at)
      end

      if mode == :comment do
        assert {:error, :stale_request} = Transaction.run([], fn _ -> comment.(2, text, at) end)
        assert {:error, :stale_request} =
          Transaction.run([], fn _ -> comment.(2, text, @selected_default_at) end)
        assert selected_seen_rows() == before
      end

      if mode in [:no_comment, :no_comment_due_default] do
        assert {:error, :stale_request} = Transaction.run([], fn _ -> certificate_no_comment.(2, at) end)
        assert selected_seen_rows() == before
      end

      if mode == :no_comment_due_default do
        assert {:error, :raw_default_fixture} = Transaction.run([], fn _ ->
          assert :ok = Settings.lock_active(person)
          future = %{"type" => "answer_no_comment", "request_id" => external, "request_revision" => 2}
          assert {:ok, {:closed, expected.refused_terminal}} ==
            SeenAnswer.sweep_no_comment_default(item, actor, future, at)
          {:error, :raw_default_fixture}
        end)
        assert selected_seen_rows() == before
      end

      if mode in [:due_default, :no_comment_due_default] do
        assert {:error, :certificate_receipt_conflict_fixture} = Transaction.run([], fn _ ->
          assert :ok = Settings.lock_client_write(person)
          other_digest = :binary.copy(<<1>>, 32)
          assert {:ok, {200, %{}, false}} = Operations.execute_client(
            {person, "", op}, other_digest, at - 1,
            fn -> {:ok, 200, %{"settings" => true}} end,
            fn %{"settings" => true} -> {:ok, %{}} end)
          stored = selected_seen_rows()
          conflict =
            if mode == :due_default, do: comment.(1, text, at), else: certificate_no_comment.(2, at)
          assert {:error, :idempotency_conflict} = conflict
          assert selected_seen_rows() == stored
          {:error, :certificate_receipt_conflict_fixture}
        end)
        assert selected_seen_rows() == before
      end

      assert {:error, :explicit_answer_fixture} = Transaction.run([], fn _ ->
        assert :ok = Settings.lock_active(person)
        assert {:error, :not_found} = OrdinarySeen.lock_target(@stale_selected_person, item)
        assert {:ok, row} = OrdinarySeen.lock_target(person, item)
        assert {:error, :stale_request} =
          Writes.recipient_answer_frame(row.record, op, sender, external, 2, {:comment, text})
        assert {:ok, %{"type" => "answer_no_comment"} = no_comment} =
          Writes.recipient_answer_frame(row.record, op, sender, external, 1, :no_comment)
        assert {:error, :unsupported} = SeenAnswer.persist_explicit(row, actor, no_comment, at)

        assert {:ok, frame} =
          Writes.recipient_answer_frame(row.record, op, sender, external, 1, {:comment, text})

        case mode do
          :comment ->
            assert {:ok, {200, item_response, false}} = comment.(1, text, at)
            assert {:ok, ^item_response} = RecipientItems.item(:postgres, actor, item)
            written = selected_seen_rows()
            assert {:ok, {200, ^item_response, true}} = comment.(1, text, at)
            assert {:error, :idempotency_conflict} = comment.(2, "Different answer", at)
            assert selected_seen_rows() == written

            assert {:ok, %{num_rows: 1}} = Transaction.query("""
              UPDATE harklight.principals SET revoked=true WHERE person_id=$1 AND key=$2
              """, [person, actor.key])
            assert {:error, :unauthorized} = comment.(1, text, at)
            assert {:ok, %{num_rows: 1}} = Transaction.query("""
              UPDATE harklight.principals SET revoked=false WHERE person_id=$1 AND key=$2
              """, [person, actor.key])

          :due_default ->
            assert {:ok, :not_due} = SeenAnswer.sweep_explicit_default(row, actor, frame, at - 1)
            assert {:error, :unsupported} = SeenAnswer.persist_explicit(row, actor, frame, at)
            # Reject even a transient receipt reservation in this transaction.
            assert {:ok, _} = Transaction.query("""
              ALTER TABLE harklight.operation_receipts
              ADD CONSTRAINT fixture_default_no_reservation CHECK (status <> 0) NOT VALID
              """, [])
            assert {:ok, {:closed, expected.refused_terminal}} == comment.(1, text, at)
            verify_default_receipts_and_origin(actor, row, op, expected.origin_entry)

          :no_comment_due_default ->
            future = %{no_comment | "request_revision" => 2}
            assert {:ok, :not_due} = SeenAnswer.sweep_no_comment_default(item, actor, future, at - 1)
            assert {:error, {"stale_revision", "request_revision", %{"current_revision" => 1}}} =
              SeenAnswer.persist_no_comment(item, actor, future, at - 1)
            assert {:error, :unsupported} = SeenAnswer.persist_no_comment(item, actor, future, at)
            assert {:error, :not_found} =
              SeenAnswer.sweep_no_comment_default(item, actor, %{future | "request_id" => "unbound"}, at)

            with_ambiguous_no_comment_id(person, external, fn id ->
              assert {:error, :unsupported} = SeenAnswer.sweep_no_comment_default(item, actor, future, at)
              assert {:error, :unsupported} = certificate_no_comment.(1, at)
              assert {:ok, %{rows: [[attributes]]}} = Transaction.query("""
                SELECT attributes FROM harklight.message_recipients WHERE person_id=$1 AND message_id=$2
                """, [person, id])
              assert {:ok, %{visible: true} = attrs} = Attributes.decode(attributes)
              assert {:ok, %{num_rows: 1}} = Transaction.query("""
                UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND message_id=$2
                """, [person, id, Attributes.encode(%{attrs | visible: false})])
              assert {:error, :unsupported} = SeenAnswer.sweep_no_comment_default(item, actor, future, at)
              assert {:error, :unsupported} = certificate_no_comment.(1, at)
              assert {:ok, %{num_rows: 1}} = Transaction.query("""
                UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND message_id=$2
                """, [person, id, attributes])
            end)

            assert selected_seen_rows() == before
            assert {:ok, _} = Transaction.query("""
              ALTER TABLE harklight.operation_receipts
              ADD CONSTRAINT fixture_default_no_reservation CHECK (status <> 0) NOT VALID
              """, [])
            assert {:ok, {:closed, expected.refused_terminal}} == certificate_no_comment.(1, at)
            verify_default_receipts_and_origin(actor, row, op, expected.origin_entry)
            settled = selected_seen_rows()
            assert {:ok, {:closed, expected.refused_terminal}} == certificate_no_comment.(1, at)
            assert selected_seen_rows() == settled

          :no_comment ->
            verify_no_comment_receipt(actor, item, no_comment, op, at, expected)
        end
        assert {:ok, %{record: %{terminal: terminal}}} = OrdinarySeen.lock_target(person, item)
        assert terminal == expected.terminal
        assert {:ok, %{"message" => %{"terminal" => agent_terminal}}} =
          AgentMessage.read({person, row.record.origin}, item, :self_hosted)
        assert agent_terminal == expected.agent_terminal
        assert {:error, :not_found} = AgentMessage.read({person, @selected_reader}, item, :self_hosted)
        assert {:ok, %{entries: retained}} = SelectedRankView.read(person)
        assert retained == expected.retained
        assert {:ok, %{ranks: ranks, keys: keys}} =
          BaselineRanks.verify_selected(&Transaction.query/2, person, retained)
        assert JSON.encode!(ranks) == JSON.encode!(expected.ranks)
        assert keys == Resources.rank_unit_keys(expected.ranks)
        assert {:ok, expected.counts} == InboxCounts.read(person)
        {:error, :explicit_answer_fixture}
      end)

      assert selected_seen_rows() == before
    end

    defp verify_default_receipts_and_origin(actor, row, op, {position, delivery}) do
      alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

      assert {:ok, %{rows: []}} = Transaction.query("""
        SELECT 1 FROM harklight.operation_receipts WHERE person_id=$1 AND operation_key=$2
        """, [actor.person, op])
      assert {:ok, %{rows: []}} = Transaction.query("""
        SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1
        """, [Attributes.key({:row, :receipts, {actor.person, actor.key, op}})])
      assert {:ok, %{rows: [[body]]}} = Transaction.query("""
        SELECT body FROM harklight.origin_feed_entries
        WHERE person_id=$1 AND origin_key=$2 AND position=$3
        """, [actor.person, row.record.origin, position])
      assert {:ok, ^delivery} = Attributes.decode(body)
    end

    defp with_ambiguous_no_comment_id(person, request_id, check) do
      alias AttentionServer.Repository.Postgres.Transaction

      assert {:ok, %{rows: [[id]]}} = Transaction.query("""
        UPDATE harklight.messages SET sender_id='app:ambiguous', message_id=$3
        WHERE person_id=$1 AND sender_id=$2 AND message_id='sibling' AND kind='ordinary'
        RETURNING id
        """, [person, @selected_sender, request_id])
      check.(id)
      assert {:ok, %{num_rows: 1}} = Transaction.query("""
        UPDATE harklight.messages SET sender_id=$2, message_id='sibling' WHERE id=$1
        """, [id, @selected_sender])
    end

    defp verify_no_comment_receipt(actor, item, frame, op, at, expected) do
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.{Attributes, SeenAnswer, Transaction}

      person = actor.person
      assert {:error, :not_found} =
        SeenAnswer.persist_no_comment(item, %{actor | person: @stale_selected_person}, frame, at)
      assert {:error, :not_found} =
        SeenAnswer.persist_no_comment(item, actor, %{frame | "request_id" => "unbound"}, at)
      assert {:error, {"stale_revision", "request_revision", %{"current_revision" => 1}}} =
        SeenAnswer.persist_no_comment(item, actor, %{frame | "request_revision" => 2}, at)

      with_ambiguous_no_comment_id(person, frame["request_id"], fn _id ->
        assert {:error, :not_found} = SeenAnswer.persist_no_comment(item, actor, frame, at)
        assert {:error, :unsupported} =
          SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 1, op, at)
      end)

      seq = expected.terminal.seq
      assert {:ok, {200, body, false}} =
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 1, op, at)
      assert {:ok, ^body} = RecipientItems.item(:postgres, actor, item)
      settled = selected_seen_rows()
      assert {:ok, {200, ^body, true}} =
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 1, op, at)
      assert {:error, :idempotency_conflict} =
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 2, op, at)
      with_ambiguous_no_comment_id(person, frame["request_id"], fn _id ->
        assert {:ok, {200, ^body, true}} =
          SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 1, op, at)
        assert {:error, :idempotency_conflict} =
          SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 2, op, at)
      end)
      fresh_key = "27e08c9a-53ae-4be3-b207-f5c150f2b38d"
      assert {:ok, {:closed, expected.refused_terminal}} ==
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 2, fresh_key, at)
      assert selected_seen_rows() == settled

      assert {:ok, %{num_rows: 1}} = Transaction.query("""
        UPDATE harklight.principals SET revoked=true WHERE person_id=$1 AND key=$2
        """, [person, actor.key])
      assert {:error, :unauthorized} =
        SeenAnswer.apply_certificate_no_comment(actor, :self_hosted, item, 1, op, at)
      assert {:ok, %{num_rows: 1}} = Transaction.query("""
        UPDATE harklight.principals SET revoked=false WHERE person_id=$1 AND key=$2
        """, [person, actor.key])

      assert {:ok, %{"seq" => ^seq, "terminal_kind" => "no_comment", "duplicate" => true}} =
        SeenAnswer.persist_no_comment(item, actor, frame, at)
      assert {:error, {"closed", nil, terminal}} =
        SeenAnswer.persist_no_comment(item, %{actor | key: "synthetic-selected-device"}, frame, at)
      assert terminal == expected.refused_terminal
      assert {:ok, %{rows: []}} = Transaction.query("""
        SELECT 1 FROM harklight.compatibility_facts WHERE family='receipts' AND address=$1
        """, [Attributes.key({:row, :receipts, {person, actor.key, op}})])

      {position, delivery} = expected.origin_entry
      assert {:ok, %{rows: [[stored]]}} = Transaction.query("""
        SELECT body FROM harklight.origin_feed_entries
        WHERE person_id=$1 AND origin_key=$2 AND position=$3
        """, [person, "synthetic-selected-device", position])
      assert {:ok, ^delivery} = Attributes.decode(stored)
    end

    defp verify_selected_cas_refusal(actor, item, operation, at, before) do
      alias AttentionServer.Repository.Postgres.{OrdinarySeen, Transaction}

      Repo.checkout(fn ->
        assert {:ok, _} = Transaction.query("CREATE TEMP SEQUENCE fixture_seen_cas_attempt", [])
        assert {:ok, _} = Transaction.query("""
          CREATE FUNCTION pg_temp.fixture_seen_cas_interference() RETURNS trigger
          LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM nextval('pg_temp.fixture_seen_cas_attempt');
            UPDATE harklight.compatibility_facts SET body='{}'::jsonb
            WHERE family='runtime_selected_rank_view';
            RETURN NEW;
          END;
          $$
          """, [])
        assert {:ok, _} = Transaction.query("""
          CREATE TRIGGER fixture_seen_cas_interference
          BEFORE INSERT ON harklight.compatibility_facts FOR EACH ROW
          WHEN (NEW.family='client_ranks')
          EXECUTE FUNCTION pg_temp.fixture_seen_cas_interference()
          """, [])
        try do
          # The rank writer has already loaded its expected runtime fact. A
          # trigger perturbs that fact before the real CAS, within this test's
          # transaction, and rolls back with the other Seen effects.
          assert {:error, :rank_projection_unavailable} = Transaction.run([], fn _ ->
            OrdinarySeen.apply(actor, item, 1, operation, at)
          end)
          assert {:ok, %{rows: [[_, true]]}} = Transaction.query("""
            SELECT last_value,is_called FROM pg_temp.fixture_seen_cas_attempt
            """, [])
          assert selected_seen_rows() == before
        after
          assert {:ok, _} = Transaction.query("""
            DROP TRIGGER fixture_seen_cas_interference ON harklight.compatibility_facts
            """, [])
          assert {:ok, _} = Transaction.query("DROP FUNCTION pg_temp.fixture_seen_cas_interference()", [])
          assert {:ok, _} = Transaction.query("DROP SEQUENCE pg_temp.fixture_seen_cas_attempt", [])
        end
      end)
    end

    defp verify_selected_bounce_reply_scores({person, sender, external} = key, item, entries, at) do
      alias AttentionServer.{ChangeLog, Engine, Placement, ReplyPriority}
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{
        Attributes, BaselineRanks, EntryViews, SelectedRankView, Streams, Transaction
      }

      person_scope = {person, ""}
      origin = "synthetic-selected-device"
      agent_scope = {person, origin}
      streams = [person_scope, agent_scope]

      assert {:error, :selected_bounce_fixture} = Transaction.run(streams, fn heads ->
        assert {:ok, %{engine: engine, keys: keys}} =
          BaselineRanks.verify_selected(&Transaction.query/2, person, entries)
        record = Map.fetch!(engine.messages, key)
        bumped = Map.put(record, "full_bounced_at_ms", at)
        position = engine.reply_group_history[key].scores |> Map.keys() |> Enum.fetch!(0)
        assert is_number(ReplyPriority.project(engine, key, position, record)["score"])

        assert {:ok, %{"entries" => public}} = EntryViews.page(person, item, nil, {:ok, 20})
        entry = Enum.find(public, &(&1["position"] == position))
        assert [{entry_family, address, _}, _] = EntryViews.facts(person, item, [entry])

        after_bounce = Engine.put_message(engine, key, bumped)
        {items, replies} = Placement.ranking_projection(after_bounce, person)
        retained = Placement.place("jev-set", items, entries, nil)
        {scored, [{^person, ^position}]} = Engine.retain_reply_scores(after_bounce, person, retained)
        view = %{algorithm: "jev-set", basis: "selected"}
        {shown, ^retained} = Placement.client_view(scored, person, view, retained, replies)
        ranks = Resources.ranks(scored, person, shown, keys)
        priority = ReplyPriority.project(scored, key, position, bumped)
        expected_history = scored.reply_group_history[key]

        assert {:ok, %{rows: [[id, attrs]]}} = Transaction.query("""
          SELECT id,attributes FROM harklight.messages
          WHERE person_id=$1 AND sender_id=$2 AND message_id=$3 AND kind='ordinary'
          """, [person, sender, external])
        assert {:ok, attrs} = Attributes.decode(attrs)
        assert {:ok, _} = Transaction.query("UPDATE harklight.messages SET attributes=$2 WHERE id=$1",
          [id, Attributes.encode(Map.put(attrs, "full_bounced_at_ms", at))])
        assert :ok = BaselineRanks.remove(%{key: key, epoch: 0}, at)

        assert {:ok, %{entries: ^retained, revision: 2}} = SelectedRankView.read(person)
        assert {:ok, %{ranks: actual}} =
          BaselineRanks.verify_selected(&Transaction.query/2, person, retained)
        assert JSON.encode!(actual) == JSON.encode!(ranks)
        assert {:ok, %{rows: [[history]]}} = Transaction.query("""
          SELECT body FROM harklight.compatibility_facts
          WHERE family='reply_group_history' AND address=$1
          """, [Attributes.key({:row, :reply_group_history, key})])
        assert {:ok, ^expected_history} = Attributes.decode(history)

        resource = ChangeLog.entry_resource(position)
        assert {:ok, changes, false, _} = Streams.person_page(person, heads[person_scope], 20)
        assert %{rev: rev} = Enum.find(changes, &(&1.kind == "entry" and &1.resource_id == resource))
        assert {:ok, [%{kind: "entry", resource_id: ^resource}], false, _} =
          Streams.agent_page(agent_scope, heads[agent_scope], 20, record.session_handle, false)
        assert {:ok, %{rows: [[projected]]}} = Transaction.query("""
          SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
          """, [entry_family, address])
        assert {:ok, %{"priority" => ^priority, "rev" => ^rev}} = Attributes.decode(projected)
        {:error, :selected_bounce_fixture}
      end)
    end

    defp selected_seen_rows do
      alias AttentionServer.Repository.Postgres.Transaction

      for relation <- ~w(people messages message_recipients answers allocation_highs origin_feed_entries operation_receipts
                         compatibility_facts stream_heads stream_changes stream_resource_revisions) do
        assert {:ok, %{rows: [[rows]]}} = Transaction.query(
          "SELECT jsonb_agg(to_jsonb(fact) ORDER BY to_jsonb(fact)) FROM harklight." <> relation <> " AS fact", [])
        rows
      end
    end

    defp selected_seen_oracle(source, {person, sender, external} = key, operation, entries, label, answer \\ :seen) do
      alias AttentionServer.{ChangeLog, Engine, Message, Placement, Store}
      alias AttentionServer.ClientAPI.{AgentResources, BulkSeen, Resources, Writes}

      copy = Path.join(Path.dirname(source), "selected-seen-#{label}.sqlite3")
      File.cp!(source, copy)
      File.cp_r!(source <> ".uploads", copy <> ".uploads")
      assert {:ok, store} = Store.open_relay(copy)

      try do
        assert {:ok, store} = Store.enable_change_log(store)
        record = store.engine.messages[key]
        assert :eligible = BulkSeen.eligible(record, 1)
        assert :answer = BulkSeen.operation(record)
        assert {:ok, keys} = ChangeLog.rank_keys(store, person)
        assert {:ok, before, false} = ChangeLog.rank_page(store, person, nil, 10)

        item = Resources.item_id(record)
        sibling = Resources.item_id(store.engine.messages[{person, sender, "sibling"}])
        outside = Resources.item_id(store.engine.messages[{person, sender, "outside"}])
        assert Enum.map(before, &elem(&1, 0)) == [item, sibling, outside]
        assert {:ok, head} = ChangeLog.head(store, person)
        view = %{algorithm: "jev-set", basis: "selected"}
        {_, before_replies} = Placement.ranking_projection(store.engine, person)
        {shown, ^entries} = Placement.client_view(store.engine, person, view, entries, before_replies)
        ranks = Resources.ranks(store.engine, person, shown, keys)
        assert {:ok, ^head, _} = ChangeLog.put_ranks(store, person, ranks, nil, {:jev_selected, entries})
        assert {:ok, ^keys} = ChangeLog.rank_keys(store, person)
        assert {:ok, ^before, false} = ChangeLog.rank_page(store, person, nil, 10)

        {command, value} =
          case answer do
            mode when mode in [:no_comment, :no_comment_due_default] ->
              revision = if mode == :no_comment_due_default, do: 2, else: 1
              {%{"type" => "answer_no_comment", "request_id" => external, "request_revision" => revision}, nil}

            :seen ->
              %{"actions" => [%{"value" => value}]} = Message.seen_descriptor()
              {%{"type" => "answer", "sender_id" => sender, "message_id" => external,
                "request_revision" => 1, "answer" => value, "answer_path" => "choice", "op_id" => operation}, value}

            {mode, text} when mode in [:comment, :due_default] ->
              {%{"type" => "answer", "sender_id" => sender, "message_id" => external,
                "request_revision" => 1, "answer" => text, "answer_path" => "comment", "op_id" => operation}, text}
          end

        due_default? = answer == :no_comment_due_default or match?({:due_default, _}, answer)
        at = if due_default?, do: @selected_default_at, else: record.accepted_at + 1_000
        if answer == :no_comment_due_default do
          assert {unchanged, {:error, "stale_revision", "request_revision", %{"current_revision" => 1}}} =
            Engine.request_command(store.engine, @selected_reader, command, at - 1)
          assert unchanged.messages[key].terminal == nil
        end
        {engine, response, touched} = Engine.with_touches(store.engine, fn engine ->
          Engine.request_command(engine, @selected_reader, command, at)
        end)
        if answer in [:no_comment, :no_comment_due_default] do
          assert {:error, :stale_request} =
            Writes.recipient_answer_frame(record, operation, sender, external, 2, :no_comment)
          assert {:ok, %{"type" => "answer_no_comment"} = planned} =
            Writes.recipient_answer_frame(record, operation, sender, external, 1, :no_comment)
          assert {^engine, ^response, ^touched} = Engine.with_touches(store.engine, fn engine ->
            Engine.request_command(engine, @selected_reader, planned, at)
          end)
        end
        assert {:ok, answered} = Store.commit(store, {engine, touched},
          %{person: person, actor: @selected_reader, action: "fixture_seen"})
        assert answered.version > store.version
        terminal = answered.engine.messages[key].terminal
        refused_terminal =
          case answer do
            _ when due_default? ->
              assert {:error, "closed", nil, snapshot} = response
              assert %{state: "answered", by: "default", actor_kind: :server, op_id: nil} = terminal
              refute Map.has_key?(answered.engine.receipts, {person, @selected_reader, operation})
              snapshot

            :no_comment ->
              assert {:ok, %{"seq" => seq, "terminal_kind" => "no_comment"}} = response
              assert %{seq: ^seq, kind: "no_comment", answer_present: false, op_id: nil} = terminal
              assert {^engine, {:ok, %{"seq" => ^seq, "duplicate" => true}}} =
                Engine.request_command(engine, @selected_reader, command, at)
              assert {^engine, {:error, "closed", nil, snapshot}} =
                Engine.request_command(engine, "synthetic-selected-device", command, at)
              fresh_key = "27e08c9a-53ae-4be3-b207-f5c150f2b38d"
              assert {:ok, %{"type" => "answer", "answer" => nil} = settled_command} =
                Writes.recipient_answer_frame(engine.messages[key], fresh_key, sender, external, 2, :no_comment)
              assert {^engine, {:error, "closed", nil, ^snapshot}} =
                Engine.request_command(engine, @selected_reader, settled_command, at)
              snapshot

            _ ->
              assert {:ok, _} = response
              assert %{state: "answered", answer: ^value} = terminal
              nil
          end

        {items, replies} = Placement.ranking_projection(answered.engine, person)
        retained = Placement.place("jev-set", items, entries, nil)
        view = %{algorithm: "jev-set", basis: "selected"}
        {shown, ^retained} = Placement.client_view(answered.engine, person, view, retained, replies)
        ranks = Resources.ranks(answered.engine, person, shown, keys)
        assert {:ok, _, _} = ChangeLog.put_ranks(answered, person, ranks, nil, {:jev_selected, retained})
        # Mirror the Relay's retry-marker cleanup after a successful rank write.
        answered = update_in(answered.change_log_touched, &MapSet.delete(&1, person))
        assert {:ok, after_page, false} = ChangeLog.rank_page(answered, person, nil, 10)
        order = Enum.map(after_page, &elem(&1, 0))
        assert order == if(label == "original", do: [outside, sibling, item], else: [sibling, outside, item])
        assert ranks[item]["section"] == "resolved"

        result = %{item: item, terminal: terminal, retained: retained, ranks: ranks, order: order,
          before: {head, before, keys}, counts: Resources.counts(answered.engine, person),
          refused_terminal: refused_terminal}

        case answer do
          :seen -> result

          _ ->
            assert {:ok, %{"terminal" => terminal}} =
              AgentResources.message(%{store: answered}, {person, record.origin}, key)
            %{high: position, entries: feed} = answered.engine.origin_feeds[{person, record.origin}]
            Map.merge(result, %{agent_terminal: terminal, origin_entry: {position, Map.fetch!(feed, position)}})
        end
      after
        Store.close(store)
      end
    end

    defp install_source_seen_failure(relay, event) do
      address = {:row, :shared_seen, event} |> AttentionServer.Store.RecordCodec.encode_key() |> Base.encode16()
      :sys.replace_state(relay, fn state ->
        assert :ok = Exqlite.Sqlite3.execute(state.store.db, """
          CREATE TRIGGER fixture_seen_failure BEFORE INSERT ON relay_records
          WHEN NEW.key = X'#{address}'
          BEGIN SELECT RAISE(ABORT, 'fixture refused Seen'); END;
          """)
        state
      end)
    end

    defp remove_source_seen_failure(relay) do
      :sys.replace_state(relay, fn state ->
        assert :ok = Exqlite.Sqlite3.execute(state.store.db, "DROP TRIGGER fixture_seen_failure")
        state
      end)
    end

    defp install_target_seen_failure(id) do
      alias AttentionServer.Repository.Postgres.Transaction
      assert Regex.match?(~r/\Ashared_[A-Za-z0-9_-]+\z/, id)
      assert {:ok, _} = Transaction.query("""
        CREATE FUNCTION harklight.fixture_seen_failure() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          RAISE EXCEPTION 'fixture refused Seen';
        END;
        $$
        """, [])
      assert {:ok, _} = Transaction.query("""
        CREATE TRIGGER fixture_seen_failure BEFORE UPDATE ON harklight.message_recipients
        FOR EACH ROW WHEN (NEW.message_id = '#{id}' AND NEW.seen_revision IS DISTINCT FROM OLD.seen_revision)
        EXECUTE FUNCTION harklight.fixture_seen_failure()
        """, [])
      :ok
    end

    defp verify_mixed_seen_state(relay, %{shared: shared, recipient: person} = fixture, retried?) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.ClientAPI.Resources
      alias AttentionServer.Repository.Postgres.{Attributes, InboxCounts, Transaction}
      store = :sys.get_state(relay).store
      source = store.engine

      for {entry, i} <- Enum.with_index(shared) do
        revision = if i == 0 or retried?, do: 1
        assert source.shared_recipients[{entry.id, person}].seen_revision == revision
        assert {:ok, %{rows: [[^revision]]}} = Transaction.query(
          "SELECT seen_revision FROM harklight.message_recipients WHERE message_id=$1 AND person_id=$2",
          [entry.id, person])
        assert {:ok, %{rows: rows}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family='shared_seen' AND address=$1",
          [Attributes.key({:row, :shared_seen, entry.event})])
        if revision do
          assert [[body]] = rows
          assert {:ok, actual} = Attributes.decode(body)
          expected = Map.fetch!(source.shared_seen, entry.event)
          assert Map.delete(actual, :at_ms) == Map.delete(expected, :at_ms)
        else
          assert rows == []
          refute Map.has_key?(source.shared_seen, entry.event)
        end
      end

      {person, sender, id} = fixture.ordinary_key
      terminal = source.messages[fixture.ordinary_key].terminal
      assert terminal.state == "answered"
      assert terminal.answer == %{"acknowledgment" => "seen"}
      assert {:ok, %{rows: [[body]]}} = Transaction.query("""
        SELECT terminal FROM harklight.messages
        WHERE person_id=$1 AND sender_id=$2 AND message_id=$3 AND kind='ordinary'
        """, [person, sender, id])
      assert {:ok, actual} = Attributes.decode(body)
      assert Map.drop(actual, [:at, :op_id]) == Map.drop(terminal, [:at, :op_id])

      item = fixture.ordinary_item
      assert {:ok, rank} = ChangeLog.rank(store, person, item)
      assert {:ok, %{rows: [[body]]}} = Transaction.query(
        "SELECT body FROM harklight.compatibility_facts WHERE family='client_ranks' AND address=$1",
        [Attributes.key({person, item})])
      assert {:ok, [^person, ^item, _, json]} = Attributes.decode(body)
      assert {:ok, ^rank} = JSON.decode_line(json <> "\n")

      counts = Resources.counts(source, person)
      assert {:ok, ^counts} = Transaction.snapshot(fn -> InboxCounts.read(person) end)
      origin = fixture.device
      %{high: high, entries: entries} = source.origin_feeds[{person, origin}]
      entry = Map.fetch!(entries, high)
      assert {:ok, %{rows: [[body]]}} = Transaction.query("""
        SELECT body FROM harklight.origin_feed_entries
        WHERE person_id=$1 AND origin_key=$2 AND position=$3
        """, [person, origin, high])
      assert {:ok, ^entry} = Attributes.decode(body)
    end

    defp verify_optional_extensions(bundle, receipt, history, selected, fallback_person) do
      alias AttentionServer.Migration.{Bundle, Connection, ImportEntryViews, ImportInboxCounts, ImportInboxRanks, ImportReceipt, ImportSession, ValidationReport}
      alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, InboxCounts, InboxRanks}

      person = hd(history["people"])
      assert {:ok, identity} = ImportReceipt.open(receipt, bundle)
      assert {:ok, options} = Connection.options(System.get_env())
      staging = ImportPipeline.material_root(receipt)

      # Match the production validation budget when testing a full report
      # against transactional corruption and legacy-absence fixtures.
      validation_timeout = 300_000

      Connection.with_options(options, fn db ->
        verify_selected_rank_fact(db, identity, bundle, selected)
        verify_retained_fallback_fact(db, identity, bundle, fallback_person)
        assert {:ok, %{"report" => report, "sha256" => digest}} =
                 ValidationReport.run(db, identity, bundle, staging)

        assert {:error, :synthetic_legacy} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: facts}} = ImportSession.query(tx,
            "DELETE FROM harklight.compatibility_facts WHERE family=ANY($1::text[])",
            [EntryViews.families() ++ [EntryViews.feed_family(), InboxCounts.family() | ImportInboxRanks.fact_families()]])
          assert facts > 0
          assert {:ok, %{num_rows: 9}} = ImportSession.query(tx,
            "DELETE FROM harklight.import_checkpoints WHERE family=ANY($1::text[])",
            [[ImportEntryViews.checkpoint_family(), ImportEntryViews.feed_checkpoint_family(), ImportInboxCounts.checkpoint_family() |
              ImportInboxRanks.checkpoint_families()]])
          assert {:ok, %{"report" => ^report, "sha256" => ^digest}} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          verify_empty_rank_extension(tx, identity, Path.dirname(bundle))
          Postgrex.rollback(tx, :synthetic_legacy)
        end, timeout: validation_timeout)

        assert {:error, :synthetic_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: count}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body='{}'::jsonb WHERE family=$1",
            [InboxRanks.order_family()])
          assert count > 0
          assert {:error, :inbox_rank_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_corruption)
        end, timeout: validation_timeout)

        assert {:error, :synthetic_checkpoint_loss} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
            "DELETE FROM harklight.import_checkpoints WHERE import_id=$1 AND family=$2",
            [identity.id, "ordinary-inbox/client_ranks/v1"])
          assert {:error, :inbox_rank_coverage_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_checkpoint_loss)
        end, timeout: validation_timeout)

        assert {:error, :synthetic_basis_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: count}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body='{}'::jsonb WHERE family=$1",
            [InboxRanks.basis_family()])
          assert count > 0
          assert {:error, :inbox_rank_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_basis_corruption)
        end, timeout: validation_timeout)

        assert {:error, :synthetic_basis_checkpoint_loss} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
            "DELETE FROM harklight.import_checkpoints WHERE import_id=$1 AND family=$2",
            [identity.id, "ordinary-inbox/client_rank_basis/v1"])
          assert {:error, :inbox_rank_coverage_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_basis_checkpoint_loss)
        end, timeout: validation_timeout)

        assert {:error, :synthetic_count_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2",
            [InboxCounts.family(), Attributes.key(person), Attributes.encode(999)])
          assert {:error, :inbox_count_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_count_corruption)
        end, timeout: validation_timeout)

        assert {:ok, manifest, _} = Bundle.verify(bundle)
        assert {:error, :synthetic_entry_corruption} = Postgrex.transaction(db, fn tx ->
          item = history["item_id"]
          entry_id = history["file_report_entry_id"]
          path = "/v2/items/#{item}/entries"
          source = Enum.find(history["observations"], &(&1["path"] == path))
          entry = Enum.find(source["body"]["entries"], &(&1["entry_id"] == entry_id))
          [{family, address, _}, _] = EntryViews.facts(person, item, [entry])

          assert {:ok, %{rows: [[body]]}} = ImportSession.query(tx,
            "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
            [family, address])
          assert {:ok, %{"delivery" => %{"file_uses" => [_]}} = stored} = Attributes.decode(body)
          stale = update_in(stored["delivery"], &Map.delete(&1, "file_uses"))
          assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2",
            [family, address, Attributes.encode(stale)])
          assert {:error, :entry_view_fact_mismatch} =
                   ImportEntryViews.verify(tx, identity, bundle, manifest)
          Postgrex.rollback(tx, :synthetic_entry_corruption)
        end)

        assert {:error, :synthetic_feed_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: count}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body='{}'::jsonb WHERE family=$1",
            [EntryViews.feed_family()])
          assert count > 0
          assert {:error, :entry_view_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_feed_corruption)
        end, timeout: validation_timeout)

        digest
      end)
    end

    defp verify_retained_fallback_fact(db, identity, bundle, person) do
      alias AttentionServer.Migration.{Bundle, ImportInboxRanks, ImportSession}
      alias AttentionServer.Repository.Postgres.{Attributes, InboxRanks}

      family = InboxRanks.retained_fallback_family()
      address = Attributes.key(person)
      source = identity.source
      assert {:ok, manifest, _} = Bundle.verify(bundle)
      assert {:ok, %{rows: [[body]]}} = ImportSession.query(db,
        "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
        [family, address])
      assert {:ok, [^source, generation, "jev_fallback"]} = Attributes.decode(body)
      assert generation < manifest.source.anchor.generation

      assert {:error, :retained_fallback_fixture} = Postgrex.transaction(db, fn tx ->
        assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
          "DELETE FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
          [family, address])
        assert {:error, :inbox_rank_fact_mismatch} =
          ImportInboxRanks.verify(tx, identity, bundle, manifest)
        assert {:ok, %{num_rows: 1}} = ImportSession.query(tx, """
          DELETE FROM harklight.import_checkpoints
          WHERE import_id=$1 AND family='ordinary-inbox/client_rank_basis_fallback/v1'
          """, [identity.id])
        assert :ok = ImportInboxRanks.verify(tx, identity, bundle, manifest)
        Postgrex.rollback(tx, :retained_fallback_fixture)
      end, timeout: 300_000)
    end

    defp verify_selected_rank_fact(db, identity, bundle, %{generation: generation, head: head, entries: entries}) do
      alias AttentionServer.Migration.{Bundle, ImportInboxRanks, ImportSession}
      alias AttentionServer.Repository.Postgres.{Attributes, BaselineRanks, SelectedRankView}

      family = SelectedRankView.scoped_family()
      address = Attributes.key(@selected_person)
      source = identity.source
      assert {:ok, %{rows: rows}} = ImportSession.query(db,
        "SELECT address,body FROM harklight.compatibility_facts WHERE family=$1", [family])
      assert [[^address, body]] = rows
      assert {:ok, [^source, ^generation, payload]} = Attributes.decode(body)
      assert {:ok, ^head, _connection, ^entries} = SelectedRankView.decode_scoped_source(payload)
      assert {:ok, manifest, _} = Bundle.verify(bundle)
      assert generation < manifest.source.anchor.generation
      assert :ok = ImportInboxRanks.verify(db, identity, bundle, manifest)
      query = &ImportSession.query(db, &1, &2)
      assert {:error, :rank_projection_unavailable} =
               BaselineRanks.verify_selected(query, @selected_person, Enum.reverse(entries))

      assert {:error, :selected_projection_rollback} = Postgrex.transaction(db, fn tx ->
        assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
          "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2",
          [family, address, Attributes.encode([source, generation, :invalid])])
        assert {:error, :inbox_rank_fact_mismatch} =
                 ImportInboxRanks.verify(tx, identity, bundle, manifest)
        Postgrex.rollback(tx, :selected_projection_rollback)
      end)
    end

    defp verify_selected_freshness(bundle, receipt, digest, source, %{entries: entries} = selected) do
      alias AttentionServer.Migration.{Connection, ImportReceipt, ValidationReport}

      [anchor, outside, sibling | replies] = entries
      assert Enum.map([anchor, outside, sibling], & &1["message_id"]) == ~w(root outside sibling)
      replacement = [anchor, sibling, outside | replies]

      assert {:ok, identity} = ImportReceipt.open(receipt, bundle)
      assert {:ok, options} = Connection.options(System.get_env())
      staging = ImportPipeline.material_root(receipt)

      Connection.with_options(options, fn db ->
        assert {:ok, %{"sha256" => ^digest} = report} =
                 ValidationReport.run(db, identity, bundle, staging)
        original = selected_import_evidence(db, identity)
        verify_imported_selected_seen(source, selected, replacement)
        assert selected_import_evidence(db, identity) == original
        assert {:ok, ^report} = ValidationReport.run(db, identity, bundle, staging)
        :ok
      end)
    end

    defp selected_import_evidence(db, identity) do
      alias AttentionServer.Migration.ImportSession
      alias AttentionServer.Repository.Postgres.{Attributes, SelectedRankView}

      assert {:ok, %{rows: [[body, ordinal, checksum]]}} = ImportSession.query(db, """
        SELECT fact.body, checkpoint.last_ordinal, checkpoint.cumulative_sha256
        FROM harklight.compatibility_facts AS fact
        JOIN harklight.import_checkpoints AS checkpoint ON checkpoint.import_id=$3
         AND checkpoint.family='ordinary-inbox/client_selected_ranks_scoped/v1'
        WHERE fact.family=$1 AND fact.address=$2
        """, [SelectedRankView.scoped_family(), Attributes.key(@selected_person), identity.id])
      assert ordinal > 0
      {body, ordinal, checksum}
    end

    defp with_selected_fixture_lock(operation) do
      alias AttentionServer.Repository.Postgres.Transaction

      scope = {@selected_person, ""}
      Transaction.run([scope], fn heads -> operation.(Map.fetch!(heads, scope)) end)
    end

    defp verify_empty_rank_extension(tx, identity, root) do
      alias AttentionServer.Migration.{Frames, ImportInboxRanks, ImportSession}
      alias AttentionServer.Repository.Postgres.InboxRanks

      person = "rank-fixture-empty"
      {:ok, ranks} = Frames.write(Path.join(root, "empty-ranks.frames"), [])
      {:ok, state} = Frames.write(Path.join(root, "empty-rank-state.frames"), [[person]])
      manifest = %{data: %{tables: %{
        "client_ranks" => %{file: "empty-ranks.frames", summary: ranks},
        "client_rank_state" => %{file: "empty-rank-state.frames", summary: state}
      }}}
      initial = %{ordinal: 0, digest: :crypto.hash(:sha256, <<>>)}
      checkpoint = ImportSession.advance(initial, [[person]])

      assert {:ok, _} = ImportSession.query(tx, """
        INSERT INTO harklight.import_checkpoints (import_id,family,last_ordinal,cumulative_sha256)
        VALUES ($1,'ordinary-inbox/client_rank_state/v1',$2,$3)
        """, [identity.id, checkpoint.ordinal, checkpoint.digest])
      assert {:error, :inbox_rank_fact_mismatch} = ImportInboxRanks.verify(tx, identity, root, manifest)

      assert {:ok, {family, address, body}} = InboxRanks.ready_fact([person])
      assert {:ok, _} = ImportSession.query(tx, """
        INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)
        """, [family, address, body])
      assert :ok = ImportInboxRanks.verify(tx, identity, root, manifest)

      assert {:ok, %{num_rows: 1}} = ImportSession.query(tx, """
        DELETE FROM harklight.import_checkpoints
        WHERE import_id=$1 AND family='ordinary-inbox/client_rank_state/v1'
        """, [identity.id])
      assert {:error, :inbox_rank_coverage_mismatch} =
               ImportInboxRanks.verify(tx, identity, root, manifest)
    end

    defp source_browser_dismissal(relay, fixture) do
      alias AttentionServer.{DashboardBackend, DashboardBrowserSession, DeviceIdentity}
      assert {:ok, person} = Relay.operator_bootstrap(relay, fixture.ders.dismiss_browser)
      assert {:ok, key} = DeviceIdentity.from_certificate(fixture.ders.dismiss_browser)
      assert :ok = Relay.setup_device(relay, person, "synthetic-browser-progress-origin")
      assert :ok = Relay.setup_sender(relay, "synthetic-browser-progress-origin", "app:compatibility")
      assert {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)
      try do
        assert {:ok, credential} = Relay.owner_browser_sign_in_create(relay, person, key)
        assert {:ok, cookie, nil} = DashboardBrowserSession.redeem(sessions, credential["sign_in_token"])
        backend = {DashboardBackend, %DashboardBackend{relay: relay, sessions: sessions}}
        origin = "https://dismissal.example.test"
        opts = Router.init(relay: relay, auth: {:browser, backend, origin})
        assert {:ok, principal} = AttentionServer.ClientAPI.Auth.web(
          Plug.Test.conn(:get, "/v2/me") |> Plug.Test.put_req_cookie("__Host-harklight", cookie), backend, relay)
        text = :binary.copy("large progress body ", 110_000) <> "💡\"\\\n"
        assert byte_size(text) > AttentionServer.LargeData.inline_limit()
        cases = for {changed?, suffix} <- [{false, "1"}, {true, "2"}] do
          message = %{"sender_id" => "app:compatibility", "message_id" => "large-progress-" <> suffix,
            "title" => "Browser Progress", "body" => text, "created_at" => 10,
            "message_type" => "fyi", "progress" => %{"percent" => 10},
            "answer_ui" => AttentionServer.Message.seen_descriptor()}
          frame = %{"v" => 1, "type" => "forward",
            "op_id" => "00000000-0000-4000-8000-00000000090" <> suffix,
            "session_handle" => "10000000-0000-4000-8000-000000000901", "message" => message}
          assert {:ok, line} = Relay.request_line(relay, "synthetic-browser-progress-origin", JSON.encode!(frame) <> "\n")
          assert {:ok, %{"type" => "ok", "seq" => seq}} = JSON.decode_line(line)
          path = "/v2/items/i#{seq}/dismiss"
          response = browser_dismiss_request(path, cookie, origin, suffix) |> Router.call(opts)
          assert %{status: 200, body: %{"item" => %{"progress_dismissed" => true,
            "message" => %{"body" => ^text}}}} = group_view(response)
          updated = if changed?, do: %{message | "progress" => %{"percent" => 20}},
            else: %{message | "title" => "Cosmetic large Progress"}
          revision = %{"v" => 1, "type" => "conversation_revise",
            "op_id" => "00000000-0000-4000-8000-00000000091" <> suffix,
            "sender_id" => message["sender_id"], "message_id" => message["message_id"],
            "base_revision" => 1, "message" => updated}
          assert {:ok, reply} = Relay.request_line(relay, "synthetic-browser-progress-origin", JSON.encode!(revision) <> "\n")
          assert {:ok, %{"type" => "ok"}} = JSON.decode_line(reply)
          {path, suffix, changed?}
        end
        cases = for {path, suffix, changed?} <- cases do
          response = browser_dismiss_request(path, cookie, origin, suffix) |> Router.call(opts)
          assert %{status: 200, body: %{"item" => %{"request_revision" => 2}}} = expected = group_view(response)
          assert (expected.body["item"]["progress_dismissed"] == true) == (not changed?)
          %{path: path, key: suffix, expected: expected, changed?: changed?}
        end
        me = Plug.Test.conn(:get, "/v2/me") |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
          |> Router.call(opts) |> group_view()
        %{cases: cases, cookie: cookie, origin: origin, person: person, key: key, principal: principal, me: me}
      after
        GenServer.stop(sessions)
      end
    end

    defp browser_dismiss_request(path, cookie, origin, suffix, revision \\ 1) do
      conn = Plug.Test.conn(:post, path, JSON.encode!(%{"request_revision" => revision}))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("idempotency-key", "744e413a-5bbb-4b98-8848-9e218d4d712" <> suffix)
      conn = if cookie, do: Plug.Test.put_req_cookie(conn, "__Host-harklight", cookie), else: conn
      if origin, do: Plug.Conn.put_req_header(conn, "origin", origin), else: conn
    end

    defp stage_browser_dismissal_session(%{origin: origin, person: person, key: key, principal: principal}) do
      alias AttentionServer.Repository.Postgres.{Identities, Transaction}
      # This FORMAT32 fixture predates durable browser sessions. Keep its real
      # cookie and owner revision for the authority comparison; stage only that
      # session after import. This is not a durable-session import assertion.
      assert {:ok, %{num_rows: 1}} = Transaction.query("""
        INSERT INTO harklight.auth_sessions
          (token_hash,person_id,principal_key,kind,principal_revision)
        SELECT $1,person_id,key,'browser',revision FROM harklight.principals
        WHERE person_id=$2 AND key=$3 AND revision=$4 AND kind='owner'
        """, [principal.session_id, person, key, principal.owner_revision])
      Router.init(relay: nil, repository: :postgres, auth: {:browser, Identities, origin},
        deployment_mode: :self_hosted, shared_messages: true, groups: true)
    end

    defp dismissal_replay(path, cookie, origin, key, opts) do
      response = browser_dismiss_request(path, cookie, origin, key) |> Router.call(opts)
      assert response.status == 200
      assert Plug.Conn.get_resp_header(response, "idempotent-replayed") == ["true"]
      group_view(response)
    end

    defp dismissal_placement(%{body: body}),
      do: {body["rev"], body["item"]["rev"], get_in(body, ["item", "rank", "group"])}

    defp verify_browser_dismissal(%{cases: cases, cookie: cookie, origin: origin,
                                  person: person, key: key, me: expected_me}, opts) do
      alias AttentionServer.Repository.Postgres.{Identities, Transaction}
      for %{path: path, key: suffix, expected: expected, changed?: changed?} <- cases do
        # Verify the authorized, imported current Item before receipt rendering.
        # Keep these stages explicit so a failed read names its boundary rather
        # than dumping the multi-megabyte expected HTTP body.
        item_id = path |> String.split("/") |> Enum.at(3)
        assert {:ok, projected} = Transaction.snapshot(fn ->
          assert {:ok, viewer} = AttentionServer.ClientAPI.Auth.web(
            browser_dismiss_request(path, cookie, origin, suffix), Identities, :postgres)
          assert {:ok, facts} = AttentionServer.Repository.Postgres.ItemSummaryFacts.read(person, item_id)
          assert is_map(facts.chat)
          assert is_map(facts.availability)
          assert {:ok, _, _, _} = AttentionServer.Repository.Postgres.Items.current_recipient(
            person, item_id, facts.request_revision)
          AttentionServer.Repository.RecipientItems.item(:postgres, viewer, item_id)
        end)
        assert projected["item"]["request_revision"] == 2
        encoded_size = projected |> JSON.encode_stream() |> Enum.reduce(0, &(byte_size(&1) + &2))
        assert encoded_size > AttentionServer.LargeData.inline_limit()
        replay = dismissal_replay(path, cookie, origin, suffix, opts)
        assert dismissal_placement(replay) == dismissal_placement(expected)
        assert replay == expected
        assert %{status: 403} = browser_dismiss_request(path, cookie, nil, "9") |> Router.call(opts)
        assert %{status: 403} = browser_dismiss_request(path, cookie, "https://wrong.example.test", "9") |> Router.call(opts)
        assert %{status: 401} = browser_dismiss_request(path, nil, origin, "9") |> Router.call(opts)
        assert {:error, :synthetic_drift} = Transaction.run([], fn _ ->
          assert {:ok, %{num_rows: 1}} = Transaction.query(
            "UPDATE harklight.principals SET revision=revision+1 WHERE person_id=$1 AND key=$2", [person, key])
          assert %{status: 401} = browser_dismiss_request(path, cookie, origin, "9") |> Router.call(opts)
          {:error, :synthetic_drift}
        end)
        assert dismissal_replay(path, cookie, origin, suffix, opts) == expected
        fresh_key = if changed?, do: "4", else: "3"
        fresh = browser_dismiss_request(path, cookie, origin, fresh_key, 2) |> Router.call(opts) |> group_view()
        assert fresh.status == 200
        if changed? do
          assert fresh.body["rev"] == expected.body["rev"] + 1
          assert fresh.body["item"]["progress_dismissed"] == true
          assert Map.drop(fresh.body["item"], ["rev", "progress_dismissed"]) ==
            Map.drop(expected.body["item"], ["rev", "progress_dismissed"])
        else
          assert fresh == expected
        end
        assert browser_dismiss_request(path, cookie, origin, fresh_key, 2) |> Router.call(opts) |> group_view() == fresh
      end
      me = Plug.Test.conn(:get, "/v2/me") |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
        |> Router.call(opts) |> group_view()
      assert me.body["features"]["feedback"] == false
      assert me.body["features"]["intent"] == false
      expected_body = expected_me.body
        |> put_in(["features", "feedback"], false)
        |> put_in(["features", "intent"], false)
      assert me == %{expected_me | body: expected_body,
        etag: [AttentionServer.ClientAPI.Reads.etag(expected_body)]}
    end

    defp source_shared_dismissal(relay, fixture) do
      people = for role <- [:dismiss, :dismiss_peer], into: %{} do
        assert {:ok, person} = Relay.hosted_account_create(relay, "synthetic-" <> Atom.to_string(role))
        assert {:ok, key} = Relay.setup_device_certificate(relay, person, fixture.ders[role])
        assert :ok = Relay.setup_sender(relay, key, "app:compatibility")
        {role, person}
      end
      assert :ok = Relay.replace_hosted_organization(relay, "synthetic-dismiss-org", Map.values(people))
      opts = Router.init(relay: relay, auth: :device, shared_messages: true, groups: true)
      message = %{"title" => "Shared progress", "created_at" => 10, "message_type" => "fyi",
        "progress" => %{"percent" => 10}, "answer_ui" => AttentionServer.Message.seen_descriptor()}
      cases = for {changed?, send_key, dismiss_key, update_key} <-
          [{false, "a", "b", "e"}, {true, "c", "d", "f"}] do
        send = %{"sender" => "app:compatibility", "message" => message,
          "recipients" => %{"kind" => "people", "people" => [people.dismiss_peer]}}
        assert %{status: 200, body: %{"message" => %{"item_id" => id}}} = fixture
          |> device_write(:dismiss, "/v2/agent/messages", send, send_key)
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
          |> Router.call(opts) |> group_view()
        recipient = :sys.get_state(relay).store.engine.shared_recipients[{id, people.dismiss_peer}]
        path = "/v2/items/" <> recipient.item_id <> "/dismiss"
        assert %{status: 200, body: %{"item" => %{"progress_dismissed" => true}}} = fixture
          |> device_write(:dismiss_peer, path, %{"request_revision" => 1}, dismiss_key)
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
          |> Router.call(opts) |> group_view()
        updated = if changed?, do: %{message | "progress" => %{"percent" => 20}},
          else: %{message | "title" => "Cosmetic title change"}
        assert %{status: 200} = fixture
          |> device_write(:dismiss, "/v2/agent/messages/" <> id, %{"message" => updated}, update_key, :put)
          |> Plug.Conn.put_req_header("if-match", "1")
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
          |> Router.call(opts)
        {path, dismiss_key, changed?}
      end
      for {path, dismiss_key, changed?} <- cases do
        # A stored dismissal receipt renders the current revision. Only a
        # change to Progress itself clears the recipient's dismissed state.
        assert %{status: 200, body: expected} = fixture
          |> device_write(:dismiss_peer, path, %{"request_revision" => 1}, dismiss_key)
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages")
          |> Router.call(opts) |> group_view()
        assert expected["item"]["request_revision"] == 2
        assert (expected["item"]["progress_dismissed"] == true) == (not changed?)
        %{path: path, expected: expected, key: dismiss_key, changed?: changed?}
      end
    end

    defp verify_shared_dismissal(fixture, opts, cases) do
      for %{path: path, expected: expected, key: key, changed?: changed?} <- cases do
        request = fn role, suffix, body, features ->
          conn = device_write(fixture, role, path, body, suffix)
          conn = if features, do: Plug.Conn.put_req_header(conn, "harklight-features", features), else: conn
          Router.call(conn, opts)
        end
        replay = request.(:dismiss_peer, key, %{"request_revision" => 1}, "shared_messages")
        assert %{status: 200, body: ^expected} = group_view(replay)
        assert Plug.Conn.get_resp_header(replay, "idempotent-replayed") == ["true"]
        next_key = if changed?, do: "6", else: "5"
        assert %{status: 401} = Plug.Test.conn(:post, path, "not JSON") |> Router.call(opts)
        alias AttentionServer.Repository.Postgres.{Attributes, Transaction}
        assert {:ok, principal} = AttentionServer.ClientAPI.Auth.device(
          device_conn(fixture, :dismiss_peer, path), {:postgres, :self_hosted})
        person = principal.person
        item = path |> String.split("/") |> Enum.at(3)
        assert {:ok, %{rows: [[original_attrs]]}} = Transaction.query(
          "SELECT attributes FROM harklight.message_recipients WHERE person_id=$1 AND item_id=$2", [person, item])
        assert {:ok, attrs} = Attributes.decode(original_attrs)
        assert {:ok, %{rows: [[delivery]]}} = Transaction.query(
          "SELECT delivery_state FROM harklight.people WHERE id=$1", [person])
        assert {:ok, %{rows: [[organization]]}} = Transaction.query(
          "SELECT organization_id FROM harklight.organization_members WHERE person_id=$1", [person])
        for drift <- [:paused, :frozen, :departed] do
          try do
            case drift do
              :paused ->
                assert {:ok, %{num_rows: 1}} = Transaction.query(
                  "UPDATE harklight.people SET delivery_state='STOPPED' WHERE id=$1", [person])
              :frozen ->
                assert {:ok, %{num_rows: 1}} = Transaction.query(
                  "UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND item_id=$2",
                  [person, item, Attributes.encode(Map.put(attrs, :frozen, %{revision: 2}))])
              :departed ->
                assert {:ok, %{num_rows: 1}} = Transaction.query(
                  "DELETE FROM harklight.organization_members WHERE person_id=$1", [person])
            end
            result = request.(:dismiss_peer, next_key, %{"request_revision" => 2}, "shared_messages") |> group_view()
            assert result.status == 403
            assert result.body["error"] == if(drift == :paused, do: "account_paused", else: "forbidden")
          after
            assert {:ok, _} = Transaction.query(
              "UPDATE harklight.people SET delivery_state=$2 WHERE id=$1", [person, delivery])
            assert {:ok, _} = Transaction.query(
              "UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND item_id=$2", [person, item, original_attrs])
            assert {:ok, _} = Transaction.query(
              "INSERT INTO harklight.organization_members VALUES ($1,$2) ON CONFLICT DO NOTHING", [organization, person])
          end
        end
        assert %{status: 404} = request.(:dismiss, next_key, %{"request_revision" => 2}, "shared_messages")
        assert %{status: 404} = request.(:dismiss_peer, next_key, %{"request_revision" => 2}, nil)
        assert %{body: %{"error" => "stale_request"}} = request.(:dismiss_peer, next_key,
          %{"request_revision" => 1}, "shared_messages") |> group_view()
        assert %{status: 200, body: fresh} = request.(:dismiss_peer, next_key,
          %{"request_revision" => 2}, "shared_messages") |> group_view()
        if changed? do
          assert fresh["rev"] == expected["rev"] + 1
          assert fresh["item"]["progress_dismissed"] == true
          assert Map.drop(fresh["item"], ["rev", "progress_dismissed"]) ==
            Map.drop(expected["item"], ["rev", "progress_dismissed"])
        else
          assert fresh == expected
        end
        assert %{status: 200, body: ^fresh} = request.(:dismiss_peer, next_key,
          %{"request_revision" => 2}, "shared_messages") |> group_view()
      end
    end

    defp add_dismissed_progress(fixture, opts) do
      send = %{
        "sender" => "app:compatibility",
        "message" => %{
          "title" => "Progress",
          "created_at" => 10,
          "message_type" => "fyi",
          "answer_ui" => AttentionServer.Message.seen_descriptor(),
          "progress" => %{"percent" => 10}
        }
      }

      assert %{status: 200, body: %{"message" => %{"item_id" => id}}} =
               fixture
               |> device_write(:progress, "/v2/agent/messages", send, "1")
               |> Router.call(opts)
               |> group_view()

      assert %{status: 200, body: %{"item" => %{"progress_dismissed" => true}}} =
               fixture
               |> device_write(:progress, "/v2/items/#{id}/dismiss", %{"request_revision" => 1}, "2")
               |> Router.call(opts)
               |> group_view()

      id
    end

    defp add_hidden_entry(fixture, opts) do
      message = %{"title" => "Visible before full bounce", "created_at" => 11}

      assert %{status: 200, body: %{"message" => %{"item_id" => item}}} =
               fixture
               |> device_write(:hidden, "/v2/agent/messages",
                   %{"sender" => "app:compatibility", "message" => message,
                     "session" => "20000000-0000-4000-8000-000000000004"}, "4")
               |> Router.call(opts)
               |> group_view()

      assert %{status: 200, body: %{"message" => %{"revision" => 2}}} =
               fixture
               |> device_write(:hidden, "/v2/agent/messages/#{item}",
                   %{"message" => %{message | "title" => "Retained revision"}}, "5", :put)
               |> Plug.Conn.put_req_header("if-match", "1")
               |> Router.call(opts)
               |> group_view()

      item
    end

    defp hide_retained_entry(path, item, device_key, fallback_person) do
      alias AttentionServer.{ChangeLog, Engine, Store}
      alias AttentionServer.ClientAPI.{FeedRenderer, Resources}
      alias AttentionServer.Store.RecordTable

      person = "synthetic-hidden-entry"
      assert {:ok, store} = Store.open_relay(path)
      try do
        assert {:ok, store} = Store.enable_change_log(store)
        assert {:ok, key} = Resources.item_key(store.engine, person, item)
        context = %{engine: store.engine, store: store, view: nil, compact_entries?: true}
        assert {:ok, rows, false, _} = ChangeLog.read(store, person, 0, 200)
        assert %{kind: :entry, resource_id: resource} = row = Enum.find(rows, fn row ->
          match?({:ok, %{"item_id" => ^item, "kind" => "revision"}},
            FeedRenderer.render(context, device_key, row))
        end)
        assert {:entry, seq} = ChangeLog.decode_resource(resource)
        assert is_nil(store.engine.jev_endpoint) and is_nil(store.engine.jev_model)

        # Seed the final durable visibility state while keeping the revision's
        # real conversation fact and change-log row in the stopped store.
        {engine, :ok, touched} = Engine.with_touches(store.engine, fn engine ->
          assert {:ok, engine} = Engine.set_algorithm_choice(engine, fallback_person, "jev-set")
          assert {:ok, engine} = Engine.set_jev_connection(engine, @selected_jev_endpoint, @selected_jev_model)
          record = Map.fetch!(engine.messages, key)
          record = Map.put(record, "full_bounced_at_ms", record.revision_accepted_at + 1)
          {Engine.put_message(engine, key, record), :ok}
        end)
        assert {:ok, hidden} = Store.commit(store, {engine, touched},
                 %{person: person, actor: "fixture", action: "full_bounce"})
        assert {:ok, retained, false, _} = ChangeLog.read(hidden, person, 0, 200)
        assert row in retained
        assert :skip = FeedRenderer.render(%{context | engine: hidden.engine, store: hidden}, device_key, row)
        capture_rank_basis(hidden, fallback_person, :jev_fallback)
        fallback_generation = hidden.version
        {hidden, selected} = capture_selected_ranks(hidden)
        {hidden, selected_http} = capture_selected_ranks(hidden, @selected_http_person)
        # Released FORMAT32 wrote only generation and ordered entries.
        legacy_payload = :erlang.term_to_binary({1, selected_http.entries}, [:deterministic, {:minor_version, 2}])
        assert :ok = RecordTable.run(hidden.db, "UPDATE client_selected_ranks SET entries=? WHERE person_id=?",
          [{:blob, legacy_payload}, @selected_http_person])
        {hidden, stale_selected} = capture_selected_ranks(hidden, @stale_selected_person)

        # This settings write advances a different account after both views
        # were sealed. The changed account's own selection loses its proof,
        # even though its rank rows and algorithm still match.
        {changed, :ok, touched} = Engine.with_touches(hidden.engine, fn engine ->
          {Engine.put_row(engine, :alert_choices, @stale_selected_person, "all"), :ok}
        end)
        assert {:ok, hidden} = Store.commit(hidden, {changed, touched},
          %{person: @stale_selected_person, actor: "fixture", action: "alerts_set"})
        assert hidden.version > selected_http.generation
        assert {:ok, stale_head} = ChangeLog.head(hidden, @stale_selected_person)
        assert stale_head > stale_selected.head
        assert {:error, :storage_unavailable} = ChangeLog.rank_page(hidden, @stale_selected_person, nil, 10)
        assert {:ok, []} = RecordTable.select(hidden.db,
          "SELECT item_id FROM client_ranks WHERE person_id = ?", [@stale_selected_person])
        assert ChangeLog.head(hidden, @selected_person) == {:ok, selected.head}
        assert ChangeLog.head(hidden, @selected_http_person) == {:ok, selected_http.head}

        {hidden, _unsupported} = capture_selected_ranks(hidden, @unsupported_selected_person)
        assert {:ok, _, _} =
          ChangeLog.put_ranks(hidden, @unsupported_selected_person, %{}, nil, {:jev_selected, selected.entries})
        assert hidden.version > fallback_generation
        capture_rank_basis(hidden, person, :baseline)
        capture_rank_basis(hidden, @advisory_person, :baseline)
        {{person, item, seq, row.rev}, selected}
      after
        Store.close(store)
      end
    end

    defp capture_selected_ranks(store, person \\ @selected_person) do
      alias AttentionServer.{ChangeLog, Engine, Placement, Store}
      alias AttentionServer.ClientAPI.Resources

      {items, replies} = Placement.ranking_projection(store.engine, person)
      order = %{"root" => 0, "outside" => 1, "sibling" => 2}
      entries =
        items
        |> Enum.sort_by(fn item ->
          if tuple_size(item.identity) == 3, do: 3, else: Map.fetch!(order, elem(item.identity, 1))
        end)
        |> Enum.map(&Placement.entry(Map.put(&1, :score, 0.75)))
      {engine, score_changes, touched} = Engine.with_touches(store.engine, fn engine ->
        assert {:ok, engine} = Engine.set_algorithm_choice(engine, person, "jev-set")
        Engine.retain_reply_scores(engine, person, entries)
      end)
      assert {:ok, store} = Store.commit(store, {engine, touched},
        %{person: person, actor: "fixture", action: "selected_scores"}, score_changes)

      view = %{algorithm: "jev-set", basis: "selected"}
      {shown, ^entries} = Placement.client_view(store.engine, person, view, entries, replies)
      assert {:ok, keys} = ChangeLog.rank_keys(store, person)
      ranks = Resources.ranks(store.engine, person, shown, keys)
      assert {:ok, head, _} = ChangeLog.put_ranks(store, person, ranks, nil, {:jev_selected, entries})

      {store, %{generation: store.version, head: head, entries: entries}}
    end

    defp capture_rank_basis(store, person, basis) do
      alias AttentionServer.{ChangeLog, Placement}
      alias AttentionServer.ClientAPI.Resources

      {items, replies} = Placement.ranking_projection(store.engine, person)
      view = case basis do
        :baseline -> Placement.baseline_view(items)
        :jev_fallback -> Placement.fallback_view(items)
      end
      {shown, _} = Placement.client_view(store.engine, person, view, view.entries, replies)
      assert {:ok, keys} = ChangeLog.rank_keys(store, person)
      ranks = Resources.ranks(store.engine, person, shown, keys)
      assert {:ok, _head, _cache} = ChangeLog.put_ranks(store, person, ranks, nil, basis)
    end

    defp verify_rank_basis({current, _, _, _}, stale) do
      alias AttentionServer.Repository.Postgres.{Attributes, InboxRanks, Transaction}

      assert {:ok, :baseline} = Transaction.snapshot(fn -> InboxRanks.verified_basis(current) end)
      assert {:error, :rank_projection_unavailable} =
        Transaction.snapshot(fn -> InboxRanks.verified_basis(stale) end)
      assert {:error, :rank_projection_unavailable} =
        Transaction.snapshot(fn -> InboxRanks.verified_basis("absent-rank-basis") end)
      assert {:error, :rank_projection_unavailable} =
        Transaction.snapshot(fn -> InboxRanks.verified_basis(@selected_person) end)

      assert {:error, :synthetic_selected_basis} = Transaction.run([], fn _ ->
        family = InboxRanks.basis_family()
        address = Attributes.key(current)
        assert {:ok, %{rows: [[body]]}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
          [family, address])
        assert {:ok, [source, generation, "baseline"]} = Attributes.decode(body)
        assert {:ok, %{num_rows: 1}} = Transaction.query(
          "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2",
          [family, address, Attributes.encode([source, generation, "jev_selected"])])
        assert {:error, :rank_projection_unavailable} = InboxRanks.verified_basis(current)
        {:error, :synthetic_selected_basis}
      end)
    end

    defp device_write(fixture, role, path, body, suffix, method \\ :post) do
      Plug.Test.conn(method, path, JSON.encode!(body))
      |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1,
          ssl_cert: Map.fetch!(fixture.ders, role)})
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("idempotency-key", "644e413a-5bbb-4b98-8848-9e218d4d712" <> suffix)
    end

    defp source_inbox_views(fixture, opts, history) do
      first_path = "/v2/inbox?limit=1"
      assert %{status: 200, resp_body: page} =
               Router.call(device_conn(fixture, :phone, first_path), opts)
      assert {:ok, %{"items" => [_], "counts" => counts, "next_page" => cursor}} =
               JSON.decode_line(page <> "\n")
      assert counts == history["baseline_final"]["counts"]

      last = List.last(history["baseline_final"]["items"])["rank"]["key"]
      past_end = "p" <> Base.url_encode64(last, padding: false)

      requests = [
        {:phone, "/v2/inbox", nil, 200},
        {:tablet, "/v2/inbox?limit=400", nil, 200},
        {:phone, first_path, nil, 200},
        {:tablet, "#{first_path}&page=#{cursor}", nil, 200},
        {:phone, "#{first_path}&page=#{past_end}", nil, 200},
        {:phone, "/v2/inbox?limit=0", nil, 400},
        {:phone, "/v2/inbox?page=p!", nil, 400},
        {:phone, "/v2/inbox?page=s.old", nil, 410},
        {:phone, "/v2/inbox", "groups", 400},
        {nil, "/v2/inbox", nil, 401}
      ]

      for {role, path, features, status} <- requests, into: %{} do
        conn = Router.call(device_conn(fixture, role, path, features), opts)
        assert conn.status == status
        {{role, path, features}, read_view(conn)}
      end
    end

    defp source_entry_views(fixture, opts, history) do
      path = "/v2/items/#{history["item_id"]}/entries"
      source = Enum.find(history["observations"], &(&1["role"] == "tablet" and &1["path"] == path))
      entries = source["body"]["entries"]
      entry_id = history["file_report_entry_id"]
      assert %{"files" => [%{"file_id" => file}, %{}], "delivery" => %{"file_uses" => reports}} =
               Enum.find(entries, &(&1["entry_id"] == entry_id))
      assert reports == [%{"file_id" => file, "transfer" => "not_transferred",
                           "transfer_reason" => "Fixture", "use" => "used"}]

      assert %{"data" => %{"delivery" => %{"file_uses" => ^reports}}} =
               Enum.find(history["catchup"]["changes"], &(get_in(&1, ["data", "entry_id"]) == entry_id))

      first = hd(entries)["entry_id"]
      last = List.last(entries)["entry_id"]
      missing = "/v2/items/i999999/entries?limit=0"

      requests = [
        {:tablet, path, nil, 200},
        {:tablet, path, "shared_messages", 200},
        {:tablet, "#{path}?limit=1", "shared_messages,groups", 200},
        {:tablet, "#{path}?before=#{last}&limit=1", nil, 200},
        {:phone, "#{path}?before=#{first}", nil, 200},
        {:phone, "#{path}?before=e999999", nil, 400},
        {:phone, "#{path}?limit=0", nil, 400},
        {:phone, path, "groups", 400},
        {:phone, missing, nil, 404},
        {:other, path, "shared_messages", 404},
        {nil, path, nil, 401}
      ]

      for {role, request_path, features, status} <- requests, into: %{} do
        conn = Router.call(device_conn(fixture, role, request_path, features), opts)
        assert conn.status == status
        {{role, request_path, features}, read_view(conn)}
      end
    end

    defp source_changes_views(fixture, opts, history) do
      verify_manifest_catchup(fixture, opts, history)
      cursor = history["saved_cursor"]
      requests = [
        {:tablet, "/v2/changes?after=#{cursor}&limit=1000", nil, 200},
        {:tablet, "/v2/changes?after=#{cursor}&limit=1", nil, 200},
        {:tablet, "/v2/changes?after=#{List.first(history["catchup"]["changes"])["rev"]}&limit=1", nil, 200},
        {:tablet, "/v2/changes?after=9223372036854775808", nil, 410},
        {:tablet, "/v2/changes?after=invalid", nil, 400},
        {:tablet, "/v2/changes?limit=0", nil, 400},
        {:tablet, "/v2/changes?after=#{cursor}", "groups", 400},
        {nil, "/v2/changes", nil, 401}
      ]

      for {role, path, features, status} <- requests, into: %{} do
        conn = Router.call(device_conn(fixture, role, path, features), opts)
        assert conn.status == status
        {{role, path, features}, read_view(conn)}
      end
    end

    defp source_agent_message_views(fixture, opts, history) do
      path = "/v2/agent/messages/" <> history["item_id"]
      requests = [{:agent, nil, 200}, {:agent, "shared_messages,groups", 200},
                  {:agent, "groups", 400}, {:tablet, nil, 404}, {:other, nil, 404}, {nil, nil, 401}]

      for {role, features, status} <- requests, into: %{} do
        conn = Router.call(device_conn(fixture, role, path, features), opts)
        assert conn.status == status

        if status == 200 do
          row = Enum.find(history["observations"], &(&1["path"] == path))
          assert {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
          assert body == row["body"]
        end

        {{role, path, features}, read_view(conn)}
      end
    end

    defp verify_manifest_catchup(fixture, opts, history) do
      expected = history["catchup"]
      conn =
        device_conn(fixture, :tablet, "/v2/changes?after=0&limit=1000")
        |> Plug.Conn.put_req_header("last-event-id", to_string(history["saved_cursor"]))
        |> Router.call(opts)

      assert %{status: 200, resp_body: body} = conn
      assert {:ok, ^expected} = JSON.decode_line(body <> "\n")
    end

    defp source_upload_views(fixture, opts, attachment) do
      path = "/v2/files/" <> attachment["file_id"]
      assert "fu" <> _ = attachment["file_id"]
      requests = [{:tablet, nil, 200}, {:tablet, "groups", 200}, {:other, nil, 404}, {nil, nil, 401}]

      views =
        for {role, features, status} <- requests, into: %{} do
          conn = Router.call(device_conn(fixture, role, path, features), opts)
          assert conn.status == status
          {{role, path, features}, read_view(conn)}
        end

      tag = ~s("#{attachment["sha256"]}")
      assert %{encoded: bytes, etag: [^tag], content_type: ["text/plain"]} =
               Map.fetch!(views, {:tablet, path, nil})
      assert bytes == attachment["bytes"]
      verify_upload_conditional(fixture, opts, path, tag)
      views
    end

    defp reopened_preparation_views(fixture, path, browser) do
      copy = Path.join(Path.dirname(fixture.root), "prepared-format32-oracle")
      File.cp_r!(fixture.root, copy)
      {:ok, relay} = CompatibilityScenarios.start(%{fixture | root: copy})

      try do
        opts = Router.init(relay: relay, auth: :device)
        response = fixture |> device_conn(:progress, path) |> Router.call(opts)
        assert %{status: 200, body: %{"item" => %{"progress_dismissed" => true}}} = group_view(response)
        {read_view(response), reopened_browser_dismissal(relay, browser)}
      after
        GenServer.stop(relay)
      end
    end

    defp reopened_browser_dismissal(relay, %{cookie: cookie, origin: origin,
                                            principal: principal, cases: cases} = browser) do
      alias AttentionServer.{DashboardBackend, DashboardBrowserSession}
      assert {:ok, sessions} = DashboardBrowserSession.start_link(relay: relay)

      try do
        # The fixture session is volatile. Restore it without changing the
        # owner, receipt, or account state on the reopened source.
        session = %{person: principal.person, key: principal.key, revision: principal.owner_revision}
        :sys.replace_state(sessions, &put_in(&1.sessions[principal.session_id], session))
        backend = {DashboardBackend, %DashboardBackend{relay: relay, sessions: sessions}}
        opts = Router.init(relay: relay, auth: {:browser, backend, origin})

        cases = Enum.map(cases, fn %{path: path, key: key} = entry ->
          %{entry | expected: dismissal_replay(path, cookie, origin, key, opts)}
        end)
        me = Plug.Test.conn(:get, "/v2/me") |> Plug.Test.put_req_cookie("__Host-harklight", cookie)
          |> Router.call(opts) |> group_view()
        %{browser | cases: cases, me: me}
      after
        GenServer.stop(sessions)
      end
    end

    defp verify_device_views(fixture, opts, device_views) do
      for {{role, path, features}, expected} <- device_views do
        conn = Router.call(device_conn(fixture, role, path, features), opts)
        assert read_view(conn) == expected
      end
    end

    defp verify_device_reads(fixture, opts, history, shared_profiles, group_views, device_views) do
      alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks, Transaction}
      assert {:error, :postgres_not_active} = Transaction.verify_ready()

      for {role, role_name} <- [{:phone, "phone"}, {:other, "other"}] do
        row = Enum.find(history["observations"], &(&1["role"] == role_name and &1["path"] == "/v2/me"))
        assert row["headers"] == []
        assert %{status: 200, resp_body: body} = Router.call(device_conn(fixture, role, "/v2/me"), opts)
        assert {:ok, observed} = JSON.decode_line(body <> "\n")
        assert_device_me_parity(row["body"], observed)

        assert %{status: 200, resp_body: body} =
                 Router.call(device_conn(fixture, role, "/v2/me", "shared_messages,groups"), opts)
        assert {:ok, shared} = JSON.decode_line(body <> "\n")
        assert_device_me_parity(shared_profiles[role], shared)

        group = Enum.find(history["observations"], &(&1["role"] == role_name and &1["path"] == "/v2/groups"))
        assert group["headers"] == [["harklight-features", "shared_messages,groups"]]
        assert %{status: 200, body: groups, etag: [etag]} = group_views[{role, "shared_messages,groups"}]
        assert Map.delete(groups, "rev") == Map.delete(group["body"], "rev")

        conditional =
          fixture
          |> device_conn(role, "/v2/groups", "shared_messages,groups")
          |> Plug.Conn.put_req_header("if-none-match", etag)

        assert %{status: 304, resp_body: ""} = Router.call(conditional, opts)
      end

      for {{role, features}, expected} <- group_views do
        conn = device_conn(fixture, role, "/v2/groups", features)
        assert group_view(Router.call(conn, opts)) == expected
      end

      assert %{status: 200} =
               fixture
               |> device_write(:progress, "/v2/items/#{history["progress_item"]}/dismiss",
                   %{"request_revision" => 1}, "3")
               |> Router.call(opts)

      verify_device_views(fixture, opts, device_views)

      agent_path = "/v2/agent/messages/" <> history["item_id"]
      %{etag: [agent_etag]} = Map.fetch!(device_views, {:agent, agent_path, nil})
      request = device_conn(fixture, :agent, agent_path)
      assert %{status: 304, resp_body: ""} =
               request |> Plug.Conn.put_req_header("if-none-match", agent_etag) |> Router.call(opts)

      [person, other] = history["people"]
      expected_counts = history["baseline_final"]["counts"]
      assert %{"unresolved" => 3} = expected_counts
      assert {:error, :transaction_required} = InboxCounts.read(person)
      assert {:ok, %{"unresolved" => 0}} =
               Transaction.snapshot(fn -> InboxCounts.read(other) end)
      assert {:error, :storage_unavailable} =
               Transaction.snapshot(fn -> InboxCounts.read("missing-account") end)
      expected_ranks =
        Enum.map(history["baseline_final"]["items"], fn item ->
          {item["item_id"], item["rank"]["key"]}
        end)

      assert [first_rank, _ | _] = expected_ranks
      assert {:ok, {^expected_ranks, false}} =
               Transaction.snapshot(fn -> InboxRanks.page(person, nil, 200) end)
      assert {:ok, {[^first_rank], true, ^expected_counts}} =
               Transaction.snapshot(fn ->
                 with {:ok, {page, more?}} <- InboxRanks.page(person, nil, 1),
                      {:ok, counts} <- InboxCounts.read(person) do
                   {:ok, {page, more?, counts}}
                 end
               end)
      {_item, first_key} = first_rank
      rest = tl(expected_ranks)
      assert {:ok, {^rest, false}} =
               Transaction.snapshot(fn -> InboxRanks.page(person, first_key, 200) end)

      verify_inbox_views(fixture, opts, device_views, person, first_rank)
      verify_agent_replay(fixture, opts, history["send_retry"])
      handoff = verify_agent_replay(fixture, opts, history["retry"])
      assert %{"status" => "recorded", "stage_outcome" => "handed",
               "entry" => %{"delivery" => %{"outcome" => "handed"}}} = handoff
      verify_entry_views(history, person, other, fixture, opts, device_views)
      verify_entry_feed_views(history, person)
      verify_manifest_catchup(fixture, opts, history)
      verify_upload_chunks(fixture, opts, person, history["attachment"])
      verify_progress_dismissal_transaction(fixture, history["progress_item"])
      verify_shared_dismissal(fixture, opts, history["shared_dismissal"])
      assert {:error, :postgres_not_active} = Transaction.verify_ready()
    end

    defp verify_progress_dismissal_transaction(fixture, item) do
      alias AttentionServer.ClientAPI.Auth
      alias AttentionServer.Repository.RecipientItems
      alias AttentionServer.Repository.Postgres.{Attributes, ProgressDismissal, Transaction}

      conn = device_conn(fixture, :progress, "/v2/items/" <> item)
      authorize = fn -> Auth.device(conn, {:postgres, :self_hosted}) end
      assert {:ok, principal} = authorize.()
      person = principal.person
      capability = %{shared?: false, groups?: false}
      flags = %{shared_messages: true, groups: true}
      project = fn who, %{"item_id" => id} -> RecipientItems.item(:postgres, who, id) end
      execute = fn key, revision, digest, projection ->
        ProgressDismissal.execute(authorize, item, revision, key, digest, capability, flags,
          System.system_time(:millisecond), projection)
      end
      digest = :crypto.hash(:sha256, "synthetic-dismissal")
      assert {:ok, {200, imported, false}} = execute.("dismiss-imported", 1, digest, project)
      assert imported["item"]["progress_dismissed"] == true
      assert {:ok, {200, ^imported, true}} = execute.("dismiss-imported", 1, digest, project)
      assert {:error, :idempotency_conflict} =
        execute.("dismiss-imported", 1, :crypto.hash(:sha256, "different"), project)
      assert {:error, {:stale_request, "request_revision"}} = execute.("dismiss-stale", 2, digest, project)

      # Remove the synthetic source dismissal to exercise a first committed
      # transition, not just a receipt-only repeat of imported state.
      assert {:ok, %{rows: [[attrs]]}} = Transaction.query(
        "SELECT attributes FROM harklight.message_recipients WHERE person_id=$1 AND item_id=$2", [person, item])
      assert {:ok, decoded} = Attributes.decode(attrs)
      clear = Attributes.encode(Map.delete(decoded, :progress_dismissed_revision))
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND item_id=$2", [person, item, clear])
      assert {:error, :storage_unavailable} =
        execute.("dismiss-rollback", 1, digest, fn _, _ -> {:error, :storage_unavailable} end)
      assert {:ok, %{rows: [[^clear]]}} = Transaction.query(
        "SELECT attributes FROM harklight.message_recipients WHERE person_id=$1 AND item_id=$2", [person, item])
      assert {:ok, {200, changed, false}} = execute.("dismiss-new", 1, digest, project)
      assert changed["item"]["progress_dismissed"] == true
      assert changed["rev"] == imported["rev"] + 1
      assert changed["item"]["rev"] == changed["rev"]
      assert {:ok, {200, ^changed, true}} = execute.("dismiss-new", 1, digest, project)
      assert {:ok, {200, ^changed, false}} = execute.("dismiss-other-key", 1, digest, project)

      # Native bearer authority uses the same imported enrollment, with pending
      # and revoked status checked by the actual web Router path.
      secret = Base.url_encode64(:binary.copy(<<7>>, 32), padding: false)
      hash = AttentionServer.DeviceProof.digest(secret) |> Base.decode16!(case: :lower)
      opts = Router.init(relay: nil, repository: :postgres, auth: {:browser, nil, nil})
      request = fn ->
        browser_dismiss_request("/v2/items/" <> item <> "/dismiss", nil, nil, "8")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> secret)
        |> Plug.Conn.put_req_header("harklight-features", "progress_kind")
        |> Plug.Conn.put_req_header("harklight-api-version", AttentionServer.ApiVersions.newest())
        |> Router.call(opts)
      end
      try do
        assert {:ok, %{num_rows: 1}} = Transaction.query("""
          INSERT INTO harklight.auth_sessions
            (token_hash,person_id,principal_key,kind,principal_revision,attributes)
          SELECT $1,person_id,key,'native',revision,$4 FROM harklight.principals
          WHERE person_id=$2 AND key=$3 AND kind='device'
          """, [hash, person, principal.key, Attributes.encode(%{pending: false})])
        assert %{status: 200, body: ^changed} = request.() |> group_view()
        # The same receipt keeps its canonical message; old clients receive
        # the legacy wire kind without changing any other response field.
        legacy = browser_dismiss_request("/v2/items/" <> item <> "/dismiss", nil, nil, "8")
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> secret)
          |> Plug.Conn.put_req_header("harklight-api-version", AttentionServer.ApiVersions.newest())
          |> Router.call(opts)
        assert group_view(legacy).body == put_in(changed, ["item", "message", "message_type"], "fyi")
        assert Plug.Conn.get_resp_header(legacy, "idempotent-replayed") == ["true"]
        assert {:ok, %{num_rows: 1}} = Transaction.query(
          "UPDATE harklight.auth_sessions SET attributes=$2 WHERE token_hash=$1", [hash, Attributes.encode(%{pending: true})])
        assert %{status: 403} = request.()
        assert {:ok, %{num_rows: 1}} = Transaction.query(
          "UPDATE harklight.auth_sessions SET attributes=$2 WHERE token_hash=$1", [hash, Attributes.encode(%{pending: false})])
        assert {:ok, %{num_rows: 1}} = Transaction.query(
          "UPDATE harklight.principals SET revoked=true WHERE person_id=$1 AND key=$2", [person, principal.key])
        assert %{status: 401} = request.()
      after
        assert {:ok, _} = Transaction.query("DELETE FROM harklight.auth_sessions WHERE token_hash=$1", [hash])
        assert {:ok, _} = Transaction.query(
          "UPDATE harklight.principals SET revoked=false WHERE person_id=$1 AND key=$2", [person, principal.key])
      end
    end

    defp verify_entry_feed_views(history, person) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.Repository.Postgres.{EntryViews, Streams, Transaction}

      catchup = history["catchup"]
      expected = Enum.filter(catchup["changes"], &(&1["kind"] == "entry"))
      refute expected == []

      assert {:ok, {actual, skipped, more, position}} = Transaction.snapshot(fn ->
        with {:ok, rows, more, position} <- Streams.person_page(person, history["saved_cursor"], 500) do
          entries = for %{kind: "entry", resource_id: id, rev: rev} <- rows,
            {:entry, seq} <- [ChangeLog.decode_resource(id)] do
            {rev, EntryViews.feed_change(person, seq, rev)}
          end

          assert Enum.all?(entries, fn {_, result} -> match?({:ok, %{}}, result) or result == :skip end)
          visible = for {rev, {:ok, data}} <- entries, do: %{"rev" => rev, "kind" => "entry", "data" => data}
          {:ok, {visible, Enum.count(entries, &match?({_, :skip}, &1)), more, position}}
        end
      end)

      assert actual == expected
      assert skipped > 0
      assert more == catchup["more"]
      assert position == catchup["rev"]
    end

    defp verify_hidden_entry({person, item, seq, rev}) do
      alias AttentionServer.ChangeLog
      alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, Streams, Transaction}

      id = ChangeLog.entry_resource(seq)
      assert {:ok, :skip} = Transaction.snapshot(fn ->
        assert {:ok, rows, false, _} = Streams.person_page(person, 0, 200)
        assert Enum.any?(rows, &match?(%{kind: "entry", resource_id: ^id, rev: ^rev}, &1))
        assert {:ok, %{rows: [[body]]}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
          [EntryViews.feed_family(), Attributes.key({person, seq})])
        assert {:ok, {^item, ^seq}} = Attributes.decode(body)
        {:ok, EntryViews.feed_change(person, seq, rev)}
      end)
    end

    defp assert_device_me_parity(expected, observed) do
      assert observed["features"]["bulk_seen"] == true
      assert observed["features"]["progress_dismissal"] == true
      assert observed["features"]["feedback"] == false
      assert observed["features"]["intent"] == false
      expected = expected |> put_in(["features", "feedback"], false) |> put_in(["features", "intent"], false)
      # The PostgreSQL store reports no company-lock marker; the SQLite stores do.
      expected = update_in(expected, ["account"], &Map.delete(&1, "company_locked"))
      assert observed == expected, inspect(CompatibilityScenarios.differences(expected, observed))
    end

    defp verify_agent_replay(fixture, opts, retry) do
      request = fn role, key, body ->
        Plug.Test.conn(:post, retry["path"], JSON.encode!(body))
        |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1,
          ssl_cert: Map.fetch!(fixture.ders, role)})
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("idempotency-key", key)
        |> Router.call(opts)
      end

      expected = Map.delete(retry["response"], "rev")
      assert %{status: 200, resp_body: body} = response = request.(:agent, retry["key"], retry["body"])
      assert Plug.Conn.get_resp_header(response, "idempotent-replayed") == ["true"]
      assert {:ok, actual} = JSON.decode_line(body <> "\n")
      assert Map.delete(actual, "rev") == expected

      mismatched =
        if Map.has_key?(retry["body"], "message"),
          do: put_in(retry["body"], ["message", "title"], "Different synthetic request"),
          else: Map.put(retry["body"], "agent", "Different synthetic agent")
      assert %{status: 409} = request.(:agent, retry["key"], mismatched)
      assert %{status: 404} = request.(:tablet, retry["key"], retry["body"])
      assert %{status: 404} = request.(:other, retry["key"], retry["body"])
      assert %{status: 404} = request.(:agent, "6c4a9e59-c9f7-4dad-b57c-419aca6fec30", retry["body"])
      actual
    end

    defp verify_upload_conditional(fixture, opts, path, tag) do
      conn =
        device_conn(fixture, :tablet, path)
        |> Plug.Conn.put_req_header("if-none-match", ~s("unmatched", W/#{tag}))
        |> Router.call(opts)

      assert %{status: 304, resp_body: ""} = conn
      assert Plug.Conn.get_resp_header(conn, "etag") == [tag]
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["private, no-cache"]
      assert Plug.Conn.get_resp_header(conn, "content-type") == []
    end

    defp verify_upload_chunks(fixture, opts, person, %{"file_id" => "fu" <> retained, "sha256" => hex}) do
      alias AttentionServer.Repository.Postgres.{Attributes, Transaction, Uploads}

      verify_upload_conditional(fixture, opts, "/v2/files/fu" <> retained, ~s("#{hex}"))
      id = "synthetic-chunked-attachment"
      path = "/v2/files/fu" <> id
      first = :binary.copy(<<0, 255>>, div(Uploads.chunk_bytes(), 2))
      last = <<42, 0, 255>>
      bytes = first <> last
      size = byte_size(bytes)
      hash = :crypto.hash(:sha256, bytes)
      attrs = Attributes.encode(%{id: id, person: person, size: size, sha256: Base.encode16(hash, case: :lower)})

      assert {:ok, %{num_rows: 1}} =
               Transaction.query(
                 "INSERT INTO harklight.uploads (id, person_id, size_bytes, sha256, attributes) VALUES ($1,$2,$3,$4,$5)",
                 [id, person, size, hash, attrs]
               )

      request = fn role -> Router.call(device_conn(fixture, role, path), opts) end

      try do
        assert {:ok, %{num_rows: 1}} =
                 Transaction.query("""
                 INSERT INTO harklight.message_uploads (message_id, revision, ordinal, upload_id)
                 SELECT message_id, revision, 10000, $2
                 FROM harklight.message_uploads WHERE upload_id = $1 LIMIT 1
                 """, [retained, id])

        assert %{status: 404} = request.(:tablet)
        assert {:ok, :stored} = Uploads.put_chunk({person, nil, id}, 0, first)
        assert {:ok, :stored} = Uploads.put_chunk({person, nil, id}, 1, last)
        assert {:ok, ^id} = Uploads.complete({person, nil, id}, 1)
        assert %{status: 200, resp_body: ^bytes} = conn = request.(:tablet)
        assert Plug.Conn.get_resp_header(conn, "content-type") == ["application/octet-stream"]
        assert %{status: 404} = request.(:other)

        assert {:ok, %{num_rows: 1}} =
                 Transaction.query(
                   "UPDATE harklight.upload_chunks SET bytes = $2 WHERE upload_id = $1 AND chunk_number = 1",
                   [id, <<41, 0, 255>>]
                 )

        assert %{status: 503, body: %{"error" => "storage_unavailable"}, etag: []} =
                 read_view(request.(:tablet))

        assert {:ok, %{num_rows: 1}} =
                 Transaction.query("DELETE FROM harklight.upload_chunks WHERE upload_id = $1 AND chunk_number = 1", [id])
        assert %{status: 503, etag: []} = read_view(request.(:tablet))

        oversized = 9_223_372_036_854_775_807
        oversized_attrs = Attributes.encode(%{id: id, person: person, size: oversized,
          sha256: Base.encode16(hash, case: :lower)})
        assert {:ok, %{num_rows: 1}} =
                 Transaction.query("UPDATE harklight.uploads SET size_bytes = $2, attributes = $3 WHERE id = $1",
                   [id, oversized, oversized_attrs])
        assert {:error, :storage_unavailable} = Uploads.ordinary_download(person, id)
        assert %{status: 503, etag: []} = read_view(request.(:tablet))
        assert %{status: 404} = request.(:other)

        assert {:ok, %{num_rows: 1}} =
                 Transaction.query("DELETE FROM harklight.message_uploads WHERE upload_id = $1", [id])
        assert %{status: 404} = request.(:tablet)
      after
        Transaction.query("DELETE FROM harklight.message_uploads WHERE upload_id = $1", [id])
        Transaction.query("DELETE FROM harklight.uploads WHERE id = $1", [id])
      end
    end

    defp verify_entry_views(history, person, other, fixture, opts, device_views) do
      alias AttentionServer.Repository.Postgres.{Attributes, EntryViews, Transaction}

      item = history["item_id"]
      path = "/v2/items/#{item}/entries"
      source = Enum.find(history["observations"], &(&1["role"] == "tablet" and &1["path"] == path))
      assert %{"entries" => expected, "older" => false} = source["body"]
      head = history["baseline_final"]["rev"]
      assert Enum.any?(expected, &match?(%{"delivery" => %{"outcome" => "handed"}}, &1))
      assert Enum.any?(expected, &match?(%{"files" => [_ | _]}, &1))

      assert {:ok, %{"entries" => ^expected, "older" => false, "rev" => ^head}} =
               Transaction.snapshot(fn -> EntryViews.page(person, item, nil, {:ok, 200}) end)
      last = List.last(expected)
      assert {:ok, %{"entries" => [^last], "older" => true, "rev" => ^head}} =
               Transaction.snapshot(fn -> EntryViews.page(person, item, nil, {:ok, 1}) end)

      before = last["entry_id"]
      older = Enum.drop(expected, -1)
      assert {:ok, %{"entries" => ^older, "older" => false, "rev" => ^head}} =
               Transaction.snapshot(fn -> EntryViews.page(person, item, before, {:ok, 200}) end)

      assert {:ok, %{rows: [[position]]}} = Transaction.query("""
        SELECT entry.position FROM harklight.conversation_entries AS entry
        JOIN harklight.conversations AS conversation ON conversation.id=entry.conversation_id
        JOIN harklight.message_recipients AS recipient ON recipient.message_id=conversation.message_id
        WHERE recipient.person_id=$1 AND recipient.item_id=$2 AND entry.kind='read_position'
        """, [person, item])
      hidden = "e#{position}"
      assert {:error, {:invalid_field, "before"}} =
               Transaction.snapshot(fn -> EntryViews.page(person, item, hidden, {:ok, 1}) end)
      assert {:error, :not_found} =
               Transaction.snapshot(fn -> EntryViews.page(other, item, nil, {:ok, 200}) end)
      conn = Router.call(device_conn(fixture, :phone, "#{path}?before=#{hidden}"), opts)
      assert %{status: 400, body: %{"error" => "invalid_field", "field" => "before"}} = read_view(conn)

      %{etag: [etag]} = Map.fetch!(device_views, {:tablet, path, nil})
      conn = device_conn(fixture, :tablet, path) |> Plug.Conn.put_req_header("if-none-match", etag)
      assert %{status: 304, resp_body: ""} = Router.call(conn, opts)

      address = Attributes.key({person, item})
      assert {:ok, %{rows: [[ready]]}} = Transaction.query("""
        DELETE FROM harklight.compatibility_facts
        WHERE family='ordinary_entry_view_state' AND address=$1 RETURNING body
        """, [address])

      try do
        conn = Router.call(device_conn(fixture, :phone, path), opts)
        assert %{status: 503, body: %{"error" => "storage_unavailable"}} = read_view(conn)
      after
        assert {:ok, %{num_rows: 1}} = Transaction.query("""
          INSERT INTO harklight.compatibility_facts(family,address,body)
          VALUES ('ordinary_entry_view_state',$1,$2)
          """, [address, ready])
      end
    end

    defp verify_inbox_views(fixture, opts, device_views, person, {id, _rank_key}) do
      alias AttentionServer.Repository.Postgres.{Attributes, Transaction}

      for features <- ["shared_messages", "shared_messages,groups"] do
        conn = Router.call(device_conn(fixture, :phone, "/v2/inbox", features), opts)
        assert %{status: 400, body: %{"error" => "unsupported"}} = read_view(conn)
      end

      path = "/v2/inbox?limit=1"
      %{encoded: page, etag: [etag]} = Map.fetch!(device_views, {:phone, path, nil})
      conn = device_conn(fixture, :phone, path) |> Plug.Conn.put_req_header("if-none-match", etag)
      assert %{status: 304, resp_body: ""} = Router.call(conn, opts)

      # Isolated projection fixture. Keep the leading rank but make the item
      # invisible and verify the cursor still advances past the scanned rank.
      assert {:ok, %{"counts" => counts, "next_page" => cursor, "rev" => head}} =
               JSON.decode_line(page <> "\n")
      assert {:ok, %{rows: [[stored]]}} = Transaction.query(
        "SELECT attributes FROM harklight.message_recipients WHERE person_id=$1 AND item_id=$2",
        [person, id])
      assert {:ok, metadata} = Attributes.decode(stored)
      assert {:ok, %{num_rows: 1}} = Transaction.query(
        "UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND item_id=$2",
        [person, id, Attributes.encode(Map.put(metadata, :visible, false))])

      try do
        assert %{status: 200, resp_body: hidden_page} =
                 Router.call(device_conn(fixture, :phone, path), opts)
        assert {:ok, %{"items" => [], "next_page" => ^cursor, "counts" => ^counts, "rev" => ^head}} =
                 JSON.decode_line(hidden_page <> "\n")
      after
        assert {:ok, %{num_rows: 1}} = Transaction.query(
          "UPDATE harklight.message_recipients SET attributes=$3 WHERE person_id=$1 AND item_id=$2",
          [person, id, stored])
      end
    end

    defp read_view(%{status: 200} = conn) do
      %{status: 200, encoded: conn.resp_body, etag: Plug.Conn.get_resp_header(conn, "etag"),
        cache: Plug.Conn.get_resp_header(conn, "cache-control"),
        content_type: Plug.Conn.get_resp_header(conn, "content-type")}
    end

    defp read_view(conn), do: group_view(conn)

    defp group_view(conn) do
      assert {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
      %{status: conn.status, body: Map.delete(body, "request_id"),
        etag: Plug.Conn.get_resp_header(conn, "etag"),
        connection: Plug.Conn.get_resp_header(conn, "connection")}
    end

    defp device_conn(fixture, role, path, features \\ nil) do
      conn = Plug.Test.conn(:get, path)

      conn =
        if role do
          Plug.Test.put_peer_data(conn, %{address: {127, 0, 0, 1}, port: 1,
            ssl_cert: Map.fetch!(fixture.ders, role)})
        else
          conn
        end

      if features, do: Plug.Conn.put_req_header(conn, "harklight-features", features), else: conn
    end
  end
end
