defmodule AttentionServer.Migration.Serve do
  @moduledoc false

  alias AttentionServer.Migration.{
    Bundle,
    Connection,
    ImportReceipt,
    PrepareBulkSeen,
    VerifyMaterial
  }

  alias AttentionServer.Repository.Postgres.{
    Config,
    Repo,
    RuntimeRole,
    Schema,
    ServePublication,
    Transaction
  }

  def run(env, command, bundle, receipt, validation_sha, installed_receipt, prepared_sha \\ nil) do
    with {:ok, validation} <- digest(validation_sha),
         {:ok, expected} <- expected_digest(command, prepared_sha),
         {:ok, options} <- Connection.options(env, :local),
         {:ok, identity} <- ImportReceipt.load(receipt),
         true <- identity.schema == Schema.digest(),
         {:ok, manifest, summary} <- Bundle.verify(bundle),
         {:ok, source} <- digest(summary.sha256),
         true <- identity.source == source,
         {:ok, {material_manifest, bindings}} <-
           VerifyMaterial.installed(
             bundle,
             manifest,
             identity,
             receipt,
             validation_sha,
             installed_receipt
           ) do
      material =
        ServePublication.hash({"harklight-installed-material", 1, material_manifest, bindings})

      Connection.with_repo(options, fn ->
        publication_transaction(fn ->
          with {:ok, _} <- Transaction.query("SET LOCAL lock_timeout = '5s'", []),
               :ok <- Transaction.verify_schema(),
               :ok <- RuntimeRole.verify_migrator(),
               :ok <- RuntimeRole.verify_grants(),
               {:ok, %{identity: ^identity, validation: ^validation} = state} <-
                 ServePublication.state(true) do
            transition(command, state, material, expected)
          else
            {:ok, _} -> {:error, :serve_identity_mismatch}
            error -> error
          end
        end)
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :serve_identity_mismatch}
    end
  end

  def status(env, receipt) do
    with {:ok, identity} <- ImportReceipt.load(receipt),
         true <- identity.schema == Schema.digest(),
         {:ok, options} <- Config.postgres_options(env) do
      Connection.with_repo(options, fn ->
        Transaction.snapshot(fn ->
          with :ok <- RuntimeRole.verify(),
               :ok <- Transaction.verify_schema(),
               {:ok, %{identity: ^identity, validation: validation} = state}
               when is_binary(validation) <- ServePublication.state() do
            case state do
              %{phase: "validated", proof: nil} ->
                result("serve-status", "validated", state, nil)

              %{phase: "active", proof: proof} when is_map(proof) ->
                result("serve-status", "active", state, proof)

              _ ->
                {:error, :serve_publication_mismatch}
            end
          else
            {:ok, _} -> {:error, :serve_identity_mismatch}
            error -> error
          end
        end)
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :serve_identity_mismatch}
    end
  end

  defp publication_transaction(operation) do
    Repo.transaction(
      fn ->
        case operation.() do
          {:ok, result} -> result
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      timeout: 300_000,
      log: false
    )
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in [:serialization_failure, :deadlock_detected] ->
          {:error, :validation_retry_required}

        _ ->
          {:error, :serve_publication_unavailable}
      end

    DBConnection.ConnectionError ->
      {:error, :serve_publication_unavailable}
  end

  defp transition(command, %{phase: "validated", proof: nil} = state, material, expected) do
    with {:ok, accounts} <-
           PrepareBulkSeen.prepared_accounts(
             {state.identity.id, state.identity.source, state.validation}
           ) do
      proof = ServePublication.prepare(state, material, accounts)

      case command do
        "prepare-serve" -> result(command, "validated", state, proof)
        "activate" -> activate(state, proof, expected)
      end
    end
  end

  defp transition(
         "activate",
         %{phase: "active", proof: %{serve: expected, material: material} = proof} = state,
         material,
         expected
       ),
       do: result("activate", "active", state, proof)

  defp transition(_, _, _, _), do: {:error, :serve_publication_mismatch}

  defp activate(state, %{serve: expected} = proof, expected) do
    with :ok <- ServePublication.write(state, proof) do
      result("activate", "active", state, proof)
    end
  end

  defp activate(_, _, _), do: {:error, :serve_publication_mismatch}

  defp result(command, phase, state, proof),
    do:
      {:ok,
       Map.merge(ServePublication.document(state, proof), %{
         "command" => command,
         "phase" => phase
       })}

  defp expected_digest("prepare-serve", nil), do: {:ok, nil}
  defp expected_digest("activate", expected), do: digest(expected)
  defp expected_digest(_, _), do: {:error, :invalid_arguments}

  defp digest(<<_::binary-size(64)>> = input) do
    case Base.decode16(input, case: :lower) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :invalid_digest}
    end
  end

  defp digest(_), do: {:error, :invalid_digest}
end
