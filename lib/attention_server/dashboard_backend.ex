defmodule AttentionServer.DashboardBackend do
  @moduledoc """
  Trusted read adapter for the self-hosted dashboard.

  Browser input contributes only an opaque cookie. The session process supplies
  the current person-owner principal; Relay serializes a fresh authority check
  with the metadata projection. The account owner designation comes from
  operator configuration, never from a browser request.
  """

  alias AttentionServer.{DashboardBrowserSession, GuidedJoin, Relay}

  # `people` is the temporary people and administrators flag
  # (docs/feature-flags.md).
  defstruct [
    :relay,
    :sessions,
    :configured_owner_person,
    :origin,
    :setup_secret_sha256,
    people: false
  ]

  def resolve_session(%__MODULE__{sessions: sessions} = backend, cookie) do
    with {:ok, %{person_id: person} = principal} <-
           DashboardBrowserSession.resolve(sessions, cookie) do
      case people(backend, :name, person) do
        {:ok, name} when is_binary(name) -> {:ok, Map.put(principal, :display_name, name)}
        _ -> {:ok, principal}
      end
    end
  end

  @doc """
  Whether this person is an administrator of this Server. The configured owner
  always is, also with the people flag off.
  """
  def administrator?(%__MODULE__{configured_owner_person: person}, %{person_id: person})
      when is_binary(person),
      do: true

  def administrator?(%__MODULE__{} = backend, %{person_id: person}),
    do: people(backend, :administrator?, {backend.configured_owner_person, person}) == {:ok, true}

  def company_available(%__MODULE__{relay: relay}, _context), do: Relay.company_enabled?(relay)

  def company_enable(backend, {principal, enabled}),
    do: company(backend, principal, :set_enabled, enabled)

  def company_member_pending(%__MODULE__{relay: relay}, reference),
    do: Relay.company_member(relay, :pending?, reference)

  def company_member_start(%__MODULE__{relay: relay} = backend, {context, browser, session}) do
    with {:ok, flow} <- Relay.company_member(relay, :begin, {context, browser, session}),
         {:ok, url} <- AttentionServer.CompanyOIDC.authorize(flow["settings"], flow, company_callback(backend)),
      do: {:ok, %{url: url, state: flow["state"]}}
  end

  def company_member_finish(%__MODULE__{relay: relay} = backend, {reference, browser, session, query}) do
    case Relay.company_member(relay, :flow, {reference, browser, session}) do
      {:ok, flow} ->
        with code when is_binary(code) <- query["code"],
             {:ok, identity} <- AttentionServer.CompanyOIDC.authenticate(flow["settings"], flow, company_callback(backend), code),
             {:ok, result} <- Relay.company_member(relay, :finish, {reference, browser, session, identity}) do
          {:ok, Map.put(result, :company_purpose, flow["purpose"]), flow["return"]}
        else
          {:error, reason} -> {:error, reason, flow["purpose"]}
          _ -> {:error, :provider_refused, flow["purpose"]}
        end
      {:error, reason, purpose} -> {:error, reason, purpose}
      {:error, reason} -> {:error, reason, "sign_in"}
    end
  end

  def company_help(%__MODULE__{relay: relay}, _context), do: Relay.company_member_help(relay)

  def company_settings(backend, principal) do
    with {:ok, settings} <- company(backend, principal, :read, nil),
      do: {:ok, AttentionServer.CompanySetup.public(settings)}
  end

  def company_save(backend, {principal, fields}), do: company(backend, principal, :save, fields)

  def company_test(backend, {principal, browser}) do
    with {:ok, test} <- company(backend, principal, :begin_test, browser),
         {:ok, url} <- AttentionServer.CompanyOIDC.authorize(test["settings"], test, company_callback(backend)) do
      {:ok, url}
    end
  end

  def company_complete(backend, {principal, browser, query}) do
    with {:ok, test} <- company(backend, principal, :take_test, {browser, query["state"]}),
         code when is_binary(code) <- query["code"],
         :ok <- AttentionServer.CompanyOIDC.complete(test["settings"], test, company_callback(backend), code) do
      :ok
    else
      _ -> {:error, :provider_refused}
    end
  end

  def company_callback(backend, _principal), do: company_callback(backend)

  def company_callback(backend), do: String.trim_trailing(backend.origin, "/") <> "/company-sign-in/callback"

  defp company(%__MODULE__{} = backend, principal, operation, payload) do
    if administrator?(backend, principal),
      do: Relay.company_setup(backend.relay, {backend.configured_owner_person, principal.person_id}, operation, payload),
      else: {:error, :forbidden}
  end

  def list_people(%__MODULE__{} = backend, principal),
    do: administer(backend, principal, :list, backend.configured_owner_person)

  def name_person(%__MODULE__{} = backend, {principal, person, name}),
    do: administer(backend, principal, :set_name, {principal.person_id, person, name})

  # The configured owner is an administrator by configuration, so there is no
  # mark to remove.
  def set_administrator(%__MODULE__{} = backend, {principal, person, administrator?}) do
    cond do
      administrator? -> change_administrator(backend, principal, person, true)
      person == principal.person_id -> {:error, :own_role}
      person == backend.configured_owner_person -> {:error, :configured_owner}
      true -> change_administrator(backend, principal, person, false)
    end
  end

  defp change_administrator(backend, principal, person, administrator?),
    do:
      administer(
        backend,
        principal,
        :set_administrator,
        {principal.person_id, person, administrator?}
      )

  @doc "Locks a person out. Nothing of theirs is deleted."
  def lock_person(%__MODULE__{} = backend, {principal, person}) do
    if protected?(backend, principal, person),
      do: {:error, :not_lockable},
      else: administer(backend, principal, :lock, {person, "administrator", principal.person_id})
  end

  @doc "Deletes the account of a person who is locked out."
  def delete_person(%__MODULE__{} = backend, {principal, person}) do
    if protected?(backend, principal, person),
      do: {:error, :not_deletable},
      else: administer(backend, principal, :delete, {person, principal.person_id})
  end

  defp protected?(backend, principal, person),
    do: person in [principal.person_id, backend.configured_owner_person]

  @doc "Takes back an administrator's lock. A lock from another source stays."
  def unlock_person(%__MODULE__{} = backend, {principal, person}),
    do: administer(backend, principal, :unlock, {person, "administrator", principal.person_id})

  def invite_person(%__MODULE__{} = backend, {principal, name}),
    do: administer(backend, principal, :invite, {principal.person_id, name})

  @doc "An open invitation with its link, for an administrator."
  def person_invitation(%__MODULE__{origin: origin} = backend, {principal, id}) do
    with {:ok, invitation} <- administer(backend, principal, :invitation, {:id, id}) do
      link = String.trim_trailing(origin, "/") <> "/invitation#" <> invitation.token
      {:ok, Map.put(invitation, :link, link)}
    end
  end

  def cancel_person_invitation(%__MODULE__{} = backend, {principal, id}),
    do: administer(backend, principal, :cancel_invitation, {principal.person_id, id})

  # The invited person has no session: the token in their link is what they hold.
  def open_invitation(%__MODULE__{} = backend, token),
    do: people(backend, :invitation, {:token, token})

  def join_options(%__MODULE__{} = backend, token), do: people(backend, :join_options, token)

  def join_finish(%__MODULE__{} = backend, {token, request}),
    do: people(backend, :join_finish, {token, request})

  defp administer(backend, principal, operation, payload) do
    if administrator?(backend, principal),
      do: people(backend, operation, payload),
      else: {:error, :forbidden}
  end

  defp people(%__MODULE__{people: true, relay: relay}, operation, payload),
    do: Relay.people(relay, operation, payload)

  defp people(_backend, _operation, _payload), do: {:error, :disabled}

  # Relay gives its Server-wide pages to the configured owner. Any other
  # administrator opens them in that place, under their own owner key.
  defp server_owner(%__MODULE__{configured_owner_person: configured} = backend, person) do
    if person != configured and administrator?(backend, %{person_id: person}),
      do: person,
      else: configured
  end

  def redeem_sign_in(%__MODULE__{sessions: sessions}, token),
    do: DashboardBrowserSession.redeem(sessions, token)

  def end_session(%__MODULE__{sessions: sessions}, cookie),
    do: DashboardBrowserSession.end_session(sessions, cookie)

  # A sign-in the dashboard saw. A `:cookie` names the browser it signed in.
  def record_sign_in(%__MODULE__{relay: relay, sessions: sessions}, event) do
    {cookie, event} = Map.pop(event, :cookie)

    event =
      with true <- is_binary(cookie),
           true <- Relay.keeps_activity?(relay),
           {:ok, %{person: person}} <- DashboardBrowserSession.context(sessions, cookie) do
        Map.put(event, :actor_person_id, person)
      else
        _ -> event
      end

    Relay.record_activity(relay, event)
  end

  def browser_context(%__MODULE__{sessions: sessions}, cookie),
    do: DashboardBrowserSession.context(sessions, cookie)

  def session_person(%__MODULE__{sessions: sessions}, cookie),
    do: DashboardBrowserSession.person(sessions, cookie)

  def agent_connected(%__MODULE__{relay: relay}, %{person_id: person}),
    do: Relay.hosted_agent_connected(relay, person)

  # Use the API's effective gate, including the store's change-log hold.
  def progress_seen?(%__MODULE__{relay: relay}, _principal),
    do:
      GenServer.call(
        relay,
        {:client_api, AttentionServer.ClientAPI.Writes, :bulk_progress_dismissal?},
        :infinity
      )

  def local_methods(%__MODULE__{relay: relay}, _context), do: Relay.native_sign_in_methods(relay)

  def issue_owner_code(%__MODULE__{relay: relay}, %{person_id: person, owner_key: key}),
    do: Relay.owner_sign_in_code(relay, person, key)

  def redeem_owner_code(%__MODULE__{relay: relay}, {code, transaction}),
    do: Relay.redeem_owner_code(relay, code, transaction)

  # While the owner is unclaimed, a Server with a setup secret on record accepts
  # the first passkey only from the link that carries it.
  def local_passkey(
        %__MODULE__{relay: relay, configured_owner_person: person} = backend,
        {operation, payload}
      )
      when operation in [:unclaimed, :claim_options, :claim_finish] do
    if setup_secret?(backend, payload) do
      Relay.local_passkey(relay, operation, {person, payload})
    else
      case Relay.local_passkey(relay, :unclaimed, {person, nil}) do
        {:ok, true} when operation == :unclaimed -> {:ok, :setup_link_required}
        {:ok, true} -> {:error, :invalid_passkey}
        refused -> refused
      end
    end
  end

  def local_passkey(%__MODULE__{relay: relay}, {operation, payload}),
    do: Relay.local_passkey(relay, operation, payload)

  defp setup_secret?(%{setup_secret_sha256: digest}, _payload) when digest in [nil, ""],
    do: true

  defp setup_secret?(%{setup_secret_sha256: digest}, %{"setup" => secret})
       when is_binary(secret),
       do: Base.encode16(:crypto.hash(:sha256, secret), case: :lower) == digest

  defp setup_secret?(_backend, _payload), do: false

  def list_devices(%__MODULE__{} = backend, %{person_id: person, owner_key: key} = principal) do
    case Relay.dashboard_inventory(backend.relay, person, key, server_owner(backend, person)) do
      {:ok, snapshot} ->
        devices =
          Enum.map(snapshot.devices, fn device ->
            Map.put(
              device,
              :can_revoke,
              device.person_name == person and not device.revoked
            )
          end)

        waiting =
          Enum.map(snapshot.waiting, fn item ->
            can_review = is_nil(item.person_name) or item.person_name == person
            item = Map.put(item, :can_review, can_review)

            if is_nil(item.person_name),
              do: %{item | person_name: "Command-line enrollment"},
              else: item
          end)

        {:ok,
         present(
           %{snapshot | devices: devices, waiting: waiting},
           person,
           Map.get(principal, :display_name)
         )}

      error ->
        error
    end
  end

  def list_devices(_, _), do: {:error, :forbidden}

  def agent_logs(%__MODULE__{} = backend, {%{person_id: person, owner_key: key}, kind}),
    do:
      Relay.dashboard_agent_logs(
        backend.relay,
        person,
        key,
        server_owner(backend, person),
        kind
      )

  def agent_logs(_, _), do: {:error, :forbidden}

  def activity(%__MODULE__{relay: relay} = backend, {%{person_id: person, owner_key: key}, request}) do
    if administrator?(backend, %{person_id: person}),
      do: Relay.dashboard_activity(relay, person, key, request),
      else: {:error, :forbidden}
  end

  def activity(_, _), do: {:error, :forbidden}

  def prioritization(
        %__MODULE__{relay: relay} = backend,
        %{person_id: person, owner_key: key}
      ),
      do: Relay.dashboard_prioritization(relay, person, key, server_owner(backend, person))

  def prioritization(_, _), do: {:error, :forbidden}

  def save_prioritization(
        %__MODULE__{relay: relay} = backend,
        {%{person_id: person, owner_key: key}, algorithm, endpoint, model}
      ),
      do:
        Relay.save_dashboard_prioritization(
          relay,
          person,
          key,
          server_owner(backend, person),
          algorithm,
          endpoint,
          model
        )

  def save_prioritization(_, _), do: {:error, :forbidden}

  def levels(
        %__MODULE__{relay: relay},
        %{person_id: person, owner_key: key}
      ),
      do: Relay.dashboard_levels(relay, person, key)

  def levels(_, _), do: {:error, :forbidden}

  def save_levels(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, rows}
      ),
      do: Relay.save_dashboard_levels(relay, person, key, rows)

  def save_levels(_, _), do: {:error, :forbidden}

  # Browser actions use only the signed-in person's current owner authority.
  # Account-wide metadata visibility does not grant cross-person mutations.
  def create_invitation(
        %__MODULE__{relay: relay, origin: origin},
        {%{person_id: person, owner_key: key}, request_id}
      ) do
    if is_binary(origin) and String.starts_with?(origin, "https://") do
      case Relay.owner_invite_create(relay, person, key, request_id) do
        {:ok, %{"invite_token" => token} = invitation} ->
          {:ok,
           invitation
           |> Map.put("tappable_url", GuidedJoin.bridge_link(origin, token))
           |> Map.put("connections_url", String.trim_trailing(origin, "/") <> "/connections")}

        error ->
          error
      end
    else
      {:error, :bridge_unavailable}
    end
  end

  # A hosted session carries the readable label its account supplied; the
  # dashboard names the signed-in person by it instead of the person UUID.
  # Authority checks above use the UUID only.
  defp present(snapshot, _person, nil), do: snapshot

  defp present(snapshot, person, display_name) when is_binary(display_name) do
    relabel = fn
      %{person_name: ^person} = row -> %{row | person_name: display_name}
      row -> row
    end

    %{
      snapshot
      | person_name: display_name,
        devices: Enum.map(snapshot.devices, relabel),
        waiting: Enum.map(snapshot.waiting, relabel)
    }
  end

  def resolve_invitation(%__MODULE__{relay: relay}, token),
    do: Relay.invitation_resolve(relay, token)

  def agent_connect(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, operation, ref, connection_name}
      ),
      do: Relay.owner_agent_connect(relay, operation, ref, person, key, connection_name)

  def agent_connect(_backend, _request), do: {:error, :unauthorized}

  def review_pending(%__MODULE__{relay: relay}, {%{person_id: person, owner_key: key}, code}),
    do: Relay.owner_pending_lookup(relay, person, key, code)

  def approve_pending(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, code, expected_key, deadline, connection_name}
      ),
      do:
        Relay.owner_pending_approve(
          relay,
          person,
          key,
          code,
          expected_key,
          deadline,
          [],
          connection_name
        )

  def decline_pending(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, code, expected_key, deadline}
      ),
      do: Relay.owner_pending_decline(relay, person, key, code, expected_key, deadline)

  def revoke_device(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, device_key}
      ),
      do: Relay.owner_connection_remove(relay, person, key, device_key)

  def rename_device(
        %__MODULE__{relay: relay},
        {%{person_id: person, owner_key: key}, device_key, name}
      ),
      do: Relay.owner_connection_rename(relay, person, key, device_key, name)
end
