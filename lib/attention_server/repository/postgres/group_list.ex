defmodule AttentionServer.Repository.Postgres.GroupList do
  @moduledoc false

  alias AttentionServer.ClientAPI.PeopleProfiles
  alias AttentionServer.Repository.Postgres.{Profiles, Transaction}

  def read(person, %{shared_messages: true, groups: true}) do
    with {:ok, revision} <- revision(person),
         {:ok, %{rows: rows}} <- Transaction.query(list_sql(), [person]),
         {:ok, groups} <- project(rows, &group/1) do
      {:ok, {revision, groups}}
    else
      {:error, :not_found} = error -> error
      _ -> {:error, :storage_unavailable}
    end
  end

  def read(_person, _flags), do: {:error, :not_found}

  defp revision(person) do
    case Transaction.query(
           """
           SELECT coalesce(stream.head, 0)
           FROM (VALUES ($1::text)) AS viewer(person_id)
           LEFT JOIN harklight.stream_heads AS stream
             ON stream.person_id = viewer.person_id AND stream.origin_key = ''
           WHERE EXISTS (
             SELECT 1 FROM harklight.organization_members
             WHERE person_id = viewer.person_id
           )
           """,
           [person]
         ) do
      {:ok, %{rows: [[revision]]}} -> {:ok, revision}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp list_sql do
    """
    WITH scoped AS (
      SELECT grp.id, grp.organization_id, grp.name, grp.manager_id, member.muted,
             ((grp.manager_id = $1) IS TRUE OR member.person_id IS NOT NULL) AS visible,
             invitation.id AS invitation_id
      FROM harklight.organization_members AS affiliation
      JOIN harklight.groups AS grp ON grp.organization_id = affiliation.organization_id
      LEFT JOIN harklight.group_members AS member
        ON member.group_id = grp.id AND member.person_id = $1
      LEFT JOIN harklight.group_invitations AS invitation
        ON invitation.group_id = grp.id AND invitation.person_id = $1 AND invitation.state = 'pending'
      WHERE affiliation.person_id = $1
        AND (grp.manager_id = $1 OR member.person_id IS NOT NULL OR invitation.id IS NOT NULL)
    )
    SELECT scoped.id, scoped.organization_id, scoped.name, scoped.manager_id,
           manager.profile, hosted.attributes, scoped.visible, scoped.muted, scoped.invitation_id,
           coalesce(roster.members, '[]'::jsonb)
    FROM scoped
    LEFT JOIN harklight.people AS manager ON manager.id = scoped.manager_id
    LEFT JOIN harklight.hosted_accounts AS hosted ON hosted.person_id = scoped.manager_id
    LEFT JOIN LATERAL (
      SELECT jsonb_agg(jsonb_build_array(person.id, person.profile, hosted.attributes)
                       ORDER BY person.id COLLATE "C") AS members
      FROM harklight.group_members AS membership
      JOIN harklight.people AS person ON person.id = membership.person_id
      LEFT JOIN harklight.hosted_accounts AS hosted ON hosted.person_id = person.id
      WHERE scoped.visible AND membership.group_id = scoped.id
    ) AS roster ON true
    """
  end

  defp group([id, organization, name, manager_id, profile, hosted, visible, muted, invitation, members]) do
    with {:ok, manager} <- speaker([manager_id, profile, hosted]),
         {:ok, members} <- project(members, &speaker/1) do
      {:ok, %{
        id: id,
        organization_id: organization,
        name: name,
        manager: manager,
        visible?: visible,
        muted: muted,
        invitation: invitation,
        members: members
      }}
    end
  end

  defp speaker([nil, nil, nil]), do: {:ok, nil}

  defp speaker([person, profile, hosted]) do
    with {:ok, profile} <- Profiles.decode(profile, hosted) do
      {:ok, PeopleProfiles.speaker_view(profile, person)}
    end
  end

  defp project(rows, decode) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case decode.(row) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end
end
