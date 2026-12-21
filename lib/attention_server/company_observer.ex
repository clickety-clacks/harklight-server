defmodule AttentionServer.CompanyObserver do
  @moduledoc """
  Explicit composition boundary for company-access observations.

  This slice ships no registered production observer. Interactive OIDC errors
  are not observations. The isolated stand-in supplies exact identity and an
  explicit company-access conclusion; all other results are non-locking.
  """

  @callback supported_issuers(term()) :: [String.t()]
  @callback observe(term(), %{issuer: String.t(), subject: String.t(), client_id: String.t()}) ::
              term()

  def outcome(
        %{
          decision: :denied,
          conclusive: true,
          authority: :company_access,
          issuer: issuer,
          subject: subject,
          client_id: client_id
        },
        %{issuer: issuer, subject: subject, client_id: client_id}
      ),
      do: :denied

  def outcome(
        %{
          decision: :allowed,
          authority: :company_access,
          issuer: issuer,
          subject: subject,
          client_id: client_id
        },
        %{issuer: issuer, subject: subject, client_id: client_id}
      ),
      do: :allowed

  def outcome(_, _), do: :inconclusive
end

defmodule AttentionServer.CompanyObserver.Worker do
  @moduledoc """
  Scheduled claim, observer I/O and result delivery, separate from Relay.
  Server composes this worker only with an explicitly supplied observer.
  """
  use GenServer
  alias AttentionServer.Relay
  @idle_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def run_once(worker), do: GenServer.call(worker, :run_once, :infinity)

  @impl true
  def init(opts) do
    state = %{relay: Keyword.fetch!(opts, :relay), observer: Keyword.fetch!(opts, :observer)}
    send(self(), :observe)
    {:ok, state}
  end

  @impl true
  def handle_call(:run_once, _from, state), do: {:reply, observe_one(state), state}

  @impl true
  def handle_info(:observe, state) do
    case observe_one(state) do
      :idle -> Process.send_after(self(), :observe, @idle_ms)
      {:error, _} -> Process.send_after(self(), :observe, @idle_ms)
      _ -> send(self(), :observe)
    end

    {:noreply, state}
  end

  defp observe_one(%{relay: relay, observer: {module, context}}) do
    issuers = supported_issuers(module, context)

    claim =
      if issuers == [], do: {:ok, nil}, else: Relay.claim_company_observation(relay, issuers)

    case claim do
      {:ok, nil} ->
        :idle

      {:ok, claim} ->
        result =
          observe(module, context, %{
            issuer: claim.issuer,
            subject: claim.subject,
            client_id: claim.client_id
          })

        Relay.finish_company_observation(relay, claim, result)

      error ->
        error
    end
  end

  defp supported_issuers(module, context) do
    module.supported_issuers(context)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp observe(module, context, identity) do
    module.observe(context, identity)
  rescue
    _ -> :inconclusive
  catch
    _, _ -> :inconclusive
  end
end
