# Seed an empty, disposable Step 2 schema from the load driver's seat manifest.
# Run with the Server disabled and a local setup connection. The normal
# PostgresServer startup subsequently uses the separate runtime role.
defmodule HarklightPerf.PostgresSeed do
  alias AttentionServer.{DeviceIdentity, JSON}

  alias AttentionServer.Repository.Postgres.{
    Attributes,
    Config,
    InboxCounts,
    InboxRanks,
    Repo,
    Schema,
    ServePublication,
    Transaction
  }

  def run(root, build_info, archive_sha256) do
    fields =
      for line <- File.stream!(build_info),
          [key, value] <- [line |> String.trim_trailing() |> String.split("=", parts: 2)],
          key in ["source_commit", "version"],
          into: %{} do
        {key, value}
      end

    %{"source_commit" => _, "version" => _} = fields
    candidate = Map.put(fields, "archive_sha256", archive_sha256)

    env = System.get_env()
    {:ok, opts} = Config.postgres_options(env, :local)
    {:ok, _} = Repo.start_link(Keyword.put(opts, :name, Repo))
    :ok = Transaction.verify_schema()
    {:ok, seats} = JSON.decode_line(File.read!(Path.join(root, "seats.json")))
    tls = Path.join(root, "server/tls")

    {:ok, publication} =
      Transaction.run([], fn _ ->
        {:ok, %{rows: [[0]]}} = Transaction.query("SELECT count(*) FROM harklight.people", [])
        digest = :crypto.hash(:sha256, "Harklight Step 2 synthetic fixture")

        exec(
          "INSERT INTO harklight.server_identity (instance_id,cursor_signing_key,cursor_epoch) VALUES ($1,$2,1)",
          [
            "step2-fixture",
            :crypto.strong_rand_bytes(32)
          ]
        )

        exec(
          "INSERT INTO harklight.import_state (import_id,source_sha256,schema_sha256,phase) VALUES ($1,$2,$3,'loading')",
          [
            "step2-fixture",
            digest,
            Schema.digest()
          ]
        )

        inactive_seats =
          seats
          |> Enum.map(&Map.fetch!(&1, "org"))
          |> Enum.uniq()
          |> Enum.flat_map(fn org -> Enum.map(5..9, &"inactive-org#{org}-seat#{&1}") end)

        Enum.each(inactive_seats, &insert_person(&1, "STOPPED"))
        Enum.each(seats, &seed_account(&1, tls))
        exec("UPDATE harklight.import_state SET phase='validated',manifest_sha256=$1", [digest])
        {:ok, state} = ServePublication.state(true)
        people = Enum.sort(Enum.map(seats, &Map.fetch!(&1, "person")))
        proof = ServePublication.prepare(state, digest, people)
        :ok = ServePublication.write(state, proof)
        {:ok, ServePublication.document(state, proof)}
      end)

    private = Path.join(root, "postgres-serve")
    File.mkdir!(private)
    File.chmod!(private, 0o700)
    identity = Path.join(private, "serve-identity.json")

    File.write!(
      identity,
      JSON.encode!(%{
        "contract_version" => 1,
        "possibly_served" => true,
        "publication" => publication,
        "candidate" => candidate
      })
    )

    File.chmod!(identity, 0o600)
    IO.puts(identity)
  end

  defp seed_account(%{"person" => person, "sender" => agent, "devices" => devices}, tls) do
    insert_person(person, "RESTORED")
    fact("client_rank_state", person, true)
    fact(InboxRanks.state_family(), person, true)
    fact(InboxCounts.family(), person, 0)

    agent = insert_device(person, agent, tls)

    exec(
      "INSERT INTO harklight.sender_grants (principal_key,pattern) VALUES ($1,'app:capacity-fixture')",
      [agent]
    )

    for name <- devices do
      device = insert_device(person, name, tls)
      fact("device_subscription_heads", {person, device}, 1)
      fact("device_subscription_senders", {person, device, 1, "app:capacity-fixture"}, true)
    end
  end

  defp insert_person(person, state),
    do: exec("INSERT INTO harklight.people (id,delivery_state) VALUES ($1,$2)", [person, state])

  defp insert_device(person, name, tls) do
    [{:Certificate, der, :not_encrypted}] =
      :public_key.pem_decode(File.read!(Path.join(tls, name <> ".pem")))

    {:ok, key} = DeviceIdentity.from_certificate(der)

    exec(
      "INSERT INTO harklight.principals (key,person_id,kind,revision) VALUES ($1,$2,'device',1)",
      [
        key,
        person
      ]
    )

    key
  end

  defp fact(family, address, body) do
    exec("INSERT INTO harklight.compatibility_facts (family,address,body) VALUES ($1,$2,$3)", [
      family,
      Attributes.key(address),
      Attributes.encode(body)
    ])
  end

  defp exec(sql, params) do
    {:ok, _} = Transaction.query(sql, params)
    :ok
  end
end

HarklightPerf.PostgresSeed.run(
  System.fetch_env!("CAL_STATE"),
  System.fetch_env!("CAL_BUILD_INFO"),
  System.fetch_env!("CAL_ARCHIVE_SHA256")
)
