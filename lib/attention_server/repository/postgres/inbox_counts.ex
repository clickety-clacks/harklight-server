defmodule AttentionServer.Repository.Postgres.InboxCounts do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, Repo, Transaction}

  @family "ordinary_inbox_counts"

  def family, do: @family

  # Read in the same snapshot as the inbox head and page. A missing fact is
  # an unavailable projection. A published zero is a valid account-wide count.
  def read(person) when is_binary(person) do
    if Repo.in_transaction?() do
      with {:ok, %{rows: [[body]]}} <-
             Transaction.query(
               "SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2",
               [@family, Attributes.key(person)]
             ),
           {:ok, count} when is_integer(count) and count >= 0 <- Attributes.decode(body) do
        {:ok, %{"unresolved" => count}}
      else
        _ -> {:error, :storage_unavailable}
      end
    else
      {:error, :transaction_required}
    end
  end
end
