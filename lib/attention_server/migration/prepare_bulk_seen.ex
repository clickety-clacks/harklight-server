defmodule AttentionServer.Migration.PrepareBulkSeen do
  @moduledoc false

  alias AttentionServer.Migration.{Connection, ImportReceipt}
  alias AttentionServer.Repository.Postgres.{Attributes, BaselineRanks, InboxRanks, Repo, SelectedRankView, Settings, Transaction}

  @family "runtime_bulk_seen_import_preparation"

  def family, do: @family

  def run(env, bundle, receipt) do
    with {:ok, identity} <- ImportReceipt.open(receipt, bundle),
         {:ok, options} <- Connection.options(env),
         {:ok, _} <- Application.ensure_all_started(:ecto_sql),
         {:ok, _} <- Application.ensure_all_started(:postgrex),
         {:ok, repo} <- Repo.start_link(Keyword.merge(options, name: nil, pool_size: 1)) do
      previous = Repo.put_dynamic_repo(repo)

      try do
        prepare(identity)
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(repo)
      end
    end
  end

  defp prepare(identity) do
    with {:ok, {digest, people}} <- Transaction.snapshot(fn ->
           with {:ok, {_, _, digest}} <- import_identity(identity, false),
                {:ok, %{rows: rows}} <- Transaction.query("""
                  SELECT DISTINCT person_id FROM harklight.messages
                  WHERE kind='ordinary' ORDER BY person_id
                  """, []) do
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
    with {:ok, result} when is_map(result) <- recorded(person, import),
         {:ok, settings} when is_map(settings) <- decode_settings(settings),
         :ok <- InboxRanks.source_ready(person),
         :ok <- InboxRanks.require_order(person),
         {:ok, state} <- SelectedRankView.state(person) do
      choice = Map.get(settings, :algorithm_choices, "baseline")

      case {choice, state.entries} do
        {"jev-set", entries} when is_list(entries) or entries == :jev_fallback -> true
        {"baseline", :baseline} -> true
        {"baseline", nil} -> result["outcome"] == "verified"
        {"jev-set", nil} -> match?({:ok, :jev_fallback}, InboxRanks.verified_basis(person))
        _ -> false
      end
    else
      _ -> false
    end
  end

  defp decode_settings(settings) when settings == %{}, do: {:ok, settings}
  defp decode_settings(settings), do: Attributes.decode(settings)
end
