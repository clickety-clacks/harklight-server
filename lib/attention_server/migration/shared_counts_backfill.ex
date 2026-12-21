defmodule AttentionServer.Migration.SharedCountsBackfill do
  @moduledoc false

  alias AttentionServer.Migration.Connection
  alias AttentionServer.Repository.Postgres.{Config, SharedCounts, Transaction}

  def run(env \\ System.get_env()) do
    with {:ok, options} <- Config.postgres_options(env) do
      Connection.with_repo(options, &backfill/0)
    end
  end

  # An explicit maintenance pass, shared by staged and already-active stores.
  # Each recipient is independent, so a retry keeps completed work.
  def backfill do
    with :ok <- Transaction.verify_schema(),
         {:ok, %{rows: [[true]]}} <-
           Transaction.query(
             "SELECT EXISTS (SELECT 1 FROM harklight.import_state WHERE singleton AND phase IN ('validated', 'active'))",
             []
           ),
         {:ok, %{rows: people}} <- Transaction.query("SELECT id FROM harklight.people ORDER BY id", []) do
      Enum.reduce_while(people, {:ok, %{ready: 0, published: 0, retry: 0}}, fn [person], {:ok, totals} ->
        case backfill_person(person) do
          {:ok, status} -> {:cont, {:ok, Map.update!(totals, status, &(&1 + 1))}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    else
      {:ok, _} -> {:error, :shared_count_store_not_validated}
      error -> error
    end
  end

  def backfill_person(person) do
    case Transaction.snapshot(fn -> SharedCounts.capture(person) end) do
      {:ok, :ready} = result -> result
      {:ok, capture} -> SharedCounts.publish(person, capture)
      error -> error
    end
  end
end
