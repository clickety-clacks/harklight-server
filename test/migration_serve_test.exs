if System.get_env("HARKLIGHT_MIGRATION_TEST_URL") do
  Code.require_file("../scripts/compatibility/scenarios.exs", __DIR__)

  defmodule AttentionServer.Migration.ServeTest do
    use ExUnit.Case, async: false

    alias AttentionServer.{CompatibilityScenarios, Engine, JSON, SharedMessages, SharedReminders, Store}
    alias AttentionServer.ClientAPI.Router
    alias AttentionServer.Migration.{CLI, Connection, PrepareBulkSeen, Serve, SharedCountsBackfill}

    alias AttentionServer.Repository.Postgres.{
      Attributes,
      InboxRanks,
      InstanceSettings,
      SelectedRankView,
      Settings,
      SharedCounts,
      Transaction
    }

    @tag timeout: 300_000
    test "prepare seals a complete destination and active readback recovers the pinned publication" do
      root = Path.join(System.tmp_dir!(), "migration-serve-#{System.unique_integer([:positive])}")
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      fixture = CompatibilityScenarios.fixture(Path.join(root, "source"))
      {:ok, relay} = CompatibilityScenarios.start(fixture)

      history =
        try do
          history = CompatibilityScenarios.run(relay, fixture)
          Map.put(history, "count_fixtures", seed_open_shared_counts(relay, fixture, history))
        after
          GenServer.stop(relay)
        end

      owner_person = hd(history["people"])
      destinations = fixture_material(root, fixture, owner_person)
      material_map = private_file(root, "material-map.json", JSON.encode!(destinations))
      source = Path.join(fixture.root, "relay.sqlite3")
      seed_retained_count_outcomes(source, history)
      sealed = File.read!(source)
      bundle = Path.join(root, "bundle")
      receipt = Path.join(root, "receipt.json")

      assert {:ok, _} =
               CLI.run([
                 "export",
                 "--source",
                 source,
                 "--output",
                 bundle,
                 "--supervisor",
                 "synthetic serve fixture",
                 "--stopped-evidence",
                 "fixture Relay stopped",
                 "--material-map",
                 material_map
               ])

      env = fixture_env(root)
      backend_selector = "ATTENTION_SERVER_STORE_BACKEND"
      previous = Map.new([backend_selector | Map.keys(env)], &{&1, System.get_env(&1)})
      System.put_env(env)
      System.delete_env(backend_selector)

      try do
        args = ["--bundle", bundle, "--receipt", receipt]
        assert {:ok, %{"phase" => "loading"}} = CLI.run(["import" | args])
        assert {:ok, validated} = CLI.run(["validate" | args])
        validation_sha = validated["validation_sha256"]
        verify_staged_shared_counts(env, history)
        verify_tampered_summary_rejected(env, history, args, receipt, validation_sha)
        assert {:ok, %{"validation_sha256" => ^validation_sha}} = CLI.run(["validate" | args])
        status_args = ["serve-status", "--receipt", receipt]

        files =
          Enum.map(Enum.sort(destinations), fn {path, destination} ->
            %{"path" => path, "destination" => destination}
          end)

        material =
          validated
          |> Map.take(
            ~w(contract_version import_id source_sha256 schema_sha256 validation_sha256)
          )
          |> Map.put("material_manifest_sha256", validated["material"]["manifest_sha256"])
          |> Map.put("files", files)

        material_path = private_file(root, "installed-material.json", JSON.encode!(material))

        serve_args =
          args ++
            ["--validation-sha256", validation_sha, "--installed-material-receipt", material_path]

        remote =
          Map.put(
            env,
            "HARKLIGHT_MIGRATOR_URL",
            "postgres://harklight_migrator@db.example.invalid/migration_serve"
          )

        assert {:error, :postgres_migrator_requires_local_target} =
                 Serve.run(
                   remote,
                   "prepare-serve",
                   bundle,
                   receipt,
                   validation_sha,
                   material_path
                 )

        assert {:error, :postgres_runtime_role_missing_grants} = CLI.run(status_args)
        grant_runtime!(env)

        assert {:ok, %{"phase" => "validated", "validation_sha256" => ^validation_sha} = status} =
                 CLI.run(status_args)

        refute Map.has_key?(status, "serve_validation_sha256")
        assert {:error, :serve_preparation_incomplete} = CLI.run(["prepare-serve" | serve_args])
        assert {:ok, %{"phase" => "validated"}} = CLI.run(["prepare-bulk-seen" | args])

        [file | remaining] = files
        relocated = private_file(root, "relocated", File.read!(file["destination"]))

        File.write!(
          material_path,
          JSON.encode!(%{
            material
            | "files" => [%{file | "destination" => relocated} | remaining]
          })
        )

        assert {:error, :installed_material_mismatch} = CLI.run(["prepare-serve" | serve_args])
        File.write!(material_path, JSON.encode!(material))

        verify_material_alias_refused(destinations, serve_args)

        prepare = ["prepare-serve" | serve_args]

        assert {:ok,
                %{
                  "phase" => "validated",
                  "applicable_accounts" => accounts,
                  "serve_validation_sha256" => digest
                } = prospective} = CLI.run(prepare)

        assert accounts > 0
        assert digest != validation_sha

        assert {:error, :postgres_migrator_requires_local_target} =
                 Serve.run(
                   remote,
                   "activate",
                   bundle,
                   receipt,
                   validation_sha,
                   material_path,
                   digest
                 )

        assert {:ok, ^prospective} = CLI.run(prepare)
        assert {:ok, ^status} = CLI.run(status_args)

        wrong_args = serve_args ++ ["--prepared-sha256", String.duplicate("0", 64)]
        assert {:error, :serve_publication_mismatch} = CLI.run(["activate" | wrong_args])
        assert {:ok, ^status} = CLI.run(status_args)

        original_activate = ["activate" | serve_args ++ ["--prepared-sha256", digest]]
        verify_stale_preparation_refused(env, prepare, original_activate)
        verify_ineligible_basis_refused(env, owner_person, prepare, original_activate)
        assert {:ok, ^status} = CLI.run(status_args)
        assert {:ok, ^prospective} = CLI.run(prepare)

        switch_to_fallback(env, owner_person)
        assert {:ok, %{"serve_validation_sha256" => next_digest} = changed} = CLI.run(prepare)

        assert Map.delete(changed, "serve_validation_sha256") ==
                 Map.delete(prospective, "serve_validation_sha256")

        assert next_digest != digest
        assert {:error, :serve_publication_mismatch} = CLI.run(original_activate)
        assert {:ok, ^status} = CLI.run(status_args)
        assert {:ok, ^changed} = CLI.run(prepare)

        activate = ["activate" | serve_args ++ ["--prepared-sha256", next_digest]]
        verify_phase_update_rollback(env, activate)
        assert {:ok, ^status} = CLI.run(status_args)

        # Drop the activation acknowledgement and check from an independent
        # runtime login against the complete prospective publication.
        assert {:ok, %{"phase" => "active"}} = CLI.run(activate)
        expected = Map.drop(changed, ["phase", "command"])

        assert {:ok, %{"phase" => "active", "command" => "serve-status"} = active} =
                 CLI.run(status_args)

        assert Map.drop(active, ["phase", "command"]) == expected
        assert {:ok, retry} = CLI.run(activate)
        assert Map.drop(retry, ["phase", "command"]) == expected
        assert {:error, :serve_publication_mismatch} = CLI.run(["activate" | wrong_args])
        assert {:error, :validated_import_required} = CLI.run(["prepare-bulk-seen" | args])
        assert {:ok, ^active} = CLI.run(status_args)
        assert File.read!(source) == sealed
      after
        Enum.each(previous, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end
    end

    defp seed_open_shared_counts(relay, fixture, history) do
      [_owner, member] = history["people"]

      direct = %{"kind" => "people", "people" => [member]}

      for {{kind, selector}, ordinal} <- Enum.with_index([
            {:group, %{"kind" => "group", "group_id" => history["group_id"]}},
            {:direct, direct},
            {:frozen, direct},
            {:bounced, direct}
          ], 1), into: %{} do
        payload = %{
          "sender" => "app:compatibility",
          "recipients" => selector,
          "message" => %{"title" => "Imported open request", "created_at" => 10, "message_type" => "request",
            "answer_ui" => %{"schema" => "attention-client.actions/1",
              "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}
        }

        conn =
          Plug.Test.conn(:post, "/v2/agent/messages", JSON.encode!(payload))
          |> Plug.Test.put_peer_data(%{address: {127, 0, 0, 1}, port: 1, ssl_cert: fixture.ders.agent})
          |> Plug.Conn.put_req_header("harklight-features", "shared_messages,groups")
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("idempotency-key", "10000000-0000-4000-8000-00000000000#{ordinal}")

        response = Router.call(conn, Router.init(relay: relay))
        assert response.status == 200, response.resp_body
        assert {:ok, %{"message" => %{"item_id" => id}}} = JSON.decode_line(response.resp_body <> "\n")
        {kind, id}
      end
    end

    defp seed_retained_count_outcomes(source, history) do
      [owner, member] = history["people"]
      %{frozen: frozen, bounced: bounced} = history["count_fixtures"]
      assert {:ok, store} = Store.open_relay(source)

      {engine, :ok, touched} = Engine.with_touches(store.engine, fn engine ->
        frozen_key = {frozen, member}
        bounced_key = {bounced, member}
        frozen_engine = SharedMessages.freeze_departures(engine, history["organization_id"], MapSet.new([member]))
        assert %{frozen: %{revision: 1}} = frozen_recipient = Map.fetch!(frozen_engine.shared_recipients, frozen_key)

        reminder = %{revision: 1, accepted_at_ms: 10, selection: %{"due_at_ms" => 20},
          outcome: :unseen_interval_elapsed}
        bounced_recipient = engine.shared_recipients |> Map.fetch!(bounced_key) |> Map.put(:reminder, reminder)

        next =
          engine
          |> Engine.put_row(:shared_recipients, frozen_key, frozen_recipient)
          |> Engine.put_row(:shared_recipients, bounced_key, bounced_recipient)

        {next, :ok}
      end)

      assert {:ok, store} =
        Store.commit(store, {engine, touched}, %{person: owner, actor: "fixture", action: "shared_counts_history"})
      assert :ok = Store.close(store)
    end

    defp verify_staged_shared_counts(env, history) do
      [_owner, member] = history["people"]
      organizations = MapSet.new([history["organization_id"]])

      with_migrator(env, fn ->
        for kind <- [:frozen, :bounced] do
          id = Map.fetch!(history["count_fixtures"], kind)
          assert {:ok, %{rows: [[body]]}} = Transaction.query(
            "SELECT attributes FROM harklight.message_recipients WHERE message_id=$1 AND person_id=$2",
            [id, member]
          )
          assert {:ok, recipient} = Attributes.decode(body)
          case kind do
            :frozen -> assert %{frozen: %{revision: 1}} = recipient
            :bounced -> assert SharedReminders.bounced?(recipient)
          end
        end

        assert {:ok, {nil, _revisions, _buckets} = build} =
          Transaction.snapshot(fn -> SharedCounts.capture(member) end)
        assert {:error, :fixture_interruption} = Transaction.run([], fn _ ->
          assert {:ok, :published} = SharedCounts.publish(member, build)
          {:error, :fixture_interruption}
        end)

        assert {:ok, {nil, _revisions, _buckets}} =
          Transaction.snapshot(fn -> SharedCounts.capture(member) end)
        assert {:ok, :published} = SharedCountsBackfill.backfill_person(member)
        assert {:ok, :ready} = SharedCountsBackfill.backfill_person(member)

        for {groups?, expected} <- [{false, 1}, {true, 2}] do
          assert {:ok, ^expected} =
            Transaction.snapshot(fn -> SharedCounts.scan(member, groups?, organizations) end)
          assert {:ok, ^expected} =
            Transaction.snapshot(fn -> SharedCounts.read(member, groups?, organizations) end)
        end

        # An import preserves the historical group in the encoded attributes
        # even when the corresponding SQL group reference is absent.
        assert {:error, :fixture_rollback} = Transaction.run([], fn _ ->
          assert {:ok, %{num_rows: 1}} = Transaction.query(
            "UPDATE harklight.messages SET group_id=NULL WHERE kind='shared' AND group_id=$1",
            [history["group_id"]]
          )
          assert {:ok, %{num_rows: 1}} = Transaction.query(
            "DELETE FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
            [SharedCounts.family(), Attributes.key(member)]
          )
          assert {:ok, {nil, _revisions, _buckets} = deleted_group} = SharedCounts.capture(member)
          assert {:ok, :published} = SharedCounts.publish(member, deleted_group)
          assert {:ok, 2} = SharedCounts.scan(member, false, organizations)
          assert {:ok, 2} = SharedCounts.read(member, false, organizations)
          assert {:ok, 0} = SharedCounts.read(member, true, MapSet.new())
          {:error, :fixture_rollback}
        end)
      end)
    end

    defp verify_tampered_summary_rejected(env, history, args, receipt, validation_sha) do
      [_owner, member] = history["people"]
      key = [SharedCounts.family(), Attributes.key(member)]
      statement = "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2"

      original = with_migrator(env, fn ->
        assert {:ok, %{rows: [[body]]}} = Transaction.query(
          "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2", key
        )
        assert {:ok, {revisions, buckets}} = Attributes.decode(body)
        tampered = Map.update!(buckets, {history["organization_id"], false}, &(&1 + 1))
        assert {:ok, %{num_rows: 1}} =
          Transaction.query(statement, key ++ [Attributes.encode({revisions, tampered})])
        body
      end)

      try do
        assert {:error, {:validation_comparison_failed, "catalog", :shared_count_coverage_mismatch}} =
          CLI.run(["validate" | args])
        assert {:ok, %{"phase" => "validated", "validation_sha256" => ^validation_sha}} =
          CLI.run(["status", "--receipt", receipt])
      after
        with_migrator(env, fn ->
          assert {:ok, %{num_rows: 1}} = Transaction.query(statement, key ++ [original])
        end)
      end
    end

    defp fixture_material(root, fixture, person) do
      certs = Path.join(fixture.root, "certs")
      File.mkdir!(Path.join(root, "tls"))

      configuration =
        Enum.map_join(
          [{"CERTFILE", "server.pem"}, {"KEYFILE", "server.key"}, {"CACERTFILE", "ca.pem"}],
          "\n",
          fn {variable, file} -> "ATTENTION_SERVER_#{variable}='#{Path.join(certs, file)}'" end
        )

      destinations = %{
        "server.env" => private_file(root, "server.env", configuration),
        "person-id" => private_file(root, "person-id", person <> "\n"),
        "owner/identity.pem" => Path.join(certs, "expired.pem"),
        "owner/identity.key" => Path.join(certs, "expired.key"),
        "tls/server.pem" => Path.join(certs, "server.pem"),
        "tls/server.key" => Path.join(certs, "server.key"),
        "tls/server.csr" => private_file(root, "tls/server.csr", "synthetic auxiliary bytes"),
        "tls/server.ext" => private_file(root, "tls/server.ext", "synthetic auxiliary bytes"),
        "tls/ca.pem" => Path.join(certs, "ca.pem"),
        "tls/ca.key" => Path.join(certs, "ca.key")
      }

      Enum.each(destinations, fn {_path, destination} -> File.chmod!(destination, 0o600) end)
      destinations
    end

    defp fixture_env(root) do
      uri = URI.parse(System.fetch_env!("HARKLIGHT_MIGRATION_TEST_URL"))
      assert uri.host in ["localhost", "127.0.0.1"]

      %{
        "HARKLIGHT_MIGRATOR_URL" =>
          "postgres://harklight_migrator@127.0.0.1:#{uri.port}/migration_serve",
        "HARKLIGHT_MIGRATOR_PASSWORD_FILE" =>
          private_file(root, "migrator-password", "synthetic-cli-password"),
        "ATTENTION_SERVER_POSTGRES_URL" =>
          "postgres://harklight@127.0.0.1:#{uri.port}/migration_serve",
        "ATTENTION_SERVER_POSTGRES_PASSWORD_FILE" =>
          private_file(root, "runtime-password", "synthetic-runtime-password")
      }
    end

    defp private_file(root, name, contents) do
      path = Path.join(root, name)
      File.write!(path, contents)
      File.chmod!(path, 0o600)
      path
    end

    defp grant_runtime!(env) do
      with_migrator(env, fn ->
        for sql <- [
              "GRANT USAGE ON SCHEMA harklight TO harklight",
              "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA harklight TO harklight",
              """
              REVOKE INSERT, UPDATE, DELETE ON harklight.import_state, harklight.server_identity,
                harklight.schema_migrations, harklight.serve_publication FROM harklight
              """
            ] do
          assert {:ok, _} = Transaction.query(sql, [])
        end
      end)
    end

    defp verify_material_alias_refused(destinations, serve_args) do
      first = destinations["tls/server.csr"]
      second = destinations["tls/server.ext"]
      bytes = File.read!(second)
      File.rm!(second)
      File.ln!(first, second)

      try do
        assert {:error, :installed_material_mismatch} = CLI.run(["prepare-serve" | serve_args])
      after
        File.rm!(second)
        File.write!(second, bytes)
        File.chmod!(second, 0o600)
      end
    end

    defp verify_stale_preparation_refused(env, prepare, activate) do
      with_migrator(env, fn ->
        assert {:ok, %{rows: [[person]]}} =
                 Transaction.query(
                   """
                   SELECT person_id FROM harklight.messages WHERE kind='ordinary' ORDER BY person_id LIMIT 1
                   """,
                   []
                 )

        family = InboxRanks.state_family()
        address = Attributes.key(person)
        assert :ok = InboxRanks.require_order(person)
        update = "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2"

        assert {:ok, %{num_rows: 1}} =
                 Transaction.query(update, [family, address, Attributes.encode(false)])

        try do
          assert {:error, :rank_projection_unavailable} = CLI.run(prepare)
          assert {:error, :rank_projection_unavailable} = CLI.run(activate)
        after
          assert {:ok, %{num_rows: 1}} =
                   Transaction.query(update, [family, address, Attributes.encode(true)])
        end
      end)
    end

    defp verify_ineligible_basis_refused(env, person, prepare, activate) do
      with_migrator(env, fn ->
        assert {:ok, %{attributes: settings}} = Settings.for_person(person, true)
        assert Map.get(settings, :algorithm_choices, "baseline") == "baseline"
        assert PrepareBulkSeen.available?(person)
        assert {:ok, view} = SelectedRankView.state(person)

        address = Attributes.key(person)
        preparation = PrepareBulkSeen.family()
        basis = SelectedRankView.runtime_family()

        assert {:ok, %{rows: [[prior]]}} =
                 Transaction.query(
                   """
                   SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
                   """,
                   [preparation, address]
                 )

        assert {:ok, {identity, result}} = Attributes.decode(prior)

        change = "UPDATE harklight.compatibility_facts SET body=$3 WHERE family=$1 AND address=$2"

        set_basis = fn entries ->
          body = Attributes.encode({view.import, view.source, view.revision + 1, entries})

          assert {:ok, %{num_rows: 1}} =
                   Transaction.query(
                     """
                     INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)
                     ON CONFLICT (family,address) DO UPDATE SET body=excluded.body
                     """,
                     [basis, address, body]
                   )
        end

        try do
          set_basis.(:jev_fallback)
          refute PrepareBulkSeen.available?(person)
          assert {:error, :rank_projection_unavailable} = CLI.run(prepare)
          assert {:error, :rank_projection_unavailable} = CLI.run(activate)

          # A missing effective basis only qualifies a verified baseline account.
          set_basis.(nil)

          for outcome <- ["verified", "reconciled"] do
            body =
              Attributes.encode(
                {identity, %{result | "outcome" => outcome, "order_changed" => false}}
              )

            assert {:ok, %{num_rows: 1}} = Transaction.query(change, [preparation, address, body])

            if outcome == "verified" do
              assert PrepareBulkSeen.available?(person)
              assert {:ok, %{"phase" => "validated"}} = CLI.run(prepare)
            else
              refute PrepareBulkSeen.available?(person)
              assert {:error, :rank_projection_unavailable} = CLI.run(prepare)
              assert {:error, :rank_projection_unavailable} = CLI.run(activate)
            end
          end
        after
          assert {:ok, %{num_rows: 1}} = Transaction.query(change, [preparation, address, prior])

          if view.body do
            assert {:ok, %{num_rows: 1}} = Transaction.query(change, [basis, address, view.body])
          else
            assert {:ok, %{num_rows: 1}} =
                     Transaction.query(
                       """
                       DELETE FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
                       """,
                       [basis, address]
                     )
          end
        end
      end)
    end

    defp switch_to_fallback(env, person) do
      with_migrator(env, fn ->
        assert {:ok, %{rows: [[key]]}} =
                 Transaction.query(
                   """
                   SELECT key FROM harklight.principals WHERE person_id=$1 AND kind='owner' AND NOT revoked
                   """,
                   [person]
                 )

        authority = %{
          deployment_mode: :self_hosted,
          configured_owner_person: person,
          person: person,
          key: key
        }

        assert {:ok, %{algorithm_id: "jev-set"}} =
                 InstanceSettings.save(authority, {"jev-set", "", ""}, 2_000_000_000_000)

        assert {:ok, %{entries: :jev_fallback}} = SelectedRankView.state(person)
        assert PrepareBulkSeen.available?(person)
      end)
    end

    defp verify_phase_update_rollback(env, activate) do
      with_migrator(env, fn ->
        assert {:ok, _} =
                 Transaction.query(
                   """
                   CREATE FUNCTION harklight.fixture_refuse_activation() RETURNS trigger LANGUAGE plpgsql AS $$
                   BEGIN
                     IF EXISTS (SELECT 1 FROM harklight.serve_publication WHERE import_id=NEW.import_id) THEN
                       RETURN NULL;
                     END IF;
                     RETURN NEW;
                   END;
                   $$
                   """,
                   []
                 )

        assert {:ok, _} =
                 Transaction.query(
                   """
                   CREATE TRIGGER fixture_refuse_activation BEFORE UPDATE OF phase ON harklight.import_state
                   FOR EACH ROW WHEN (NEW.phase = 'active') EXECUTE FUNCTION harklight.fixture_refuse_activation()
                   """,
                   []
                 )

        try do
          assert {:error, :serve_publication_failed} = CLI.run(activate)

          assert {:ok, %{rows: [[0]]}} =
                   Transaction.query("SELECT count(*) FROM harklight.serve_publication", [])
        after
          assert {:ok, _} =
                   Transaction.query(
                     "DROP TRIGGER fixture_refuse_activation ON harklight.import_state",
                     []
                   )

          assert {:ok, _} =
                   Transaction.query("DROP FUNCTION harklight.fixture_refuse_activation()", [])
        end
      end)
    end

    defp with_migrator(env, operation) do
      {:ok, options} = Connection.options(env, :local)
      Connection.with_repo(options, operation)
    end
  end
end
