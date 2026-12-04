defmodule AttentionServer.Migration.PrepareBulkSeen do
  @moduledoc false

  alias AttentionServer.Migration.{Connection, ImportReceipt}
  alias AttentionServer.Repository.Postgres.{Attributes, BaselineRanks, InboxRanks, SelectedRankView, Settings, Transaction}

  @family "runtime_bulk_seen_import_preparation"

  def family, do: @family

  # The caller holds the validated import row in the publication transaction.
  # An exact row for each actual account plus the family total excludes orphans.
  def prepared_accounts(import) do
    with {:ok, people} <- ordinary_accounts(),
         {:ok, %{rows: [[count]]}} <- Transaction.query("""
           SELECT count(*) FROM harklight.compatibility_facts WHERE family=$1
           """, [@family]),
         true <- count == length(people) do
      people
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn [person], {:ok, accounts} ->
        with {:ok, %{"outcome" => outcome, "order_changed" => changed?}} <- recorded(person, import),
             {:ok, %{attributes: settings}} <- Settings.for_person(person, true),
             choice = Map.get(settings, :algorithm_choices, "baseline"),
             :ok <- check_prepared_basis(person, choice, outcome),
             {:ok, digest} <- BaselineRanks.prepared_fingerprint(person, choice) do
          {:cont, {:ok, [{person, outcome, changed?, digest} | accounts]}}
        else
          {:error, _} = error -> {:halt, error}
          _ -> {:halt, {:error, :serve_preparation_incomplete}}
        end
      end)
      |> case do
        {:ok, accounts} -> {:ok, Enum.reverse(accounts)}
        error -> error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :serve_preparation_incomplete}
    end
  end

  def run(env, bundle, receipt) do
    with {:ok, identity} <- ImportReceipt.open(receipt, bundle),
         {:ok, options} <- Connection.options(env) do
      Connection.with_repo(options, fn -> prepare(identity) end)
    end
  end

  defp prepare(identity) do
    with {:ok, {digest, people}} <- Transaction.snapshot(fn ->
           with {:ok, {_, _, digest}} <- import_identity(identity, false),
                {:ok, rows} <- ordinary_accounts() do
             {:ok, {digest, rows}}
           end
         end) do
      accounts = Enum.map(people, fn [person] ->
        case prepare_account(identity, person) do
          {:ok, result} -> Map.put(result, "account", person)
          {:error, _} -> %{"account" => person, "outcome" => "unavailable", "order_changed" => nil}
        end
      end)

      with {:ok, {_, _, ^digest}} <- import_identity(identity, false) do
        {:ok, Map.merge(ImportReceipt.document(identity), %{
          "command" => "prepare-bulk-seen", "phase" => "validated",
          "validation_sha256" => Base.encode16(digest, case: :lower),
          "report" => %{"bulk_seen_preparation" => accounts}
        })}
      end
    end
  end

  defp ordinary_accounts do
    case Transaction.query("""
           SELECT DISTINCT person_id FROM harklight.messages
           WHERE kind='ordinary' ORDER BY person_id
           """, []) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} = error -> error
    end
  end

  defp prepare_account(identity, person) do
    Transaction.run([], fn _ ->
      with {:ok, import} <- import_identity(identity, true),
           {:ok, previous} <- recorded(person, import) do
        if previous, do: {:ok, previous}, else: prepare_account_ranks(person, import)
      end
    end)
  end

  defp prepare_account_ranks(person, import) do
    with {:ok, %{attributes: settings, seed: seed}} <- Settings.for_person(person, true),
         {:ok, %{rows: origins}} <- Transaction.query("""
           SELECT DISTINCT origin_key FROM harklight.messages
           WHERE person_id=$1 AND kind='ordinary' AND origin_key<>''
           """, [person]),
         seeds = Map.new(origins, fn [origin] -> {{person, origin}, 0} end),
         {:ok, heads} <- Transaction.lock_streams(Map.put(seeds, {person, ""}, seed)),
         {:ok, %{rows: [[at]]}} <- Transaction.query("""
           SELECT coalesce(max(created_at_ms),0) FROM harklight.stream_changes WHERE person_id=$1
           """, [person]),
         choice = Map.get(settings, :algorithm_choices, "baseline"),
         {:ok, result} <- BaselineRanks.prepare_import(person, choice, heads, at),
         {:ok, %{num_rows: 1}} <- Transaction.query("""
           INSERT INTO harklight.compatibility_facts (family, address, body) VALUES ($1, $2, $3)
           """, [@family, Attributes.key(person), Attributes.encode({import, result})]) do
      {:ok, result}
    else
      {:error, _} = error -> error
      _ -> {:error, :rank_projection_unavailable}
    end
  end

  defp import_identity(%{id: id, source: source, schema: schema}, lock?) do
    lock = if lock?, do: " FOR UPDATE", else: ""

    case Transaction.query("""
           SELECT import_id, source_sha256, schema_sha256, manifest_sha256
           FROM harklight.import_state WHERE singleton AND phase='validated'
           """ <> lock, []) do
      {:ok, %{rows: [[^id, ^source, ^schema, digest]]}} when is_binary(digest) ->
        {:ok, {id, source, digest}}
      {:error, _} = error -> error
      _ -> {:error, :validated_import_required}
    end
  end

  defp recorded(person, import) do
    case Transaction.query("""
           SELECT body FROM harklight.compatibility_facts WHERE family=$1 AND address=$2
           """, [@family, Attributes.key(person)]) do
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, %{rows: [[body]]}} ->
        case Attributes.decode(body) do
          {:ok, {^import, %{"outcome" => outcome, "order_changed" => changed?} = result}}
          when outcome in ["verified", "reconciled"] and is_boolean(changed?) -> {:ok, result}
          _ -> {:error, :rank_projection_unavailable}
        end
      {:error, _} = error -> error
    end
  end

  # Discovery and the write path share the same per-account check. An empty
  # account has no ordinary rank-dependent operation to prepare.
  def available?(person) do
    case Transaction.query("""
           SELECT state.import_id, state.source_sha256, state.manifest_sha256, state.phase, person.settings,
             EXISTS (SELECT 1 FROM harklight.messages WHERE person_id=$1 AND kind='ordinary')
           FROM harklight.import_state state
           LEFT JOIN harklight.people person ON person.id=$1
           WHERE state.singleton
           """, [person]) do
      {:ok, %{rows: []}} -> true
      {:ok, %{rows: [[id, source, digest, phase, settings, ordinary?]]}}
      when phase in ["validated", "active"] and is_binary(digest) and is_map(settings) ->
        not ordinary? or basis_available?(person, {id, source, digest}, settings)
      _ -> false
    end
  end

  defp basis_available?(person, import, settings) do
    with {:ok, %{"outcome" => outcome}} <- recorded(person, import),
         {:ok, settings} when is_map(settings) <- decode_settings(settings) do
      choice = Map.get(settings, :algorithm_choices, "baseline")
      check_prepared_basis(person, choice, outcome) == :ok
    else
      _ -> false
    end
  end

  defp check_prepared_basis(person, choice, outcome) do
    with :ok <- InboxRanks.source_ready(person),
         :ok <- InboxRanks.require_order(person),
         {:ok, %{entries: entries}} <- SelectedRankView.state(person) do
      case {choice, entries} do
        {"jev-set", entries} when is_list(entries) or entries == :jev_fallback -> :ok
        {"baseline", :baseline} -> :ok
        {"baseline", nil} when outcome == "verified" -> :ok
        {"jev-set", nil} ->
          if InboxRanks.verified_basis(person) == {:ok, :jev_fallback},
            do: :ok,
            else: {:error, :rank_projection_unavailable}

        _ -> {:error, :rank_projection_unavailable}
      end
    end
  end

  defp decode_settings(settings) when settings == %{}, do: {:ok, settings}
  defp decode_settings(settings), do: Attributes.decode(settings)
end
