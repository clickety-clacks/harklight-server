defmodule AttentionServer.AgentLogs do
  @moduledoc "Separate anonymous administrator-only feedback and intent records."
  alias AttentionServer.Store.RecordTable

  def table(:feedback), do: "harklight_feedback_log"
  def table(:intent), do: "harklight_intent_log"

  def append(nil, _kind, _tool, _text, _at), do: {:error, :storage_unavailable}

  def append(db, kind, tool, text, at) do
    with :ok <- ensure_table(db, kind) do
      RecordTable.run(db, "INSERT INTO #{table(kind)} (at_ms, tool, text) VALUES (?, ?, ?)", [
        at,
        tool,
        text
      ])
    end
  end

  def list(nil, _kind), do: {:error, :storage_unavailable}

  def list(db, kind) do
    with :ok <- ensure_table(db, kind),
         {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT at_ms, tool, text FROM #{table(kind)} ORDER BY at_ms, rowid",
             []
           ) do
      {:ok, Enum.map(rows, &Map.new(Enum.zip(~w(at_ms tool text), &1)))}
    end
  end

  defp ensure_table(db, kind) do
    RecordTable.run(
      db,
      "CREATE TABLE IF NOT EXISTS #{table(kind)} (at_ms INTEGER NOT NULL, tool TEXT NOT NULL, text TEXT NOT NULL)",
      []
    )
  end
end
