if System.get_env("HARKLIGHT_MIGRATION_TEST_URL") do
  Code.require_file("../scripts/compatibility/scenarios.exs", __DIR__)

  defmodule AttentionServer.Migration.ServeTest do
    use ExUnit.Case, async: false

    alias AttentionServer.{CompatibilityScenarios, JSON}
    alias AttentionServer.Migration.{CLI, Connection}
    alias AttentionServer.Repository.Postgres.Transaction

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
          CompatibilityScenarios.run(relay, fixture)
        after
          GenServer.stop(relay)
        end

      destinations = fixture_material(root, fixture, hd(history["people"]))
      material_map = private_file(root, "material-map.json", JSON.encode!(destinations))
      source = Path.join(fixture.root, "relay.sqlite3")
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
      previous = Map.new(Map.keys(env), &{&1, System.get_env(&1)})
      System.put_env(env)

      try do
        args = ["--bundle", bundle, "--receipt", receipt]
        assert {:ok, %{"phase" => "loading"}} = CLI.run(["import" | args])
        assert {:ok, validated} = CLI.run(["validate" | args])
        validation_sha = validated["validation_sha256"]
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

        assert {:ok,
                %{
                  "phase" => "validated",
                  "applicable_accounts" => accounts,
                  "serve_validation_sha256" => digest
                } = prospective} = CLI.run(["prepare-serve" | serve_args])

        assert accounts > 0
        assert digest != validation_sha
        assert {:ok, ^prospective} = CLI.run(["prepare-serve" | serve_args])
        assert {:ok, ^status} = CLI.run(status_args)

        wrong_args = serve_args ++ ["--prepared-sha256", String.duplicate("0", 64)]
        assert {:error, :serve_publication_mismatch} = CLI.run(["activate" | wrong_args])
        assert {:ok, ^status} = CLI.run(status_args)

        # Drop the activation acknowledgement and check from an independent
        # runtime login against the complete prospective publication.
        activate = ["activate" | serve_args ++ ["--prepared-sha256", digest]]
        assert {:ok, %{"phase" => "active"}} = CLI.run(activate)
        expected = Map.drop(prospective, ["phase", "command"])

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

    defp fixture_material(root, fixture, person) do
      certs = Path.join(fixture.root, "certs")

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
        "ATTENTION_SERVER_STORE_BACKEND" => "postgres",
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
      {:ok, options} = Connection.options(env)

      Connection.with_repo(options, fn ->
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
  end
end
