defmodule AttentionServer.Repository.Postgres.DeviceMe do
  @moduledoc false

  alias AttentionServer.Engine
  alias AttentionServer.Repository.Postgres.{Attributes, Certificates, Profiles, Transaction}

  def read(person, key, mode, profile?) do
    case Transaction.query(
           """
           SELECT identity.instance_id, person.delivery_state, person.profile, hosted.attributes,
                  ARRAY(SELECT organization_id FROM harklight.organization_members
                        WHERE person_id = person.id ORDER BY organization_id COLLATE "C"),
                  ARRAY(SELECT pattern FROM harklight.sender_grants
                        WHERE principal_key = $4 ORDER BY pattern COLLATE "C"),
                  (SELECT attributes FROM harklight.principals WHERE key = $4),
                  auth.body, roster.body,
                  EXISTS (
                    SELECT 1 FROM harklight.compatibility_facts
                    WHERE family = 'harklight_person_locks' AND address = $5
                  )
           FROM harklight.people AS person
           CROSS JOIN harklight.server_identity AS identity
           LEFT JOIN harklight.hosted_accounts AS hosted ON hosted.person_id = person.id
           LEFT JOIN harklight.compatibility_facts AS auth
             ON auth.family = 'harklight_auth_schema' AND auth.address = $2
           LEFT JOIN harklight.compatibility_facts AS roster
             ON roster.family = 'harklight_migration_roster' AND roster.address = $3
           WHERE person.id = $1
           """,
           [person, Attributes.key(1), Attributes.key(key), key, Attributes.key({person, "company"})]
         ) do
      {:ok, %{rows: [[instance, delivery, profile, hosted, organizations, grants, principal, auth, roster, company_lock]]}} ->
        with {:ok, profile} <- if(profile?, do: Profiles.decode(profile, hosted), else: {:ok, nil}) do
          {:ok, %{
            instance: instance,
            paused?: delivery == "STOPPED",
            company_locked?: company_locked?(hosted, mode, company_lock),
            organizations: organizations,
            sender_names: Engine.legacy_sender_names(Certificates.agent_connection?(principal, grants != []), grants),
            migration?: Certificates.migration_available?(key, person, mode, auth, roster),
            connection_name: connection_name(principal),
            profile: profile
          }}
        end

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp company_locked?(nil, :self_hosted, company_lock), do: company_lock
  defp company_locked?(nil, _mode, _company_lock), do: nil

  defp company_locked?(hosted, _mode, _company_lock) do
    case Attributes.decode(hosted) do
      {:ok, %{} = account} -> "company" in Map.get(account, :locks, [])
      _ -> nil
    end
  end

  # The connection's current Devices label, from its principal attributes.
  defp connection_name(nil), do: nil

  defp connection_name(attributes) do
    case Attributes.decode(attributes) do
      {:ok, %{label: label}} when is_binary(label) and label != "" -> label
      _ -> nil
    end
  end
end
