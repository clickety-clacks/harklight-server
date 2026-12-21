defmodule AttentionServer.CompanyObservations do
  @moduledoc false
  alias AttentionServer.{BrowserAuth, Clock}
  alias AttentionServer.Store.RecordTable
  alias Exqlite.Sqlite3
  @interval_ms 30 * 60 * 1_000

  def interval_ms, do: @interval_ms

  def ensure_tables(db) do
    Sqlite3.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_company_observations (
      issuer TEXT NOT NULL, subject TEXT NOT NULL, person_id TEXT NOT NULL,
      next_due_ms INTEGER NOT NULL, claim_id TEXT, settings_revision INTEGER NOT NULL,
      proof_revision INTEGER NOT NULL, last_attempt_ms INTEGER, outcome TEXT,
      PRIMARY KEY (issuer, subject)
    );
    """)
  end

  def claim(db, identities, revision, now) do
    RecordTable.transaction(db, fn ->
      with :ok <- ensure_tables(db),
           :ok <- prepare(db, identities, revision, now),
           {:ok, rows} <-
             RecordTable.select(
               db,
               "SELECT issuer, subject, person_id, proof_revision FROM harklight_company_observations WHERE next_due_ms <= ? AND settings_revision = ? ORDER BY next_due_ms, issuer, subject",
               [now, revision]
             ) do
        eligible = MapSet.new(identities, &{&1.issuer, &1.subject, &1.person_id})

        case Enum.find(rows, fn [issuer, subject, person, _] ->
               MapSet.member?(eligible, {issuer, subject, person})
             end) do
          nil ->
            {:ok, nil}

          [issuer, subject, person, proof] ->
            claim = %{
              issuer: issuer,
              subject: subject,
              person_id: person,
              claim_id: BrowserAuth.new_secret(),
              settings_revision: revision,
              proof_revision: proof
            }

            with :ok <-
                   RecordTable.run(
                     db,
                     "UPDATE harklight_company_observations SET next_due_ms = ?, claim_id = ?, last_attempt_ms = ?, outcome = NULL WHERE issuer = ? AND subject = ?",
                     [now + @interval_ms, claim.claim_id, now, issuer, subject]
                   ),
                 do: {:ok, claim}
        end
      end
    end)
  end

  defp prepare(db, identities, revision, now) do
    Enum.reduce_while(identities, :ok, fn identity, :ok ->
      next_due = now + :erlang.phash2({identity.issuer, identity.subject}, @interval_ms)

      result =
        RecordTable.run(
          db,
          """
          INSERT INTO harklight_company_observations VALUES (?, ?, ?, ?, NULL, ?, 0, NULL, NULL)
          ON CONFLICT(issuer, subject) DO UPDATE SET person_id = excluded.person_id,
            next_due_ms = excluded.next_due_ms, claim_id = NULL,
            settings_revision = excluded.settings_revision, outcome = NULL
          WHERE person_id != excluded.person_id OR settings_revision != excluded.settings_revision
          """,
          [identity.issuer, identity.subject, identity.person_id, next_due, revision]
        )

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  def current?(db, claim) do
    with {:ok, [[1]]} <-
           RecordTable.select(
             db,
             "SELECT 1 FROM harklight_company_observations WHERE issuer = ? AND subject = ? AND person_id = ? AND claim_id = ? AND settings_revision = ? AND proof_revision = ?",
             [
               claim.issuer,
               claim.subject,
               claim.person_id,
               claim.claim_id,
               claim.settings_revision,
               claim.proof_revision
             ]
           ),
         do: true,
         else: (_ -> false)
  end

  def finish(db, claim, outcome) do
    RecordTable.run(
      db,
      "UPDATE harklight_company_observations SET outcome = ?, claim_id = NULL WHERE issuer = ? AND subject = ? AND claim_id = ? AND proof_revision = ?",
      [Atom.to_string(outcome), claim.issuer, claim.subject, claim.claim_id, claim.proof_revision]
    )
  end

  # An unsupported/unobserved identity creates no observation record. A newer
  # validated member proof supersedes only a record that already exists.
  def proved(db, identity, person, now \\ Clock.now_ms()) do
    case RecordTable.select(
           db,
           "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'harklight_company_observations'"
         ) do
      {:ok, []} ->
        :ok

      {:ok, [[1]]} ->
        RecordTable.run(
          db,
          "UPDATE harklight_company_observations SET proof_revision = proof_revision + 1, claim_id = NULL, next_due_ms = ?, outcome = 'interactive_proof' WHERE issuer = ? AND subject = ? AND person_id = ?",
          [now + @interval_ms, identity.issuer, identity.subject, person]
        )

      error ->
        error
    end
  end
end
