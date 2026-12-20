# Lossless staging only, into the isolated fixture's unpublished PostgreSQL DB.
alias AttentionServer.Migration.{Bundle, Frames, ImportSession, ImportTables, SourceTables}
alias AttentionServer.Repository.Postgres.{Attributes, Schema}
[bundle, url] = System.argv()
uri = URI.parse(url)
[user, password] = String.split(uri.userinfo, ":", parts: 2)

{:ok, db} =
  Postgrex.start_link(
    hostname: uri.host,
    port: uri.port || 5432,
    username: URI.decode(user),
    password: URI.decode(password),
    database: String.trim_leading(uri.path, "/")
  )

{:ok, manifest, summary} = Bundle.verify(bundle)

identity = %{
  id: "quota-catalog-fixture",
  source: Base.decode16!(summary.sha256, case: :lower),
  schema: Schema.digest()
}

{:ok, :claimed} = ImportSession.claim(db, identity)
:ok = ImportTables.run(db, identity, bundle)
:ok = ImportTables.run(db, identity, bundle)

for table <-
      ~w(storage_accounts storage_account_people storage_objects storage_object_refs storage_reservations storage_upload_objects storage_person_claims) do
  source = Map.fetch!(manifest.data.tables, table)

  {:ok, _} =
    Frames.fold(Path.join(bundle, source.file), source.summary, 0, fn values, count ->
      {:ok, address, _} = SourceTables.fact(table, values)

      {:ok, %{rows: [[body]]}} =
        ImportSession.query(
          db,
          "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
          [table, Attributes.key(address)]
        )

      {:ok, ^values} = Attributes.decode(body)
      {:ok, count + 1}
    end)
end

{:ok, %{rows: [["loading"]]}} =
  ImportSession.query(db, "SELECT phase FROM harklight.import_state", [])

:ok = GenServer.stop(db)

IO.puts(
  "quota catalog PostgreSQL staging: exact durable rows and replay preserved; destination remains unpublished/loading"
)
