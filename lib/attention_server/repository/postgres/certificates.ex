defmodule AttentionServer.Repository.Postgres.Certificates do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.{Attributes, Transaction}
  alias AttentionServer.Store.AuthSchema

  @scope_sql """
  SELECT principal.person_id, principal.kind, auth.body, roster.body,
         principal.attributes,
         EXISTS (
           SELECT 1 FROM harklight.sender_grants WHERE principal_key = principal.key
         ),
         EXISTS (
           SELECT 1 FROM harklight.auth_sessions
           WHERE person_id = principal.person_id AND principal_key = principal.key AND kind = 'native'
         )
  FROM harklight.principals AS principal
  LEFT JOIN harklight.compatibility_facts AS auth
    ON auth.family = 'harklight_auth_schema' AND auth.address = $2
  LEFT JOIN harklight.compatibility_facts AS roster
    ON roster.family = 'harklight_migration_roster' AND roster.address = $3
  WHERE principal.key = $1 AND NOT principal.revoked
  """

  def resolve(key, mode), do: resolve(key, mode, false)

  def resolve(key, mode, diagnostic?) when mode in [:self_hosted, :saas] do
    with {:ok, person, kind, _receipt_lane} <- resolve_scope(key, mode, @scope_sql, diagnostic?),
         do: {:ok, person, kind}
  end

  def lock_device(principal, mode) do
    with {:ok, _receipt_lane} <- lock_recipient_device(principal, mode), do: :ok
  end

  # FORMAT32 uses retained original-response receipts for eligible
  # migration devices. Read the lane with the same authority check.
  def lock_recipient_device(%{kind: :device, person: person, key: key}, mode)
      when mode in [:self_hosted, :saas] do
    case resolve_scope(key, mode, @scope_sql <> " FOR SHARE OF principal") do
      {:ok, ^person, :device, receipt_lane} -> {:ok, receipt_lane}
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp resolve_scope(key, mode, sql, diagnostic? \\ false) do
    case Transaction.query(sql, [key, Attributes.key(1), Attributes.key(key)]) do
      {:ok, %{rows: [[person, "device", auth, roster, attributes, granted?, native?]]}} ->
        device(key, person, mode, auth, roster, agent_connection?(attributes, granted?), native?, diagnostic?)

      {:ok, _} ->
        {:error, :unauthorized}

      {:error, _} ->
        {:error, :storage_unavailable}
    end
  end

  # The device was approved as an agent connection. Devices imported before
  # the explicit marker existed are recognized by the sender grants that
  # used to mark them.
  @doc false
  def agent_connection?(attributes, granted?) do
    case Attributes.decode(attributes) do
      {:ok, %{"agent_connection" => true}} -> true
      _ -> granted?
    end
  end

  def agent_reader?(person, key) do
    case Transaction.query(
           "SELECT attributes, EXISTS (SELECT 1 FROM harklight.sender_grants WHERE principal_key=$2) FROM harklight.principals WHERE person_id=$1 AND key=$2",
           [person, key]
         ) do
      {:ok, %{rows: [[attributes, granted?]]}} -> agent_connection?(attributes, granted?)
      _ -> false
    end
  end

  def migration_available?(key, person, :self_hosted, auth, roster) when not is_nil(auth) do
    generation = AuthSchema.supported_generation()

    with {:ok, [1, ^generation, 0]} <- Attributes.decode(auth),
         {:ok, {^person, phase}} <- roster_row(roster, key) do
      phase in ["legacy", "pending"]
    else
      _ -> false
    end
  end

  def migration_available?(_key, _person, _mode, _auth, _roster), do: false

  # FORMAT32 predates the auth generation on some stores. On those stores
  # an enrolled device certificate needs no roster or agent marker.
  defp device(_key, person, _mode, nil, _roster, _agent?, _native?, _diagnostic?),
    do: {:ok, person, :device, :recent}

  defp device(key, person, mode, auth, roster, agent?, native?, diagnostic?) do
    generation = AuthSchema.supported_generation()

    with {:ok, [1, ^generation, disabled]} when disabled in [0, 1] <- Attributes.decode(auth),
         {:ok, migration} <- roster_row(roster, key) do
      if eligible?(migration, person, mode, disabled, agent?, native?) do
        lane = if is_nil(migration), do: :recent, else: :retained
        {:ok, person, :device, lane}
      else
        {:error, if(diagnostic?, do: :certificate_disabled_by_migration, else: :unauthorized)}
      end
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp roster_row(nil, _key), do: {:ok, nil}

  defp roster_row(encoded, key) do
    with {:ok, [^key, person, phase]}
         when is_binary(person) and phase in ["legacy", "pending", "activated", "removed"] <-
           Attributes.decode(encoded) do
      {:ok, {person, phase}}
    else
      _ -> {:error, :invalid_roster}
    end
  end

  defp eligible?(nil, _person, _mode, _disabled, agent?, native?), do: agent? and not native?

  defp eligible?({person, phase}, person, mode, disabled, _agent?, _native?),
    do: phase in ["legacy", "pending"] and mode == :self_hosted and disabled == 0

  defp eligible?(_roster, _person, _mode, _disabled, _agent?, _native?), do: false
end
