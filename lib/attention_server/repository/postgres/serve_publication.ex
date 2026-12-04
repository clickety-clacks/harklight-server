defmodule AttentionServer.Repository.Postgres.ServePublication do
  @moduledoc false

  alias AttentionServer.Migration.ImportReceipt
  alias AttentionServer.Repository.Postgres.{Attributes, RuntimeRole, Schema, Transaction}

  @state """
  SELECT i.import_id, i.source_sha256, i.schema_sha256, i.manifest_sha256, i.phase,
         s.instance_id, s.cursor_epoch, s.cursor_signing_key,
         p.contract_version, p.schema_version, p.applicable_accounts, p.runtime_role, p.serve_mode,
         p.serve_validation_sha256, p.installed_material_sha256, p.server_identity_sha256
  FROM harklight.import_state i
  JOIN harklight.server_identity s ON s.singleton
  LEFT JOIN harklight.serve_publication p ON p.import_id = i.import_id
  WHERE i.singleton
  """

  def state(lock? \\ false) do
    read_state(&Transaction.query/2, lock?)
  end

  defp read_state(query, lock?) do
    sql = if lock?, do: @state <> " FOR UPDATE OF i", else: @state

    case query.(sql, []) do
      {:ok, %{rows: [[id, source, schema, validation, phase, instance, epoch, key | stored]]}} ->
        server_identity = hash({"harklight-server-identity", 1, instance, epoch, key})

        with {:ok, proof} <- stored_proof(stored, server_identity) do
          {:ok,
           %{
             identity: %{id: id, source: source, schema: schema},
             validation: validation,
             phase: phase,
             server_identity: server_identity,
             proof: proof
           }}
        end

      {:ok, %{rows: []}} ->
        {:error, :serve_identity_unavailable}

      _ ->
        {:error, :serve_publication_unavailable}
    end
  end

  def runtime_state(query \\ &Transaction.query/2) do
    schema_digest = Schema.digest()

    with :ok <- RuntimeRole.verify(query),
         :ok <- Transaction.verify_schema(query),
         {:ok, %{identity: %{schema: ^schema_digest}, validation: validation} = state}
         when is_binary(validation) <- read_state(query, false) do
      case state do
        %{phase: "validated", proof: nil} -> {:ok, state}
        %{phase: "active", proof: proof} when is_map(proof) -> {:ok, state}
        _ -> {:error, :serve_publication_mismatch}
      end
    else
      {:ok, _} -> {:error, :serve_identity_mismatch}
      error -> error
    end
  end

  def verify_active(query, expected) do
    case runtime_state(query) do
      {:ok, %{phase: "active", proof: proof} = state} ->
        if document(state, proof) === expected,
          do: :ok,
          else: {:error, :serve_publication_mismatch}

      {:ok, _} ->
        {:error, :postgres_not_active}

      {:error, _} = error ->
        error
    end
  end

  defp stored_proof([nil, nil, nil, nil, nil, nil, nil, nil], _server_identity),
    do: {:ok, nil}

  defp stored_proof(
         [1, version, count, "harklight", "isolated", serve, material, expected],
         expected
       ) do
    if version == Schema.version() do
      {:ok, %{serve: serve, material: material, accounts: count}}
    else
      {:error, :unsupported_schema}
    end
  end

  defp stored_proof(_, _), do: {:error, :serve_publication_mismatch}

  def prepare(state, material, accounts) do
    identity = state.identity

    serve =
      hash({
        "harklight-postgres-serve",
        1,
        identity.id,
        identity.source,
        identity.schema,
        Schema.version(),
        state.validation,
        material,
        state.server_identity,
        "harklight",
        "isolated",
        accounts
      })

    %{serve: serve, material: material, accounts: length(accounts)}
  end

  def write(%{phase: "validated", proof: nil} = state, proof) do
    with {:ok, %{num_rows: 1}} <-
           Transaction.query(
             """
             INSERT INTO harklight.serve_publication
               (contract_version, import_id, schema_version, serve_validation_sha256,
                installed_material_sha256, server_identity_sha256, applicable_accounts,
                runtime_role, serve_mode)
             VALUES (1, $1, $2, $3, $4, $5, $6, 'harklight', 'isolated')
             """,
             [
               state.identity.id,
               Schema.version(),
               proof.serve,
               proof.material,
               state.server_identity,
               proof.accounts
             ]
           ),
         {:ok, %{num_rows: 1}} <-
           Transaction.query(
             """
             UPDATE harklight.import_state SET phase = 'active'
             WHERE singleton AND import_id = $1 AND phase = 'validated' AND manifest_sha256 = $2
             """,
             [state.identity.id, state.validation]
           ) do
      :ok
    else
      _ -> {:error, :serve_publication_failed}
    end
  end

  def document(state, nil) do
    state.identity
    |> ImportReceipt.document()
    |> Map.put("validation_sha256", hex(state.validation))
  end

  def document(state, proof) do
    Map.merge(document(state, nil), %{
      "schema_version" => Schema.version(),
      "serve_validation_sha256" => hex(proof.serve),
      "installed_material_sha256" => hex(proof.material),
      "server_identity_sha256" => hex(state.server_identity),
      "applicable_accounts" => proof.accounts,
      "runtime_role" => "harklight",
      "serve_mode" => "isolated"
    })
  end

  def hash(value), do: :crypto.hash(:sha256, Attributes.key(value))

  defp hex(value), do: Base.encode16(value, case: :lower)
end
