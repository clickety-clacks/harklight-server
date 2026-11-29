if System.get_env("HARKLIGHT_MIGRATION_TEST_URL") do
  Code.require_file("../scripts/compatibility/scenarios.exs", __DIR__)

  defmodule AttentionServer.Migration.CLIPipelineTest do
    use ExUnit.Case, async: false
    alias AttentionServer.{CompatibilityScenarios, JSON}
    alias AttentionServer.ClientAPI.Router
    alias AttentionServer.Migration.{CLI, ImportPipeline}

    @tag timeout: 600_000
    test "command path prepares an empty owned database, resumes and validates without activation" do
      root = Path.join(System.tmp_dir!(), "migration-cli-#{System.unique_integer([:positive])}")
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      fixture = CompatibilityScenarios.fixture(Path.join(root, "source"))
      {:ok, relay} = CompatibilityScenarios.start(fixture)
      {history, shared_profiles, group_views} = try do
        history = CompatibilityScenarios.run(relay, fixture)
        opts = Router.init(relay: relay, auth: :device)
        assert %{status: 200, resp_body: page} =
                 Router.call(device_conn(fixture, :phone, "/v2/inbox?limit=1"), opts)
        assert {:ok, %{"items" => [_], "counts" => counts}} = JSON.decode_line(page <> "\n")
        assert counts == history["baseline_final"]["counts"]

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
        {history, shared_profiles, group_views}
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
      original = File.read!(source)
      bundle = Path.join(root, "bundle")
      receipt = Path.join(root, "receipt.json")
      assert {:ok, %{"bundle_version" => 2}} = CLI.run(["export", "--source", source, "--output", bundle,
        "--supervisor", "synthetic fixture", "--stopped-evidence", "fixture Relay stopped", "--material-map", map])
      assert {:ok, _} = CLI.run(["verify", bundle])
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
        stable_digest = verify_inbox_extensions(bundle, receipt)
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
        assert {:ok, ^validated} = CLI.run(["validate" | args])
        assert {:ok, %{"phase" => "validated"}} = CLI.run(["status", "--receipt", receipt])
        assert {:ok, resumed} = CLI.run(["import" | args])
        assert resumed["phase"] == "validated" and resumed["validation_sha256"] == validated["validation_sha256"]
        assert resumed["material"] == validated["material"]
        assert {:ok, %{"migration_ready" => false}} = CLI.run(["capabilities"])
        assert {:error, :invalid_arguments} = CLI.run(["activate", "--receipt", receipt])
        verify_device_reads(fixture, history, shared_profiles, group_views, uri.port, password)
      after
        Enum.each(previous, fn {key, value} ->
          if is_nil(value), do: System.delete_env(key), else: System.put_env(key, value)
        end)
      end
      assert File.read!(source) == original
      assert {:ok, _} = CLI.run(["verify", bundle])
    end

    defp verify_inbox_extensions(bundle, receipt) do
      alias AttentionServer.Migration.{Connection, ImportInboxCounts, ImportInboxRanks, ImportReceipt, ImportSession, ValidationReport}
      alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks}

      assert {:ok, identity} = ImportReceipt.open(receipt, bundle)
      assert {:ok, options} = Connection.options(System.get_env())
      staging = ImportPipeline.material_root(receipt)

      Connection.with_options(options, fn db ->
        assert {:ok, %{"report" => report, "sha256" => digest}} =
                 ValidationReport.run(db, identity, bundle, staging)

        assert {:error, :synthetic_legacy} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: facts}} = ImportSession.query(tx,
            "DELETE FROM harklight.compatibility_facts WHERE family=ANY($1::text[])",
            [[InboxCounts.family() | ImportInboxRanks.fact_families()]])
          assert facts > 0
          assert {:ok, %{num_rows: 3}} = ImportSession.query(tx,
            "DELETE FROM harklight.import_checkpoints WHERE family=ANY($1::text[])",
            [[ImportInboxCounts.checkpoint_family() | ImportInboxRanks.checkpoint_families()]])
          assert {:ok, %{"report" => ^report, "sha256" => ^digest}} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          verify_empty_rank_extension(tx, identity, Path.dirname(bundle))
          Postgrex.rollback(tx, :synthetic_legacy)
        end)

        assert {:error, :synthetic_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: count}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body='{}'::jsonb WHERE family=$1",
            [InboxRanks.order_family()])
          assert count > 0
          assert {:error, :inbox_rank_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_corruption)
        end)

        assert {:error, :synthetic_checkpoint_loss} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: 1}} = ImportSession.query(tx,
            "DELETE FROM harklight.import_checkpoints WHERE import_id=$1 AND family=$2",
            [identity.id, "ordinary-inbox/client_ranks/v1"])
          assert {:error, :inbox_rank_coverage_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_checkpoint_loss)
        end)

        assert {:error, :synthetic_count_corruption} = Postgrex.transaction(db, fn tx ->
          assert {:ok, %{num_rows: 2}} = ImportSession.query(tx,
            "UPDATE harklight.compatibility_facts SET body=$2 WHERE family=$1",
            [InboxCounts.family(), AttentionServer.Repository.Postgres.Attributes.encode(999)])
          assert {:error, :inbox_count_fact_mismatch} =
                   ValidationReport.in_transaction(tx, identity, bundle, staging)
          Postgrex.rollback(tx, :synthetic_count_corruption)
        end)

        digest
      end)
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

    defp verify_device_reads(fixture, history, shared_profiles, group_views, port, password_file) do
      alias AttentionServer.Repository.Postgres.{InboxCounts, InboxRanks, Repo, Transaction}

      start_supervised!({Repo, hostname: "127.0.0.1", port: port,
        username: "harklight_migrator", password: File.read!(password_file), database: "migration_cli"})
      assert {:error, :postgres_not_active} = Transaction.verify_ready()
      opts = Router.init(relay: nil, repository: :postgres, auth: :device,
        deployment_mode: :self_hosted, shared_messages: true, groups: true)

      for {role, role_name} <- [{:phone, "phone"}, {:other, "other"}] do
        row = Enum.find(history["observations"], &(&1["role"] == role_name and &1["path"] == "/v2/me"))
        assert row["headers"] == []
        assert %{status: 200, resp_body: body} = Router.call(device_conn(fixture, role, "/v2/me"), opts)
        assert {:ok, observed} = JSON.decode_line(body <> "\n")
        assert observed == row["body"], inspect(CompatibilityScenarios.differences(row["body"], observed))

        assert %{status: 200, resp_body: body} =
                 Router.call(device_conn(fixture, role, "/v2/me", "shared_messages,groups"), opts)
        assert {:ok, shared} = JSON.decode_line(body <> "\n")
        assert shared == shared_profiles[role]

        group = Enum.find(history["observations"], &(&1["role"] == role_name and &1["path"] == "/v2/groups"))
        assert group["headers"] == [["harklight-features", "shared_messages,groups"]]
        assert %{status: 200, body: groups, etag: [etag]} = group_views[{role, "shared_messages,groups"}]
        assert groups == group["body"]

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

      assert {:error, :postgres_not_active} = Transaction.verify_ready()
    end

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
