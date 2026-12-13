defmodule AttentionServer.AgentLogs do
  @moduledoc "Separate administrator-only feedback and intent records."
  alias AttentionServer.Store.RecordTable

  def table(:feedback), do: "harklight_feedback_log"
  def table(:intent), do: "harklight_intent_log"

  def append(nil, _kind, _engine, _principal, _tool, _text, _at),
    do: {:error, :storage_unavailable}

  def append(db, kind, engine, principal, tool, text, at) do
    device = Map.get(engine.devices, principal.key, %{})

    row = [
      AttentionServer.ConversationFiles.new_upload_id(),
      at,
      principal.person,
      principal.key,
      Map.get(device, :label) || principal.key,
      tool,
      text
    ]

    with :ok <- ensure_table(db, kind) do
      RecordTable.run(
        db,
        "INSERT INTO #{table(kind)} (id, at_ms, account, agent, agent_label, tool, text) VALUES (?, ?, ?, ?, ?, ?, ?)",
        row
      )
    end
  end

  def list(nil, _kind), do: {:error, :storage_unavailable}

  def list(db, kind) do
    with :ok <- ensure_table(db, kind),
         {:ok, rows} <-
           RecordTable.select(
             db,
             "SELECT id, at_ms, account, agent, agent_label, tool, text FROM #{table(kind)} ORDER BY at_ms, id",
             []
           ) do
      {:ok,
       Enum.map(rows, &Map.new(Enum.zip(~w(id at_ms account agent agent_label tool text), &1)))}
    end
  end

  defp ensure_table(db, kind) do
    RecordTable.run(
      db,
      "CREATE TABLE IF NOT EXISTS #{table(kind)} (id TEXT PRIMARY KEY, at_ms INTEGER NOT NULL, account TEXT NOT NULL, agent TEXT NOT NULL, agent_label TEXT NOT NULL, tool TEXT NOT NULL, text TEXT NOT NULL)",
      []
    )
  end
end
