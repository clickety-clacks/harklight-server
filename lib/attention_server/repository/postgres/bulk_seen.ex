defmodule AttentionServer.Repository.Postgres.BulkSeen do
  @moduledoc false

  alias AttentionServer.ClientAPI.BulkSeen
  alias AttentionServer.Migration.PrepareBulkSeen

  alias AttentionServer.Repository.Postgres.{
    Certificates,
    NativeSessions,
    OrdinarySeen,
    Settings,
    SharedSeen,
    Transaction
  }

  # Each row has its own commit and revalidates the admitted device and
  # account. A later row can see a revocation or pause without undoing the
  # outcomes already returned by earlier transactions.
  def run_row(
        %{kind: :device, person: person} = principal,
        auth,
        item,
        revision,
        capability,
        flags,
        op,
        at
      ) do
    # PostgreSQL text cannot match a zero byte. Keep the row valid on the
    # wire and return the unknown-item outcome without attempting a lookup.
    if String.contains?(item, <<0>>) do
      :ineligible
    else
      Transaction.run([], fn _ ->
        with :ok <- lock_authority(principal, auth, at),
             :ok <- Settings.lock_active(person),
             true <- PrepareBulkSeen.available?(person) do
          case BulkSeen.target(item) do
            :shared -> SharedSeen.mark(person, item, revision, capability, flags, at)
            :ordinary -> OrdinarySeen.apply(principal, item, revision, op, at)
          end
        else
          false -> {:error, :rank_projection_unavailable}
          {:error, _} = error -> error
        end
      end)
      |> row_outcome()
    end
  end

  defp row_outcome({:ok, outcome}), do: outcome
  defp row_outcome({:error, reason}) when reason in [:unauthorized, :forbidden, :account_paused],
    do: :ineligible
  defp row_outcome({:error, _}), do: :retryable

  defp lock_authority(principal, {:certificate, mode}, _at),
    do: Certificates.lock_device(principal, mode)

  defp lock_authority(principal, :web, at) do
    case NativeSessions.lock(principal, at) do
      {:ok, %{pending: false}} -> :ok
      {:ok, %{pending: true}} -> {:error, :forbidden}
      {:error, _} = error -> error
    end
  end
end
