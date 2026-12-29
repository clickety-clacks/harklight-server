defmodule AttentionServer.Relay do
  @moduledoc """
  Serialized relay core with an optional durable SQLite store.

  Authenticated client commands are applied directly to the engine. Devices
  reach the Relay through client API v2 (`ClientAPI.Listener`); the Relay
  keeps no device sessions.
  """

  use GenServer
  require Logger
  alias AttentionServer.SharedAnswers

  @default_sweep_retry_ms 1_000
  @max_timer_delay_ms 4_294_967_295
  @prioritization_debounce_ms 250
  @hosted_test_states ~w(no-devices device-waiting device-enrolled)
  @hosted_phone_link_window_ms 600_000
  @hosted_test_label "Test account"
  @hosted_test_device "Test device"

  alias AttentionServer.{
    ActivityLog,
    AppliedScoreRecord,
    BrowserAuth,
    BrowserRecipient,
    BounceDecision,
    BouncePolicy,
    ChangeLog,
    ConnectorGrants,
    Conversation,
    ConversationFiles,
    DashboardConnections,
    Diagnostics,
    DeviceIdentity,
    DeviceMigration,
    DeviceProof,
    Engine,
    HostedConnections,
    ImportanceFeedback,
    Message,
    NativeSignIn,
    People,
    JevClient,
    JevRanking,
    LocalPasskeys,
    LocalSignIn,
    Placement,
    ProgressReminders,
    RouteBIndex,
    Store
  }

  alias AttentionServer.JSON, warn: false
  alias AttentionServer.Repository.Command
  alias AttentionServer.Repository.CommittedRead
  alias AttentionServer.Store.Persistence

  require CommittedRead

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  def setup_person(server, person), do: GenServer.call(server, {:setup_person, person}, :infinity)

  def setup_device(server, person, key),
    do: GenServer.call(server, {:setup_device, person, key}, :infinity)

  @doc false
  def operator_organization_member(server, person, member?),
    do: GenServer.call(server, {:operator_organization_member, person, member?}, :infinity)

  @doc "Local-operator bootstrap from a public owner certificate; no network caller uses this API."
  def operator_bootstrap(server, certificate_der) do
    with {:ok, key} <- DeviceIdentity.from_certificate(certificate_der),
         do: GenServer.call(server, {:operator_bootstrap, key}, :infinity)
  end

  @doc "Local-operator owner recovery retains the person and retires the old owner key."
  def operator_recover(server, person, certificate_der) do
    with {:ok, key} <- DeviceIdentity.from_certificate(certificate_der),
         do: GenServer.call(server, {:operator_recover, person, key}, :infinity)
  end

  def owner_revision(server, person, verified_owner_key),
    do: GenServer.call(server, {:owner_revision, person, verified_owner_key}, :infinity)

  @doc "Read device metadata under current owner authority; only a configured self-host owner can see all persons."
  def dashboard_inventory(server, person, owner_key, configured_owner_person),
    do:
      GenServer.call(
        server,
        {:dashboard_inventory, person, owner_key, configured_owner_person},
        :infinity
      )

  def dashboard_prioritization(server, person, owner_key, configured_owner_person),
    do:
      GenServer.call(
        server,
        {:dashboard_prioritization, person, owner_key, configured_owner_person},
        :infinity
      )

  def dashboard_levels(:postgres, person, owner_key),
    do: CommittedRead.execute(:postgres, {:dashboard_levels, person, owner_key})

  def dashboard_levels(server, person, owner_key),
    do: GenServer.call(server, {:dashboard_levels, person, owner_key}, :infinity)

  def save_dashboard_levels(:postgres, person, owner_key, levels) do
    actor = %{kind: :owner, person: person, key: owner_key}

    Command.execute(
      :postgres,
      actor,
      {:dashboard_levels, levels},
      nil,
      AttentionServer.Clock.now_ms()
    )
  end

  def save_dashboard_levels(server, person, owner_key, levels),
    do: ActivityLog.call(server, {:save_dashboard_levels, person, owner_key, levels})

  def save_dashboard_prioritization(
        server,
        person,
        owner_key,
        configured_owner_person,
        algorithm,
        endpoint,
        model
      ),
      do:
        ActivityLog.call(server, {:save_dashboard_prioritization, person, owner_key, configured_owner_person, algorithm, endpoint, model})

  def owner_identity(server, verified_owner_key),
    do: GenServer.call(server, {:owner_identity, verified_owner_key}, :infinity)

  def focus_stream_attach(server, verified_agent_key, worker),
    do: GenServer.call(server, {:focus_stream_attach, verified_agent_key, worker}, :infinity)

  def upload_begin(server, verified_device_key, attributes, size),
    do: GenServer.call(server, {:upload_begin, verified_device_key, attributes, size}, :infinity)

  def upload_end(server, lease), do: GenServer.call(server, {:upload_end, lease}, :infinity)

  def upload_file(server, verified_device_key, attributes, path, size, sha256, lease \\ nil),
    do:
      upload_file_outside_relay(
        server,
        verified_device_key,
        attributes,
        path,
        size,
        sha256,
        lease
      )

  def fetch_file(server, verified_device_key, upload_id) do
    GenServer.call(server, {:fetch_file, verified_device_key, upload_id}, :infinity)
    |> verify_fetched_file()
  end

  def browser_fetch_file(server, person, owner_key, owner_revision, upload_id) do
    GenServer.call(
      server,
      {:browser_fetch_file, person, owner_key, owner_revision, upload_id},
      :infinity
    )
    |> verify_fetched_file()
  end

  defp verify_fetched_file({:ok, upload, path}) do
    case Store.verify_upload(path, upload) do
      :ok -> {:ok, upload, path}
      error -> error
    end
  end

  defp verify_fetched_file(error), do: error

  defp upload_file_outside_relay(server, key, attrs, path, size, hash, lease) do
    case GenServer.call(server, {:upload_prepare, key, attrs, size, hash, lease}, :infinity) do
      {:ok, :duplicate, reply} ->
        {:ok, reply}

      {:ok, upload, upload_dir} ->
        case Store.stage_upload(upload_dir, upload, path) do
          {:ok, staged} ->
            try do
              case Store.publish_staged_upload(upload_dir, upload, staged) do
                {:ok, published} ->
                  GenServer.call(
                    server,
                    {:upload_commit, key, upload, published, lease},
                    :infinity
                  )

                error ->
                  error
              end
            after
              _ = File.rm(staged)
            end

          error ->
            error
        end

      error ->
        error
    end
  end

  @doc "Release a bounded owner response in mutation order only while its TLS key/revision is current."
  def owner_send_line(server, person, verified_owner_key, revision, socket, line),
    do:
      GenServer.call(
        server,
        {:owner_send_line, person, verified_owner_key, revision, socket, line},
        :infinity
      )

  @doc "Pending-certificate submission seam for the separate narrow HTTPS listener."
  def hosted_agent_connect(server, operation, request, origin \\ nil),
    do: GenServer.call(server, {:hosted_agent_connect, operation, request, origin}, :infinity)

  @doc """
  Inspect, approve or decline an agent connect attempt from a signed-in
  self-hosted dashboard owner session.
  """
  def owner_agent_connect(server, operation, ref, person, owner_key, connection_name \\ nil)
      when operation in [:inspect, :approve, :decline],
      do:
        ActivityLog.call(server, {:owner_agent_connect, operation, ref, person, owner_key, connection_name})

  def pending_enroll(server, certificate_der, label, kind \\ nil),
    do: GenServer.call(server, {:pending_enroll, certificate_der, label, kind}, :infinity)

  def pending_status(server, status_secret),
    do: GenServer.call(server, {:pending_status, status_secret}, :infinity)

  def pending_resume(server, status_secret, certificate_der),
    do: GenServer.call(server, {:pending_resume, status_secret, certificate_der}, :infinity)

  def pending_cancel(server, secret, code, expected_key, deadline),
    do: GenServer.call(server, {:pending_cancel, secret, code, expected_key, deadline}, :infinity)

  @doc """
  Adds one line to the activity record (`AttentionServer.ActivityLog`) for
  something that happened outside a Relay commit, such as a sign-in. It never
  fails the caller: a Server that keeps no record, or cannot write it, answers
  `:ok` all the same.
  """
  def record_activity(:postgres, _event), do: :ok

  def record_activity(server, event) do
    GenServer.call(server, {:record_activity, event}, :infinity)
  catch
    :exit, _ -> :ok
  end

  @doc "Whether this Server keeps the activity record."
  def keeps_activity?(:postgres), do: false
  def keeps_activity?(server), do: GenServer.call(server, :keeps_activity?, :infinity)

  @doc "Key argument must come from TLS CertificateVerify, never a body-supplied identity."
  def device_remove(server, verified_key),
    do: ActivityLog.call(server, {:device_remove, verified_key})

  # Only cleanup TLS admission uses this retained identity; it grants no relay access.
  def legacy_device_enrollment?(server),
    do: GenServer.call(server, :legacy_device_enrollment?, :infinity)

  def removal_identity(server, key),
    do: GenServer.call(server, {:removal_identity, key}, :infinity)

  @doc "Issue a one-use browser credential under the verified current person's owner."
  def owner_browser_sign_in_create(server, person, verified_owner_key),
    do:
      GenServer.call(
        server,
        {:owner_browser_sign_in_create, person, verified_owner_key},
        :infinity
      )

  @doc "Authenticate a bearer once, returning its stored person-owner principal only after commit."
  def consume_browser_sign_in(server, token),
    do: GenServer.call(server, {:consume_browser_sign_in, token}, :infinity)

  def owner_sign_in_code(server, person, key),
    do: GenServer.call(server, {:owner_sign_in_code, person, key}, :infinity)

  def redeem_owner_code(server, code, transaction),
    do: GenServer.call(server, {:redeem_owner_code, code, transaction}, :infinity)

  def local_passkey(server, operation, payload),
    do: GenServer.call(server, {:local_passkey, operation, payload}, :infinity)

  def claim_company_observation(server, issuers),
    do: GenServer.call(server, {:claim_company_observation, issuers}, :infinity)
  def finish_company_observation(server, claim, result),
    do: GenServer.call(server, {:finish_company_observation, claim, result}, :infinity)

  @doc """
  Company member continuations on a self-hosted Server.
  """
  def company_member(server, operation, payload),
    do: ActivityLog.call(server, {:company_member, operation, payload})

  def company_member_help(server), do: GenServer.call(server, :company_member_help)

  def company_enabled?(server), do: GenServer.call(server, :company_enabled?)

  def company_setup(server, authority, operation, payload),
    do: GenServer.call(server, {:company_setup, authority, operation, payload})

  def people(server, operation, payload),
    do: ActivityLog.call(server, {:people, operation, payload})

  def redeem_browser_fragment(server, token, session_hash),
    do: GenServer.call(server, {:redeem_browser_fragment, token, session_hash}, :infinity)

  def browser_session(server, hash),
    do: GenServer.call(server, {:browser_session, hash}, :infinity)

  @doc "Whose live session this is, without extending it."
  def browser_session_person(server, hash),
    do: GenServer.call(server, {:browser_session_person, hash}, :infinity)

  @doc """
  The Hosted accounts signed in in one browser. `newest` is the session hash in
  `__Host-harklight` (or `nil`) and `named` the `{person, hash}` pairs of the
  per-person cookies. Extends no session. `copy` is the person whose own cookie
  should now hold the newest sign-in; the session that replaced there is ended.
  """
  def browser_accounts(server, newest, named, capability),
    do: GenServer.call(server, {:browser_accounts, newest, named, capability}, :infinity)

  def hosted_browser_grant(server, person, transaction, method, signed_in_as \\ nil),
    do:
      GenServer.call(
        server,
        {:hosted_browser_grant, person, transaction, method, signed_in_as},
        :infinity
      )

  def redeem_hosted_browser_grant(server, grant, transaction),
    do: GenServer.call(server, {:redeem_hosted_browser_grant, grant, transaction}, :infinity)

  def certificate_device_person(server, key),
    do: GenServer.call(server, {:certificate_device_person, key}, :infinity)

  def certificate_device_auth(server, key),
    do: GenServer.call(server, {:certificate_device_person, key, true}, :infinity)

  def migration_grant(server, principal),
    do: GenServer.call(server, {:migration_grant, principal}, :infinity)

  def finish_migration(server, principal, signature),
    do: GenServer.call(server, {:finish_migration, principal, signature}, :infinity)

  def native_sign_in_methods(server),
    do: GenServer.call(server, :native_sign_in_methods, :infinity)

  def create_native_transaction(server, verifier_hash),
    do: GenServer.call(server, {:create_native_transaction, verifier_hash}, :infinity)

  def issue_hosted_phone_link(server, request),
    do: GenServer.call(server, {:issue_hosted_phone_link, request}, :infinity)

  def redeem_native_transaction(server, request),
    do: GenServer.call(server, {:redeem_native_transaction, request}, :infinity)

  def native_session(server, bearer),
    do: GenServer.call(server, {:native_session, bearer}, :infinity)

  def first_agent_binding(server, principal),
    do: GenServer.call(server, {:first_agent_binding, principal})

  def authorize_hosted_native_transaction(server, person, transaction, method),
    do:
      GenServer.call(
        server,
        {:authorize_hosted_native_transaction, person, transaction, method},
        :infinity
      )

  def owner_invite_create(server, person, owner_key),
    do: GenServer.call(server, {:owner_invite_create, person, owner_key}, :infinity)

  def owner_invite_create(server, person, owner_key, request_id),
    do: GenServer.call(server, {:owner_invite_create, person, owner_key, request_id}, :infinity)

  def dashboard_origin(server), do: GenServer.call(server, :dashboard_origin, :infinity)

  @doc """
  Create, or return, the one person for a hosted account reference. The person's
  owner key is held by the server and never leaves it; the hosted side gets only
  the person identifier.
  """
  def replace_hosted_organization(server, ref, people),
    do: GenServer.call(server, {:replace_hosted_organization, ref, people}, :infinity)

  def delete_hosted_organization(server, ref),
    do: GenServer.call(server, {:delete_hosted_organization, ref}, :infinity)

  def replace_hosted_group(server, ref, name, people, version),
    do: GenServer.call(server, {:replace_hosted_group, ref, name, people, version}, :infinity)

  def delete_hosted_group(server, ref),
    do: GenServer.call(server, {:delete_hosted_group, ref}, :infinity)

  def hosted_first_messages(:postgres, people),
    do: AttentionServer.HostedFirstMessages.postgres(people)

  def hosted_first_messages(server, people),
    do: GenServer.call(server, {:hosted_first_messages, people}, :infinity)

  # PostgreSQL does not yet project this history for browser reads.
  def hosted_agent_connected(:postgres, _person), do: {:error, :storage_unavailable}

  def hosted_agent_connected(server, person),
    do: GenServer.call(server, {:hosted_agent_connected, person})

  @doc "Hosted: the person's devices, agent connections and waiting requests."
  def agent_log_append(server, kind, tool, text),
    do: GenServer.call(server, {:agent_log_append, kind, tool, text}, :infinity)

  def agent_logs(server, kind), do: GenServer.call(server, {:agent_logs, kind}, :infinity)

  def dashboard_agent_logs(server, person, key, owner, kind),
    do: GenServer.call(server, {:dashboard_agent_logs, person, key, owner, kind}, :infinity)

  @doc "The Activity record for a signed-in administrator: `request` is `{:page, before}` or `{:older, before}`."
  def dashboard_activity(server, person, key, request),
    do: GenServer.call(server, {:dashboard_activity, person, key, request}, :infinity)

  def hosted_connections(server, person),
    do: GenServer.call(server, {:hosted_connections, person}, :infinity)

  @doc "Hosted: Connections' \"Remove device permanently\", or sign-out for a browser."
  def hosted_connection_remove(server, person, id),
    do: GenServer.call(server, {:hosted_connection_remove, person, id}, :infinity)

  @doc "Hosted: Connections' Rename for one of the person's devices or agent connections."
  def hosted_connection_rename(server, person, id, name),
    do: GenServer.call(server, {:hosted_connection_rename, person, id, name}, :infinity)

  def hosted_account_create(server, account_ref),
    do: GenServer.call(server, {:hosted_account_create, account_ref}, :infinity)

  @doc false
  def connector_grant(server, operation, id, body),
    do: GenServer.call(server, {:connector_grant, operation, id, body}, :infinity)

  @doc """
  The person and device key of a connector grant's agent connection, for the
  Hosted loopback listener. A grant provisioned before connections existed
  gets its connection here. A revoked grant is `{:error, :grant_revoked}`.
  """
  def connector_principal(server, grant_id),
    do: GenServer.call(server, {:connector_principal, grant_id}, :infinity)

  @doc """
  Issue a one-use browser sign-in for a hosted person under its server-held owner
  key, recording the readable label the dashboard shows for it. Refuses any
  person that no hosted account owns.
  """
  def hosted_sign_in_create(server, person, label),
    do: GenServer.call(server, {:hosted_sign_in_create, person, label}, :infinity)

  def hosted_notice(server, person, request),
    do: GenServer.call(server, {:hosted_notice, person, request}, :infinity)

  def delete_hosted_person(server, person),
    do: GenServer.call(server, {:delete_hosted_person, person}, :infinity)

  def hosted_set_algorithm(server, person, algorithm),
    do: GenServer.call(server, {:hosted_set_algorithm, person, algorithm}, :infinity)

  def hosted_delivery_state(server, person, target_state),
    do: GenServer.call(server, {:hosted_delivery_state, person, target_state}, :infinity)

  @doc """
  Sets or lifts one source's lock on a hosted account (`"company"` or
  `"administrator"`). `{:ok, %{person_id:, source:, locked:, sources:}}`.
  """
  def hosted_lock(server, person, source, locked?, contact \\ :unchanged),
    do: GenServer.call(server, {:hosted_lock, person, source, locked?, contact}, :infinity)

  @doc "The sources locking a hosted account and whether billing has stopped it."
  def hosted_lock_state(server, person),
    do: GenServer.call(server, {:hosted_lock_state, person}, :infinity)

  @doc "Switches Not pressing, Buried and the trace on or off for one hosted person."
  def hosted_importance_feedback(server, person, enabled?),
    do: GenServer.call(server, {:hosted_importance_feedback, person, enabled?}, :infinity)

  @doc false
  # Orders and scores a person's messages again after their marks changed. The
  # ranker is not asked: it never learns of a mark. A mark also moves the
  # message's return deadline.
  def reapply_marks(state, person),
    do: state |> ensure_priority_view(person) |> reschedule_bounce_sweep()

  @doc """
  Put the designated test account's person into a named product state:
  `no-devices`, `device-waiting` or `device-enrolled`. Acts on no other person.
  """
  def hosted_test_reset(server, target_state),
    do: GenServer.call(server, {:hosted_test_reset, target_state}, 30_000)

  def invitation_resolve(server, token),
    do: GenServer.call(server, {:invitation_resolve, token}, :infinity)

  def invited_enroll(server, invite_token, certificate_der, label, status_secret, kind \\ nil),
    do:
      GenServer.call(
        server,
        {:invited_enroll, invite_token, certificate_der, label, status_secret, kind},
        :infinity
      )

  def owner_pending_decline(server, person, owner_key, code, expected_key, deadline),
    do:
      ActivityLog.call(server, {:owner_pending_decline, person, owner_key, code, expected_key, deadline})

  @doc "Owner-key arguments must come from a proved management TLS peer."
  def owner_pending_lookup(server, person, verified_owner_key, code),
    do:
      GenServer.call(server, {:owner_pending_lookup, person, verified_owner_key, code}, :infinity)

  def owner_pending_approve(
        server,
        person,
        verified_owner_key,
        code,
        expected_key,
        expected_expires_at,
        sender_grants,
        connection_name \\ nil
      ),
      do:
        ActivityLog.call(server, {:owner_pending_approve, person, verified_owner_key, code, expected_key, expected_expires_at, sender_grants, connection_name})

  def owner_revoke_device(server, person, verified_owner_key, device_key),
    do:
      ActivityLog.call(server, {:owner_revoke_device, person, verified_owner_key, device_key})

  @doc """
  Removes one of the person's connections for the dashboard's Devices page:
  a device or agent connection, or a Hosted connector grant. Requires the
  person's current owner key.
  """
  def owner_connection_remove(server, person, verified_owner_key, id),
    do:
      ActivityLog.call(server, {:owner_connection_remove, person, verified_owner_key, id})

  @doc "Renames one of the person's connections. Requires the current owner key."
  def owner_connection_rename(server, person, verified_owner_key, id, name),
    do:
      ActivityLog.call(server, {:owner_connection_rename, person, verified_owner_key, id, name})

  def owner_grant_sender(server, person, verified_owner_key, device_key, pattern),
    do:
      GenServer.call(
        server,
        {:owner_grant_sender, person, verified_owner_key, device_key, pattern},
        :infinity
      )

  def owner_revoke_sender(server, person, verified_owner_key, device_key, pattern),
    do:
      GenServer.call(
        server,
        {:owner_revoke_sender, person, verified_owner_key, device_key, pattern},
        :infinity
      )

  def owner_grant_enrollment_read(
        server,
        person,
        verified_owner_key,
        connector,
        grant_id,
        source,
        target
      ),
      do:
        GenServer.call(
          server,
          {:owner_grant_enrollment_read, person, verified_owner_key, connector, grant_id, source,
           target},
          :infinity
        )

  def owner_revoke_enrollment_read(server, person, verified_owner_key, grant_id),
    do:
      GenServer.call(
        server,
        {:owner_revoke_enrollment_read, person, verified_owner_key, grant_id},
        :infinity
      )

  def owner_grant_maintainer(server, person, verified_owner_key, grant_id, grantee, scopes),
    do:
      GenServer.call(
        server,
        {:owner_grant_maintainer, person, verified_owner_key, grant_id, grantee, scopes},
        :infinity
      )

  def owner_revoke_maintainer(server, person, verified_owner_key, grant_id),
    do:
      GenServer.call(
        server,
        {:owner_revoke_maintainer, person, verified_owner_key, grant_id},
        :infinity
      )

  @doc "Local projection fixture only; does not expose agent service authority on the wire."
  def setup_agent_fixture(server, person, id, key, sender_ids),
    do: GenServer.call(server, {:setup_agent_fixture, person, id, key, sender_ids}, :infinity)

  def fixture_agent_answer(server, key, frame),
    do: GenServer.call(server, {:fixture_agent_answer, key, frame}, :infinity)

  def revoke_agent_fixture(server, key),
    do: GenServer.call(server, {:revoke_agent_fixture, key}, :infinity)

  @doc "Local operator/test provisioning of a certificate's public-key identity."
  def setup_device_certificate(server, person, certificate_der) do
    with {:ok, key} <- DeviceIdentity.from_certificate(certificate_der),
         :ok <- setup_device(server, person, key),
         do: {:ok, key}
  end

  def setup_sender(server, key, pattern),
    do: GenServer.call(server, {:setup_sender, key, pattern}, :infinity)

  def revoke_device(server, key), do: ActivityLog.call(server, {:revoke_device, key})

  @doc "Trusted local fixture seam for an externally recorded source-owner delegation."
  def grant_source_report(server, person, key, source, senders, delegation_ref),
    do:
      GenServer.call(
        server,
        {:grant_source_report, person, key, source, senders, delegation_ref},
        :infinity
      )

  def revoke_source_report(server, person, key, source),
    do: GenServer.call(server, {:revoke_source_report, person, key, source}, :infinity)

  @doc "Trusted local owner fixture for one exact enrollment disclosure grant."
  def grant_enrollment_read_fixture(server, person, connector, grant_id, source, target, issuer),
    do:
      GenServer.call(
        server,
        {:grant_enrollment_read_fixture, person, connector, grant_id, source, target, issuer},
        :infinity
      )

  def revoke_enrollment_read_fixture(server, person, grant_id),
    do: GenServer.call(server, {:revoke_enrollment_read_fixture, person, grant_id}, :infinity)

  if Mix.env() == :test do
    def request_line(server, verified_key, line),
      do: GenServer.call(server, {:request_line, verified_key, line}, :infinity)
  end

  @doc false
  def apply_client_command(server, key, command, sources, durable \\ nil),
    do: GenServer.call(server, {:client_command, key, command, sources, durable}, :infinity)

  @doc false
  def push_server_id(server), do: GenServer.call(server, :push_server_id, :infinity)

  @doc false
  def claim_push(server, now_ms), do: GenServer.call(server, {:claim_push, now_ms}, :infinity)

  @doc false
  def refresh_push_claim(server, claim),
    do: GenServer.call(server, {:refresh_push_claim, claim}, :infinity)

  @doc false
  def enable_push(server), do: GenServer.call(server, :enable_push, :infinity)

  @doc false
  def finish_push(server, claim, outcome, now_ms),
    do: GenServer.call(server, {:finish_push, claim, outcome, now_ms}, :infinity)

  def acknowledged_cursor(server, verified_key),
    do: GenServer.call(server, {:cursor, verified_key}, :infinity)

  @doc "The current person for an enrolled, unrevoked device key (client API principal)."
  def device_person(server, verified_key),
    do: GenServer.call(server, {:device_person, verified_key}, :infinity)

  @doc "Whether a person's account is paused (`inactive_account`), for the client API."
  def account_paused?(server, person),
    do: GenServer.call(server, {:account_paused?, person}, :infinity)

  def end_browser_session(server, browser_session_id),
    do: GenServer.call(server, {:end_browser_session, browser_session_id}, :infinity)

  def browser_push(server, principal, operation),
    do: GenServer.call(server, {:browser_push, principal, operation}, :infinity)

  # Closed chats leave memory a day after their item closed unless the start-up
  # option says otherwise. The first step runs soon after start, because a
  # start loads every chat.
  @park_after_ms 86_400_000
  @park_first_ms 1_000
  @park_interval_ms 60_000

  @impl true
  def init(opts) do
    case startup_store_with_cutoff(opts) do
      {:ok, store, cutoff} ->
        with_parked_chats(%{store: store}, fn -> start(store, cutoff, opts) end)

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Start-up steps read parked chats from the saved store, as requests do.
  defp start(store, cutoff, opts) do
    clock = Keyword.get(opts, :clock, &AttentionServer.Clock.now_ms/0)

    # A browser push configuration whose key cannot be used leaves the
    # feature off, exactly as when it is not configured.
    opts =
      case AttentionServer.BrowserPush.Transport.configure(opts[:browser_push]) do
        :ok ->
          opts

        {:error, _} ->
          Logger.warning(
            "event=harklight_optional_feature_disabled feature=browser_push reason=invalid_configuration"
          )

          Keyword.put(opts, :browser_push, nil)
      end

    initialized =
      with {:ok, cleaned} <- startup_cleanup(store, clock.(), cutoff),
           {:ok, restored} <- restore_ended_origin_sessions(cleaned),
           {:ok, marked} <- backfill_agent_connections(restored),
           :ok <- AttentionServer.BrowserPush.initialize(marked, opts[:browser_push]),
           {:ok, affiliated} <- initialize_shared_affiliation(marked, opts),
           {:ok, switched_on} <- ImportanceFeedback.load(affiliated.db),
           do: {:ok, affiliated, switched_on}

    case initialized do
      {:ok, store, switched_on} ->
        state = %{
          importance_feedback: switched_on,
          store: %{store | browser_push: not is_nil(opts[:browser_push])},
          browser_push: opts[:browser_push],
          browser_push_worker: nil,
          hosted_jev_connection: hosted_jev_connection(opts),
          feature_flags_path: Keyword.get(opts, :feature_flags_path),
          shared_messages: Keyword.get(opts, :shared_messages, false) == true,
          groups: Keyword.get(opts, :groups, false) == true,
          progress_seen: Keyword.get(opts, :progress_seen, false) == true,
          # Temporary flag (docs/feature-flags.md): closed chats leave memory.
          park_closed_chats: Keyword.get(opts, :park_closed_chats, false) == true,
          park_closed_chats_after_ms:
            Keyword.get(opts, :park_closed_chats_after_ms) || @park_after_ms,
          feature_flags_warned: false,
          clock: clock,
          company_recovery_owner_person: Keyword.get(opts, :company_recovery_owner_person),
          default_index: Engine.default_index(store.engine),
          default_timer: nil,
          default_timer_generation: 0,
          bounce_deadline_timer: nil,
          bounce_deadline_generation: 0,
          upload_index: build_upload_index(store.engine),
          active_uploads: %{},
          socket_writes: %{},
          focus_clients: %{},
          focus_clients_by_person: %{},
          held_shows: %{},
          agent_show_receipts: %{},
          focus_streams: %{},
          focus_streams_by_person: %{},
          applied_score_record:
            AppliedScoreRecord.start(
              Keyword.get(opts, :deployment_mode, :self_hosted),
              Keyword.get(opts, :jev_score_record_path)
            ),
          client_rank_cache: %{},
          client_rank_retry: nil,
          scrub: AttentionServer.Store.Scrub.new(),
          priority_views: %{},
          priority_recorded_scores: %{},
          priority_generations: %{},
          priority_timers: %{},
          priority_jobs: %{},
          priority_queued: %{},
          priority_sequences: %{},
          priority_evaluator: Keyword.get(opts, :priority_evaluator, &JevClient.evaluate/1),
          priority_caches: %{},
          priority_cache_epochs: %{},
          priority_failures: %{},
          priority_retry_timers: %{},
          priority_deadline_timers: %{},
          agent_fixture_mode: Keyword.get(opts, :agent_fixture_mode, false) == true,
          source_fixture_mode: Keyword.get(opts, :source_fixture_mode, false) == true,
          enrollment_fixture_mode: Keyword.get(opts, :enrollment_fixture_mode, false) == true,
          push_enabled: Keyword.get(opts, :push_enabled, false) == true,
          sender_names: Keyword.get(opts, :sender_names, %{}),
          join_configuration: Keyword.get(opts, :join_configuration),
          dashboard_origin: Keyword.get(opts, :dashboard_origin),
          hosted_agent_connect_origin: Keyword.get(opts, :hosted_agent_connect_origin),
          hosted_phone_configure: Keyword.get(opts, :hosted_phone_configure, false),
          hosted_phone_links: %{},
          request_address: nil,
          native_passkeys: Keyword.get(opts, :native_passkeys, false),
          hosted_sign_in_methods:
            Keyword.get(opts, :hosted_sign_in_methods) || ~w(google apple email_code),
          first_agent_socket: Keyword.get(opts, :first_agent_socket),
          hosted_test_account: Keyword.get(opts, :hosted_test_account),
          deployment_mode: Keyword.get(opts, :deployment_mode, :self_hosted),
          upload_cap: Keyword.get(opts, :upload_cap, :none)
        }

        state = initialize_priority_views(state)
        state = initialize_client_ranks(state)
        state = reschedule_default_sweep(state, state.default_index)
        state = reschedule_bounce_sweep(state)
        if opts[:browser_push], do: send(self(), :browser_push_dispatch)
        schedule_change_log_prune(0)
        schedule_scrub()
        if state.park_closed_chats, do: schedule_park(@park_first_ms)
        {:ok, AttentionServer.AgentAPI.FeedActivity.reset(state)}

      error ->
        Store.close(store)

        {:stop,
         startup_reason(opts, :store_initialization_failed, {:storage_unavailable, error})}
    end
  end

  defp restore_ended_origin_sessions(store) do
    engine = store.engine
    next = Conversation.reopen_ended(engine)

    if next === engine do
      {:ok, store}
    else
      audit = %{
        person: "system",
        actor: "local_operator",
        action: "restore_ended_origin_sessions"
      }

      case Store.commit(store, next, audit) do
        {:ok, restored} -> {:ok, restored}
        {:error, reason, _} -> {:error, reason}
      end
    end
  end

  # Sender grants used to mark which certificate devices are agent
  # connections. Carry that over to the explicit marker once.
  defp backfill_agent_connections(store) do
    next = Engine.backfill_agent_connections(store.engine)

    if next === store.engine do
      {:ok, store}
    else
      audit = %{person: "system", actor: "local_operator", action: "backfill_agent_connections"}

      case Store.commit(store, next, audit) do
        {:ok, marked} -> {:ok, marked}
        {:error, reason, _} -> {:error, reason}
      end
    end
  end

  defp initialize_shared_affiliation(store, opts) do
    if store.mode == :keyed and Keyword.get(opts, :shared_messages) == true and
         Keyword.get(opts, :deployment_mode, :self_hosted) == :self_hosted and
         not Map.has_key?(store.engine.local_organizations, :default) do
      next = Engine.initialize_local_organization(store.engine)

      audit = %{
        person: "system",
        actor: "local_operator",
        action: "initialize_local_organization"
      }

      case Store.commit(store, next, audit) do
        {:ok, initialized} -> {:ok, initialized}
        {:error, reason, _} -> {:error, reason}
      end
    else
      {:ok, store}
    end
  end

  defp startup_store_with_cutoff(opts) do
    with {:ok, cutoff} <- AttentionServer.BouncePolicy.cutoff(),
         {:ok, store} <- open_startup_store(opts) do
      {:ok, store, cutoff}
    end
  end

  # The store writes the change log in every commit. It is turned on once,
  # here, before any startup commit; a store that cannot keep it (one with no
  # path) does not start.
  # Change-log rows older than the retention window are pruned daily; a cursor
  # older than the oldest retained row gets cursor_expired.
  @change_log_retention_ms 30 * 24 * 60 * 60 * 1_000
  @change_log_prune_interval_ms 24 * 60 * 60 * 1_000
  @client_rank_retry_ms 250

  # Store.Scrub compares one range of records per interval: about a thousandth
  # of the Relay's time, and seven minutes for a store of 40,000 records.
  @scrub_interval_ms 1_000

  defp schedule_scrub, do: Process.send_after(self(), :scrub, @scrub_interval_ms)

  defp schedule_park(after_ms), do: Process.send_after(self(), :park_closed_chats, after_ms)

  defp schedule_change_log_prune(delay_ms),
    do: Process.send_after(self(), :change_log_prune, delay_ms)

  defp open_startup_store(opts) do
    case Store.open_relay(Keyword.get(opts, :store_path), startup_park(opts)) do
      {:ok, store} ->
        store = Store.track_relay_writes(store)
        with_parked_chats(%{store: store}, fn -> initialize_store(store, opts) end)

      {:error, reason} ->
        {:error, startup_reason(opts, :store_open_failed, reason)}
    end
  end

  # With the flag on, the chats the park step would park are not loaded at all.
  defp startup_park(opts) do
    if Keyword.get(opts, :park_closed_chats, false) == true do
      clock = Keyword.get(opts, :clock, &AttentionServer.Clock.now_ms/0)
      {clock.(), Keyword.get(opts, :park_closed_chats_after_ms) || @park_after_ms}
    end
  end

  defp initialize_store(store, opts) do
    result =
      if Keyword.get(opts, :sign_in_s1, false) do
        mode = Keyword.get(opts, :deployment_mode, :self_hosted)
        devices = Keyword.get(opts, :auth_migration_devices, [])

        cond do
          mode == :saas and devices != [] ->
            {:error, :hosted_auth_migration_not_supported}

          Enum.uniq(devices) != devices ->
            {:error, :duplicate_auth_migration_device}

          true ->
            Store.activate_auth(store, mode, devices)
        end
      else
        {:ok, store}
      end

    with {:ok, ready} <- result,
         :ok <- prepare_browser_activity(ready),
         :ok <- prepare_people(ready, opts) do
      enable_change_log(ready, opts)
    else
      {:error, reason} ->
        Store.close(store)

        {:error,
         startup_reason(opts, :store_initialization_failed, {:storage_unavailable, reason})}
    end
  end

  defp prepare_browser_activity(%{auth_schema: %{}, db: db}), do: BrowserAuth.ensure_activity(db)
  defp prepare_browser_activity(_store), do: :ok

  defp prepare_people(%{db: db}, opts) do
    if is_nil(db) or Keyword.get(opts, :deployment_mode, :self_hosted) != :self_hosted,
      do: :ok,
      else: People.ensure_tables(db)
  end

  defp enable_change_log(store, opts) do
    case Store.enable_change_log(store) do
      {:ok, store} ->
        {:ok, store}

      {:error, reason} ->
        Diagnostics.failure(:server_startup, :configuration, reason, :unavailable)
        Store.close(store)

        {:error,
         startup_reason(opts, :store_initialization_failed, {:storage_unavailable, reason})}
    end
  end

  # The local operator CLI needs the phase without exposing internal reasons.
  # Regular Relay callers keep their existing startup errors.
  defp startup_reason(opts, phase, reason)
       when reason == :storage_unavailable or
              (is_tuple(reason) and tuple_size(reason) == 2 and
                 elem(reason, 0) == :storage_unavailable) do
    if Keyword.get(opts, :operator_startup_errors, false), do: phase, else: reason
  end

  defp startup_reason(_opts, _phase, reason), do: reason

  defp startup_cleanup(store, now_ms, cutoff) do
    actor_keys = browser_actor_keys(store.engine)
    engine = discard_browser_actor_state(store.engine, actor_keys)

    with :ok <- Store.discard_building_inbox_snapshots(store),
         {:ok, store} <- commit_browser_cleanup(store, engine),
         {:ok, store} <- resume_bounces(store, now_ms, cutoff),
         :ok <- Store.discard_browser_inbox_snapshots(store) do
      {:ok, store}
    else
      {:error, reason, _store} -> {:error, reason}
      error -> error
    end
  end

  defp resume_bounces(store, now_ms, cutoff) do
    {engine, keys, counts} = BounceDecision.startup(store.engine, now_ms, cutoff)

    if engine == store.engine do
      {:ok, store}
    else
      audit = %{person: "system", actor: "bounce_decision", action: "resume_bounces"}

      with {:ok, engine} <-
             AttentionServer.AgentAPI.Advisories.stamp_decisions(store, engine, keys),
           {:ok, updated} <- commit(store, engine, audit) do
        if counts.backfilled > 0 do
          Logger.info(
            "event=harklight_bounce_backfill selections=#{counts.backfilled} overdue_full_bounces=#{counts.backfilled_full}"
          )
        end

        {:ok, updated}
      end
    end
  end

  defp commit_browser_cleanup(store, engine) do
    if engine == store.engine do
      {:ok, store}
    else
      commit(store, engine, %{
        person: "system",
        actor: "browser_session",
        action: "browser_session_restart"
      })
    end
  end

  @impl true
  def terminate(_reason, %{store: store} = state) do
    if worker = state[:browser_push_worker] do
      {pid, _monitor} = worker
      Process.exit(pid, :shutdown)
    end

    Store.close(store)
  end

  # Issue a one-use browser sign-in for a person under its verified or server-held
  # owner key. The URL is present only when a dashboard origin is configured.
  defp issue_browser_sign_in(state, engine, person, owner, actor) do
    token = "hbs1_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    {:ok, hash} = AttentionServer.BrowserSignIn.token_hash(token)
    now = AttentionServer.Clock.now_ms()

    case AttentionServer.BrowserSignIn.issue(engine, person, owner, hash, now) do
      {:ok, next, record} ->
        case commit(state.store, next, %{
               person: person,
               actor: actor,
               action: "owner_browser_sign_in_create"
             }) do
          {:ok, store} ->
            response = %{
              "v" => 1,
              "person_id" => person,
              "sign_in_token" => token,
              "expires_at" => record.expires_at
            }

            response =
              case state.dashboard_origin do
                origin when is_binary(origin) ->
                  Map.put(response, "sign_in_url", origin <> "/sign-in#" <> token)

                _ ->
                  response
              end

            {:ok, response, %{state | store: store}}

          _ ->
            {:error, :storage_unavailable}
        end

      error ->
        error
    end
  end

  defp hosted_phone_configure?(state) do
    state.hosted_phone_configure and state.deployment_mode == :saas and
      is_map(state.store.auth_schema)
  end

  defp issue_hosted_phone_link_request(
         %{"person_id" => person, "display_name" => name, "email" => email} = request,
         state
       )
       when map_size(request) == 3 and is_binary(person) and byte_size(person) > 0 and
              is_binary(name) and byte_size(name) > 0 and is_binary(email) and
              byte_size(email) > 0 do
    case hosted_unlocked_record(state.store.engine, person) do
      {:ok, _} ->
        now = state.clock.()
        token = BrowserAuth.new_secret()
        digest = DeviceProof.digest(token)
        expires = now + @hosted_phone_link_window_ms
        grant = %{person: person, name: name, email: email, expires: expires}
        links = Map.reject(state.hosted_phone_links, fn {_, grant} -> grant.expires <= now end)
        links = Map.put(links, digest, grant)

        Process.send_after(
          self(),
          {:expire_hosted_phone_link, digest, expires},
          @hosted_phone_link_window_ms
        )

        {:reply, {:ok, token}, %{state | hosted_phone_links: links}}

      error ->
        {:reply, error, state}
    end
  end

  defp issue_hosted_phone_link_request(_, state), do: {:reply, {:error, :invalid_request}, state}

  defp redeem_hosted_phone_link(
         %{
           "token" => token,
           "public_key" => _,
           "label" => _,
           "session_hash" => _,
           "signature" => _
         } = request,
         state
       )
       when map_size(request) == 6 do
    now = state.clock.()
    store = state.store

    with true <- DeviceProof.secret?(token),
         digest = DeviceProof.digest(token),
         {:ok, grant} <- phone_link_grant(state.hosted_phone_links, digest, now),
         {:ok, _} <- hosted_record(store.engine, grant.person),
         {:ok, next, redemption, response} <-
           NativeSignIn.prepare_phone_link(store.db, store.engine, grant.person, request, now) do
      response = Map.merge(response, %{"display_name" => grant.name, "email" => grant.email})

      case commit_native_redemption(state, next, redemption, response) do
        {:reply, {:ok, _} = result, committed} ->
          used = %{used: true, expires: grant.expires}
          links = Map.put(committed.hosted_phone_links, digest, used)
          {:reply, result, %{committed | hosted_phone_links: links}}

        error ->
          error
      end
    else
      false -> {:reply, {:error, :invalid_request}, state}
      {:error, :not_hosted} -> {:reply, {:error, :link_invalid}, state}
      error -> {:reply, error, state}
    end
  end

  defp redeem_hosted_phone_link(_, state), do: {:reply, {:error, :invalid_request}, state}

  defp phone_link_grant(links, digest, now) do
    case Map.get(links, digest) do
      nil -> {:error, :link_invalid}
      %{expires: expires} when expires <= now -> {:error, :link_expired}
      %{used: true} -> {:error, :link_used}
      %{person: _} = grant -> {:ok, grant}
      _ -> {:error, :link_expired}
    end
  end

  defp commit_native_redemption(state, next, redemption, response) do
    audit = %{
      person: redemption.person,
      actor: redemption.device,
      action: "native_sign_in",
      native_redemption: redemption
    }

    case commit(state.store, next, audit) do
      {:ok, store} ->
        notify_native_recovery(redemption)
        {:reply, {:ok, response}, %{state | store: store}}

      _ ->
        {:reply, {:error, :storage_unavailable}, state}
    end
  end

  # Locking ends the person's own browser sessions and withdraws their pending
  # app sign-ins, in the commit that records the lock. Other people's sessions in
  # the same browser stay.
  defp drop_phone_links(state, person) do
    links = Map.reject(state.hosted_phone_links, fn {_, grant} -> Map.get(grant, :person) == person end)
    %{state | hosted_phone_links: links}
  end

  defp hosted_lock_sessions(%{auth_schema: %{}, db: db}, person, true),
    do: BrowserAuth.person_sessions(db, person)

  defp hosted_lock_sessions(_store, _person, _locked?), do: {:ok, []}

  defp commit_hosted_lock(state, next, person, source, locked?, sessions) do
    audit = %{
      person: person,
      actor: "hosted_component",
      action: "hosted_person_#{if locked?, do: "lock", else: "unlock"}_#{source}"
    }

    audit =
      case state.store do
        %{auth_schema: %{}} when locked? ->
          Map.put(audit, :person_rows, fn db ->
            with :ok <- NativeSignIn.withdraw_authorized(db, person),
                 :ok <- BrowserAuth.withdraw_grants(db, person) do
              Enum.reduce_while(sessions, :ok, fn hash, :ok ->
                case BrowserAuth.delete_session(db, hash) do
                  :ok -> {:cont, :ok}
                  error -> {:halt, error}
                end
              end)
            end
          end)

        _ ->
          audit
      end

    if next == state.store.engine do
      {:ok, state}
    else
      case commit(state.store, next, audit) do
        {:ok, store} -> {:ok, %{state | store: store}}
        {:error, _, _} -> {:error, :storage_unavailable}
      end
    end
  end

  # A locked account's owner key has no authority: the sign-in is refused as locked.
  defp hosted_owner_revision(engine, person, key) do
    case Engine.owner_revision(engine, person, key) do
      {:error, :forbidden} -> {:error, :locked}
      other -> other
    end
  end

  defp hosted_unlocked_record(engine, person) do
    with {:ok, record} <- hosted_record(engine, person),
         false <- Engine.locked_out?(engine, person) do
      {:ok, record}
    else
      true -> {:error, :locked}
      error -> error
    end
  end

  defp hosted_record(engine, person) do
    case Engine.hosted_account(engine, person) do
      %{} = record -> {:ok, record}
      nil -> {:error, :not_hosted}
    end
  end

  # The test account is always labelled "Test account"; any other hosted account
  # carries the label the hosted side last supplied, and keeps it when none is given.
  defp hosted_label_for(engine, person, true, _label),
    do: Engine.hosted_account_label(engine, person, @hosted_test_label)

  defp hosted_label_for(engine, _person, false, nil), do: {:ok, engine}

  defp hosted_label_for(engine, person, false, label),
    do: Engine.hosted_account_label(engine, person, label)

  defp with_hosted_label(map, key, engine), do: with_hosted_label(map, key, engine, map.person_id)

  defp with_hosted_label(map, key, engine, person) do
    case Engine.hosted_account(engine, person) do
      %{label: label} when is_binary(label) -> Map.put(map, key, label)
      _ -> map
    end
  end

  # Reach the named test state through the ordinary invitation, join and approval
  # steps with a throwaway device stand-in, so the dashboard shows real rows.
  defp hosted_test_stage(engine, _person, _owner, "no-devices", _state), do: {:ok, engine, nil}

  defp hosted_test_stage(_engine, _person, _owner, _target, %{join_configuration: nil}),
    do: {:error, :join_unavailable}

  defp hosted_test_stage(engine, person, owner, target, state) do
    now = AttentionServer.Clock.now_ms()
    token = :crypto.strong_rand_bytes(32)
    hash = :crypto.hash(:sha256, token)
    %{cert: certificate} = hosted_test_device()
    status_hash = :crypto.hash(:sha256, :crypto.strong_rand_bytes(32))
    config = state.join_configuration

    with {:ok, invited, _invite} <-
           AttentionServer.GuidedJoin.create(engine, person, owner, hash, config),
         {:ok, waiting, %{"approval_code" => code}} <-
           guided_pending(
             invited,
             hash,
             certificate,
             @hosted_test_device,
             status_hash,
             config,
             "device",
             8
           ) do
      case target do
        "device-waiting" ->
          {:ok, waiting, code}

        "device-enrolled" ->
          item = Map.fetch!(waiting.pending_enrollments, code)

          case Engine.pending_approve(
                 waiting,
                 person,
                 owner,
                 code,
                 item.key,
                 item.expires_at,
                 [],
                 now
               ) do
            {:ok, enrolled, _device_key} -> {:ok, enrolled, code}
            {:error, reason} -> {:error, reason}
          end
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :refused}
    end
  end

  defp hosted_test_device do
    :public_key.pkix_test_root_cert(String.to_charlist(@hosted_test_device),
      key: {:namedCurve, :secp256r1}
    )
  end

  defp guided_pending(_, _, _, _, _, _, _, 0), do: {:error, :refused}

  defp guided_pending(engine, hash, cert, label, secret, config, kind, attempts) do
    code = :crypto.strong_rand_bytes(7) |> Base.encode32(padding: false) |> binary_part(0, 10)

    case AttentionServer.GuidedJoin.redeem(engine, hash, cert, label, secret, code, config, kind) do
      {:error, :collision} ->
        guided_pending(engine, hash, cert, label, secret, config, kind, attempts - 1)

      result ->
        result
    end
  end

  defp secret_hash(hex) when is_binary(hex) and byte_size(hex) == 64 do
    with {:ok, secret} <- Base.decode16(hex, case: :lower),
         true <- byte_size(secret) == 32,
         do: {:ok, :crypto.hash(:sha256, secret)},
         else: (_ -> {:error, :invalid_secret})
  end

  defp secret_hash(_), do: {:error, :invalid_secret}

  defp generate_pending(_engine, _certificate, _label, _kind, 0),
    do: {:error, :storage_unavailable}

  defp generate_pending(engine, certificate, label, kind, attempts) do
    secret = :crypto.strong_rand_bytes(32)
    secret_hash = :crypto.hash(:sha256, secret)

    # A key that already has a waiting plain request gets that same request and
    # approval code back; only its status secret changes.
    case Engine.pending_restart(engine, certificate, label, secret_hash) do
      {:ok, next, code} ->
        {:ok, next, code, secret}

      :none ->
        code = :crypto.strong_rand_bytes(7) |> Base.encode32(padding: false) |> binary_part(0, 10)

        case Engine.pending_enroll(engine, certificate, label, code, secret_hash, kind) do
          {:ok, next} -> {:ok, next, code, secret}
          {:error, :collision} -> generate_pending(engine, certificate, label, kind, attempts - 1)
          error -> error
        end
    end
  end

  @impl true
  def handle_call({:from_address, address, request}, from, state) do
    case handle_call(request, from, %{state | request_address: address}) do
      {:reply, reply, next} -> {:reply, reply, %{next | request_address: nil}}
      {:noreply, next} -> {:noreply, %{next | request_address: nil}}
    end
  end

  def handle_call(request, from, state) do
    with_parked_chats(state, fn ->
      Persistence.with_reads(state.store.engine, fn ->
        case dispatch_call(request, from, state) do
          {:reply, {:socket_write, socket, authority, frames, completion}, next} ->
            next = rank_client_items(state, next)
            {:noreply, enqueue_socket_write(next, socket, authority, frames, completion, from)}

          {:reply, reply, next} ->
            {:reply, reply, finalize_server_step(state, next)}

          {:noreply, next} ->
            {:noreply, finalize_server_step(state, next)}
        end
      end)
    end)
  end

  # Reads of parked chats go to the saved store for the length of one step.
  defp with_parked_chats(%{store: store}, step) do
    AttentionServer.ParkedChats.with_reader(
      AttentionServer.Store.ParkedChatReader.new(store.db, store.upload_dir),
      step
    )
  end

  defp dispatch_call(request, _from, state) when CommittedRead.supported?(request),
    do: {:reply, CommittedRead.execute(state.store.engine, request), state}

  if Mix.env() == :test do
    defp dispatch_call({:request_line, key, raw}, _from, state) do
      {reply, next} = request(state, key, raw)
      {:reply, reply, next}
    end
  end

  defp dispatch_call(
         {:client_command, key, command, sources, durable},
         _from,
         state
       ) do
    with {:ok, person} <- Engine.authorized_person(state.store.engine, key),
         {:ok, nil} <- before_app_command(state, durable),
         :ok <- client_command_enabled(state, command),
         :ok <- Command.verify_sources(state.store, person, sources) do
      {reply, next} = perform_command(state, key, command, sources, durable)
      {:reply, committed_app_response(next, durable, reply), next}
    else
      {:replay, status, body} -> {:reply, {:retained, status, body, true}, state}
      {:error, :idempotency_conflict} -> {:reply, {:error, "operation_conflict", nil, nil}, state}
      error -> {:reply, error, state}
    end
  end

  defp dispatch_call(:push_server_id, _from, state),
    do: {:reply, state.store.engine.relay_instance_id, state}

  defp dispatch_call(:enable_push, _from, state),
    do: {:reply, :ok, %{state | push_enabled: true}}

  defp dispatch_call({:claim_push, now_ms}, _from, state) when is_integer(now_ms) do
    case Engine.claim_push(state.store.engine, now_ms) do
      {:ok, next_engine, claim} when next_engine == state.store.engine ->
        {:reply, {:ok, claim}, state}

      {:ok, next_engine, claim} ->
        with {:ok, claim} <- put_push_revision(state.store, claim),
             {:ok, store} <-
               commit(state.store, next_engine, %{
                 person: if(claim, do: claim.person, else: "system"),
                 actor: "apns_dispatcher",
                 action: "push_claim"
               }) do
          {:reply, {:ok, claim}, %{state | store: store}}
        else
          _ -> {:reply, {:error, :storage_unavailable}, state}
        end
    end
  end

  defp dispatch_call({:refresh_push_claim, claim}, _from, state) do
    result =
      case Engine.refresh_push_claim(
             state.store.engine,
             claim,
             state.shared_messages,
             Map.get(state, :groups, false)
           ) do
        {:ok, refreshed} -> put_push_revision(state.store, refreshed)
        :skip -> :skip
      end

    {:reply, result, state}
  end

  defp dispatch_call({:finish_push, claim, outcome, now_ms}, _from, state)
       when is_integer(now_ms) do
    case Engine.finish_push(state.store.engine, claim, outcome, now_ms) do
      {:ok, next_engine} when next_engine == state.store.engine ->
        {:reply, :ok, state}

      {:ok, next_engine} ->
        case commit(state.store, next_engine, %{
               person: claim.person,
               actor: "apns_dispatcher",
               action: "push_finish"
             }) do
          {:ok, store} -> {:reply, :ok, %{state | store: store}}
          {:error, _, _} -> {:reply, {:error, :storage_unavailable}, state}
        end
    end
  end

  defp dispatch_call({:device_person, key}, _from, state),
    do: {:reply, Engine.authorized_person(state.store.engine, key), state}

  defp dispatch_call({:account_paused?, person}, _from, state),
    do: {:reply, Engine.delivery_stopped?(state.store.engine, person), state}

  defp dispatch_call(
         {:dashboard_prioritization, person, key, configured_owner_person},
         _from,
         state
       ) do
    if state.deployment_mode == :self_hosted and person == configured_owner_person and
         match?({:ok, ^person, _revision}, Engine.owner_identity(state.store.engine, key)) do
      state = ensure_priority_view(state, person)
      {:reply, {:ok, priority_settings(state, person)}, state}
    else
      {:reply, {:error, :forbidden}, state}
    end
  end

  defp dispatch_call({:save_dashboard_levels, person, key, rows}, _from, state) do
    with {:ok, ^person, _revision} <- Engine.owner_identity(state.store.engine, key),
         {:ok, levels} <- BouncePolicy.normalize_levels(rows),
         {:ok, next, config} <-
           BounceDecision.configure_levels(state.store.engine, person, levels, state.clock.()) do
      if next == state.store.engine do
        {:reply, {:ok, %{"levels" => BouncePolicy.public_levels(config.levels)}}, state}
      else
        case commit(
               state.store,
               next,
               %{
                 person: person,
                 actor: key,
                 action: "dashboard_levels",
                 activity: activity(state, settings_event(person, "priority levels"))
               }
             ) do
          {:ok, store} ->
            next_state = %{state | store: store}

            {:reply, {:ok, %{"levels" => BouncePolicy.public_levels(config.levels)}}, next_state}

          _ ->
            {:reply, {:error, :storage_unavailable}, state}
        end
      end
    else
      {:error, :invalid_levels} -> {:reply, {:error, :invalid_levels}, state}
      _ -> {:reply, {:error, :forbidden}, state}
    end
  end

  defp dispatch_call(
         {:save_dashboard_prioritization, person, key, configured_owner_person, algorithm,
          endpoint, model},
         _from,
         state
       ) do
    case save_priority_settings(
           state,
           person,
           key,
           configured_owner_person,
           algorithm,
           endpoint,
           model
         ) do
      {:ok, next, result} -> {:reply, {:ok, result}, next}
      {:error, reason, next, result} -> {:reply, {:error, reason, result}, next}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:upload_begin, key, attrs, size}, {worker, _}, state) do
    with {:ok, person} <- Engine.authorized_person(state.store.engine, key),
         true <- valid_upload_attributes?(attrs),
         true <- is_integer(size) and size >= 0,
         true <- state.upload_cap == :none or size <= state.upload_cap do
      case begin_upload(state, person, key, attrs, worker) do
        {:ok, lease, next} -> {:reply, {:ok, lease}, next}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      false when is_integer(size) and is_integer(state.upload_cap) and size > state.upload_cap ->
        {:reply, {:error, :upload_cap_exceeded}, state}

      _ ->
        {:reply, {:error, :invalid_upload}, state}
    end
  end

  defp dispatch_call({:upload_end, lease}, _from, state) do
    if active = Map.get(state.active_uploads, lease),
      do: Process.demonitor(active.monitor, [:flush])

    {:reply, :ok, %{state | active_uploads: Map.delete(state.active_uploads, lease)}}
  end

  defp dispatch_call({:upload_prepare, key, attrs, size, hash, lease}, _from, state),
    do: upload_prepare_call(state, key, attrs, size, hash, lease)

  defp dispatch_call({:upload_commit, key, upload, published, lease}, _from, state),
    do: upload_commit_call(state, key, upload, published, lease)

  defp dispatch_call({:fetch_file, key, id}, _from, state) do
    case Engine.authorized_person(state.store.engine, key) do
      {:ok, person} ->
        {:reply, fetched_file_for_person(state, person, id), state}

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call(
         {:browser_fetch_file, person, owner_key, owner_revision, id},
         _from,
         state
       ) do
    case Engine.owner_revision(state.store.engine, person, owner_key) do
      {:ok, ^owner_revision} ->
        {:reply, fetched_file_for_person(state, person, id), state}

      _ ->
        {:reply, {:error, :session_ended}, state}
    end
  end

  # Client API v2 modules run in the relay's serialized step, so a response and
  # the change-log position it reports come from one state.
  defp dispatch_call({:client_api, handler, request}, from, state) when is_atom(handler),
    do: handler.handle_call(request, from, state)

  defp dispatch_call({:focus_stream_attach, key, worker}, _from, state) when is_pid(worker) do
    case focus_device_person(state.store.engine, key) do
      {:ok, person} ->
        if existing = Map.get(state.focus_streams, worker) do
          Process.demonitor(existing.monitor, [:flush])
        end

        monitor = Process.monitor(worker)
        stream = %{key: key, person: person, monitor: monitor}
        next = put_focus_stream(state, worker, stream)
        {:reply, {:ok, focus_list(next, person)}, next}

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call({:origin_ack2, key, feed_seq, declaration}, _from, state) do
    case Engine.origin_ack2(state.store.engine, key, feed_seq, declaration) do
      {:ok, next, reply} ->
        case commit(state.store, next, audit(state.store.engine, key, "origin_ack2")) do
          {:ok, store} -> {:reply, {:ok, reply}, %{state | store: store}}
          _ -> {:reply, {:error, :storage_unavailable}, state}
        end

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call({:owner_send_line, person, key, revision, socket, line}, _from, state) do
    result =
      case Engine.owner_revision(state.store.engine, person, key) do
        {:ok, ^revision} ->
          {:socket_write, socket, {:owner, person, key, revision}, [line], :result}

        _ ->
          {:error, :forbidden}
      end

    {:reply, result, state}
  end

  defp dispatch_call(
         {:pending_enroll, _certificate, _label, _kind},
         _from,
         %{deployment_mode: :saas, store: %{auth_schema: %{}}} = state
       ),
       do: {:reply, {:error, :not_found}, state}

  defp dispatch_call({:pending_enroll, certificate_der, label, kind}, _from, state) do
    case generate_pending(state.store.engine, certificate_der, label, kind, 8) do
      {:ok, next_engine, code, secret} ->
        case commit(state.store, next_engine, %{
               person: "unassigned",
               actor: "pending_submitter",
               action: "pending_enrollment"
             }) do
          {:ok, store} ->
            {:reply,
             {:ok,
              %{
                approval_code: code,
                status_secret: Base.encode16(secret, case: :lower),
                expires_at: next_engine.pending_enrollments[code].expires_at,
                status_expires_at: next_engine.pending_enrollments[code].status_expires_at
              }}, %{state | store: store}}

          {:error, _, _} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:local_passkey, operation, payload}, _from, state) do
    result =
      case {state.deployment_mode, state.store} do
        {:self_hosted, %{auth_schema: %{}}} -> local_passkey_operation(state, operation, payload)
        _ -> {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:claim_company_observation, issuers}, _from, state) do
    result =
      with {:ok, settings, identities} <- company_observation_candidates(state, issuers) do
        case identities do
          [] ->
            {:ok, nil}

          _ ->
            with {:ok, claim} <-
                   AttentionServer.CompanyObservations.claim(
                     state.store.db,
                     identities,
                     AttentionServer.CompanySetup.observation_revision(settings),
                     state.clock.()
                   ) do
              {:ok, if(claim, do: Map.put(claim, :client_id, settings["client_id"]))}
            end
        end
      else
        :unavailable -> {:ok, nil}
        error -> error
      end

    {:reply, result, state}
  end

  defp dispatch_call({:finish_company_observation, claim, result}, _from, state) do
    with {:ok, settings, identities} <- company_observation_candidates(state, [claim.issuer]),
         true <-
           AttentionServer.CompanySetup.observation_revision(settings) == claim.settings_revision,
         true <- settings["client_id"] == claim.client_id,
         true <-
           Enum.any?(
             identities,
             &(&1.issuer == claim.issuer and &1.subject == claim.subject and
                 &1.person_id == claim.person_id)
           ),
         true <- AttentionServer.CompanyObservations.current?(state.store.db, claim) do
      outcome = AttentionServer.CompanyObserver.outcome(result, claim)

      applied =
        if outcome == :denied,
          do: people_operation(state, :lock, {claim.person_id, "company", nil}),
          else: {:reply, :ok, state}

      case applied do
        {:reply, :ok, next} ->
          reply =
            with :ok <- AttentionServer.CompanyObservations.finish(next.store.db, claim, outcome),
                 do: {:ok, outcome}

          {:reply, reply, next}

        other ->
          other
      end
    else
      _ -> {:reply, {:ok, :superseded}, state}
    end
  end

  defp dispatch_call({:company_member, :pending?, reference}, _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}, db: db}} = state) when not is_nil(db),
    do: {:reply, AttentionServer.CompanyMembers.pending?(db, reference), state}

  defp dispatch_call({:company_member, operation, payload}, _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}, db: db}} = state) when not is_nil(db) do
    if AttentionServer.CompanySetup.enabled?(db) do
      with :ok <- AttentionServer.CompanyMembers.ensure_tables(db) do
        company_member_operation(state, operation, payload)
      else
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :disabled}, state}
    end
  end
  defp dispatch_call({:company_member, :pending?, _}, _from, state), do: {:reply, false, state}
  defp dispatch_call({:company_member, _, _}, _from, state), do: {:reply, {:error, :disabled}, state}

  defp dispatch_call(:company_member_help, _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}, db: db}} = state) when not is_nil(db) do
    result = with :ok <- AttentionServer.CompanySetup.ensure_tables(db),
         {:ok, settings} <- AttentionServer.CompanySetup.read(db),
      do: {:ok, AttentionServer.CompanySetup.public(settings)}
    {:reply, result, state}
  end
  defp dispatch_call(:company_member_help, _from, state), do: {:reply, {:error, :disabled}, state}

  defp dispatch_call(:company_enabled?, _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}, db: db}} = state) when not is_nil(db),
    do: {:reply, AttentionServer.CompanySetup.enabled?(db), state}
  defp dispatch_call(:company_enabled?, _from, state), do: {:reply, false, state}

  defp dispatch_call({:company_setup, {configured, person}, operation, payload}, _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}, db: db}} = state) when not is_nil(db) do
    result =
      if People.administrator?(db, configured, person) do
        with :ok <- AttentionServer.CompanySetup.ensure_tables(db) do
          case {operation, payload} do
            {:read, _} -> AttentionServer.CompanySetup.read(db)
            {:save, fields} -> AttentionServer.CompanySetup.save(db, fields)
            {:set_enabled, enabled} -> AttentionServer.CompanySetup.set_enabled(db, enabled)
            {:begin_test, browser} -> AttentionServer.CompanySetup.begin_test(db, person, browser)
            {:take_test, {browser, reference}} -> AttentionServer.CompanySetup.take_test(db, person, browser, reference)
          end
        end
      else
        {:error, :forbidden}
      end
    {:reply, result, state}
  end

  defp dispatch_call({:company_setup, _, _, _}, _from, state),
    do: {:reply, {:error, :disabled}, state}

  defp dispatch_call(
         {:people, operation, payload},
         _from,
         %{deployment_mode: :self_hosted, store: %{auth_schema: %{}}} = state
       ),
       do: people_operation(state, operation, payload)

  defp dispatch_call({:people, _operation, _payload}, _from, state),
    do: {:reply, {:error, :disabled}, state}

  defp dispatch_call({:owner_sign_in_code, person, key}, _from, state) do
    result =
      case {state.deployment_mode, state.store} do
        {:self_hosted, %{auth_schema: %{}, db: db, engine: engine}} ->
          LocalSignIn.issue(db, engine, person, key, state.clock.())

        _ ->
          {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:redeem_owner_code, code, transaction}, _from, state) do
    result =
      case {state.deployment_mode, state.store} do
        {:self_hosted, %{auth_schema: %{}, db: db, engine: engine}} ->
          LocalSignIn.redeem(db, engine, code, transaction, state.clock.())

        _ ->
          {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp dispatch_call(
         {:owner_browser_sign_in_create, _, _},
         _from,
         %{store: %{auth_schema: %{}}} = state
       ),
       do: {:reply, {:error, :not_found}, state}

  defp dispatch_call({:owner_browser_sign_in_create, person, owner}, _from, state) do
    case issue_browser_sign_in(state, state.store.engine, person, owner, owner) do
      {:ok, response, next} -> {:reply, {:ok, response}, next}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:replace_hosted_organization, ref, people}, _from, state) do
    result =
      Engine.replace_hosted_organization(state.store.engine, ref, people, Ecto.UUID.generate())

    commit_hosted_organization(state, result, "hosted_organization_replace")
  end

  defp dispatch_call({:delete_hosted_organization, ref}, _from, state) do
    result = Engine.delete_hosted_organization(state.store.engine, ref)
    commit_hosted_organization(state, result, "hosted_organization_delete")
  end

  defp dispatch_call(
         {:replace_hosted_group, ref, name, people, version},
         _from,
         %{deployment_mode: :saas, groups: true, shared_messages: true, store: %{mode: :keyed}} =
           state
       ) do
    result =
      AttentionServer.Groups.replace_hosted(
        state.store.engine,
        ref,
        Ecto.UUID.generate(),
        name,
        people,
        version
      )

    commit_hosted_group(state, result, "hosted_group_replace")
  end

  defp dispatch_call({:replace_hosted_group, _, _, _, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  defp dispatch_call(
         {:delete_hosted_group, ref},
         _from,
         %{deployment_mode: :saas, groups: true, shared_messages: true, store: %{mode: :keyed}} =
           state
       ) do
    result = AttentionServer.Groups.delete_hosted(state.store.engine, ref)
    commit_hosted_organization(state, result, "hosted_group_delete")
  end

  defp dispatch_call({:delete_hosted_group, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  # Revoking a grant removes its connection the way Devices does, which
  # revokes the grant in the same commit.
  defp dispatch_call(
         {:connector_grant, :revoke, id, nil},
         _from,
         %{deployment_mode: :saas} = state
       )
       when is_binary(id) do
    key = ConnectorGrants.connection_key(id)

    case {state.store.engine.connector_grants[id], state.store.engine.devices[key]} do
      {%{person: person}, %{person: person, revoked: false}} ->
        remove_device(state, person, key, "hosted_component", "connector_revoke")

      _ ->
        connector_grant_transition(state, :revoke, id, nil)
    end
  end

  defp dispatch_call(
         {:connector_grant, operation, id, body},
         _from,
         %{deployment_mode: :saas} = state
       ),
       do: connector_grant_transition(state, operation, id, body)

  defp dispatch_call({:connector_grant, _, _, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  defp dispatch_call({:connector_principal, id}, _from, %{deployment_mode: :saas} = state)
       when is_binary(id) do
    engine = state.store.engine

    case engine.connector_grants[id] do
      %{revoked: true} ->
        {:reply, {:error, :grant_revoked}, state}

      %{person: person, revoked: false} ->
        key = ConnectorGrants.connection_key(id)

        case engine.devices[key] do
          %{person: ^person, revoked: false} ->
            {:reply, {:ok, person, key}, state}

          %{revoked: true} ->
            {:reply, {:error, :grant_revoked}, state}

          nil ->
            {next, result, touched} =
              Engine.with_touches(engine, fn engine ->
                case ConnectorGrants.ensure_connection(engine, id, state.clock.()) do
                  {:ok, next} -> {next, :ok}
                  error -> {engine, error}
                end
              end)

            with :ok <- result,
                 next =
                   if(state.store.mode == :keyed, do: %{next | touched_keys: touched}, else: next),
                 {:ok, store} <-
                   commit(state.store, next, %{
                     person: person,
                     actor: "hosted_component",
                     action: "connector_connection"
                   }) do
              next_state = ensure_priority_view_if_missing(%{state | store: store}, person)
              {:reply, {:ok, person, key}, next_state}
            else
              {:error, :grant_revoked} -> {:reply, {:error, :grant_revoked}, state}
              {:error, :grant_conflict} -> {:reply, {:error, :unauthorized}, state}
              _ -> {:reply, {:error, :storage_unavailable}, state}
            end

          _ ->
            {:reply, {:error, :unauthorized}, state}
        end

      _ ->
        {:reply, {:error, :unauthorized}, state}
    end
  end

  defp dispatch_call({:connector_principal, _}, _from, state),
    do: {:reply, {:error, :unauthorized}, state}

  defp dispatch_call({:hosted_first_messages, people}, _from, state),
    do: {:reply, {:ok, AttentionServer.HostedFirstMessages.read(state.store.engine, people)}, state}

  defp dispatch_call({:hosted_agent_connected, person}, _from, state),
    do: {:reply, Engine.hosted_agent_connected(state.store.engine, person), state}

  defp dispatch_call({:agent_log_append, kind, tool, text}, _from, state) do
    result = AttentionServer.AgentLogs.append(state.store.db, kind, tool, text, state.clock.())
    {:reply, result, state}
  end

  defp dispatch_call({:agent_logs, kind}, _from, state) do
    {:reply, AttentionServer.AgentLogs.list(state.store.db, kind), state}
  end

  defp dispatch_call({:dashboard_agent_logs, person, key, owner, kind}, _from, state) do
    if state.deployment_mode == :self_hosted and person == owner and
         match?({:ok, ^person, _}, Engine.owner_identity(state.store.engine, key)) do
      {:reply, AttentionServer.AgentLogs.list(state.store.db, kind), state}
    else
      {:reply, {:error, :forbidden}, state}
    end
  end

  defp dispatch_call({:dashboard_activity, person, key, request}, _from, state) do
    result =
      with true <- ActivityLog.enabled?(state.deployment_mode),
           {:ok, ^person, _} <- Engine.owner_identity(state.store.engine, key) do
        case request do
          {:page, before} -> ActivityLog.page(state.store.db, before, 50)
          {:older, before} -> ActivityLog.older(state.store.db, before, 500)
        end
      else
        false -> {:error, :not_found}
        _ -> {:error, :forbidden}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:hosted_connections, person}, _from, state) do
    engine = state.store.engine

    if is_map(Engine.hosted_account(engine, person)),
      do: {:reply, {:ok, HostedConnections.list(engine, state.store.db, person, state.clock.())}, state},
      else: {:reply, {:error, :unknown_person}, state}
  end

  # The same removal as the dashboard's, without the owner key the hosted
  # component does not hold. A browser is signed out as Sign out does.
  defp dispatch_call({:hosted_connection_remove, person, id}, from, state) do
    case HostedConnections.lookup(state.store.engine, state.store.db, person, id, state.clock.()) do
      {:device, key} ->
        remove_device(state, person, key, "hosted_component", "hosted_connection_remove")

      {:browser, session} ->
        dispatch_call({:end_browser_session, session}, from, state)

      :not_found ->
        {:reply, {:error, :not_found}, state}
    end
  end

  # The same rename as the dashboard's, for a device or agent connection.
  defp dispatch_call({:hosted_connection_rename, person, id, name}, _from, state) do
    engine = state.store.engine

    with {:device, key} <- HostedConnections.lookup(engine, state.store.db, person, id, state.clock.()),
         {:ok, name} <- DashboardConnections.normalize_name(name) |> invalid_connection_name(),
         {:ok, next} <- DashboardConnections.rename(engine, person, key, name) do
      if next == engine do
        {:reply, {:ok, name}, state}
      else
        case commit(state.store, next, %{
               person: person,
               actor: "hosted_component",
               action: "hosted_connection_rename"
             }) do
          {:ok, store} -> {:reply, {:ok, name}, %{state | store: store}}
          _ -> {:reply, {:error, :storage_unavailable}, state}
        end
      end
    else
      :not_found -> {:reply, {:error, :not_found}, state}
      {:browser, _} -> {:reply, {:error, :not_found}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:hosted_account_create, account_ref}, _from, state) do
    engine = state.store.engine
    test? = is_binary(state.hosted_test_account) and account_ref == state.hosted_test_account
    person = Ecto.UUID.generate()
    owner_key = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    with {:ok, next, record} <-
           Engine.hosted_account_create(engine, account_ref, test?, person, owner_key),
         {:ok, next} <- hosted_label_for(next, record.person, test?, nil) do
      if next == engine do
        {:reply, {:ok, record.person}, state}
      else
        case commit(state.store, next, %{
               person: record.person,
               actor: "hosted_component",
               action: "hosted_account_create"
             }) do
          {:ok, store} ->
            next_state = ensure_priority_view_if_missing(%{state | store: store}, record.person)
            {:reply, {:ok, record.person}, next_state}

          _ ->
            {:reply, {:error, :storage_unavailable}, state}
        end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:hosted_sign_in_create, person, label}, _from, state) do
    engine = state.store.engine

    with {:ok, record} <- hosted_record(engine, person),
         owner when is_binary(owner) <- Engine.hosted_owner_key(engine, person),
         {:ok, _} <- hosted_owner_revision(engine, person, owner),
         true <- is_binary(label) || {:error, :invalid_label},
         true <- is_binary(state.dashboard_origin) || {:error, :no_public_origin},
         {:ok, labelled} <- hosted_label_for(engine, person, record.test, label),
         {:ok, response, next} <-
           issue_browser_sign_in(state, labelled, person, owner, "hosted_component") do
      {:reply, {:ok, Map.fetch!(response, "sign_in_url")}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :not_hosted}, state}
    end
  end

  defp dispatch_call(
         {:delete_hosted_person, person},
         _from,
         %{deployment_mode: :saas, store: %{db: db}} = state
       )
       when not is_nil(db) do
    if Engine.hosted_account(state.store.engine, person) do
      case delete_person(state, person, "hosted_component", "hosted_person_delete") do
        {:ok, next} -> {:reply, hosted_person_cleanup(next.store, person, :deleted), next}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:reply, hosted_person_cleanup(state.store, person, :unknown), state}
    end
  end

  defp dispatch_call({:delete_hosted_person, _person}, _from, state),
    do: {:reply, {:error, :unsupported}, state}

  defp dispatch_call({:hosted_notice, person, request}, _from, %{deployment_mode: :saas} = state) do
    case Engine.hosted_notice(state.store.engine, person, request, state.clock.()) do
      {:ok, next, %{created: true} = result} ->
        case commit(state.store, next, %{
               person: person,
               actor: "hosted_component",
               action: "hosted_notice"
             }) do
          {:ok, store} ->
            next_state = refresh_pending_set(state, %{state | store: store}, person)
            {:reply, {:ok, result}, next_state}

          {:error, _, _} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:ok, _engine, duplicate} ->
        {:reply, {:ok, duplicate}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call({:hosted_notice, _person, _request}, _from, state),
    do: {:reply, {:error, :unknown_person}, state}

  defp dispatch_call({:hosted_set_algorithm, person, algorithm}, _from, state) do
    case set_hosted_algorithm(state, person, algorithm) do
      {:ok, next} ->
        result = %{person_id: person, algorithm_id: algorithm}

        result =
          if algorithm == "jev-set" and
               match?(%{basis: "fallback"}, Map.get(next.priority_views, person)),
             do: Map.put(result, :status, "waiting"),
             else: result

        {:reply, {:ok, result}, next}

      {:error, reason, next} ->
        {:reply, {:error, reason}, next}
    end
  end

  defp dispatch_call({:hosted_delivery_state, person, target_state}, _from, state) do
    case Engine.set_hosted_delivery_state(state.store.engine, person, target_state) do
      {:ok, next_engine, committed_state} ->
        result = %{person_id: person, state: committed_state}

        if next_engine == state.store.engine do
          {:reply, {:ok, result}, state}
        else
          case commit(state.store, next_engine, %{
                 person: person,
                 actor: "hosted_component",
                 action: "hosted_delivery_state"
               }) do
            {:ok, store} ->
              {:reply, {:ok, result}, %{state | store: store}}

            {:error, _, _} ->
              {:reply, {:error, :storage_unavailable}, state}
          end
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:hosted_lock_state, person}, _from, state),
    do: {:reply, Engine.hosted_lock_state(state.store.engine, person), state}

  defp dispatch_call({:hosted_lock, person, source, locked?, contact}, _from, state) do
    engine = state.store.engine

    with {:ok, next, sources} <- Engine.set_hosted_lock(engine, person, source, locked?, contact),
         {:ok, sessions} <- hosted_lock_sessions(state.store, person, locked?),
         {:ok, %{billing_stopped: billing}} <- Engine.hosted_lock_state(next, person),
         result = %{
           person_id: person,
           source: source,
           locked: locked?,
           sources: sources,
           billing_stopped: billing,
           restricted: sources != [] or billing,
           company_sign_in_contact: Map.get(Engine.hosted_account(next, person), "company_sign_in_contact")
         },
         {:ok, state} <- commit_hosted_lock(state, next, person, source, locked?, sessions) do
      state = if locked?, do: drop_phone_links(state, person), else: state
      {:reply, {:ok, result}, Enum.reduce(sessions, state, &close_browser_session(&2, &1))}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:hosted_importance_feedback, person, enabled?}, _from, state)
       when is_boolean(enabled?) do
    engine = state.store.engine
    result = %{person_id: person, enabled: enabled?}

    cond do
      is_nil(Engine.hosted_account(engine, person)) ->
        {:reply, {:error, :unknown_person}, state}

      ImportanceFeedback.enabled?(state, person) == enabled? ->
        {:reply, {:ok, result}, state}

      true ->
        audit = %{
          person: person,
          actor: "hosted_component",
          action: "hosted_importance_feedback",
          importance_switch: {person, enabled?}
        }

        case commit(state.store, ImportanceFeedback.switch(engine, person, enabled?), audit) do
          {:ok, store} ->
            change = if enabled?, do: &MapSet.put/2, else: &MapSet.delete/2
            people = change.(state.importance_feedback, person)
            next = %{state | store: store, importance_feedback: people}
            {:reply, {:ok, result}, reapply_marks(next, person)}

          {:error, _, _} ->
            {:reply, {:error, :storage_unavailable}, state}
        end
    end
  end

  defp dispatch_call({:hosted_importance_feedback, _person, _enabled}, _from, state),
    do: {:reply, {:error, :invalid_state}, state}

  defp dispatch_call({:hosted_test_reset, target_state}, _from, state) do
    engine = state.store.engine

    with true <- target_state in @hosted_test_states || {:error, :unknown_state},
         account_ref when is_binary(account_ref) <-
           state.hosted_test_account || {:error, :not_designated},
         %{person: person} <-
           Map.get(engine.hosted_accounts, account_ref) || {:error, :not_created},
         owner when is_binary(owner) <- Engine.hosted_owner_key(engine, person),
         {:ok, cleared, _removed_keys} <- Engine.hosted_test_reset(engine, person),
         {:ok, staged, code} <- hosted_test_stage(cleared, person, owner, target_state, state),
         {:ok, store} <-
           commit(state.store, staged, %{
             person: person,
             actor: "hosted_component",
             action: "hosted_test_reset"
           }) do
      next = %{state | store: store}

      next =
        if pending_signature(engine, person) != pending_signature(staged, person),
          do: pending_set_changed(next, person),
          else: next

      result = %{state: target_state, person_id: person}
      result = if target_state == "device-waiting", do: Map.put(result, :code, code), else: result
      {:reply, {:ok, result}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      {:error, _, _} -> {:reply, {:error, :storage_unavailable}, state}
      _ -> {:reply, {:error, :not_created}, state}
    end
  end

  defp dispatch_call({:certificate_device_person, key}, from, state),
    do: dispatch_call({:certificate_device_person, key, false}, from, state)

  defp dispatch_call({:certificate_device_person, key, diagnostic?}, _from, state) do
    result =
      case state.store do
        %{auth_schema: nil, engine: engine} ->
          Engine.authorized_person(engine, key)

        %{auth_schema: schema, db: db, engine: engine} ->
          with %{person: person, revoked: false} <- engine.devices[key],
               true <-
                 certificate_device_allowed?(
                   state.deployment_mode,
                   schema,
                   db,
                   engine,
                   person,
                   key
                 ) do
            {:ok, person}
          else
            false when diagnostic? -> {:error, :certificate_disabled_by_migration}
            _ -> {:error, :unauthorized}
          end
      end

    {:reply, result, state}
  end

  defp dispatch_call({:migration_grant, principal}, _from, state) do
    result =
      with %{kind: :device, session_id: nil, key: key, person: person} <- principal,
           %{auth_schema: %{device_certificates_disabled: false}, db: db, engine: engine} <-
             state.store,
           :self_hosted <- state.deployment_mode,
           %{person: ^person, revoked: false} <- engine.devices[key],
           "https://" <> _ = origin <- state.dashboard_origin do
        DeviceMigration.issue(db, person, key, origin, state.clock.())
      else
        _ -> {:error, :unauthorized}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:finish_migration, principal, signature}, _from, state) do
    result =
      with %{kind: :device, session_id: hash} when is_binary(hash) <- principal,
           %{auth_schema: %{device_certificates_disabled: false}, db: db, engine: engine} <-
             state.store,
           :self_hosted <- state.deployment_mode do
        DeviceMigration.activate(db, engine, hash, signature)
      else
        _ -> {:error, :unauthorized}
      end

    case result do
      {:ok, device, true} ->
        ChangeLog.notify_closing([{{:device_certificate, device}, :revoked}])
        {:reply, :ok, state}

      {:ok, _, false} ->
        {:reply, :ok, state}

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call(
         {:redeem_native_transaction, %{"method" => "link_token"} = request},
         _from,
         state
       ) do
    if hosted_phone_configure?(state) do
      redeem_hosted_phone_link(request, state)
    else
      {:reply, {:error, :disabled}, state}
    end
  end

  defp dispatch_call({:redeem_native_transaction, %{"token" => _} = request}, _from, state) do
    result =
      with :self_hosted <- state.deployment_mode,
           %{auth_schema: %{device_certificates_disabled: false}, db: db, engine: engine} <-
             state.store do
        DeviceMigration.redeem(db, engine, request, state.clock.())
      else
        _ -> {:error, :unauthorized}
      end

    case result do
      {:ok, response, previous} ->
        if previous, do: ChangeLog.notify_closing([{{:device_session, previous}, :revoked}])
        {:reply, {:ok, response}, state}

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call(:native_sign_in_methods, _from, state) do
    methods =
      case {state.store.auth_schema, state.deployment_mode} do
        {%{}, :saas} -> {:ok, state.hosted_sign_in_methods}
        {%{}, :self_hosted} -> {:ok, if(AttentionServer.CompanySetup.enabled?(state.store.db), do: ~w(owner_code company), else: ~w(owner_code))}
        _ -> {:error, :disabled}
      end

    methods =
      case methods do
        {:ok, available} when state.native_passkeys -> {:ok, available ++ ["passkey"]}
        result -> result
      end

    methods =
      case methods do
        {:ok, available} ->
          {:ok,
           if(hosted_phone_configure?(state), do: available ++ ["link_token"], else: available)}

        error ->
          error
      end

    {:reply, methods, state}
  end

  defp dispatch_call({:create_native_transaction, verifier_hash}, _from, state) do
    pending_window_ms =
      if state.deployment_mode == :saas, do: 60 * 60 * 1_000, else: 10 * 60 * 1_000

    result =
      case state.store do
        %{auth_schema: %{}, db: db} ->
          NativeSignIn.begin(db, verifier_hash, state.clock.(), pending_window_ms)

        _ ->
          {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:issue_hosted_phone_link, request}, _from, state) do
    if hosted_phone_configure?(state) do
      issue_hosted_phone_link_request(request, state)
    else
      {:reply, {:error, :disabled}, state}
    end
  end

  defp dispatch_call({:redeem_native_transaction, request}, _from, state) do
    case state.store do
      %{auth_schema: %{}, db: db, engine: engine} ->
        result =
          NativeSignIn.prepare_redemption(
            db,
            engine,
            request,
            state.clock.(),
            state.deployment_mode
          )

        case result do
          {:ok, next, redemption, response} ->
            commit_native_redemption(state, next, redemption, response)

          {:ok, %{"person_id" => person, "device_id" => device} = response} ->
            case Engine.authorized_person(engine, device) do
              {:ok, ^person} -> {:reply, {:ok, response}, state}
              _ -> {:reply, {:error, :unauthorized}, state}
            end

          error ->
            {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :disabled}, state}
    end
  end

  defp dispatch_call({:native_session, bearer}, _from, state) do
    result =
      with %{auth_schema: %{}, db: db, engine: engine} <- state.store,
           true <- DeviceProof.secret?(bearer),
           hash = DeviceProof.digest(bearer),
           {:ok, %{device_id: device, person_id: person} = session} <-
             NativeSignIn.lookup_session(db, hash),
           {:ok, ^person} <- Engine.authorized_person(engine, device) do
        {:ok, Map.put(session, :hash, hash)}
      else
        {:error, reason} when reason not in [:unauthorized, :forbidden] ->
          {:error, :storage_unavailable}

        _ ->
          {:error, :unauthorized}
      end

    {:reply, result, state}
  end

  defp dispatch_call(
         {:first_agent_binding, principal},
         _from,
         %{deployment_mode: :saas, first_agent_socket: "/" <> path} = state
       )
       when path != "" do
    # Only Auth.web's native bearer branch supplies a device-session hash.
    # A certificate or connector authenticates without one. Browser sessions
    # have a different principal kind.
    result =
      with %{kind: :device, pending: false, person: person, key: device, session_id: hash}
           when is_binary(hash) <- principal,
           %{auth_schema: %{}, db: db, engine: engine} <- state.store,
           {:ok, %{device_id: ^device, person_id: ^person, pending: false}} <-
             NativeSignIn.lookup_session(db, hash),
           {:ok, ^person} <- Engine.authorized_person(engine, device),
           %{account_ref: ref} when is_binary(ref) and ref != "" <-
             Engine.hosted_account(engine, person) do
        {:ok, state.first_agent_socket, %{"account_ref" => ref, "person_id" => person}}
      else
        {:error, reason} when reason not in [:unauthorized, :forbidden] ->
          {:error, :unavailable}

        _ ->
          {:error, :forbidden}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:first_agent_binding, _principal}, _from, state),
    do: {:reply, {:error, :unsupported}, state}

  defp dispatch_call(
         {:authorize_hosted_native_transaction, person, transaction, method},
         _from,
         state
       ) do
    result =
      with :saas <- state.deployment_mode,
           %{auth_schema: %{}, db: db, engine: engine} <- state.store,
           {:ok, _record} <- hosted_record(engine, person),
           {:ok, _} <- hosted_owner_revision(engine, person, Engine.hosted_owner_key(engine, person)) do
        NativeSignIn.authorize_hosted(db, transaction, person, method, state.clock.())
      else
        :self_hosted -> {:error, :disabled}
        %Store{auth_schema: nil} -> {:error, :disabled}
        error -> error
      end

    {:reply, result, state}
  end

  defp dispatch_call({:hosted_browser_grant, person, transaction, method, signed_in_as}, _from, state) do
    result =
      with :saas <- state.deployment_mode,
           %{auth_schema: %{}, db: db, engine: engine} <- state.store,
           {:ok, _record} <- hosted_record(engine, person),
           key when is_binary(key) <- Engine.hosted_owner_key(engine, person),
           {:ok, revision} <- hosted_owner_revision(engine, person, key) do
        BrowserAuth.issue_hosted(
          db,
          transaction,
          person,
          key,
          revision,
          method,
          signed_in_as,
          state.clock.()
        )
      else
        :self_hosted -> {:error, :disabled}
        %Store{auth_schema: nil} -> {:error, :disabled}
        {:error, :locked} -> {:error, :locked}
        _ -> {:error, :not_hosted}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:redeem_hosted_browser_grant, grant, transaction}, _from, state) do
    result =
      case {state.deployment_mode, state.store} do
        {:saas, %{auth_schema: %{}, db: db, engine: engine}} ->
          BrowserAuth.redeem_hosted(db, engine, grant, transaction, state.clock.())

        _ ->
          {:error, :disabled}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:browser_push_claim, claim}, _from, state) do
    result =
      if state.browser_push,
        do: AttentionServer.BrowserPush.Intents.dispatch(state, claim),
        else: :skip

    {:reply, result, state}
  end

  defp dispatch_call(:browser_push_next, _from, state) do
    {:reply, AttentionServer.BrowserPush.Intents.next(state.store), state}
  end

  defp dispatch_call({:browser_push_gone, binding}, _from, state) do
    result =
      AttentionServer.Store.RecordTable.run(
        state.store.db,
        "DELETE FROM harklight_browser_push_bindings WHERE subscription_id = ?",
        [binding]
      )

    {:reply, result, state}
  end

  defp dispatch_call({:browser_push, principal, operation}, _from, state) do
    result =
      case operation do
        {:intent, id} ->
          with {:ok, %{"supported" => true}} <-
                 AttentionServer.BrowserPush.request(
                   state.store,
                   state.browser_push,
                   principal,
                   :get
                 ),
               do: AttentionServer.BrowserPush.Intents.resolve(state, principal, id)

        _ ->
          AttentionServer.BrowserPush.request(
            state.store,
            state.browser_push,
            principal,
            operation
          )
      end

    result =
      if match?({:ok, %{"supported" => false}}, result) and is_tuple(operation),
        do: {:error, :not_found},
        else: result

    {:reply, result, state}
  end

  defp dispatch_call({:browser_session_person, hash}, _from, state),
    do: {:reply, session_owner(hash, state), state}

  defp dispatch_call(
         {:browser_accounts, newest, named, capability},
         _from,
         %{deployment_mode: :saas, store: %{auth_schema: %{}}} = state
       ) do
    {reply, state} = signed_in_accounts(newest, named, capability, state)
    {:reply, reply, state}
  end

  defp dispatch_call({:browser_accounts, _newest, _named, _capability}, _from, state),
    do: {:reply, {:error, :disabled}, state}

  defp dispatch_call({:browser_session, hash}, _from, state) do
    now = state.clock.()

    result =
      with %{auth_schema: %{}, db: db, engine: engine} <- state.store,
           {:ok, %{person: person, key: key, revision: revision} = session} <-
             BrowserAuth.session(db, hash, now),
           {:ok, ^revision} <- Engine.owner_revision(engine, person, key),
           :ok <- BrowserAuth.note_authenticated(db, hash, now) do
        {:ok, with_hosted_label(session, :display_name, engine, person)}
      else
        {:error, reason} when reason not in [:invalid_session, :forbidden] ->
          {:error, :storage_unavailable}

        _ ->
          {:error, :invalid_session}
      end

    {:reply, result, state}
  end

  defp dispatch_call({:consume_browser_sign_in, token}, _from, state),
    do: consume_browser_fragment(state, token, nil)

  defp dispatch_call({:redeem_browser_fragment, token, hash}, _from, state),
    do: consume_browser_fragment(state, token, hash)

  defp dispatch_call({:owner_invite_create, person, owner}, _from, state) do
    token = :crypto.strong_rand_bytes(32)
    hash = :crypto.hash(:sha256, token)

    case AttentionServer.GuidedJoin.create(
           state.store.engine,
           person,
           owner,
           hash,
           state.join_configuration
         ) do
      {:ok, next, invite} ->
        case commit(state.store, next, %{
               person: person,
               actor: owner,
               action: "owner_invite_create"
             }) do
          {:ok, store} ->
            response = AttentionServer.GuidedJoin.invitation_response(invite, token)
            {:reply, {:ok, response}, %{state | store: store}}

          _ ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call(:dashboard_origin, _from, state),
    do: {:reply, state.dashboard_origin, state}

  defp dispatch_call({:invitation_resolve, token}, _from, state) do
    with {:ok, _hash} <- secret_hash(token) do
      result =
        case AttentionServer.GuidedJoin.resolve(
               state.store.engine,
               token,
               state.join_configuration
             ) do
          {:ok, %{"person_id" => person} = response} ->
            {:ok, with_hosted_label(response, "account_label", state.store.engine, person)}

          other ->
            other
        end

      {:reply, result, state}
    else
      _ -> {:reply, {:error, :unavailable}, state}
    end
  end

  defp dispatch_call({:owner_invite_create, person, owner, request_id}, _from, state) do
    result =
      AttentionServer.GuidedJoin.create_for_request(
        state.store.engine,
        person,
        owner,
        request_id,
        state.join_configuration
      )

    case result do
      {:ok, next, invite, token} ->
        case commit(state.store, next, %{
               person: person,
               actor: owner,
               action: "owner_invite_create",
               operation_id: request_id
             }) do
          {:ok, store} ->
            response = AttentionServer.GuidedJoin.invitation_response(invite, token)
            {:reply, {:ok, response}, %{state | store: store}}

          _ ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      error ->
        {:reply, error, state}
    end
  end

  # Agents connect through web sign-in; an invitation joins a phone or iPad.
  # Agent CLIs that still redeem one are told to run setup without it.
  defp dispatch_call(
         {:invited_enroll, _token, _certificate, _label, _secret, "agent"},
         _from,
         state
       ),
       do: {:reply, {:error, :refused}, state}

  defp dispatch_call(
         {:invited_enroll, token, certificate, label, status_secret, kind},
         _from,
         state
       ) do
    with {:ok, hash} <- secret_hash(token), {:ok, status_hash} <- secret_hash(status_secret) do
      case guided_pending(
             state.store.engine,
             hash,
             certificate,
             label,
             status_hash,
             state.join_configuration,
             kind,
             8
           ) do
        {:ok, next, response} ->
          with {:ok, response} <- enrollment_status(state.store, {:ok, response}),
               {:ok, committed} <-
                 commit(state.store, next, %{
                   person: next.join_invitations[hash].person,
                   actor: "invited_submitter",
                   action: "invited_pending_enrollment"
                 }) do
            {:reply, {:ok, response}, %{state | store: committed}}
          else
            {:error, :not_found} -> {:reply, {:error, :refused}, state}
            _ -> {:reply, {:error, :storage_unavailable}, state}
          end

        error ->
          {:reply, error, state}
      end
    else
      _ -> {:reply, {:error, :refused}, state}
    end
  end

  defp dispatch_call(
         {:hosted_agent_connect, operation, request, _origin},
         _from,
         %{deployment_mode: :saas, hosted_agent_connect_origin: "https://" <> _ = origin} = state
       ),
       do: agent_connect(state, %{origin: origin}, operation, request)

  # A self-hosted Server builds the approval URL from the origin the agent
  # reached, and approves only from its own signed-in dashboard.
  defp dispatch_call(
         {:hosted_agent_connect, operation, request, "https://" <> _ = origin},
         _from,
         %{deployment_mode: mode} = state
       )
       when mode != :saas and operation in [:start, :status, :cancel] do
    # Without guided enrollment this Server cannot connect agents; say so
    # rather than ask the agent to retry.
    if is_nil(state.join_configuration),
      do: {:reply, {:error, :unsupported}, state},
      else: agent_connect(state, %{origin: origin}, operation, request)
  end

  defp dispatch_call({:hosted_agent_connect, _, _, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  defp dispatch_call(
         {:owner_agent_connect, operation, ref, person, owner_key, connection_name},
         _from,
         %{deployment_mode: mode} = state
       )
       when mode != :saas and is_binary(ref) and is_binary(person) and is_binary(owner_key) do
    agent_connect(
      state,
      %{origin: nil, owner_key: owner_key},
      operation,
      %{"browser_attempt_ref" => ref, "person_id" => person}
      |> then(fn request ->
        if operation == :approve,
          do: Map.put(request, "connection_name", connection_name),
          else: request
      end)
    )
  end

  defp dispatch_call({:owner_agent_connect, _, _, _, _, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  defp dispatch_call({:pending_cancel, secret, code, key, deadline}, _from, state) do
    with {:ok, hash} <- secret_hash(secret) do
      case Engine.pending_cancel(state.store.engine, hash, code, key, deadline) do
        {:ok, next, reply} ->
          case commit(state.store, next, %{
                 person: "requester",
                 actor: "pending_submitter",
                 action: "pending_cancel"
               }) do
            {:ok, store} -> {:reply, {:ok, reply}, %{state | store: store}}
            _ -> {:reply, {:error, :storage_unavailable}, state}
          end

        error ->
          {:reply, error, state}
      end
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call(:keeps_activity?, _from, state),
    do: {:reply, ActivityLog.enabled?(state.deployment_mode), state}

  defp dispatch_call({:record_activity, event}, _from, state) do
    with %{} = row <- activity(state, identify(state, event)),
         %Store{db: db} when not is_nil(db) <- state.store,
         {:error, reason} <- ActivityLog.insert(db, row) do
      Diagnostics.failure(:server_storage, :state_commit, reason, :unavailable)
    end

    {:reply, :ok, state}
  end

  defp dispatch_call(:legacy_device_enrollment?, _from, state),
    do: {:reply, is_nil(state.store.auth_schema), state}

  defp dispatch_call({:removal_identity, key}, _from, state),
    do: {:reply, legacy_removal_identity(state, key), state}

  defp dispatch_call({:client_devices, principal, operation}, _from, state) do
    with %Store{auth_schema: %{}} <- state.store,
         :ok <- authorize_device_management(state, principal) do
      manage_devices(state, principal, operation)
    else
      %Store{} -> {:reply, {:error, :disabled}, state}
      error -> {:reply, error, state}
    end
  end

  defp dispatch_call({:device_remove, key}, _from, state) do
    with {:ok, _person} <- legacy_removal_identity(state, key),
         {:ok, next, reply} <- Engine.device_remove(state.store.engine, key) do
      next = revoke_origin_sessions(next, reply["person_id"], key)

      case commit_device_removal(
             state,
             next,
             reply["person_id"],
             key,
             key,
             "device_self_remove"
           ) do
        {:ok, next} ->
          next = remove_focus_device(next, key, reply["person_id"])
          {:reply, {:ok, reply}, next}

        {:error, _, next, :committed} ->
          next = remove_focus_device(next, key, reply["person_id"])
          {:reply, {:error, :storage_unavailable}, next}

        {:error, _, _, :not_committed} ->
          {:reply, {:error, :storage_unavailable}, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  defp dispatch_call({:owner_pending_decline, person, owner, code, key, deadline}, _from, state) do
    case Engine.pending_decline(state.store.engine, person, owner, code, key, deadline) do
      {:ok, next} ->
        label =
          case Engine.pending_lookup(state.store.engine, person, owner, code) do
            {:ok, %{label: label}} -> label
            _ -> nil
          end

        event = %{kind: "device_declined", actor_person_id: person, target_device_name: label}

        case commit(state.store, next, %{
               person: person,
               actor: owner,
               action: "owner_device_decline",
               activity: activity(state, event)
             }) do
          {:ok, store} -> {:reply, :ok, %{state | store: store}}
          _ -> {:reply, {:error, :storage_unavailable}, state}
        end

      error ->
        {:reply, error, state}
    end
  end

  defp dispatch_call({:pending_status, secret_hex}, _from, state) when is_binary(secret_hex) do
    with {:ok, secret} <- Base.decode16(secret_hex, case: :lower),
         true <- byte_size(secret) == 32 do
      hash = :crypto.hash(:sha256, secret)
      result = enrollment_status(state.store, Engine.pending_status(state.store.engine, hash))
      {:reply, result, state}
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:pending_status, _}, _from, state),
    do: {:reply, {:error, :not_found}, state}

  defp dispatch_call({:pending_resume, secret_hex, cert_der}, _from, state) do
    with {:ok, hash} <- secret_hash(secret_hex) do
      case Engine.pending_resume(state.store.engine, hash, cert_der) do
        {:ok, _engine, reply} -> {:reply, {:ok, reply}, state}
        error -> {:reply, error, state}
      end
    else
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:owner_pending_lookup, person, key, code}, _from, state),
    do: {:reply, Engine.pending_lookup(state.store.engine, person, key, code), state}

  defp dispatch_call(
         {:owner_pending_approve, person, key, code, expected_key, expected_expires_at, senders,
          connection_name},
         _from,
         state
       ) do
    now_ms = AttentionServer.Clock.now_ms()

    result =
      with :ok <- authorize_enrollment_account(state, person, code),
           :ok <- authorize_enrollment_kind(state, code) do
        Engine.pending_approve(
          state.store.engine,
          person,
          key,
          code,
          expected_key,
          expected_expires_at,
          senders,
          now_ms,
          connection_name
        )
      end

    case result do
      {:ok, next_engine, device_key} ->
        event = %{kind: "device_approved", actor_person_id: person, device_id: device_key}

        case commit(state.store, next_engine, %{
               person: person,
               actor: key,
               action: "owner_device_approve",
               activity: activity(state, event, next_engine)
             }) do
          {:ok, store} ->
            next_state = ensure_priority_view_if_missing(%{state | store: store}, person)
            {:reply, {:ok, device_key}, next_state}

          {:error, _, _} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:owner_connection_remove, person, owner_key, id}, from, state) do
    engine = state.store.engine

    with {:ok, _revision} <- Engine.owner_revision(engine, person, owner_key) do
      case DashboardConnections.lookup(engine, person, id) do
        {_, %{revoked: true}} -> {:reply, :ok, state}
        {:device, _} -> dispatch_call({:owner_revoke_device, person, owner_key, id}, from, state)
        {:connector, _} -> dispatch_call({:connector_grant, :revoke, id, nil}, from, state)
        nil -> {:reply, {:error, :not_found}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:owner_connection_rename, person, owner_key, id, name}, _from, state) do
    engine = state.store.engine

    with {:ok, _revision} <- Engine.owner_revision(engine, person, owner_key),
         {:ok, name} <- DashboardConnections.normalize_name(name) |> invalid_connection_name(),
         {:ok, next} <- DashboardConnections.rename(engine, person, id, name) do
      if next == engine do
        {:reply, :ok, state}
      else
        old_name = engine.devices[id] && engine.devices[id][:label]

        event = %{
          kind: "device_renamed",
          actor_person_id: person,
          device_id: id,
          detail: old_name && "was " <> old_name
        }

        case commit(state.store, next, %{
               person: person,
               actor: owner_key,
               action: "owner_connection_rename",
               activity: activity(state, event, next)
             }) do
          {:ok, store} -> {:reply, :ok, %{state | store: store}}
          _ -> {:reply, {:error, :storage_unavailable}, state}
        end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:owner_revoke_device, person, owner_key, device_key}, _from, state) do
    case Engine.owner_revoke_device(state.store.engine, person, owner_key, device_key) do
      {:ok, next_engine} ->
        next_engine = revoke_origin_sessions(next_engine, person, device_key)

        case commit_device_removal(
               state,
               next_engine,
               person,
               device_key,
               owner_key,
               "owner_device_revoke"
             ) do
          {:ok, next} ->
            next = remove_focus_device(next, device_key, person)
            {:reply, :ok, next}

          {:error, _, next, :committed} ->
            next = remove_focus_device(next, device_key, person)
            {:reply, {:error, :storage_unavailable}, next}

          {:error, _, _, :not_committed} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:owner_grant_sender, person, key, device, pattern}, _from, state),
    do:
      setup(
        state,
        Engine.owner_grant_sender(state.store.engine, person, key, device, pattern),
        person,
        key,
        "owner_sender_grant"
      )

  defp dispatch_call({:owner_revoke_sender, person, key, device, pattern}, _from, state),
    do:
      setup(
        state,
        Engine.owner_revoke_sender(state.store.engine, person, key, device, pattern),
        person,
        key,
        "owner_sender_revoke"
      )

  defp dispatch_call(
         {:owner_grant_enrollment_read, person, key, connector, grant_id, source, target},
         _from,
         state
       ),
       do:
         setup(
           state,
           Engine.owner_grant_enrollment_read(
             state.store.engine,
             person,
             key,
             connector,
             grant_id,
             source,
             target
           ),
           person,
           key,
           "owner_enrollment_read_grant"
         )

  defp dispatch_call({:owner_revoke_enrollment_read, person, key, grant_id}, _from, state),
    do:
      setup(
        state,
        Engine.owner_revoke_enrollment_read(state.store.engine, person, key, grant_id),
        person,
        key,
        "owner_enrollment_read_revoke"
      )

  defp dispatch_call(
         {:owner_grant_maintainer, person, key, grant_id, grantee, scopes},
         _from,
         state
       ),
       do:
         setup(
           state,
           Engine.owner_grant_maintainer(
             state.store.engine,
             person,
             key,
             grant_id,
             grantee,
             scopes,
             AttentionServer.Clock.now_ms()
           ),
           person,
           key,
           "owner_maintainer_grant"
         )

  defp dispatch_call({:owner_revoke_maintainer, person, key, grant_id}, _from, state),
    do:
      setup(
        state,
        Engine.owner_revoke_maintainer(
          state.store.engine,
          person,
          key,
          grant_id,
          AttentionServer.Clock.now_ms()
        ),
        person,
        key,
        "owner_maintainer_revoke"
      )

  defp dispatch_call({:operator_bootstrap, key}, _from, state) do
    person = Ecto.UUID.generate()

    with {:ok, next_engine} <- Engine.operator_bootstrap(state.store.engine, person, key),
         {:ok, next_engine} <- Engine.set_local_organization_member(next_engine, person, true) do
      now = state.clock.()
      audit = %{person: person, actor: "local_operator", action: "owner_bootstrap"}

      audit =
        if state.deployment_mode == :self_hosted,
          do: Map.put(audit, :person_rows, &People.record_joined(&1, person, nil, now)),
          else: audit

      case commit(state.store, next_engine, audit) do
        {:ok, store} ->
          next_state = ensure_priority_view_if_missing(%{state | store: store}, person)
          {:reply, {:ok, person}, next_state}

        {:error, _, _} ->
          {:reply, {:error, :storage_unavailable}, state}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call({:operator_organization_member, person, member?}, _from, state),
    do:
      setup(
        state,
        Engine.set_local_organization_member(state.store.engine, person, member?),
        person,
        "local_operator",
        if(member?, do: "organization_member_add", else: "organization_member_remove")
      )

  defp dispatch_call({:operator_recover, person, key}, _from, state),
    do:
      setup(
        state,
        Engine.operator_recover(state.store.engine, person, key),
        person,
        "local_operator",
        "owner_recovery"
      )

  defp dispatch_call({:setup_person, person}, _from, state),
    do:
      setup(
        state,
        Engine.setup_person(state.store.engine, person),
        person,
        "local_setup",
        "person_setup"
      )

  defp dispatch_call({:setup_device, person, key}, _from, state),
    do:
      setup(
        state,
        Engine.setup_device(state.store.engine, person, key),
        person,
        "local_setup",
        "device_setup"
      )

  defp dispatch_call(
         {:setup_agent_fixture, person, id, key, senders},
         _from,
         %{agent_fixture_mode: true} = state
       ),
       do:
         setup(
           state,
           Engine.setup_agent_fixture(state.store.engine, person, id, key, senders),
           person,
           "local_fixture",
           "agent_fixture_setup"
         )

  defp dispatch_call({:setup_agent_fixture, _, _, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call({:revoke_agent_fixture, key}, _from, %{agent_fixture_mode: true} = state),
    do:
      setup(
        state,
        Engine.revoke_agent_fixture(state.store.engine, key),
        get_in(state.store.engine.agents, [key, :person]),
        "local_owner_fixture",
        "agent_fixture_revoke"
      )

  defp dispatch_call({:revoke_agent_fixture, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call(
         {:fixture_agent_answer, key, frame},
         _from,
         %{agent_fixture_mode: true} = state
       ) do
    case Engine.fixture_agent_answer(state.store.engine, key, frame) do
      {:ok, next_engine, fields} ->
        person = get_in(state.store.engine.agents, [key, :person])
        target = origin_feed_target_for_person(next_engine, person, frame)

        case commit(state.store, next_engine, %{
               person: person,
               actor: key,
               action: "agent_fixture_answer"
             }) do
          {:ok, store} ->
            next_state =
              record_origin_feed_change(
                %{state | store: store},
                state.store.engine,
                next_engine,
                target
              )

            next_state =
              if pending_signature(state.store.engine, person) !=
                   pending_signature(next_engine, person),
                 do: pending_set_changed(next_state, person),
                 else: next_state

            {:reply, {:ok, fields}, next_state}

          {:error, _, _} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, reason, field, _terminal} ->
        {:reply, {:error, reason, field}, state}
    end
  end

  defp dispatch_call({:fixture_agent_answer, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call({:setup_sender, key, pattern}, _from, state) do
    person = person_of(state.store.engine, key)

    setup(
      state,
      Engine.setup_sender(state.store.engine, key, pattern),
      person,
      "local_setup",
      "sender_setup"
    )
  end

  defp dispatch_call(
         {:grant_source_report, person, key, source, senders, delegation_ref},
         _from,
         %{source_fixture_mode: true} = state
       ) do
    setup(
      state,
      Engine.grant_source_report(
        state.store.engine,
        person,
        key,
        source,
        senders,
        delegation_ref
      ),
      person,
      "local_source_owner_fixture",
      "source_report_grant"
    )
  end

  defp dispatch_call({:grant_source_report, _, _, _, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call(
         {:revoke_source_report, person, key, source},
         _from,
         %{source_fixture_mode: true} = state
       ) do
    setup(
      state,
      Engine.revoke_source_report(state.store.engine, person, key, source),
      person,
      "local_source_owner_fixture",
      "source_report_revoke"
    )
  end

  defp dispatch_call({:revoke_source_report, _, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call(
         {:grant_enrollment_read_fixture, person, connector, grant_id, source, target, issuer},
         _from,
         %{enrollment_fixture_mode: true} = state
       ),
       do:
         setup(
           state,
           Engine.grant_enrollment_read(
             state.store.engine,
             person,
             connector,
             grant_id,
             source,
             target,
             issuer
           ),
           person,
           "local_owner_fixture",
           "enrollment_read_grant"
         )

  defp dispatch_call({:grant_enrollment_read_fixture, _, _, _, _, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call(
         {:revoke_enrollment_read_fixture, person, grant_id},
         _from,
         %{enrollment_fixture_mode: true} = state
       ),
       do:
         setup(
           state,
           Engine.revoke_enrollment_read(state.store.engine, person, grant_id),
           person,
           "local_owner_fixture",
           "enrollment_read_revoke"
         )

  defp dispatch_call({:revoke_enrollment_read_fixture, _, _}, _from, state),
    do: {:reply, {:error, :not_supported}, state}

  defp dispatch_call({:revoke_device, key}, _from, state) do
    person = person_of(state.store.engine, key)

    case Engine.revoke_device(state.store.engine, key) do
      {:ok, next_engine} ->
        next_engine = revoke_origin_sessions(next_engine, person, key)

        case commit_device_removal(
               state,
               next_engine,
               person,
               key,
               "local_setup",
               "device_revoke"
             ) do
          {:ok, next} ->
            next = remove_focus_device(next, key, person)
            {:reply, :ok, next}

          {:error, _, next, :committed} ->
            next = remove_focus_device(next, key, person)
            {:reply, {:error, :storage_unavailable}, next}

          {:error, _, _, :not_committed} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Signing a browser out closes its v2 feeds and ends its focus report.
  defp dispatch_call({:end_browser_session, browser_session_id}, _from, state) do
    result =
      case state.store do
        %{auth_schema: %{}, db: db} when is_binary(browser_session_id) ->
          BrowserAuth.remove_session(db, browser_session_id)

        _ ->
          :ok
      end

    case result do
      :ok ->
        {:reply, :ok, close_browser_session(state, browser_session_id)}

      _ ->
        {:reply, {:error, :storage_unavailable}, state}
    end
  end

  # Each frame is released under current authority. A released write belongs
  # to that connection; its completion never occupies the shared core.
  defp dispatch_call({:socket_write_frame, socket, token, frame}, _from, state) do
    case Map.get(state.socket_writes, socket) do
      %{token: ^token, job: job} ->
        case authorize_socket_write(state, job.authority, frame) do
          {:ok, bytes} -> {:reply, {:ok, bytes}, state}
          error -> {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :fenced}, state}
    end
  end

  defp upload_prepare_call(state, key, attrs, size, hash, lease) do
    with {:ok, person} <- Engine.authorized_person(state.store.engine, key),
         true <- is_integer(size) and size >= 0,
         true <- state.upload_cap == :none or size <= state.upload_cap,
         true <- valid_upload_attributes?(attrs),
         :ok <- upload_lease_status(state, lease, upload_group(person, key, attrs)),
         true <- is_binary(hash) and Regex.match?(~r/\A[0-9a-f]{64}\z/, hash) do
      base = %{
        person: person,
        uploader: key,
        uploader_kind: upload_source(state, person, key, attrs, lease),
        op_id: attrs["op_id"],
        sender_id: attrs["sender_id"],
        message_id: attrs["message_id"],
        revision: attrs["revision"],
        name: attrs["name"],
        size: size,
        sha256: hash,
        last_activity_ms: AttentionServer.Clock.now_ms()
      }

      # Client API v2 (POST /v2/files) keeps the sent Content-Type. Only that
      # path sets this atom key; today's decoded-JSON attributes cannot.
      base = put_client_content_type(base, attrs)

      previous =
        state.upload_index.ids_by_group
        |> Map.get(upload_group(person, key, attrs), MapSet.new())
        |> Enum.find_value(fn id ->
          case Map.get(state.store.engine.uploads, id) do
            %{person: ^person, uploader: ^key, op_id: op_id, name: name} = upload
            when op_id == base.op_id and name == base.name ->
              {id, upload}

            _ ->
              nil
          end
        end)

      case previous do
        {_id, upload} ->
          if Map.drop(upload, [:id, :last_activity_ms, :uploader_kind, :staged_file_id]) ==
               Map.drop(base, [:last_activity_ms, :uploader_kind]) do
            {:reply, {:ok, :duplicate, upload_reply(upload, true)}, state}
          else
            {:reply, {:error, :upload_conflict}, state}
          end

        nil ->
          upload = Map.put(base, :id, ConversationFiles.new_upload_id())

          {:reply, {:ok, upload, state.store.upload_dir}, state}
      end
    else
      {:error, :upload_discarded} ->
        {:reply, {:error, :upload_discarded}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}

      false
      when is_integer(size) and is_integer(state.upload_cap) and
             size > state.upload_cap ->
        {:reply, {:error, :upload_cap_exceeded}, state}

      _ ->
        {:reply, {:error, :invalid_upload}, state}
    end
  end

  defp put_client_content_type(base, %{client_api_v2_content_type: type}) when is_binary(type),
    do: Map.put(base, :content_type, type)

  defp put_client_content_type(base, _attrs), do: base

  defp upload_commit_call(state, key, upload, published, lease) do
    result =
      with {:ok, person} <- Engine.authorized_person(state.store.engine, key),
           true <- person == upload.person and key == upload.uploader,
           :ok <- upload_lease_status(state, lease, upload_group(upload)),
           true <- state.upload_cap == :none or upload.size <= state.upload_cap do
        previous =
          state.upload_index.ids_by_group
          |> Map.get(upload_group(upload), MapSet.new())
          |> Enum.find_value(fn id ->
            case Map.get(state.store.engine.uploads, id) do
              %{person: ^person, uploader: ^key, op_id: op_id, name: name} = stored
              when op_id == upload.op_id and name == upload.name ->
                {id, stored}

              _ ->
                nil
            end
          end)

        case previous do
          {_id, stored} ->
            if Map.drop(stored, [:id, :last_activity_ms, :uploader_kind, :staged_file_id]) ==
                 Map.drop(upload, [:id, :last_activity_ms, :uploader_kind]) do
              {:reply, {:ok, upload_reply(stored, true)}, state}
            else
              {:reply, {:error, :upload_conflict}, state}
            end

          nil ->
            upload = %{upload | last_activity_ms: AttentionServer.Clock.now_ms()}

            case Store.put_published_upload(state.store, upload) do
              {:ok, store} ->
                index = add_upload_to_index(state.upload_index, upload)

                {:reply, {:ok, upload_reply(upload, false)},
                 %{state | store: store, upload_index: index}}

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end
        end
      else
        {:error, reason} -> {:reply, {:error, reason}, state}
        _ -> {:reply, {:error, :invalid_upload}, state}
      end

    # A canceled lease, competing duplicate, or failed metadata commit must not
    # leave newly published bytes addressable. The large rename ran in the
    # connection process; this unlink only removes an uncommitted target.
    case result do
      {:reply, {:ok, %{"duplicate" => false}}, _} ->
        result

      _ ->
        _ = File.rm(published)
        result
    end
  end

  @impl true
  def handle_info(message, state) do
    with_parked_chats(state, fn ->
      Persistence.with_reads(state.store.engine, fn ->
        {:noreply, next} = dispatch_info(message, state)
        {:noreply, finalize_server_step(state, next)}
      end)
    end)
  end

  defp finalize_server_step(before, next) do
    old = before.store.engine
    current = next.store.engine

    next =
      if next.shared_messages and
           (old.shared_messages != current.shared_messages or
              old.shared_recipients != current.shared_recipients) do
        next
        |> reschedule_default_sweep(Engine.default_index(current))
        |> reschedule_bounce_sweep()
      else
        next
      end

    fence_socket_writes(rank_client_items(before, next))
  end

  defp initialize_client_ranks(state) do
    persist_client_ranks(state, Map.keys(state.store.engine.persons))
  end

  # Client API v2 ranks are computed once per change, here, and stored with
  # the change log, so reads page from the stored order. A person is ranked
  # when a commit changed their client resources or their priority view
  # changed.
  defp rank_client_items(before, next) do
    views_changed =
      if before.priority_views === next.priority_views do
        []
      else
        (Map.keys(before.priority_views) ++ Map.keys(next.priority_views))
        |> Enum.uniq()
        |> Enum.reject(&(Map.get(before.priority_views, &1) === Map.get(next.priority_views, &1)))
      end

    # Failed ranks stay touched until the timer retries them. Reads and other
    # unrelated Relay traffic must not repeatedly retry a failing write.
    persons =
      next.store.change_log_touched
      |> MapSet.union(MapSet.new(views_changed))
      |> MapSet.difference(before.store.change_log_touched)

    persist_client_ranks(next, persons)
  end

  defp persist_client_ranks(state, persons) do
    state = Enum.reduce(persons, state, &store_client_ranks(&2, &1))

    if state.client_rank_retry == nil and MapSet.size(state.store.change_log_touched) > 0 do
      timer = Process.send_after(self(), :retry_client_ranks, @client_rank_retry_ms)
      %{state | client_rank_retry: timer}
    else
      state
    end
  end

  # The person's last stored ranking is kept here, so an unchanged re-rank is
  # compared in memory and writes nothing. A failure drops it, and the next
  # ranking compares against SQLite again.
  defp store_client_ranks(state, person) do
    store = state.store
    cache = Map.get(state.client_rank_cache, person)

    result =
      if Map.has_key?(store.engine.persons, person) do
        previous =
          case cache do
            %{units: units} -> {:ok, units}
            nil -> ChangeLog.rank_keys(store, person)
          end

        with {:ok, previous} <- previous do
          view = Map.get(state.priority_views, person)

          ranks =
            AttentionServer.ClientAPI.Resources.ranks(
              store.engine,
              person,
              view,
              previous
            )

          basis =
            case view do
              %{algorithm: "baseline", basis: "selected"} ->
                :baseline

              %{algorithm: "jev-set", basis: "fallback"} ->
                :jev_fallback

              %{algorithm: "jev-set", basis: "selected", engine_entries: entries} ->
                {:jev_selected, entries}

              _ ->
                nil
            end

          ChangeLog.put_ranks(store, person, ranks, cache, basis)
        end
      else
        {:ok, nil, nil}
      end

    case result do
      {:ok, _head, next_cache} ->
        caches =
          if next_cache,
            do: Map.put(state.client_rank_cache, person, next_cache),
            else: Map.delete(state.client_rank_cache, person)

        store = %{store | change_log_touched: MapSet.delete(store.change_log_touched, person)}
        %{state | store: store, client_rank_cache: caches}

      error ->
        retry_client_rank(state, person, error)
    end
  rescue
    error -> retry_client_rank(state, person, error)
  end

  defp retry_client_rank(state, person, error) do
    Diagnostics.failure(:server_storage, :state_commit, error, :retry)

    store = %{
      state.store
      | change_log_touched: MapSet.put(state.store.change_log_touched, person)
    }

    %{state | store: store, client_rank_cache: Map.delete(state.client_rank_cache, person)}
  end

  defp dispatch_info(:browser_push_dispatch, %{browser_push_worker: nil} = state) do
    if AttentionServer.BrowserPush.Transport.enabled?(state.browser_push) do
      relay = self()
      config = state.browser_push

      {pid, monitor} =
        spawn_monitor(fn ->
          case AttentionServer.BrowserPush.drain(relay, config) do
            :ok -> :ok
            _ -> exit(:browser_push_unavailable)
          end
        end)

      {:noreply, %{state | browser_push_worker: {pid, monitor}}}
    else
      {:noreply, state}
    end
  end

  defp dispatch_info(:browser_push_dispatch, state), do: {:noreply, state}

  defp dispatch_info(
         {:DOWN, ref, :process, pid, reason},
         %{browser_push_worker: {pid, ref}} = state
       ) do
    # A commit can arrive after the worker's last empty read. Re-read once
    # at its completion, without a timer or an idle dispatch loop.
    next = %{state | browser_push_worker: nil}

    if reason == :normal do
      case AttentionServer.BrowserPush.Intents.next(state.store) do
        {:ok, %{} = _claim} -> send(self(), :browser_push_dispatch)
        _ -> :ok
      end
    else
      Diagnostics.failure(:browser_push, :dispatch, :storage_unavailable, :unavailable)
    end

    {:noreply, next}
  end

  defp dispatch_info(:retry_client_ranks, state) do
    {:noreply,
     persist_client_ranks(%{state | client_rank_retry: nil}, state.store.change_log_touched)}
  end

  defp dispatch_info({:socket_write_done, socket, token, result}, state) do
    case Map.get(state.socket_writes, socket) do
      %{token: ^token} = write ->
        Process.demonitor(write.monitor, [:flush])
        state = %{state | socket_writes: Map.delete(state.socket_writes, socket)}
        {reply, state} = finish_socket_write(state, write.job, result)
        GenServer.reply(write.job.from, reply)

        if result == :ok do
          {:noreply, start_queued_write(state, socket, write.queue)}
        else
          {:noreply, fail_queued_writes(state, write.queue, result)}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:agent_feed_activity, action, scope}, state) do
    {:noreply, AttentionServer.AgentAPI.FeedActivity.handle_info(action, scope, state)}
  end

  defp dispatch_info({:expire_hosted_phone_link, digest, expires}, state) do
    links =
      case Map.get(state.hosted_phone_links, digest) do
        %{expires: ^expires} -> Map.put(state.hosted_phone_links, digest, %{expires: expires})
        _ -> state.hosted_phone_links
      end

    {:noreply, %{state | hosted_phone_links: links}}
  end

  defp dispatch_info(:change_log_prune, state) do
    before_ms = state.clock.() - @change_log_retention_ms

    case AttentionServer.ChangeLog.prune(state.store, before_ms) do
      {:ok, _deleted} -> :ok
      {:error, reason} -> Diagnostics.failure(:server_storage, :periodic_cleanup, reason, :retry)
    end

    # This runs at startup and daily. File IO stays in the worker, while
    # Relay reads and acknowledges the durable list of pending discards.
    relay = self()
    Task.start(fn -> AttentionServer.ClientAPI.Uploads.clean_discarded(relay) end)

    schedule_change_log_prune(@change_log_prune_interval_ms)

    receipts =
      Map.reject(state.agent_show_receipts, fn {_, receipt} -> receipt.at_ms < before_ms end)

    {:noreply, prune_browser_sessions(%{state | agent_show_receipts: receipts})}
  end

  # Parks the chats that are due (AttentionServer.ParkedChats.due/3). The
  # engine in the state is the committed one, so their entries are saved.
  defp dispatch_info(
         :park_closed_chats,
         %{park_closed_chats: true, store: %{mode: :keyed, db: db} = store} = state
       )
       when not is_nil(db) do
    schedule_park(@park_interval_ms)

    now = state.clock.()
    after_ms = state.park_closed_chats_after_ms
    due = AttentionServer.ParkedChats.due(store.engine, now, after_ms)
    engine = Enum.reduce(due, store.engine, &AttentionServer.ParkedChats.park(&2, &1))
    # An item's agent-feed entries follow its chat once its agents have
    # nothing left to do on it (AttentionServer.ParkedFeeds.due/3).
    feeds = AttentionServer.ParkedFeeds.due(engine, now, after_ms)

    if due == [] and feeds == [] and map_size(store.engine.receipts) == 0 do
      {:noreply, state}
    else
      engine = AttentionServer.ParkedFeeds.park(engine, feeds)
      # Receipts of the writes saved since the last look leave memory too.
      store = Store.park_receipts(%{store | engine: engine})
      # This step still holds the engine it started with, so what was parked
      # is collected in a step of its own.
      send(self(), :collect_parked_chats)
      {:noreply, %{state | store: store}}
    end
  end

  defp dispatch_info(:park_closed_chats, state), do: {:noreply, state}

  # Parked entries sit in the old part of the Relay's heap, which is otherwise
  # collected only when it has to grow.
  defp dispatch_info(:collect_parked_chats, state) do
    :erlang.garbage_collect()
    {:noreply, state}
  end

  defp dispatch_info(:scrub, state) do
    {store, scrub} = AttentionServer.Store.Scrub.step(state.store, state.scrub)
    schedule_scrub()
    {:noreply, %{state | store: store, scrub: scrub}}
  end

  defp dispatch_info(:refresh_bounce_sweep, state), do: {:noreply, reschedule_bounce_sweep(state)}

  defp dispatch_info(:refresh_default_sweep_index, state) do
    {:noreply, reschedule_default_sweep(state, Engine.default_index(state.store.engine))}
  end

  defp dispatch_info(
         {:bounce_due, generation},
         %{bounce_deadline_generation: generation} = state
       ) do
    state = %{state | bounce_deadline_timer: nil}
    now_ms = state.clock.()

    case sweep_shared_reminders(state, now_ms) do
      {:ok, state} ->
        case sweep_progress_reminders(state, now_ms) do
          {:ok, state} -> sweep_individual_bounces(state, now_ms)
          {:error, reason} -> bounce_sweep_failed(state, reason)
        end

      {:error, reason} ->
        bounce_sweep_failed(state, reason)
    end
  end

  defp dispatch_info({:bounce_due, _stale_generation}, state), do: {:noreply, state}

  defp dispatch_info(
         {:default_sweep, generation},
         %{default_timer_generation: generation} = state
       ) do
    state = %{state | default_timer: nil}
    old_engine = state.store.engine
    now_ms = state.clock.()

    due_index =
      state.default_index
      |> Enum.filter(fn {_key, at} -> is_integer(at) and at <= now_ms end)
      |> Map.new()

    next_engine = Engine.sweep_due_defaults(old_engine, now_ms, due_index)

    {next_engine, shared_ids} =
      if state.shared_messages,
        do: SharedAnswers.apply_defaults(next_engine, now_ms, state.groups),
        else: {next_engine, []}

    if next_engine == old_engine do
      if map_size(due_index) == 0,
        do: {:noreply, reschedule_default_sweep(state, state.default_index)},
        else: {:noreply, schedule_default_retry(state)}
    else
      case commit(state.store, next_engine, %{
             person: "system",
             actor: "default_answer",
             action: "default_answer_sweep",
             shared_default_answers: shared_ids
           }) do
        {:ok, store} ->
          next_state = %{state | store: store}

          next_state =
            next_engine.origin_feeds
            |> Map.keys()
            |> Enum.reduce(next_state, fn target, current ->
              record_origin_feed_change(current, old_engine, next_engine, target)
            end)

          people = Map.keys(next_engine.persons)

          next_state =
            Enum.reduce(people, next_state, fn person, current ->
              if pending_signature(old_engine, person) != pending_signature(next_engine, person),
                do: pending_set_changed(current, person),
                else: current
            end)

          {:noreply, next_state}

        {:error, reason, next_store} ->
          Diagnostics.failure(:message_default, :default_sweep, reason, :unavailable)
          {:noreply, schedule_default_retry(%{state | store: next_store})}
      end
    end
  end

  defp dispatch_info({:default_sweep, _stale_generation}, state), do: {:noreply, state}

  defp dispatch_info({:prioritization_due, person, generation}, state) do
    case Map.get(state.priority_timers, person) do
      %{generation: ^generation} ->
        next = %{state | priority_timers: Map.delete(state.priority_timers, person)}

        if Map.has_key?(next.priority_jobs, person) do
          {:noreply, %{next | priority_queued: Map.put(next.priority_queued, person, generation)}}
        else
          {:noreply, start_priority_pass(next, person, generation)}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:priority_retry, person, generation}, state) do
    case Map.get(state.priority_retry_timers, person) do
      %{generation: ^generation} ->
        state = %{state | priority_retry_timers: Map.delete(state.priority_retry_timers, person)}
        {:noreply, schedule_priority_pass(state, person)}

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:priority_deadline, person, due}, state) do
    case Map.get(state.priority_deadline_timers, person) do
      %{due: ^due} ->
        state = %{
          state
          | priority_deadline_timers: Map.delete(state.priority_deadline_timers, person)
        }

        {:noreply, schedule_priority_pass(state, person)}

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:prioritization_result, person, sequence, generation, result}, state) do
    case Map.get(state.priority_jobs, person) do
      %{sequence: ^sequence, generation: ^generation, monitor: monitor} = job ->
        Process.demonitor(monitor, [:flush])
        {:noreply, finish_priority_pass(state, person, job, result)}

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:DOWN, monitor, :process, pid, reason}, state) do
    priority_job =
      Enum.find(state.priority_jobs, fn {_person, job} -> job.monitor == monitor end)

    cond do
      write = Enum.find(state.socket_writes, fn {_, write} -> write.monitor == monitor end) ->
        {socket, _} = write
        {:noreply, cancel_socket_write(state, socket, {:error, :closed})}

      priority_job ->
        {person, job} = priority_job
        {:noreply, finish_priority_pass(state, person, job, {:error, :unavailable})}

      active =
          Enum.find(state.active_uploads, fn {_lease, upload} ->
            upload.monitor == monitor
          end) ->
        {lease, upload} = active

        Diagnostics.failure(
          :origin_https,
          :upload_read,
          reason,
          :canceled,
          Diagnostics.operation_id(upload)
        )

        {:noreply, %{state | active_uploads: Map.delete(state.active_uploads, lease)}}

      match?(%{monitor: ^monitor}, Map.get(state.focus_streams, pid)) ->
        {:noreply, delete_focus_stream(state, pid)}

      true ->
        {:noreply, state}
    end
  end

  defp begin_upload(state, person, key, attrs, worker) do
    lease = make_ref()

    uploader_kind =
      Engine.upload_source(
        state.store.engine,
        person,
        key,
        attrs["sender_id"],
        attrs["message_id"]
      )
      |> Atom.to_string()

    monitor = Process.monitor(worker)

    active =
      Map.put(state.active_uploads, lease, %{
        group: upload_group(person, key, attrs),
        uploader_kind: uploader_kind,
        canceled: false,
        monitor: monitor
      })

    {:ok, lease, %{state | active_uploads: active}}
  end

  if Mix.env() == :test do
    defp request(state, key, raw) do
      case Engine.authorized_person(state.store.engine, key) do
        {:ok, _person} ->
          cond do
            not state.push_enabled and push_request?(raw) ->
              {{:ok, error_line(raw, "forbidden")}, state}

            not state.source_fixture_mode and source_report_request?(raw) ->
              {{:ok, error_line(raw, "not_supported")}, state}

            true ->
              perform_request_line(state, key, raw)
          end

        _ ->
          {{:error, :forbidden}, state}
      end
    end

    defp source_report_request?(raw) do
      case JSON.decode_line(raw) do
        {:ok, %{"type" => type}} when type in ["source_bind", "source_result"] -> true
        _ -> false
      end
    end

    defp push_request?(raw) do
      case JSON.decode_line(raw) do
        {:ok, %{"type" => type}} when type in ["push_register", "push_remove", "push_status"] ->
          true

        _ ->
          false
      end
    end

    defp perform_request_line(state, key, raw) do
      {next_engine, reply} = Engine.request_line(state.store.engine, key, raw, state.clock.())
      next_engine = with_coverage_availability(state, key, next_engine)
      next_engine = with_initial_origin_availability(state, key, next_engine)

      operation_id =
        case JSON.decode_line(raw) do
          {:ok, request} when is_map(request) -> Diagnostics.operation_id(request)
          _ -> nil
        end

      targets =
        case JSON.decode_line(raw) do
          {:ok, request} when is_map(request) ->
            origin_feed_targets(state.store.engine, next_engine, key, request)

          _ ->
            []
        end

      finish_request(
        state,
        key,
        next_engine,
        reply,
        operation_id,
        targets,
        request_action(raw),
        raw
      )
    end
  end

  @doc false
  def apply_agent_command(state, key, command, sources),
    do: perform_command(state, key, command, sources)

  @doc false
  def apply_account_retract(state, {person, _, _} = message_key, actor, frame) do
    engine = state.store.engine
    {next, reply} = Engine.request_account_retract(engine, actor, frame, state.clock.())
    origin = engine.messages[message_key].origin

    finish_request(
      state,
      actor,
      next,
      reply,
      Diagnostics.operation_id(frame),
      [{person, origin}],
      "conversation_withdraw",
      frame
    )
  end

  @doc false
  def apply_agent_file_use(state, key, seq, name, outcome, op_id) do
    case Engine.origin_file_report(state.store.engine, key, seq, name, outcome, op_id) do
      {:ok, engine, reply} ->
        case commit(state.store, engine, audit(state.store.engine, key, "origin_file_use")) do
          {:ok, store} -> {{:ok, reply}, %{state | store: store}}
          _ -> {{:error, :storage_unavailable}, state}
        end

      error ->
        {error, state}
    end
  end

  @doc false
  def apply_agent_advisory_ack(state, {person, _, _} = item, key, advisory_id) do
    case AttentionServer.AgentAPI.Advisories.acknowledge(
           state.store.engine,
           {person, key},
           item,
           advisory_id
         ) do
      {:ok, next, reply} when next == state.store.engine ->
        {{:ok, reply}, state}

      {:ok, next, reply} ->
        case commit(state.store, next, audit(state.store.engine, key, "origin_advisory_ack")) do
          {:ok, store} -> {{:ok, reply}, %{state | store: store}}
          _ -> {{:error, :storage_unavailable}, state}
        end

      error ->
        {error, state}
    end
  end

  @doc false
  def apply_agent_command(state, request), do: dispatch_call(request, nil, state)

  defp client_command_enabled(%{push_enabled: false}, %{"type" => type})
       when type in ["push_register", "push_remove"],
       do: {:error, "forbidden", nil, nil}

  defp client_command_enabled(_state, _command), do: :ok

  @doc false
  def apply_bulk_acknowledge_command(state, key, %{"type" => type} = command)
      when type in ["message_open", "answer"],
      do: perform_command(state, key, command, %{})

  defp perform_command(state, key, command, staged_sources, durable \\ nil) do
    {next_engine, reply} =
      Command.execute(state.store, key, command, staged_sources, state.clock.())

    next_engine = acknowledged_seen(state, key, command, next_engine)
    next_engine = with_coverage_availability(state, key, next_engine)
    next_engine = initial_delivery_availability(state, key, next_engine, command)
    operation_id = Diagnostics.operation_id(command)
    targets = origin_feed_targets(state.store.engine, next_engine, key, command)

    finish_request(
      state,
      key,
      next_engine,
      reply,
      operation_id,
      targets,
      command["type"] || "relay_request",
      command,
      app_receipt_capture(state, durable, reply)
    )
  end

  # Acknowledging an item (the flag, or an answer with the Seen action) also
  # marks it Seen at its current request revision, in the same commit
  # (docs/progress-seen.md "State").
  defp acknowledged_seen(
         state,
         key,
         %{"type" => type, "sender_id" => sender, "message_id" => id},
         next
       )
       when type in ["message_open", "answer"] do
    old = state.store.engine

    with true <- AttentionServer.ClientAPI.Reads.viewed_available?(state),
         {:ok, person} <- Engine.authorized_person(next, key),
         item = {person, sender, id},
         %{} = record <- Map.get(next.messages, item),
         false <- acknowledged?(old, item, Map.get(old.messages, item)),
         true <- acknowledged?(next, item, record),
         false <- Engine.viewed?(next, item, record) do
      Engine.put_viewed(next, item, Map.get(record, :revision, 1), state.clock.())
    else
      _ -> next
    end
  end

  defp acknowledged_seen(_state, _key, _command, next), do: next

  defp acknowledged?(engine, item, %{} = record) do
    AttentionServer.ClientAPI.Resources.acknowledged?(engine, item, record) or
      case record do
        %{terminal: %{state: "answered"} = terminal} ->
          match?(
            %{"kind" => "acknowledged"},
            AttentionServer.ClientAPI.Resources.answer_outcome(record, terminal)
          )

        _ ->
          false
      end
  end

  defp acknowledged?(_engine, _item, _record), do: false

  defp refresh_new_agent_session(
         before,
         next,
         origin,
         %{:agent_api_v2 => true, "type" => "forward", "session_handle" => handle}
       )
       when is_binary(handle) do
    old = before.store.engine
    engine = next.store.engine

    with {:ok, person} <- Engine.authorized_person(engine, origin),
         scope = {person, origin, handle},
         true <-
           Conversation.reopened?(old, engine, scope) or
             not RouteBIndex.v2_session?(old.route_b_index, scope) do
      AttentionServer.AgentAPI.FeedActivity.refresh_session(next, scope)
    else
      _ -> next
    end
  end

  defp refresh_new_agent_session(_, next, _, _), do: next

  defp before_app_command(_state, nil), do: {:ok, nil}

  defp before_app_command(state, receipt),
    do: AttentionServer.ClientAPI.Writes.lookup_app_receipt(state, receipt)

  defp committed_app_response(_state, nil, reply), do: reply

  defp committed_app_response(state, receipt, reply) do
    with {:ok, %{digest: digest, body: encoded, status: status, original_response: true}} <-
           AttentionServer.ClientAPI.Idempotency.lookup_retained(
             state.store.db,
             receipt.person,
             receipt.key
           ),
         true <- digest == receipt.digest,
         {:ok, body} <- JSON.decode_line(encoded <> "\n") do
      {:retained, status, body, false}
    else
      _ -> reply
    end
  end

  defp app_receipt_capture(_state, nil, _reply), do: nil

  defp app_receipt_capture(state, durable, reply) do
    if match?({:ok, _}, reply) or match?({:error, _, _, terminal} when is_map(terminal), reply) do
      fn store ->
        snapshot = %{state | store: store}

        with {:ok, status, body} <-
               AttentionServer.ClientAPI.Writes.materialize_app_receipt(durable, reply, snapshot),
             :ok <-
               AttentionServer.ClientAPI.Idempotency.save_retained(
                 store.db,
                 durable.person,
                 durable.key,
                 durable.digest,
                 status,
                 body
               ) do
          :ok
        else
          {:error, _} = error -> error
          _ -> {:error, :receipt_unavailable}
        end
      end
    end
  end

  defp finish_request(
         state,
         key,
         next_engine,
         reply,
         operation_id,
         targets,
         action,
         original,
         receipt_capture \\ nil
       ) do
    if next_engine == state.store.engine and is_nil(receipt_capture) do
      {reply, state}
    else
      audit = Map.put(audit(state.store.engine, key, action), :operation_id, operation_id)

      audit =
        if receipt_capture, do: Map.put(audit, :app_receipt_capture, receipt_capture), else: audit

      audit = ImportanceFeedback.trace_answer(audit, state, key, next_engine, original)

      case commit_request(state.store, next_engine, audit, original) do
        {:ok, store} ->
          next_state = %{state | store: store}

          next_state =
            if action == "answer",
              do: record_answer_upload_references(next_state, audit.person, original),
              else: next_state

          next_state =
            case Engine.authorized_person(next_engine, key) do
              {:ok, person} ->
                notify_coverage_change(
                  next_state,
                  state.store.engine,
                  person,
                  key,
                  next_engine.touched_keys
                )

              _ -> next_state
            end

          next_state =
            if action == "message_open", do: reschedule_bounce_sweep(next_state), else: next_state

          next_state =
            Enum.reduce(targets, next_state, fn target, current ->
              record_origin_feed_change(current, state.store.engine, next_engine, target)
            end)

          next_state =
            case Engine.principal(state.store.engine, key) do
              {:ok, %{person: person}} ->
                refresh_pending_set(state, next_state, person)

              _ ->
                next_state
            end

          {reply, refresh_new_agent_session(state, next_state, key, original)}

        {:error, _, _} ->
          {storage_failure(original), state}
      end
    end
  end

  if Mix.env() == :test do
    defp storage_failure(raw) when is_binary(raw),
      do: {:ok, error_line(raw, "storage_unavailable")}
  end

  defp storage_failure(_command), do: {:error, "storage_unavailable", nil, nil}

  defp commit_request(store, next, audit, original) do
    case Command.prepare_commit(store, next, audit, original) do
      {:ok, prepared} -> commit(store, prepared, audit)
      _ -> {:error, :storage_unavailable, store}
    end
  end

  defp hosted_jev_connection(opts) do
    if Keyword.get(opts, :deployment_mode) == :saas do
      with true <- JevClient.key_configured?(),
           {:ok, endpoint} when is_binary(endpoint) <-
             JevClient.normalize_endpoint(Keyword.get(opts, :jev_endpoint)),
           {:ok, model} when is_binary(model) <-
             JevClient.normalize_model(Keyword.get(opts, :jev_model)) do
        {endpoint, model}
      else
        _ -> {nil, nil}
      end
    end
  end

  defp jev_connection(%{hosted_jev_connection: connection}) when is_tuple(connection),
    do: connection

  defp jev_connection(%{store: %{engine: engine}}),
    do: {engine.jev_endpoint, engine.jev_model}

  defp jev_ready?(state) do
    {endpoint, model} = jev_connection(state)
    JevClient.connection_ready?(endpoint, model)
  end

  defp priority_choice(%{deployment_mode: :saas} = state, person) do
    if match?({endpoint, _model} when is_binary(endpoint), state.hosted_jev_connection) and
         Engine.hosted_account(state.store.engine, person) do
      "jev-set"
    else
      "baseline"
    end
  end

  defp priority_choice(state, person), do: Placement.choice(state.store.engine, person)

  defp initialize_priority_views(state) do
    Enum.reduce(Map.keys(state.store.engine.persons), state, fn person, current ->
      current = ensure_priority_view(current, person)
      engine = current.store.engine

      if Placement.reassess(engine, person, nil, priority_choice(current, person)) == :whole_set and
           jev_ready?(current) and
           Placement.ranking_items(engine, person) != [] do
        schedule_priority_pass(current, person)
      else
        current
      end
    end)
  end

  defp ensure_priority_view(state, person) do
    engine = state.store.engine
    choice = priority_choice(state, person)
    {items, reply_summary} = Placement.ranking_projection(engine, person)
    previous = Map.get(state.priority_views, person)

    view =
      cond do
        choice == "baseline" ->
          Placement.baseline_view(items)

        not jev_ready?(state) ->
          Placement.fallback_view(items)

        match?(%{algorithm: "jev-set", basis: "selected"}, previous) ->
          %{
            algorithm: "jev-set",
            basis: "selected",
            entries:
              Placement.place(
                choice,
                items,
                Map.get(previous, :engine_entries, previous.entries),
                nil
              )
          }

        true ->
          Placement.fallback_view(items)
      end

    put_priority_view(state, person, view, reply_summary)
  end

  defp ensure_priority_view_if_missing(state, person) do
    if Map.has_key?(state.priority_views, person),
      do: state,
      else: ensure_priority_view(state, person)
  end

  defp put_priority_view(state, person, view, reply_summary) do
    previous = Map.get(state.priority_views, person)
    engine_entries = Map.get(view, :engine_entries, Map.get(view, :entries, []))

    {next, projected_entries} =
      Engine.retain_reply_scores(state.store.engine, person, engine_entries)

    audit = %{person: person, actor: "server", action: "reply_group_scores"}

    case Store.commit(state.store, next, audit, projected_entries) do
      {:ok, store} ->
        publish_priority_view(
          %{state | store: store},
          person,
          view,
          previous,
          engine_entries,
          reply_summary
        )

      {:error, _, _} ->
        state
    end
  end

  defp publish_priority_view(state, person, view, previous, engine_entries, reply_summary) do
    {shown, engine_entries} =
      Placement.client_view(state.store.engine, person, view, engine_entries, reply_summary)

    message_entries_by_identity = shown.message_entries_by_identity
    comparable = Map.take(shown, [:algorithm, :basis, :reason, :entries, :replies, :list_items])

    if previous &&
         Map.take(previous, [:algorithm, :basis, :reason, :entries, :replies, :list_items]) ==
           comparable do
      Map.put(
        state,
        :priority_views,
        Map.put(
          state.priority_views,
          person,
          previous
          |> Map.put(:engine_entries, engine_entries)
          |> Map.put(:message_entries_by_identity, message_entries_by_identity)
        )
      )
    else
      view =
        comparable
        |> Map.put(:engine_entries, engine_entries)
        |> Map.put(:message_entries_by_identity, message_entries_by_identity)

      index = AttentionServer.ClientAPI.Resources.index_reply_entries(view.replies)
      view = Map.put(view, :reply_entries_by_item, index)

      Map.put(state, :priority_views, Map.put(state.priority_views, person, view))
    end
  end

  defp refresh_pending_set(previous, next, person) do
    if pending_signature(previous.store.engine, person) !=
         pending_signature(next.store.engine, person),
       do: pending_set_changed(next, person),
       else: next
  end

  defp pending_signature(engine, person) do
    engine
    |> Placement.ranking_items(person)
    |> Enum.map(&{&1.identity, &1.revision, &1.message})
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp pending_set_changed(state, person) do
    {state, schedule?} = reassess_priority(state, person)

    if schedule? do
      schedule_priority_pass(state, person)
    else
      state |> clear_priority_cache(person) |> invalidate_priority_work(person)
    end
  end

  defp priority_settings_changed(state, person) do
    {state, schedule?} = state |> clear_priority_cache(person) |> reassess_priority(person)

    if schedule?,
      do: schedule_priority_pass(state, person),
      else: invalidate_priority_work(state, person)
  end

  defp reassess_priority(state, person) do
    previous = Map.get(state.priority_views, person)
    state = ensure_priority_view(state, person)
    engine = state.store.engine

    previous_entries =
      if is_map(previous), do: Map.get(previous, :engine_entries, previous.entries), else: []

    schedule? =
      Placement.reassess(engine, person, previous_entries, priority_choice(state, person)) ==
        :whole_set and jev_ready?(state) and Placement.ranking_items(engine, person) != []

    {state, schedule?}
  end

  defp invalidate_priority_work(state, person) do
    case Map.get(state.priority_timers, person) do
      %{ref: ref} -> Process.cancel_timer(ref)
      _ -> :ok
    end

    generation = Map.get(state.priority_generations, person, 0) + 1

    case Map.get(state.priority_retry_timers, person) do
      %{ref: ref} -> Process.cancel_timer(ref)
      _ -> :ok
    end

    case Map.get(state.priority_jobs, person) do
      %{pid: pid} -> Process.exit(pid, :kill)
      _ -> :ok
    end

    %{
      state
      | priority_generations: Map.put(state.priority_generations, person, generation),
        priority_timers: Map.delete(state.priority_timers, person),
        priority_retry_timers: Map.delete(state.priority_retry_timers, person),
        priority_queued: Map.delete(state.priority_queued, person)
    }
  end

  defp schedule_priority_pass(state, person) do
    state = invalidate_priority_work(state, person)
    generation = Map.fetch!(state.priority_generations, person)
    engine = state.store.engine

    if priority_choice(state, person) == "jev-set" and jev_ready?(state) and
         Placement.ranking_items(engine, person) != [] do
      ref =
        Process.send_after(
          self(),
          {:prioritization_due, person, generation},
          @prioritization_debounce_ms
        )

      %{
        state
        | priority_timers:
            Map.put(state.priority_timers, person, %{ref: ref, generation: generation})
      }
    else
      state
    end
  end

  defp start_priority_pass(state, person, generation) do
    engine = state.store.engine

    cond do
      Map.get(state.priority_generations, person, 0) != generation ->
        state

      priority_choice(state, person) != "jev-set" ->
        state

      Map.has_key?(state.priority_jobs, person) ->
        %{state | priority_queued: Map.put(state.priority_queued, person, generation)}

      not jev_ready?(state) ->
        state |> clear_priority_cache(person) |> set_fallback_priority_view(person)

      true ->
        items = Placement.ranking_items(engine, person)
        sequence = Map.get(state.priority_sequences, person, 0) + 1
        parent = self()
        cache = Map.get(state.priority_caches, person, %{})
        cache_epoch = Map.get(state.priority_cache_epochs, person, 0)
        now = state.clock.()
        evaluator = state.priority_evaluator
        {endpoint, model} = jev_connection(state)

        {pid, monitor} =
          spawn_monitor(fn ->
            result =
              JevRanking.run(items, cache, endpoint, model, now, evaluator)

            send(parent, {:prioritization_result, person, sequence, generation, result})
          end)

        %{
          state
          | priority_sequences: Map.put(state.priority_sequences, person, sequence),
            priority_jobs:
              Map.put(state.priority_jobs, person, %{
                pid: pid,
                monitor: monitor,
                sequence: sequence,
                generation: generation,
                cache_epoch: cache_epoch,
                endpoint: endpoint,
                model: model
              })
        }
    end
  end

  defp finish_priority_pass(state, person, job, result) do
    state = %{state | priority_jobs: Map.delete(state.priority_jobs, person)}
    state = if is_map(result), do: log_priority_pass(state, result), else: state
    engine = state.store.engine
    generation = Map.get(state.priority_generations, person, 0)

    {endpoint, model} = jev_connection(state)

    same_connection? =
      priority_choice(state, person) == "jev-set" and
        Map.get(job, :endpoint, endpoint) == endpoint and
        Map.get(job, :model, model) == model and
        Map.get(job, :cache_epoch, Map.get(state.priority_cache_epochs, person, 0)) ==
          Map.get(state.priority_cache_epochs, person, 0)

    ready? =
      same_connection? and jev_ready?(state)

    current? = generation == job.generation and ready?

    state =
      if current? do
        {items, reply_summary} = Placement.ranking_projection(engine, person)
        previous = Map.get(state.priority_views, person)

        case result do
          %{cache: cache, scores: scores, overflow: overflow} = pass ->
            state = %{state | priority_caches: Map.put(state.priority_caches, person, cache)}

            {state, score_commit_failed?} =
              if map_size(scores) > 0 do
                entries = Placement.place("jev-set", items, [], {:ranked, scores, overflow})

                put_scored_priority_view(state, person, items, entries, reply_summary)
              else
                {put_priority_view(state, person, Placement.fallback_view(items), reply_summary),
                 false}
              end

            state =
              state
              |> schedule_priority_retry(
                person,
                if(score_commit_failed?, do: 1, else: pass.failed)
              )
              |> schedule_priority_deadline(person, pass.considered)

            if Enum.any?(pass.considered, fn item ->
                 JevRanking.deadline_class(item, pass.now) !=
                   JevRanking.deadline_class(item, state.clock.())
               end),
               do: schedule_priority_pass(state, person),
               else: state

          {:ok, scores} when is_map(scores) and map_size(scores) > 0 ->
            previous_entries =
              if is_map(previous), do: Map.get(previous, :engine_entries, []), else: []

            entries = Placement.place("jev-set", items, previous_entries, {:scored, scores})

            {scored_state, score_commit_failed?} =
              put_scored_priority_view(state, person, items, entries, reply_summary)

            if score_commit_failed?,
              do: schedule_priority_retry(scored_state, person, 1),
              else: scored_state

          _ ->
            state
            |> put_priority_view(person, Placement.fallback_view(items), reply_summary)
            |> schedule_priority_retry(person, 1)
        end
      else
        cond do
          ready? and is_map(result) and Map.has_key?(result, :cache) ->
            %{state | priority_caches: Map.put(state.priority_caches, person, result.cache)}

          generation == job.generation and priority_choice(state, person) == "jev-set" and
              not jev_ready?(state) ->
            state |> clear_priority_cache(person) |> set_fallback_priority_view(person)

          true ->
            state
        end
      end

    case Map.pop(state.priority_queued, person) do
      {nil, _remaining_queued} ->
        state

      {^generation, remaining_queued} when not is_map_key(state.priority_timers, person) ->
        start_priority_pass(%{state | priority_queued: remaining_queued}, person, generation)

      {_stale, remaining_queued} ->
        %{state | priority_queued: remaining_queued}
    end
  end

  defp put_scored_priority_view(state, person, items, entries, reply_summary) do
    old_engine = state.store.engine

    {next_engine, changed_keys} =
      BounceDecision.record_scores_with_changes(old_engine, person, entries, state.clock.())

    case persist_bounce_decision(
           state,
           old_engine,
           next_engine,
           changed_keys,
           "bounce_score_selection"
         ) do
      {:ok, next_state} ->
        next_state =
          put_priority_view(
            next_state,
            person,
            %{
              algorithm: "jev-set",
              basis: "selected",
              engine_entries: entries
            },
            reply_summary
          )
          |> record_applied_scores(person, items, entries)

        {next_state, false}

      {:error, reason} ->
        Diagnostics.failure(:bounce_schedule, :score_selection_commit, reason, :unavailable)

        {put_priority_view(state, person, Placement.fallback_view(items), reply_summary), true}
    end
  end

  defp persist_bounce_decision(state, old_engine, next_engine, _changed_keys, _action)
       when old_engine == next_engine,
       do: {:ok, state}

  defp persist_bounce_decision(state, _old_engine, next_engine, changed_keys, action) do
    audit = %{person: "system", actor: "bounce_decision", action: action}

    with {:ok, next_engine} <-
           AttentionServer.AgentAPI.Advisories.stamp_decisions(
             state.store,
             next_engine,
             changed_keys
           ),
         {:ok, store} <- commit(state.store, next_engine, audit) do
      {:ok, reschedule_bounce_sweep(%{state | store: store})}
    else
      {:error, reason, _store} ->
        {:error, reason}

      {:error, _} = error ->
        error

      error ->
        {:error, error}
    end
  end

  defp record_applied_scores(%{applied_score_record: nil} = state, _person, _items, _entries),
    do: state

  defp record_applied_scores(state, person, items, entries) do
    # A failed durable history commit must not be logged as an applied score.
    case Map.get(state.priority_views, person) do
      %{engine_entries: ^entries} -> append_applied_scores(state, person, items, entries)
      _ -> state
    end
  end

  defp append_applied_scores(state, person, items, entries) do
    items = Map.new(items, &{&1.identity, &1})
    now = state.clock.()
    model = state.store.engine.jev_model
    previous = Map.get(state.priority_recorded_scores, person, %{})

    current =
      Map.new(
        for %{"score" => score} = entry <- entries,
            do: {Placement.identity(entry), {score, model}}
      )

    # Ranking passes merge reused cache entries with new results. Rebuilding a
    # view must not give an unchanged score a new record or timestamp.
    rows =
      for %{"score" => score} = entry <- entries,
          Map.get(previous, Placement.identity(entry)) != {score, model} do
        item = Map.fetch!(items, Placement.identity(entry))

        %{
          "time" => now,
          "person" => person,
          "sender_id" => entry["sender_id"],
          "message_id" => entry["message_id"],
          "title" => item.message["title"],
          "score" => score,
          "model" => model
        }
        |> then(fn row ->
          case entry do
            %{"conversation_seq" => seq} ->
              Map.merge(row, %{"kind" => "reply", "conversation_seq" => seq})

            _ ->
              row
          end
        end)
      end

    AppliedScoreRecord.record(state.applied_score_record, rows)
    %{state | priority_recorded_scores: Map.put(state.priority_recorded_scores, person, current)}
  end

  defp set_fallback_priority_view(state, person) do
    {items, reply_summary} = Placement.ranking_projection(state.store.engine, person)
    put_priority_view(state, person, Placement.fallback_view(items), reply_summary)
  end

  defp clear_priority_cache(state, person) do
    for timers <- [state.priority_deadline_timers, state.priority_retry_timers],
        %{ref: ref} <- [Map.get(timers, person)] do
      Process.cancel_timer(ref)
    end

    %{
      state
      | priority_caches: Map.delete(state.priority_caches, person),
        priority_cache_epochs: Map.update(state.priority_cache_epochs, person, 1, &(&1 + 1)),
        priority_failures: Map.delete(state.priority_failures, person),
        priority_retry_timers: Map.delete(state.priority_retry_timers, person),
        priority_deadline_timers: Map.delete(state.priority_deadline_timers, person)
    }
  end

  defp log_priority_pass(state, %{sent: sent} = pass) when sent > 0 do
    outcome =
      cond do
        pass.failed == 0 -> "ok"
        pass.failed == sent -> "failed"
        true -> "partial"
      end

    Logger.info(
      "event=harklight_priority_pass outcome=#{outcome} requests=#{sent - if(pass.finals_sent, do: 1, else: 0)} " <>
        "finals=#{if(pass.finals_sent, do: 1, else: 0)} considered=#{length(pass.considered)} " <>
        "clipped=#{length(pass.clipped)} bytes=#{pass.bytes} elapsed_ms=#{pass.elapsed_ms}"
    )

    state
  end

  defp log_priority_pass(state, _pass), do: state

  defp schedule_priority_retry(state, person, failed) do
    if failed > 0 do
      count = Map.get(state.priority_failures, person, 0) + 1
      delay = Enum.at([10_000, 30_000, 60_000, 120_000], count - 1, 300_000)
      generation = Map.get(state.priority_generations, person, 0)
      ref = Process.send_after(self(), {:priority_retry, person, generation}, delay)

      %{
        state
        | priority_failures: Map.put(state.priority_failures, person, count),
          priority_retry_timers:
            Map.put(state.priority_retry_timers, person, %{ref: ref, generation: generation})
      }
    else
      %{state | priority_failures: Map.delete(state.priority_failures, person)}
    end
  end

  defp schedule_priority_deadline(state, person, considered) do
    case Map.get(state.priority_deadline_timers, person) do
      %{ref: ref} -> Process.cancel_timer(ref)
      _ -> :ok
    end

    state = %{
      state
      | priority_deadline_timers: Map.delete(state.priority_deadline_timers, person)
    }

    now = state.clock.()

    case JevRanking.next_deadline(considered, now) do
      nil ->
        state

      due ->
        ref =
          Process.send_after(
            self(),
            {:priority_deadline, person, due},
            min(max(due - now + 1, 1), @max_timer_delay_ms)
          )

        %{
          state
          | priority_deadline_timers:
              Map.put(state.priority_deadline_timers, person, %{ref: ref, due: due})
        }
    end
  end

  defp priority_settings(state, person) do
    engine = state.store.engine
    view = Map.get(state.priority_views, person)

    %{
      person_id: person,
      algorithm_id: Placement.choice(engine, person),
      endpoint: engine.jev_endpoint || "",
      model: engine.jev_model || "",
      key_status: JevClient.key_status(),
      basis: if(is_map(view), do: Map.get(view, :basis), else: nil)
    }
  end

  defp save_priority_settings(
         state,
         person,
         key,
         configured_owner_person,
         algorithm,
         endpoint,
         model
       ) do
    cond do
      algorithm not in ["baseline", "jev-set"] ->
        {:error, :unknown_algorithm}

      state.deployment_mode != :self_hosted or person != configured_owner_person or
          not match?({:ok, ^person, _}, Engine.owner_identity(state.store.engine, key)) ->
        {:error, :forbidden}

      true ->
        with {:ok, endpoint} <- JevClient.normalize_endpoint(endpoint),
             {:ok, model} <- JevClient.normalize_model(model) do
          save_priority_settings_authorized(state, person, key, algorithm, endpoint, model)
        end
    end
  end

  defp save_priority_settings_authorized(state, person, key, requested, endpoint, model) do
    engine = state.store.engine
    connection_changed? = engine.jev_endpoint != endpoint or engine.jev_model != model

    with {:ok, configured} <- Engine.set_jev_connection(engine, endpoint, model),
         {:ok, changed} <- Engine.set_algorithm_choice(configured, person, requested) do
      next_state =
        if changed == engine do
          state
        else
          case commit(state.store, changed, %{
                 person: person,
                 actor: key,
                 action: "prioritization_settings",
                 activity: activity(state, settings_event(person, "prioritization"))
               }) do
            {:ok, store} ->
              next = %{state | store: store}

              affected_people =
                if connection_changed? do
                  changed.persons
                  |> Map.keys()
                  |> Enum.filter(&(Placement.choice(changed, &1) == "jev-set"))
                  |> then(&Enum.uniq([person | &1]))
                else
                  [person]
                end

              Enum.reduce(affected_people, next, fn affected_person, current ->
                current =
                  if connection_changed? and
                       match?(
                         %{basis: "selected"},
                         Map.get(current.priority_views, affected_person)
                       ) do
                    %{
                      current
                      | priority_views: Map.delete(current.priority_views, affected_person)
                    }
                  else
                    current
                  end

                priority_settings_changed(current, affected_person)
              end)

            {:error, _, _} ->
              nil
          end
        end

      if is_nil(next_state) do
        {:error, :storage_unavailable}
      else
        {:ok, next_state, priority_settings(next_state, person)}
      end
    end
  end

  defp set_hosted_algorithm(state, person, algorithm) do
    engine = state.store.engine

    cond do
      algorithm not in ["baseline", "jev-set"] ->
        {:error, :unknown_algorithm, state}

      state.deployment_mode != :saas or is_nil(Engine.hosted_account(engine, person)) ->
        {:error, :not_hosted, state}

      priority_choice(state, person) == algorithm ->
        {:ok, ensure_priority_view(state, person)}

      true ->
        {:error, :algorithm_managed_by_server, state}
    end
  end

  defp covered_handles(engine, person, origin) do
    handles =
      for {{^person, ^origin, handle}, session} <- engine.origin_sessions,
          covered?(session),
          do: handle

    Enum.sort(handles)
  end

  defp covered?(session), do: get_in(session, [:support, "origin_listener"]) == true

  # No origin stream attaches to a protocol 0.1 session handle any more, so the
  # legacy status of a stored session never reports a listener. Client API v2
  # sessions report availability through FeedActivity.
  defp origin_session_status(engine, {person, origin, handle}) do
    Conversation.status(engine, person, origin, handle, false)
  end

  defp append_origin_availability_if_changed(engine, person, origin, handle, previous, current) do
    case current do
      {:ok, status} ->
        previous_availability =
          case previous do
            {:ok, prior} -> prior["availability"]
            _ -> nil
          end

        if previous_availability == status["availability"] do
          engine
        else
          Engine.origin_availability(
            engine,
            person,
            origin,
            handle,
            status["availability"],
            status["last_detached_at"]
          )
        end

      _ ->
        engine
    end
  end

  defp certificate_device_allowed?(mode, schema, db, engine, person, key) do
    case DeviceMigration.phase(db, key) do
      {:ok, ^person, phase} when phase in ["legacy", "pending"] ->
        mode == :self_hosted and not schema.device_certificates_disabled

      {:error, :unknown_device} ->
        agent_certificate?(db, engine, person, key)

      _ ->
        false
    end
  end

  defp enrollment_status(
         %{auth_schema: %{}, db: db, engine: engine},
         {:ok, %{"state" => "approved", "person_id" => person, "device_id" => key}} = status
       ) do
    if DeviceMigration.phase(db, key) == {:error, :unknown_device} and
         agent_certificate?(db, engine, person, key),
       do: status,
       else: {:error, :not_found}
  end

  defp enrollment_status(_store, status), do: status

  defp authorize_enrollment_account(
         %{deployment_mode: :saas, store: %{auth_schema: %{}, engine: engine}},
         person,
         code
       ) do
    case engine.pending_enrollments[code] || engine.pending_history[code] do
      %{agent_connect: _} -> {:error, :not_found}
      %{person: ^person, joined: true} -> :ok
      _ -> {:error, :not_found}
    end
  end

  defp authorize_enrollment_account(%{store: %{engine: engine}}, _person, code) do
    case engine.pending_enrollments[code] || engine.pending_history[code] do
      %{agent_connect: _} -> {:error, :not_found}
      _ -> :ok
    end
  end

  defp invalid_connection_name(:error), do: {:error, :invalid_name}
  defp invalid_connection_name(ok), do: ok

  # After S1 a phone or other person device signs in; only agent
  # connections are approved by the owner.
  defp authorize_enrollment_kind(%{store: %{auth_schema: %{}, engine: engine}}, code) do
    case engine.pending_enrollments[code] do
      %{enrollment_kind: "device"} -> {:error, :person_device}
      _ -> :ok
    end
  end

  defp authorize_enrollment_kind(_state, _code), do: :ok

  # An agent connection keeps its certificate after S1; invitation-joined
  # phones sign in instead.
  defp agent_certificate?(db, engine, person, key) do
    # Late recovery replaces the certificate with a native session. Its removal
    # revokes the device or atomically replaces the session.
    Engine.agent_connection?(engine, person, key) and
      NativeSignIn.device_session_hash(db, key) == {:ok, nil}
  end

  defp legacy_removal_identity(state, key) do
    case {state.deployment_mode, state.store.auth_schema, state.store.engine.devices[key]} do
      {_, nil, %{person: person}} ->
        {:ok, person}

      {:self_hosted, %{device_certificates_disabled: false}, %{person: person, revoked: false}} ->
        if DeviceMigration.eligible?(state.store.db, person, key),
          do: {:ok, person},
          else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  defp notify_native_recovery(%{old_device: "attached", device: device, previous: previous}) do
    closed = [{{:device_certificate, device}, :revoked}]
    closed = if previous, do: [{{:device_session, previous}, :revoked} | closed], else: closed
    ChangeLog.notify_closing(closed)
  end

  defp notify_native_recovery(_), do: :ok

  defp authorize_device_management(state, %{
         kind: :browser,
         person: person,
         key: key,
         owner_revision: revision
       }) do
    case Engine.owner_revision(state.store.engine, person, key) do
      {:ok, ^revision} -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp authorize_device_management(state, %{
         kind: :device,
         person: person,
         key: key,
         session_id: hash
       })
       when is_binary(hash) do
    with {:ok, %{device_id: ^key, person_id: ^person, pending: false}} <-
           NativeSignIn.lookup_session(state.store.db, hash),
         {:ok, ^person} <- Engine.authorized_person(state.store.engine, key) do
      :ok
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp authorize_device_management(_state, _principal), do: {:error, :forbidden}

  defp manage_devices(state, principal, :list) do
    person = principal.person

    result =
      with {:ok, signed_in} <- NativeSignIn.signed_in_devices(state.store.db, person) do
        devices =
          for {id, %{person: ^person, revoked: false} = device} <- state.store.engine.devices do
            %{
              "device_id" => id,
              "label" => Map.get(device, :label),
              "signed_in_at" => Map.get(signed_in, id),
              "current" => principal.kind == :device and principal.key == id
            }
          end

        {:ok, Enum.sort_by(devices, & &1["device_id"])}
      end

    {:reply, result, state}
  end

  defp manage_devices(state, %{person: person}, {:known, device}) do
    {:reply, {:ok, match?(%{person: ^person}, state.store.engine.devices[device])}, state}
  end

  defp manage_devices(state, %{kind: :device, key: device} = principal, :sign_out),
    do: manage_devices(state, principal, {:remove, device})

  defp manage_devices(state, _principal, :sign_out),
    do: {:reply, {:error, :forbidden}, state}

  defp manage_devices(state, %{person: person, key: actor}, {:remove, device}) do
    case state.store.engine.devices[device] do
      %{person: ^person} -> remove_device(state, person, device, actor, "client_device_remove")
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  # Deletes a person and everything of theirs in one commit. The files it names
  # for removal are unlinked afterwards by `hosted_person_cleanup/3`.
  defp delete_person(state, person, actor, action, activity_row \\ nil) do
    # Deleting an account weighs every record against every other, so the
    # parked chats and receipts come back into memory for it.
    state = put_in(state.store.engine, AttentionServer.ParkedChats.restore_all(state.store.engine))
    state = %{state | store: Store.restore_receipts(state.store)}
    engine = state.store.engine
    keys = for {key, %{person: ^person}} <- engine.devices, do: key
    agent_keys = for {key, %{person: ^person}} <- engine.agents, do: key

    {next_engine, :deleted, touched} =
      AttentionServer.HostedPersonDeletion.prepare(engine, person)

    files = AttentionServer.Store.PersonDeletion.files_before_commit(engine, next_engine)

    audit = %{
      person: person,
      actor: actor,
      action: action,
      activity: activity_row,
      delete_person: %{person: person, agent_keys: Enum.uniq(keys ++ agent_keys), files: files}
    }

    next_engine =
      if state.store.mode == :keyed,
        do: %{next_engine | touched_keys: touched},
        else: next_engine

    case commit(state.store, next_engine, audit) do
      {:ok, store} ->
        ChangeLog.notify_closing([{{:person, person}, :revoked}])
        next = %{state | store: store} |> refresh_shared_upload_index()
        next = Enum.reduce(keys ++ agent_keys, next, &remove_focus_device(&2, &1, person))
        {:ok, forget_person_runtime(next, person, keys ++ agent_keys)}

      {:error, _, _} ->
        {:error, :storage_unavailable}
    end
  end

  defp hosted_person_cleanup(store, person, status) do
    with :ok <- AttentionServer.Store.PersonDeletion.cleanup(store, person), do: {:ok, status}
  end

  defp forget_person_runtime(state, person, keys) do
    active_uploads =
      Map.new(state.active_uploads, fn {lease, upload} ->
        if elem(upload.group, 0) == person,
          do: {lease, %{upload | canceled: true}},
          else: {lease, upload}
      end)

    scopes = MapSet.new(keys, &AttentionServer.ClientAPI.Idempotency.agent_scope(person, &1))

    receipts =
      Map.reject(state.agent_show_receipts, fn {{scope, _}, _} ->
        MapSet.member?(scopes, scope)
      end)

    phone_links =
      Map.reject(state.hosted_phone_links, fn {_, grant} -> grant[:person] == person end)

    store = %{
      state.store
      | change_log_touched: MapSet.delete(state.store.change_log_touched, person)
    }

    state =
      %{
        state
        | store: store,
          active_uploads: active_uploads,
          agent_show_receipts: receipts,
          hosted_phone_links: phone_links,
          importance_feedback: MapSet.delete(state.importance_feedback, person)
      }
      |> invalidate_priority_work(person)
      |> clear_priority_cache(person)

    Enum.reduce(~w(client_rank_cache priority_views priority_recorded_scores priority_generations
                   priority_cache_epochs priority_sequences priority_jobs)a, state, fn field,
                                                                                       current ->
      Map.update!(current, field, &Map.delete(&1, person))
    end)
  end

  defp remove_device(state, person, device, actor, action) do
    case Engine.revoke_device(state.store.engine, device) do
      {:ok, next_engine} ->
        next_engine = revoke_origin_sessions(next_engine, person, device)

        case commit_device_removal(state, next_engine, person, device, actor, action) do
          {:ok, next} ->
            {:reply, :ok, remove_focus_device(next, device, person)}

          {:error, _, next, :committed} ->
            {:reply, {:error, :storage_unavailable}, remove_focus_device(next, device, person)}

          {:error, _, _, :not_committed} ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp connector_grant_transition(state, operation, id, body) do
    engine = state.store.engine

    {next, result, touched} =
      Engine.with_touches(
        engine,
        &ConnectorGrants.transition(&1, operation, id, body, state.clock.())
      )

    if MapSet.size(touched) == 0 do
      {:reply, result, state}
    else
      grant_id = if operation == :provision, do: body["grant_id"], else: id
      grant = Map.fetch!(next.connector_grants, grant_id)
      audit = %{person: grant.person, actor: "hosted_component", action: "connector_#{operation}"}
      next = if state.store.mode == :keyed, do: %{next | touched_keys: touched}, else: next

      case commit(state.store, next, audit) do
        {:ok, store} ->
          next_state = %{state | store: store}

          next_state =
            if operation in [:send, :reply],
              do: refresh_pending_set(state, next_state, grant.person),
              else: next_state

          {:reply, result, next_state}

        _ ->
          {:reply, {:error, :storage_unavailable}, state}
      end
    end
  end

  defp commit_device_removal(state, next_engine, person, key, actor, action) do
    engine = state.store.engine
    references = Map.get(state.upload_index.references_by_person, person, MapSet.new())

    abandoned_ids =
      for {id, %{person: ^person, uploader: ^key}} <- engine.uploads,
          not MapSet.member?(references, id),
          do: id

    next_engine = Enum.reduce(abandoned_ids, next_engine, &Engine.delete_row(&2, :uploads, &1))
    audit = %{person: person, actor: actor, action: action}
    audit = if state.store.auth_schema, do: Map.put(audit, :auth_device_removal, key), else: audit

    # `revoke_device` is the Server's own command, with no signed-in person.
    event = %{
      kind: "device_removed",
      actor_person_id: if(action != "device_revoke", do: person),
      device_id: key
    }

    case commit(state.store, next_engine, Map.put(audit, :activity, activity(state, event))) do
      {:ok, store} ->
        removed = removed_upload_ids(engine, store.engine, abandoned_ids)
        upload_index = remove_uploads_from_index(state.upload_index, engine, removed)

        active_uploads =
          Map.new(state.active_uploads, fn {lease, upload} ->
            case upload.group do
              {^person, ^key, _op_id, _sender, _message, _revision} ->
                {lease, %{upload | canceled: true}}

              _ ->
                {lease, upload}
            end
          end)

        next = %{state | store: store, upload_index: upload_index, active_uploads: active_uploads}

        case Store.delete_uploads(store, removed, audit) do
          {:ok, store} ->
            next =
              AttentionServer.AgentAPI.FeedActivity.refresh_origin(
                %{next | store: store},
                person,
                key
              )

            {:ok, next}

          {:error, reason, store} ->
            next =
              AttentionServer.AgentAPI.FeedActivity.refresh_origin(
                %{next | store: store},
                person,
                key
              )

            {:error, reason, next, :committed}
        end

      {:error, reason, _store} ->
        {:error, reason, state, :not_committed}
    end
  end

  defp revoke_origin_sessions(engine, person, origin) do
    index = engine.route_b_index

    Enum.reduce(RouteBIndex.origin_sessions(index, person, origin), engine, fn handle, current ->
      case Conversation.mark_gone(current, person, origin, handle) do
        {:ok, gone} -> gone
        _ -> current
      end
    end)
  end

  defp origin_availability_changes(before, after_state, person, origin) do
    Enum.reduce(after_state.store.engine.origin_sessions, after_state.store.engine, fn
      {{^person, ^origin, handle} = key, _}, engine ->
        old = origin_session_status(before.store.engine, key)
        current = origin_session_status(engine, key)

        previous =
          case old do
            {:ok, status} -> status["availability"]
            _ -> nil
          end

        case current do
          {:ok, status} ->
            if is_nil(previous) or previous == status["availability"] do
              engine
            else
              engine =
                if status["availability"] == "not_listening" do
                  {:ok, detached} = Conversation.mark_detached(engine, person, origin, handle)
                  detached
                else
                  engine
                end

              case origin_session_status(engine, key) do
                {:ok, updated} ->
                  append_origin_availability_if_changed(
                    engine,
                    person,
                    origin,
                    handle,
                    old,
                    {:ok, updated}
                  )

                _ ->
                  engine
              end
            end

          _ ->
            engine
        end

      _, engine ->
        engine
    end)
  end

  defp with_coverage_availability(state, _key, next)
       when state.store.engine.origin_sessions == next.origin_sessions, do: next

  defp with_coverage_availability(state, key, next) do
    case Engine.authorized_person(next, key) do
      {:ok, person} ->
        origin_availability_changes(
          state,
          %{state | store: %{state.store | engine: next}},
          person,
          key
        )

      _ ->
        next
    end
  end

  defp requeue_covered(state, person, origin) do
    engine =
      Enum.reduce(
        covered_handles(state.store.engine, person, origin),
        state.store.engine,
        fn handle, engine ->
          BounceDecision.requeue_supported_session(engine, {person, origin, handle})
        end
      )

    audit = %{person: person, actor: origin, action: "bounce_requeue"}

    case commit(state.store, engine, audit) do
      {:ok, store} -> reschedule_bounce_sweep(%{state | store: store})
      {:error, _, _} -> state
    end
  end

  defp notify_coverage_change(state, old_engine, person, origin, touched) do
    if coverage_changed?(old_engine, state.store.engine, person, origin, touched) do
      requeue_covered(state, person, origin)
    else
      state
    end
  end

  # A keyed commit names every session it changed, so only those are compared.
  defp coverage_changed?(old, next, person, origin, %MapSet{} = touched) do
    Enum.any?(touched, fn
      {:row, :origin_sessions, {^person, ^origin, _handle} = key} ->
        covered?(old.origin_sessions[key]) != covered?(next.origin_sessions[key])

      _ ->
        false
    end)
  end

  defp coverage_changed?(old, next, person, origin, nil),
    do: covered_handles(old, person, origin) != covered_handles(next, person, origin)

  defp initial_delivery_availability(
         state,
         key,
         engine,
         %{"type" => "forward", "message" => message}
       )
       when is_map(message) do
    with {:ok, person} <- Engine.authorized_person(engine, key),
         item = {person, message["sender_id"], message["message_id"]},
         false <- Map.has_key?(state.store.engine.messages, item),
         %{agent_api_v2: true, origin: ^key, accepted_seq: seq, session_handle: handle}
         when is_binary(handle) <- Map.get(engine.messages, item) do
      activity = AttentionServer.AgentAPI.FeedActivity.activity(state)

      listening =
        AttentionServer.AgentAPI.FeedActivity.listening?(
          engine,
          activity,
          {person, key, handle},
          message["sender_id"]
        )

      Engine.agent_feed_delivery_availability(engine, person, seq, listening)
    else
      _ -> with_initial_origin_availability(state, key, engine)
    end
  end

  defp initial_delivery_availability(state, key, engine, _frame),
    do: with_initial_origin_availability(state, key, engine)

  defp with_initial_origin_availability(state, key, next_engine) do
    case Engine.authorized_person(next_engine, key) do
      {:ok, person} ->
        high = Map.get(next_engine.persons, person, 0)
        previous_high = Map.get(state.store.engine.persons, person, 0)

        case Map.get(next_engine.events, {person, high}) do
          %{kind: :delivery, key: message_key} when high > previous_high ->
            record = next_engine.messages[message_key]

            if is_binary(Map.get(record, :session_handle)) do
              handle = record.session_handle
              {:ok, current} = Engine.origin_status(next_engine, key, handle, false)

              Engine.origin_delivery_availability(
                next_engine,
                person,
                high,
                current["availability"],
                current["last_detached_at"]
              )
            else
              next_engine
            end

          _ ->
            next_engine
        end

      _ ->
        next_engine
    end
  end

  defp setup(state, {:ok, next_engine}, person, actor, action) do
    case commit(state.store, next_engine, %{person: person, actor: actor, action: action}) do
      {:ok, store} ->
        state = %{state | store: store}
        state = ensure_priority_view_if_missing(state, person)
        {:reply, :ok, state}

      {:error, _, _} ->
        {:reply, {:error, :storage_unavailable}, state}
    end
  end

  defp setup(state, {:error, reason}, _person, _actor, _action),
    do: {:reply, {:error, reason}, state}

  defp reschedule_default_sweep(state, index) do
    if is_reference(state.default_timer), do: Process.cancel_timer(state.default_timer)

    generation = state.default_timer_generation + 1

    state = %{
      state
      | default_index: index,
        default_timer: nil,
        default_timer_generation: generation
    }

    legacy = Enum.min(Map.values(index), fn -> nil end)

    shared =
      if state.shared_messages, do: SharedAnswers.next_default(state.store.engine, state.groups)

    case Enum.min(Enum.reject([legacy, shared], &is_nil/1), fn -> nil end) do
      at when is_integer(at) ->
        delay = min(max(at - state.clock.(), 0), @max_timer_delay_ms)
        timer = Process.send_after(self(), {:default_sweep, generation}, delay)
        %{state | default_timer: timer}

      _ ->
        state
    end
  end

  defp schedule_default_retry(state) do
    generation = state.default_timer_generation + 1
    timer = Process.send_after(self(), {:default_sweep, generation}, @default_sweep_retry_ms)
    %{state | default_timer: timer, default_timer_generation: generation}
  end

  defp sweep_shared_reminders(%{shared_messages: false} = state, _now_ms), do: {:ok, state}

  defp sweep_shared_reminders(state, now_ms) do
    {next, notices, changed} =
      AttentionServer.SharedReminders.evaluate_due(state.store.engine, now_ms, state.groups)

    if changed == [] do
      {:ok, state}
    else
      audit = %{
        person: "system",
        actor: "shared_reminders",
        action: "shared_reminder_due",
        shared_reminders: notices,
        shared_reminder_recipients: changed
      }

      with {:ok, next} <- stamp_shared_reminders(state.store, next, notices),
           {:ok, store} <- commit(state.store, next, audit) do
        {:ok, %{state | store: store}}
      else
        {:error, reason, _} -> {:error, reason}
        {:error, _} = error -> error
      end
    end
  end

  # Progress update reminders (docs/progress-seen.md), only with the flag on.
  defp sweep_progress_reminders(%{progress_seen: true} = state, now_ms) do
    {next, changed} = ProgressReminders.sweep(state.store.engine, now_ms)

    if changed == [] do
      {:ok, state}
    else
      audit = %{person: "system", actor: "progress_reminders", action: "progress_reminder_due"}

      with {:ok, next} <-
             AttentionServer.AgentAPI.Advisories.stamp_decisions(state.store, next, changed),
           {:ok, store} <- commit(state.store, next, audit) do
        {:ok, %{state | store: store}}
      else
        {:error, reason, _} -> {:error, reason}
        {:error, _} = error -> error
      end
    end
  end

  defp sweep_progress_reminders(state, _now_ms), do: {:ok, state}

  defp bounce_sweep_failed(state, reason) do
    Diagnostics.failure(:bounce_schedule, :decision_commit, reason, :unavailable)
    {:noreply, schedule_bounce_retry(state)}
  end

  defp stamp_shared_reminders(store, engine, notices) do
    Enum.reduce_while(notices, {:ok, engine}, fn {id, advisory}, {:ok, current} ->
      record = current.shared_messages[id]

      case AttentionServer.AgentChangeLog.head(store, {record.sender_person, record.sender_key}) do
        {:ok, rev} ->
          record = put_in(record[:shared_advisories][advisory]["decided_at_rev"], rev)
          {:cont, {:ok, Engine.put_row(current, :shared_messages, id, record)}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp sweep_individual_bounces(state, now_ms) do
    old_engine = state.store.engine
    {next_engine, changed_keys} = BounceDecision.evaluate_due_with_changes(old_engine, now_ms)

    if changed_keys == [] do
      {:noreply, reschedule_bounce_sweep(state)}
    else
      case persist_bounce_decision(state, old_engine, next_engine, changed_keys, "bounce_due") do
        {:ok, next_state} ->
          people =
            for {person, _, _} = key <- changed_keys,
                BounceDecision.inbox_open?(old_engine.messages[key]),
                not BounceDecision.inbox_open?(next_engine.messages[key]),
                uniq: true,
                do: person

          {:noreply, Enum.reduce(people, next_state, &pending_set_changed(&2, &1))}

        {:error, reason} ->
          Diagnostics.failure(:bounce_schedule, :decision_commit, reason, :unavailable)
          {:noreply, schedule_bounce_retry(state)}
      end
    end
  end

  defp reschedule_bounce_sweep(state) do
    if is_reference(state.bounce_deadline_timer),
      do: Process.cancel_timer(state.bounce_deadline_timer)

    generation = state.bounce_deadline_generation + 1

    state = %{
      state
      | bounce_deadline_timer: nil,
        bounce_deadline_generation: generation
    }

    engine = state.store.engine
    legacy = BounceDecision.next_deadline(engine)

    shared =
      if state.shared_messages,
        do: AttentionServer.SharedReminders.next_deadline(engine, state.groups)

    progress =
      if Map.get(state, :progress_seen) == true, do: ProgressReminders.next_deadline(engine)

    case Enum.min(Enum.reject([legacy, shared, progress], &is_nil/1), fn -> nil end) do
      due_at when is_integer(due_at) ->
        delay = min(max(due_at - state.clock.(), 0), @max_timer_delay_ms)
        timer = Process.send_after(self(), {:bounce_due, generation}, delay)
        %{state | bounce_deadline_timer: timer}

      _ ->
        state
    end
  end

  defp schedule_bounce_retry(state) do
    if is_reference(state.bounce_deadline_timer),
      do: Process.cancel_timer(state.bounce_deadline_timer)

    generation = state.bounce_deadline_generation + 1
    timer = Process.send_after(self(), {:bounce_due, generation}, @default_sweep_retry_ms)

    %{state | bounce_deadline_timer: timer, bounce_deadline_generation: generation}
  end

  defp put_push_revision(_store, nil), do: {:ok, nil}

  defp put_push_revision(_store, %{locator: nil, stream: stream} = claim)
       when stream in [:shared, :badge],
       do: {:ok, claim}

  defp put_push_revision(store, %{person: person, locator: locator} = claim)
       when is_map(locator) do
    # Relay serializes the claim with the writes that queued it. The committed
    # person head covers every coalesced change, including entry and count rows
    # that can follow the item row in the same write.
    case ChangeLog.head(store, person) do
      {:ok, rev} when rev > 0 -> {:ok, put_in(claim.locator["rev"], rev)}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp put_push_revision(_store, _claim), do: {:error, :storage_unavailable}

  defp commit_hosted_group(state, {:ok, next, result}, action) do
    case commit_hosted_organization(state, {:ok, next}, action) do
      {:reply, :ok, updated} -> {:reply, {:ok, result}, updated}
      error -> error
    end
  end

  defp commit_hosted_group(state, {:error, reason}, _action),
    do: {:reply, {:error, reason}, state}

  defp commit_hosted_organization(state, {:ok, next}, action) do
    audit = %{person: "system", actor: "hosted_component", action: action}

    case commit(state.store, next, audit) do
      {:ok, store} -> {:reply, :ok, %{state | store: store}}
      _ -> {:reply, {:error, :storage_unavailable}, state}
    end
  end

  defp commit_hosted_organization(state, {:error, reason}, _action),
    do: {:reply, {:error, reason}, state}

  defp local_passkey_operation(state, operation, {person, request})
       when operation in [:unclaimed, :claim_options, :claim_finish] do
    with {:ok, principal} <-
           LocalPasskeys.unclaimed_owner(state.store.db, state.store.engine, person) do
      case operation do
        :unclaimed ->
          {:ok, true}

        :claim_options ->
          LocalPasskeys.registration_options(
            state.store.db,
            state.dashboard_origin,
            nil,
            person,
            state.clock.()
          )

        :claim_finish ->
          LocalPasskeys.claim(state.store.db, principal, request, state.clock.())
      end
    end
  end

  defp local_passkey_operation(state, :assertion_options, request) do
    transaction = Map.get(request, "transaction")

    if is_nil(transaction) or state.native_passkeys do
      LocalPasskeys.assertion_options(
        state.store.db,
        state.dashboard_origin,
        transaction,
        state.clock.()
      )
    else
      {:error, :invalid_passkey}
    end
  end

  defp local_passkey_operation(state, :assertion_finish, request),
    do:
      LocalPasskeys.authenticate(
        state.store.db,
        state.store.engine,
        request,
        state.clock.(),
        state.native_passkeys
      )

  defp local_passkey_operation(state, operation, {cookie, request})
       when operation in [:registration_options, :registration_finish] and is_binary(cookie) do
    hash = BrowserAuth.hash(cookie)
    now = state.clock.()

    with {:ok, %{person: person, key: key, revision: revision} = principal} <-
           BrowserAuth.session(state.store.db, hash, now),
         {:ok, ^revision} <- Engine.owner_revision(state.store.engine, person, key),
         :ok <- BrowserAuth.note_authenticated(state.store.db, hash, now) do
      case operation do
        :registration_options ->
          LocalPasskeys.registration_options(
            state.store.db,
            state.dashboard_origin,
            hash,
            person,
            state.clock.()
          )

        :registration_finish ->
          LocalPasskeys.register(state.store.db, hash, principal, request, state.clock.())
      end
    else
      _ -> {:error, :invalid_passkey}
    end
  end

  defp local_passkey_operation(_state, _operation, _request), do: {:error, :invalid_passkey}

  defp company_observation_candidates(
         %{
           deployment_mode: :self_hosted,
           company_recovery_owner_person: owner,
           store: %{db: db, auth_schema: %{}, engine: engine}
         },
         issuers
       )
       when is_binary(owner) and not is_nil(db) do
    with true <- AttentionServer.CompanySetup.enabled?(db),
         {:ok, settings} <- AttentionServer.CompanySetup.read(db),
         true <- AttentionServer.CompanyMembers.configured?(settings),
         true <- settings["issuer"] in issuers,
         %MapSet{} = members <- Map.get(engine.local_organizations, :default),
         {:ok, [[1]]} <-
           AttentionServer.Store.RecordTable.select(
             db,
             "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'harklight_company_bindings'"
           ),
         {:ok, rows} <-
           AttentionServer.Store.RecordTable.select(
             db,
             "SELECT issuer, subject, person_id FROM harklight_company_bindings WHERE issuer = ?",
             [settings["issuer"]]
           ) do
      identities =
        for [issuer, subject, person] <- rows,
            person != owner and MapSet.member?(members, person) and
              Map.has_key?(engine.owners, person),
            do: %{issuer: issuer, subject: subject, person_id: person}

      {:ok, settings, identities}
    else
      false -> :unavailable
      nil -> :unavailable
      {:ok, []} -> :unavailable
      error -> error
    end
  end

  defp company_observation_candidates(_, _), do: :unavailable

  defp company_member_operation(state, :begin, {context, browser, session}) do
    result = with {:ok, context} <- company_member_context(state, context, session),
      do: AttentionServer.CompanyMembers.begin(state.store.db, context, browser)
    {:reply, result, state}
  end

  defp company_member_operation(state, :flow, {reference, browser, session}) do
    result = with {:ok, flow} <- AttentionServer.CompanyMembers.flow(state.store.db, reference, browser) do
      with :ok <- company_member_current_connection(state, flow),
           :ok <- company_link_session(state, flow, session) do
        {:ok, flow}
      else
        {:error, reason} -> {:error, reason, flow["purpose"]}
      end
    end
    {:reply, result, state}
  end

  defp company_member_operation(state, :finish, {reference, browser, session, identity}) do
    with {:ok, flow} <- AttentionServer.CompanyMembers.flow(state.store.db, reference, browser),
         :ok <- company_member_current_connection(state, flow) do
      company_member_finish(state, flow, session, identity)
    else
      error -> {:reply, error, state}
    end
  end

  defp company_member_current_connection(state, flow) do
    with {:ok, settings} <- AttentionServer.CompanySetup.read(state.store.db),
         true <- AttentionServer.CompanyMembers.configured?(settings),
         true <- AttentionServer.CompanySetup.observation_revision(settings) ==
           AttentionServer.CompanySetup.observation_revision(flow["settings"]) do
      :ok
    else
      _ -> {:error, :invalid_sign_in}
    end
  end

  defp company_link_session(state, %{"purpose" => "link"} = flow, session) when is_binary(session) do
    with true <- Base.encode16(BrowserAuth.hash(session)) == flow["session_hash"],
         {:ok, person} <- session_owner(BrowserAuth.hash(session), state),
         true <- person == flow["person_id"], do: :ok, else: (_ -> {:error, :invalid_sign_in})
  end
  defp company_link_session(_, %{"purpose" => "link"}, _), do: {:error, :invalid_sign_in}
  defp company_link_session(_, _, _), do: :ok

  defp company_member_context(state, %{"purpose" => "join", "token" => token} = context, _session) do
    with {:ok, invitation} <- People.invitation(state.store.db, :token, token),
      do: {:ok, Map.put(context, "person_id", invitation.person_id)}
  end

  defp company_member_context(state, %{"purpose" => "link"} = context, session) when is_binary(session) do
    with {:ok, person} <- session_owner(BrowserAuth.hash(session), state) do
      {:ok, context |> Map.put("person_id", person) |> Map.put("session_hash", Base.encode16(BrowserAuth.hash(session)))}
    end
  end

  defp company_member_context(state, %{"purpose" => "sign_in"} = context, _session) do
    case context["transaction"] do
      nil -> {:ok, context}
      transaction ->
        if NativeSignIn.pending_transaction?(state.store.db, transaction, state.clock.()),
          do: {:ok, context}, else: {:error, :invalid_sign_in}
    end
  end
  defp company_member_context(_, _, _), do: {:error, :invalid_sign_in}

  defp company_member_finish(state, %{"purpose" => "join"} = flow, _session, identity) do
    # The commit worker copies what this function refers to, so not `state`.
    clock = state.clock

    join_invitation(state, flow["token"], "company", fn db, principal ->
      with :ok <- AttentionServer.CompanyMembers.bind(db, identity, principal.person, clock.()),
        do: AttentionServer.CompanyMembers.spend(db, flow["state"])
    end)
  end

  defp company_member_finish(state, %{"purpose" => "link"} = flow, session, identity) when is_binary(session) do
    result = with true <- Base.encode16(BrowserAuth.hash(session)) == flow["session_hash"],
         {:ok, person} <- session_owner(BrowserAuth.hash(session), state),
         true <- person == flow["person_id"] do
      AttentionServer.Store.RecordTable.transaction(state.store.db, fn ->
        with :ok <- AttentionServer.CompanyMembers.bind(state.store.db, identity, person, state.clock.()),
             :ok <- AttentionServer.CompanyMembers.spend(state.store.db, flow["state"]),
          do: {:ok, %{linked: true, method: "company"}}
      end)
    else
      _ -> {:error, :invalid_sign_in}
    end
    {:reply, result, state}
  end

  defp company_member_finish(state, %{"purpose" => "sign_in"} = flow, _session, identity) do
    with {:ok, person} <- AttentionServer.CompanyMembers.person(state.store.db, identity),
         :ok <- AttentionServer.CompanyObservations.proved(state.store.db, identity, person, state.clock.()),
         {:ok, locks} <- People.locks(state.store.db, person) do
      cleared = if Enum.any?(locks, &(&1.source == "company")),
        do: people_operation(state, :unlock, {person, "company", person}),
        else: {:reply, :ok, state}
      case cleared do
        {:reply, :ok, state} -> company_member_session(state, flow, person)
        {:reply, error, state} -> {:reply, error, state}
      end
    else
      error -> {:reply, error, state}
    end
  end
  defp company_member_finish(state, _, _, _), do: {:reply, {:error, :invalid_sign_in}, state}

  defp company_member_session(state, flow, person) do
    result = with %{key: key} <- Map.get(state.store.engine.owners, person),
         {:ok, revision} <- Engine.owner_revision(state.store.engine, person, key) do
      AttentionServer.Store.RecordTable.transaction(state.store.db, fn ->
        grant = case flow["transaction"] do
          nil ->
            cookie = BrowserAuth.new_secret()
            with :ok <- BrowserAuth.add_session(state.store.db, BrowserAuth.hash(cookie), person, key, revision, "self_hosted", state.clock.()),
              do: {:ok, %{cookie: cookie, method: "company"}}
          transaction ->
            with {:ok, reference} <- NativeSignIn.authorize_local_company(state.store.db, transaction, person, state.clock.()),
              do: {:ok, %{transaction: reference, method: "company"}}
        end
        with {:ok, result} <- grant,
             :ok <- AttentionServer.CompanyMembers.spend(state.store.db, flow["state"]),
          do: {:ok, result}
      end)
    else
      _ -> {:error, :forbidden}
    end
    {:reply, result, state}
  end

  defp people_operation(state, :join_options, token) do
    result =
      with {:ok, invitation} <- People.invitation(state.store.db, :token, token) do
        LocalPasskeys.registration_options(
          state.store.db,
          state.dashboard_origin,
          nil,
          invitation.person_id,
          state.clock.()
        )
      end

    {:reply, result, state}
  end

  defp people_operation(state, :join_finish, {token, request}) do
    case LocalPasskeys.verify_registration(state.store.db, nil, request, state.clock.()) do
      {:ok, credential} ->
        join_invitation(state, token, "passkey", &LocalPasskeys.save_registration(&1, credential, &2))

      error ->
        {:reply, error, state}
    end
  end

  defp people_operation(state, :lock, {person, source, by}) do
    db = state.store.db
    # The commit worker copies what `write` refers to, so not `state`.
    clock = state.clock

    with true <- Map.has_key?(state.store.engine.persons, person) || {:error, :not_found},
         {:ok, locks} <- People.locks(db, person),
         {:ok, sessions} <- BrowserAuth.person_sessions(db, person),
         next = Engine.set_delivery_state(state.store.engine, person, "STOPPED"),
         write = &People.lock(&1, person, source, by, sessions, clock.()),
         row =
           unless(Enum.any?(locks, &(&1.source == source)),
             do: activity(state, people_event("person_locked_out", by, person))
           ),
         {:ok, state} <- change_lock(state, next, person, by, "person_lock", write, row) do
      {:reply, :ok, Enum.reduce(sessions, state, &close_browser_session(&2, &1))}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp people_operation(state, :unlock, {person, source, by}) do
    with {:ok, locks} <- People.locks(state.store.db, person) do
      next =
        if Enum.map(locks, & &1.source) == [source],
          do: Engine.set_delivery_state(state.store.engine, person, "RESTORED"),
          else: state.store.engine

      row =
        if Enum.any?(locks, &(&1.source == source)),
          do: activity(state, people_event("person_let_back_in", by, person))

      write = &People.unlock(&1, person, source)

      case change_lock(state, next, person, by, "person_unlock", write, row) do
        {:ok, state} -> {:reply, :ok, state}
        error -> {:reply, error, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  # Only a person who is locked out, whichever source holds the lock.
  defp people_operation(state, :delete, {person, by}) do
    with true <- Map.has_key?(state.store.engine.persons, person) || {:error, :not_found},
         true <- Engine.locked_out?(state.store.engine, person) || {:error, :not_locked},
         row = activity(state, people_event("person_deleted", by, person)),
         {:ok, next} <- delete_person(state, person, by, "person_delete", row) do
      # The account is gone even when a file could not be unlinked, which is logged.
      _ = hosted_person_cleanup(next.store, person, :deleted)
      {:reply, :ok, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp people_operation(state, operation, payload),
    do: {:reply, people_result(state, operation, payload), state}

  # The lock's row and the account state it decides change in one transaction.
  # When another source still holds a lock, only the row changes.
  defp change_lock(state, next, person, by, action, write, row) do
    if next == state.store.engine do
      result =
        AttentionServer.Store.RecordTable.transaction(state.store.db, fn ->
          with :ok <- write.(state.store.db),
               :ok <- ActivityLog.insert(state.store.db, row),
               do: {:ok, :saved}
        end)

      with {:ok, :saved} <- result, do: {:ok, state}
    else
      audit = %{person: person, actor: by || action, action: action, person_rows: write, activity: row}

      case commit(state.store, next, audit) do
        {:ok, store} -> {:ok, %{state | store: store}}
        {:error, _, _} -> {:error, :storage_unavailable}
      end
    end
  end

  defp people_result(%{store: %{db: db}}, :locks, person), do: People.locks(db, person)

  defp people_result(%{store: %{db: db}}, :administrator?, {configured, person}),
    do: {:ok, People.administrator?(db, configured, person)}

  defp people_result(%{store: %{db: db}}, :name, person), do: {:ok, People.name(db, person)}

  defp people_result(%{store: %{db: db, engine: engine}}, :list, configured),
    do: People.list(db, engine, configured)

  defp people_result(%{store: %{db: db, engine: engine}} = state, :set_name, {actor, person, name}) do
    people_write(state, fn ->
      with :ok <- People.set_name(db, engine, person, name),
           do: {:ok, :ok, people_event("person_renamed", actor, person)}
    end)
  end

  defp people_result(
         %{store: %{db: db, engine: engine}} = state,
         :set_administrator,
         {actor, person, administrator?}
       ) do
    kind = if administrator?, do: "administrator_added", else: "administrator_removed"

    people_write(state, fn ->
      with :ok <- People.set_administrator(db, engine, person, administrator?),
           do: {:ok, :ok, people_event(kind, actor, person)}
    end)
  end

  defp people_result(%{store: %{db: db}} = state, :invite, {actor, name}) do
    people_write(state, fn ->
      with {:ok, invitation} <-
             People.invite(
               db,
               Ecto.UUID.generate(),
               Ecto.UUID.generate(),
               name,
               actor,
               state.clock.()
             ) do
        event = people_event("person_invited", actor, invitation.person_id)
        {:ok, {:ok, invitation}, Map.put(event, :target_name, invitation.name)}
      end
    end)
  end

  defp people_result(%{store: %{db: db}}, :invitation, {field, value}),
    do: People.invitation(db, field, value)

  defp people_result(%{store: %{db: db}} = state, :cancel_invitation, {actor, id}) do
    people_write(state, fn ->
      with {:ok, invitation} <- People.invitation(db, :id, id),
           :ok <- People.cancel(db, id) do
        event = people_event("invitation_cancelled", actor, invitation.person_id)
        {:ok, :ok, Map.put(event, :target_name, invitation.name)}
      end
    end)
  end

  defp people_write(%{store: %{db: db}} = state, write) do
    result =
      AttentionServer.Store.RecordTable.transaction(db, fn ->
        with {:ok, reply, event} <- write.(),
             :ok <- ActivityLog.insert(db, activity(state, event)),
             do: {:ok, reply}
      end)

    case result do
      {:ok, reply} -> reply
      error -> error
    end
  end

  defp people_event(kind, actor, person),
    do: %{kind: kind, actor_person_id: actor, target_person_id: person}

  # Creates the invited person in the running Server. The owner key is held by
  # the Server, as for a hosted account: this person signs in without one.
  # `save_sign_in` stores how they proved who they are, in the same commit.
  defp join_invitation(state, token, method, save_sign_in) do
    db = state.store.db
    now = state.clock.()
    key = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    cookie = BrowserAuth.new_secret()

    with {:ok, %{person_id: person} = invitation} <- People.invitation(db, :token, token),
         {:ok, next} <- Engine.operator_bootstrap(state.store.engine, person, key),
         {:ok, revision} <- Engine.owner_revision(next, person, key),
         {:ok, next} <- Engine.set_local_organization_member(next, person, true) do
      sign_in = fn db ->
        with :ok <- save_sign_in.(db, %{person: person, key: key, revision: revision}) do
          BrowserAuth.add_session(
            db,
            BrowserAuth.hash(cookie),
            person,
            key,
            revision,
            "self_hosted",
            now
          )
        end
      end

      case commit(state.store, next, %{
             person: person,
             actor: "invitation",
             action: "invitation_join",
             activity:
               activity(state, %{
                 kind: "person_joined",
                 actor_person_id: person,
                 actor_name: invitation.name,
                 method: method
               }),
             person_rows: &People.join(&1, invitation, now, sign_in)
           }) do
        {:ok, store} ->
          next_state = ensure_priority_view_if_missing(%{state | store: store}, person)
          {:reply, {:ok, %{cookie: cookie, method: method}}, next_state}

        {:error, _, _} ->
          {:reply, {:error, :storage_unavailable}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp consume_browser_fragment(state, token, session_hash) do
    with {:ok, hash} <- AttentionServer.BrowserSignIn.token_hash(token),
         {:ok, next, principal} <- AttentionServer.BrowserSignIn.consume(state.store.engine, hash),
         {:ok, audit} <- browser_fragment_audit(state, principal, session_hash) do
      case commit(state.store, next, audit) do
        {:ok, committed} ->
          principal = with_hosted_label(principal, :display_name, next)

          principal =
            if Map.has_key?(audit, :browser_session),
              do: Map.put(principal, :persistent, true),
              else: principal

          {:reply, {:ok, principal}, %{state | store: committed}}

        _ ->
          {:reply, {:error, :storage_unavailable}, state}
      end
    else
      _ -> {:reply, {:error, :invalid_sign_in}, state}
    end
  end

  defp session_owner(hash, %{store: %{auth_schema: %{}, db: db, engine: engine}} = state) do
    with {:ok, %{person: person, key: key, revision: revision}} <-
           BrowserAuth.session(db, hash, state.clock.()),
         {:ok, ^revision} <- Engine.owner_revision(engine, person, key) do
      {:ok, person}
    else
      {:ok, _} -> {:error, :invalid_session}
      {:error, reason} when reason in [:invalid_session, :forbidden] -> {:error, :invalid_session}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp session_owner(_hash, _state), do: {:error, :invalid_session}

  defp signed_in_accounts(newest, named, capability, state) do
    with {:ok, sessions} <- live_named_sessions(named, state),
         {:ok, person} <- newest_person(newest, state),
         old = Map.get(sessions, person),
         {:ok, state} <- replace_browser_session(state, old, newest),
         sessions = if(person, do: Map.put(sessions, person, newest), else: sessions),
         {:ok, accounts} <- browser_account_rows(sessions, capability, state) do
      copy = if person && List.keyfind(named, person, 0) != {person, newest}, do: person
      {{:ok, %{accounts: accounts, copy: copy}}, state}
    else
      _ -> {{:error, :storage_unavailable}, state}
    end
  end

  # A per-person cookie counts only when its session really is that person's.
  defp live_named_sessions(named, state) do
    Enum.reduce_while(named, {:ok, %{}}, fn {person, hash}, {:ok, sessions} ->
      case session_owner(hash, state) do
        {:ok, ^person} -> {:cont, {:ok, Map.put(sessions, person, hash)}}
        {:error, :storage_unavailable} = error -> {:halt, error}
        _ -> {:cont, {:ok, sessions}}
      end
    end)
  end

  defp newest_person(nil, _state), do: {:ok, nil}

  defp newest_person(hash, state) do
    case session_owner(hash, state) do
      {:error, :invalid_session} -> {:ok, nil}
      result -> result
    end
  end

  defp replace_browser_session(state, old, newest) when old in [nil, newest], do: {:ok, state}

  defp replace_browser_session(state, old, newest) do
    with :ok <- BrowserAuth.replace_session(state.store.db, old, newest),
         do: {:ok, close_browser_session(state, old)}
  end

  # Oldest sign-in first; sessions older than the recorded time come before.
  defp browser_account_rows(sessions, capability, state) do
    with {:ok, rows} <-
           Enum.reduce_while(sessions, {:ok, []}, fn {person, hash}, {:ok, rows} ->
             case BrowserAuth.session_details(state.store.db, hash) do
               {:ok, details} when is_map(details) ->
                 {:cont, {:ok, [{details.created_at || 0, person, details.signed_in_as} | rows]}}

               _ ->
                 {:halt, {:error, :storage_unavailable}}
             end
           end) do
      {:ok,
       for {_at, person, signed_in_as} <- Enum.sort(rows) do
         %{
           "person_id" => person,
           "signed_in_as" => signed_in_as,
           "display_name" => nil,
           "waiting" => AttentionServer.ClientAPI.Reads.unseen(state, person, capability)
         }
         |> with_hosted_label("display_name", state.store.engine, person)
       end}
    end
  end

  defp close_browser_session(state, hash) do
    AttentionServer.ChangeLog.notify_closing([{{:browser_session, hash}, :revoked}])
    key = {:browser, hash}
    next = end_focus(state, key)
    %{next | held_shows: Map.delete(next.held_shows, key)}
  end

  defp prune_browser_sessions(%{store: %{auth_schema: %{}, db: db}} = state) do
    case BrowserAuth.expired_sessions(db, state.clock.()) do
      {:ok, rows} ->
        Enum.reduce(rows, state, fn [hash], state ->
          case BrowserAuth.remove_session(db, hash) do
            :ok -> close_browser_session(state, hash)
            {:error, reason} ->
              Diagnostics.failure(:server_storage, :periodic_cleanup, reason, :retry)
              state
          end
        end)

      {:error, reason} ->
        Diagnostics.failure(:server_storage, :periodic_cleanup, reason, :retry)
        state
    end
  end

  defp prune_browser_sessions(state), do: state

  defp browser_fragment_audit(state, principal, hash) do
    audit = %{
      person: principal.person_id,
      actor: principal.owner_key,
      action: "browser_sign_in_consume"
    }

    case {state.store.auth_schema, state.deployment_mode, hash} do
      {nil, _, _} ->
        {:ok, audit}

      {%{}, :saas, hash} when is_binary(hash) and byte_size(hash) == 32 ->
        {:ok, Map.put(audit, :browser_session, {hash, principal.owner_revision, "hosted", state.clock.()})}

      _ ->
        {:error, :invalid_sign_in}
    end
  end

  # The row for `AttentionServer.ActivityLog`, or nil on a deployment that keeps
  # no record. A change puts it in its commit audit as `activity:`. `engine` is
  # the state to read names from, when the change's own result holds them.
  defp activity(state, event, engine \\ nil) do
    if ActivityLog.enabled?(state.deployment_mode) do
      event =
        event
        |> Map.put_new(:address, state.request_address)
        |> Map.put_new_lazy(:actor_name, fn ->
          activity_person_name(state.store.db, event[:actor_person_id])
        end)
        |> Map.put_new_lazy(:target_name, fn ->
          activity_person_name(state.store.db, event[:target_person_id])
        end)

      ActivityLog.resolve(engine || state.store.engine, event, state.clock.())
    end
  end

  defp activity_person_name(db, person) when not is_nil(db) and is_binary(person),
    do: People.name(db, person)

  defp activity_person_name(_db, _person), do: nil

  defp settings_event(person, detail),
    do: %{kind: "settings_changed", actor_person_id: person, detail: detail}

  defp agent_connect_event(old, next, :approve, %{"person_id" => person}) do
    case Map.keys(next.devices) -- Map.keys(old.devices) do
      [device] -> %{kind: "device_approved", actor_person_id: person, device_id: device}
      _ -> %{kind: "device_approved", actor_person_id: person}
    end
  end

  defp agent_connect_event(old, _next, :decline, %{"person_id" => person} = request) do
    label =
      Enum.find_value(old.pending_enrollments, fn {_code, item} ->
        get_in(item, [:agent_connect, "browser_ref"]) == request["browser_attempt_ref"] &&
          item.label
      end)

    %{kind: "device_declined", actor_person_id: person, target_device_name: label}
  end

  defp agent_connect_event(_old, _next, _operation, _request), do: nil

  # A sign-in handler knows what was presented, not always who presented it.
  # Look the person up from it. None of these hints is stored.
  defp identify(%{store: %Store{db: db}} = state, event) when not is_nil(db) do
    person =
      event[:actor_person_id] ||
        with true <- ActivityLog.enabled?(state.deployment_mode),
             {sql, value} <- hint(event),
             {:ok, [[person]]} <- AttentionServer.Store.RecordTable.select(db, sql, [value]) do
          person
        else
          _ -> nil
        end

    Map.put(event, :actor_person_id, person)
  end

  defp identify(_state, event), do: event

  defp hint(%{owner_code: code}) when is_binary(code) do
    {"SELECT person_id FROM harklight_owner_codes WHERE code_hash = ?",
     DeviceProof.digest(code |> String.trim() |> String.upcase())}
  end

  defp hint(%{passkey_id: id}) when is_binary(id) do
    with {:ok, id} <- Base.url_decode64(id, padding: false),
         do: {"SELECT person_id FROM harklight_passkeys WHERE credential_id = ?", {:blob, id}}
  end

  defp hint(%{native_transaction: ref}) when is_binary(ref),
    do: {"SELECT person_id FROM harklight_native_transactions WHERE transaction_id = ?", ref}

  defp hint(_), do: nil

  defp commit(store, next, audit) do
    result = Store.commit(store, next, audit)

    if match?({:ok, _}, result) and store.engine.messages != next.messages do
      send(self(), :refresh_default_sweep_index)
    end

    if match?({:ok, _}, result) and
         (BounceDecision.next_deadline(store.engine) != BounceDecision.next_deadline(next) or
            ProgressReminders.next_deadline(store.engine) != ProgressReminders.next_deadline(next)) do
      send(self(), :refresh_bounce_sweep)
    end

    result
  end

  defp origin_feed_targets(
         old_engine,
         next_engine,
         key,
         %{"type" => "forward", "message" => %{"sender_id" => sender, "supersedes" => ids}} =
           request
       )
       when is_list(ids) do
    case origin_feed_target(next_engine, key, request) do
      {person, _origin} = own ->
        target_origins =
          Enum.flat_map(ids, fn id ->
            if is_binary(id) do
              case Map.get(old_engine.messages, {person, sender, id}) do
                %{origin: origin, terminal: nil} -> [{person, origin}]
                _ -> []
              end
            else
              []
            end
          end)

        Enum.uniq([own | target_origins])

      nil ->
        []
    end
  end

  defp origin_feed_targets(_old_engine, next_engine, key, request) do
    case origin_feed_target(next_engine, key, request) do
      nil -> []
      target -> [target]
    end
  end

  defp origin_feed_target(engine, key, request) do
    case Engine.authorized_person(engine, key) do
      {:ok, person} ->
        case Map.get(request, "type") do
          "forward" ->
            {person, key}

          "answer_no_comment" ->
            request_id = Map.get(request, "request_id")

            matches =
              for {{^person, _sender, ^request_id} = message_key, record} <- engine.messages,
                  do: {message_key, record}

            case matches do
              [{{^person, _sender, ^request_id}, %{origin: origin}}] -> {person, origin}
              _ -> nil
            end

          _ ->
            origin_feed_target_for_person(engine, person, request)
        end

      _ ->
        nil
    end
  end

  defp origin_feed_target_for_person(engine, person, request) do
    sender = Map.get(request, "sender_id")
    message_id = Map.get(request, "message_id")

    case Map.get(engine.messages, {person, sender, message_id}) do
      %{origin: origin} -> {person, origin}
      _ -> nil
    end
  end

  defp record_origin_feed_change(state, old_engine, next_engine, {person, origin}) do
    key = {person, origin}
    old_feed = Map.get(old_engine.origin_feeds, key, %{high: 0, entries: %{}})
    next_feed = Map.get(next_engine.origin_feeds, key, %{high: 0, entries: %{}})

    if next_feed.high > old_feed.high do
      new_ids =
        (old_feed.high + 1)..next_feed.high
        |> Enum.flat_map(fn seq ->
          next_feed.entries
          |> Map.fetch!(seq)
          |> Map.get("files", [])
          |> Enum.map(&Map.get(&1, "upload_id"))
          |> Enum.reject(&is_nil/1)
        end)
        |> MapSet.new()

      upload_index = add_upload_references(state.upload_index, person, new_ids)

      %{state | upload_index: upload_index}
    else
      state
    end
  end

  defp record_origin_feed_change(state, _old_engine, _next_engine, _target), do: state

  defp record_answer_upload_references(state, person, raw) when is_binary(raw) do
    case JSON.decode_line(raw) do
      {:ok, frame} -> record_answer_upload_references(state, person, frame)
      _ -> state
    end
  end

  defp record_answer_upload_references(state, person, %{"sender_id" => sender, "message_id" => id}) do
    case Map.get(state.store.engine.messages, {person, sender, id}) do
      %{terminal: %{"files" => files}} ->
        ids = for %{"tier" => "upload", "upload_id" => upload} <- files, into: MapSet.new(), do: upload
        %{state | upload_index: add_upload_references(state.upload_index, person, ids)}

      _ -> state
    end
  end

  defp record_answer_upload_references(state, _person, _request), do: state

  defp add_upload_references(index, person, ids) do
    if MapSet.size(ids) == 0 do
      index
    else
      references_by_person =
        Map.update(index.references_by_person, person, ids, &MapSet.union(&1, ids))

      %{
        index
        | references_by_person: references_by_person,
          unsubmitted_agent_upload_ids: MapSet.difference(index.unsubmitted_agent_upload_ids, ids)
      }
    end
  end

  defp audit(engine, key, action),
    do: %{person: person_of(engine, key), actor: key, action: action}

  defp person_of(engine, key) do
    case get_in(engine.devices, [key, :person]) || get_in(engine.agents, [key, :person]) do
      nil ->
        case BrowserRecipient.person(key) do
          {:ok, person} -> if(Map.has_key?(engine.persons, person), do: person, else: nil)
          _ -> nil
        end

      person ->
        person
    end
  end

  if Mix.env() == :test do
    defp request_action(raw) do
      case JSON.decode_line(raw) do
        {:ok, %{"type" => type}}
        when type in [
               "forward",
               "answer",
               "lifecycle",
               "message_open",
               "subscribe_remote",
               "source_bind",
               "source_result",
               "push_register",
               "push_remove"
             ] ->
          type

        _ ->
          "relay_request"
      end
    end

    defp error_line(%{} = frame, reason, field) do
      base("error", frame)
      |> Map.put("reason", reason)
      |> then(fn result -> if field, do: Map.put(result, "field", field), else: result end)
      |> line()
    end

    defp error_line(%{} = frame, reason), do: error_line(frame, reason, nil)

    defp error_line(raw, reason) when is_binary(raw) do
      case JSON.decode_line(raw) do
        {:ok, %{} = frame} -> error_line(frame, reason)
        _ -> error_line(%{}, reason)
      end
    end

    defp base(type, frame) do
      result = %{"v" => 1, "type" => type}
      if is_binary(Map.get(frame, "ref")), do: Map.put(result, "ref", frame["ref"]), else: result
    end

    defp line(frame), do: JSON.encode_line(frame)
  end

  @doc false
  def agent_focus(state, person, key) do
    case focus_device_person(state.store.engine, key) do
      {:ok, ^person} -> {:ok, focus_list(state, person)}
      _ -> {:error, :forbidden}
    end
  end

  defp focus_device_person(engine, key) do
    case Map.get(engine.devices, key) do
      %{person: person, revoked: false} -> {:ok, person}
      _ -> {:error, :forbidden}
    end
  end

  defp focus_list(state, person),
    do: Enum.map(focus_entries(state, person), fn {_key, client} -> client end)

  defp focus_entries(state, person) do
    client_keys =
      state.focus_clients_by_person
      |> Map.get(person, MapSet.new())
      |> MapSet.to_list()

    state.focus_clients
    |> Map.take(client_keys)
    |> Enum.flat_map(fn {key, focus} ->
      with true <- focus.connected,
           {id, label, kind} <- focus_client_identity(state.store.engine, person, key, focus) do
        client =
          %{
            "client_id" => id,
            "device_name" => label,
            "screen" => focus.screen,
            "reported_at" => focus.reported_at,
            "in_front" => focus.screen in ["inbox", "fyi", "message", "chat", "settings"],
            "connected" => true
          }
          |> maybe_focus_field(focus, :sender_id, "sender_id")
          |> maybe_focus_field(focus, :message_id, "message_id")
          |> maybe_focus_field(focus, :visible_event_id, "visible_event_id")

        client = if kind == :browser, do: Map.put(client, "kind", "browser"), else: client
        [{key, client}]
      else
        _ -> []
      end
    end)
    |> Enum.sort_by(fn {_key, client} -> {-client["reported_at"], client["client_id"]} end)
  end

  defp focus_client_identity(engine, person, {:browser, session_id}, %{
         browser: %{owner: owner, revision: revision, name: label},
         person: person
       }) do
    if Engine.owner_revision(engine, person, owner) == {:ok, revision} do
      {AttentionServer.ClientAPI.Focus.device_id({:browser, session_id}), label, :browser}
    end
  end

  defp focus_client_identity(engine, person, key, _focus) do
    case Map.get(engine.devices, key) do
      %{person: ^person, revoked: false} = device ->
        label = Map.get(device, :label)

        label =
          if is_binary(label) and label != "",
            do: label,
            else: "Device " <> String.slice(key, 0, 8)

        {key, label, :device}

      _ ->
        nil
    end
  end

  defp maybe_focus_field(client, focus, source, target) do
    case Map.fetch(focus, source) do
      {:ok, value} -> Map.put(client, target, value)
      :error -> client
    end
  end

  defp notify_focus_change(old_state, new_state, person) do
    if focus_list(old_state, person) == focus_list(new_state, person),
      do: new_state,
      else: notify_focus_streams(new_state, person)
  end

  defp notify_focus_streams(state, person) do
    data = %{"clients" => focus_list(state, person)}

    state.focus_streams_by_person
    |> Map.get(person, MapSet.new())
    |> Enum.each(fn worker ->
      case Map.get(state.focus_streams, worker) do
        nil -> :ok
        _stream -> send(worker, {:focus_change, data})
      end
    end)

    state
  end

  defp end_focus(state, key) do
    existing = Map.get(state.focus_clients, key, %{})
    person = existing[:person]
    AttentionServer.ClientAPI.Focus.cancel_lapse(existing[:client_api_token])
    next = delete_focus_client(state, key)
    if person, do: notify_focus_change(state, next, person), else: next
  end

  defp person_for_device(engine, device_key) do
    case Map.get(engine.devices, device_key) do
      %{person: person} -> person
      _ -> nil
    end
  end

  defp close_focus_streams(state, agent_key) do
    state.focus_streams
    |> Enum.filter(fn {_worker, stream} -> stream.key == agent_key end)
    |> Enum.reduce(state, fn {worker, stream}, current ->
      Process.demonitor(stream.monitor, [:flush])
      send(worker, :focus_forbidden)
      delete_focus_stream(current, worker)
    end)
  end

  defp put_focus_client(state, key, focus) do
    old_person =
      case Map.get(state.focus_clients, key) do
        %{person: person} -> person
        _ -> nil
      end

    new_person = Map.get(focus, :person)

    index =
      state.focus_clients_by_person
      |> remove_person_index(old_person, key)
      |> add_person_index(new_person, key)

    %{
      state
      | focus_clients: Map.put(state.focus_clients, key, focus),
        focus_clients_by_person: index
    }
  end

  defp delete_focus_client(state, key) do
    case Map.pop(state.focus_clients, key) do
      {nil, _clients} ->
        state

      {focus, clients} ->
        index = remove_person_index(state.focus_clients_by_person, Map.get(focus, :person), key)
        %{state | focus_clients: clients, focus_clients_by_person: index}
    end
  end

  defp put_focus_stream(state, worker, stream) do
    old_person =
      case Map.get(state.focus_streams, worker) do
        %{person: person} -> person
        _ -> nil
      end

    index =
      state.focus_streams_by_person
      |> remove_person_index(old_person, worker)
      |> add_person_index(stream.person, worker)

    %{
      state
      | focus_streams: Map.put(state.focus_streams, worker, stream),
        focus_streams_by_person: index
    }
  end

  defp delete_focus_stream(state, worker) do
    case Map.pop(state.focus_streams, worker) do
      {nil, _streams} ->
        state

      {stream, streams} ->
        index = remove_person_index(state.focus_streams_by_person, stream.person, worker)
        %{state | focus_streams: streams, focus_streams_by_person: index}
    end
  end

  defp add_person_index(index, nil, _key), do: index

  defp add_person_index(index, person, key),
    do: Map.update(index, person, MapSet.new([key]), &MapSet.put(&1, key))

  defp remove_person_index(index, nil, _key), do: index

  defp remove_person_index(index, person, key) do
    case Map.get(index, person) do
      nil ->
        index

      keys ->
        remaining = MapSet.delete(keys, key)

        if MapSet.size(remaining) == 0,
          do: Map.delete(index, person),
          else: Map.put(index, person, remaining)
    end
  end

  defp remove_focus_device(state, device_key, person) do
    focus = Map.get(state.focus_clients, device_key)

    person =
      person ||
        case focus do
          %{person: focus_person} -> focus_person
          _ -> person_for_device(state.store.engine, device_key)
        end

    next = state |> delete_focus_client(device_key)
    next = %{next | held_shows: Map.delete(next.held_shows, device_key)}
    next = close_focus_streams(next, device_key)

    if person, do: notify_focus_streams(next, person), else: next
  end

  @doc false
  # Client API v2 focus (contract rulings round 11): today's focus report,
  # carried by PUT /v2/devices/me/focus instead of a session, and kept in
  # memory only, as today. Called only by ClientAPI.Focus inside the relay
  # step. A report applies today's reported_at rule and focus notices, and
  # takes the device's held show; a lapse of its ttl, or signed_out, ends
  # focus as today's disconnect does.
  # Returns {held_show | nil, state}.
  def client_api_focus(state, {:report, key, person, browser, reported, token, accepts_url?}) do
    now = state.clock.()
    existing = Map.get(state.focus_clients, key)
    changed = is_nil(existing) or focus_fields(existing) != reported

    reported_at =
      cond do
        is_nil(existing) -> now
        changed and reported["screen"] in ["inbox", "fyi", "message", "chat", "settings"] -> now
        true -> existing.reported_at
      end

    focus =
      reported
      |> Map.new(fn {name, value} -> {String.to_existing_atom(name), value} end)
      |> Map.merge(%{reported_at: reported_at, person: person, connected: true, browser: browser})
      |> Map.put(:client_api_token, token)

    next = put_focus_client(state, key, focus)
    next = if person, do: notify_focus_change(state, next, person), else: next

    case Map.pop(next.held_shows, key) do
      {nil, _shows} -> {nil, next}
      {%{"target" => "url"}, _shows} when not accepts_url? -> {nil, next}
      {held, shows} -> {held, %{next | held_shows: shows}}
    end
  end

  def client_api_focus(state, {:signed_out, key}), do: {nil, end_focus(state, key)}

  def client_api_focus(state, {:lapse, key, token}) do
    case Map.get(state.focus_clients, key) do
      %{client_api_token: ^token} -> {nil, end_focus(state, key)}
      _ -> {nil, state}
    end
  end

  defp focus_fields(focus) do
    focus
    |> Map.take([:screen, :sender_id, :message_id, :visible_event_id])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  @doc false
  def apply_agent_show(state, key, request, show_id),
    do: handle_view_show(state, key, Map.put(request, :show_id, show_id))

  defp handle_view_show(state, key, request) do
    case focus_device_person(state.store.engine, key) do
      {:ok, person} -> validate_and_send_show(state, person, request)
      error -> {error, state}
    end
  end

  defp validate_and_send_show(state, person, request) do
    url? = request["target"] == "url"

    cond do
      not url? and not Message.sender_id?(request["sender_id"]) ->
        {{:error, {:invalid_field, "sender_id"}}, state}

      not url? and not Message.nonempty?(request["message_id"]) ->
        {{:error, {:invalid_field, "message_id"}}, state}

      request["target"] not in ["message", "chat", "thread", "url"] ->
        {{:error, {:invalid_field, "target"}}, state}

      Map.has_key?(request, "target_client") and Map.has_key?(request, "target_device_name") ->
        {{:error, {:invalid_field, "target_client"}}, state}

      Map.has_key?(request, "target_client") and
          not AttentionServer.ClientAPI.Focus.valid_device_id?(request["target_client"]) ->
        {{:error, {:invalid_field, "target_client"}}, state}

      Map.has_key?(request, "target_device_name") and
          not Message.nonempty?(request["target_device_name"]) ->
        {{:error, {:invalid_field, "target_device_name"}}, state}

      not url? and
          not Map.has_key?(
            state.store.engine.messages,
            {person, request["sender_id"], request["message_id"]}
          ) ->
        {{:error, {:not_found, "message_id"}}, state}

      true ->
        target = show_target(focus_entries(state, person), request)

        case target do
          nil ->
            {{:error, {:not_found, "target_client"}}, state}

          {key, client} ->
            if url? and
                 not AttentionServer.ApiVersions.Connections.recipient_support?(
                   state.store.db,
                   person,
                   key,
                   AttentionServer.ApiVersions.UrlShow
                 ) do
              {{:error, :url_show_unsupported}, state}
            else
              hold_show(state, key, client, request)
            end
        end
    end
  end

  defp show_target(entries, %{"target_client" => id}),
    do: Enum.find(entries, fn {_key, client} -> client["client_id"] == id end)

  defp show_target(entries, request) do
    native = Enum.reject(entries, fn {_key, client} -> client["kind"] == "browser" end)

    case request do
      %{"target_device_name" => name} ->
        wanted = normalized_device_name(name)

        Enum.find(native, fn {_key, client} ->
          normalized_device_name(client["device_name"]) == wanted
        end)

      _ ->
        List.first(native)
    end
  end

  defp normalized_device_name(name),
    do: name |> String.replace("’", "'") |> String.downcase()

  defp hold_show(state, key, client, request) do
    held =
      request
      |> Map.take(["item_id", "url", "target"])
      |> Map.merge(%{
        "show_id" => Map.fetch!(request, :show_id),
        "accepted_at" => state.clock.()
      })

    next = %{state | held_shows: Map.put(state.held_shows, key, held)}

    {{:ok, key,
      %{
        "client_id" => client["client_id"],
        "device_name" => client["device_name"],
        "delivery" => "held"
      }}, next}
  end

  defp browser_actor_keys(engine) do
    keys =
      Enum.map(engine.cursors, fn {{_person, key}, _seq} -> key end) ++
        Enum.map(engine.conversation_cursors, fn {{_person, key}, _seq} -> key end) ++
        Enum.map(engine.conversation_opened, fn {_person, key} -> key end) ++
        Enum.map(engine.receipts, fn {{_person, key, _op_id}, _receipt} -> key end) ++
        Enum.map(engine.uploads, fn {_id, upload} -> upload.uploader end)

    keys
    |> Enum.uniq()
    |> Enum.filter(&(BrowserRecipient.person(&1) != :error))
  end

  defp discard_browser_actor_state(engine, actor_keys) do
    actor_keys = MapSet.new(actor_keys)

    cursors =
      Map.reject(engine.cursors, fn {{_, actor}, _} -> MapSet.member?(actor_keys, actor) end)

    conversation_cursors =
      Map.reject(engine.conversation_cursors, fn {{_, actor}, _} ->
        MapSet.member?(actor_keys, actor)
      end)

    opened =
      MapSet.filter(engine.conversation_opened, fn {_, actor} ->
        not MapSet.member?(actor_keys, actor)
      end)

    receipts =
      Map.reject(engine.receipts, fn {{_, actor, _}, _} -> MapSet.member?(actor_keys, actor) end)

    engine
    |> Engine.replace_rows(:cursors, cursors)
    |> Engine.replace_rows(:conversation_cursors, conversation_cursors)
    |> Engine.replace_members(:conversation_opened, opened)
    |> Engine.replace_rows(:receipts, receipts)
  end

  defp upload_reply(upload, duplicate) do
    %{
      "upload_id" => upload.id,
      "name" => upload.name,
      "size" => upload.size,
      "sha256" => upload.sha256,
      "duplicate" => duplicate
    }
  end

  defp valid_upload_attributes?(attrs) when is_map(attrs) do
    Message.uuid?(attrs["op_id"]) and
      Message.sender_id?(attrs["sender_id"]) and
      Message.nonempty?(attrs["message_id"]) and
      is_integer(attrs["revision"]) and attrs["revision"] > 0 and
      ConversationFiles.valid_name?(attrs["name"])
  end

  defp valid_upload_attributes?(_), do: false

  defp upload_group(person, key, attrs) do
    {person, key, attrs["op_id"], attrs["sender_id"], attrs["message_id"], attrs["revision"]}
  end

  defp upload_group(upload) do
    {upload.person, upload.uploader, upload.op_id, upload.sender_id, upload.message_id,
     upload.revision}
  end

  defp upload_lease_status(_state, nil, _group), do: :ok

  defp upload_lease_status(state, lease, group) do
    case Map.get(state.active_uploads, lease) do
      %{group: ^group, canceled: false} -> :ok
      %{group: ^group, canceled: true} -> {:error, :upload_discarded}
      _ -> {:error, :invalid_upload}
    end
  end

  defp agent_upload?(engine, upload) do
    case Map.get(upload, :uploader_kind) do
      "agent" ->
        true

      "client" ->
        false

      _ ->
        Engine.upload_source(
          engine,
          upload.person,
          upload.uploader,
          upload.sender_id,
          upload.message_id
        ) == :agent
    end
  end

  defp referenced_upload?(upload_index, person, id) do
    upload_index.references_by_person
    |> Map.get(person, MapSet.new())
    |> MapSet.member?(id)
  end

  @doc false
  def staged_upload_attached?(state, person, file_id) do
    state.upload_index.references_by_person
    |> Map.get(person, MapSet.new())
    |> Enum.any?(fn id ->
      match?(%{staged_file_id: ^file_id}, Map.get(state.store.engine.uploads, id))
    end)
  end

  defp fetched_file_for_person(state, person, id) do
    engine = state.store.engine

    with %{person: ^person} = upload <- Map.get(engine.uploads, id),
         true <- referenced_upload?(state.upload_index, person, id),
         {:ok, path} <- Store.get_upload(state.store, id) do
      {:ok, upload, path}
    else
      {:error, :storage_unavailable} -> {:error, :storage_unavailable}
      _ -> {:error, :not_found}
    end
  end

  defp upload_source(state, person, key, attrs, lease) do
    group = upload_group(person, key, attrs)

    case Map.get(state.active_uploads, lease) do
      %{group: ^group, uploader_kind: kind} ->
        kind

      _ ->
        state.store.engine
        |> Engine.upload_source(person, key, attrs["sender_id"], attrs["message_id"])
        |> Atom.to_string()
    end
  end

  @doc false
  def refresh_shared_upload_index(state),
    do: %{state | upload_index: build_upload_index(state.store.engine)}

  defp build_upload_index(engine) do
    empty = %{
      references_by_person: %{},
      ids_by_group: %{},
      unsubmitted_agent_upload_ids: MapSet.new()
    }

    references =
      Enum.reduce(engine.origin_feeds, empty, fn {{person, _origin}, feed}, index ->
        ids =
          Enum.reduce(feed.entries, MapSet.new(), fn {_seq, entry}, found ->
            Enum.reduce(Map.get(entry, "files", []), found, fn file, acc ->
              case Map.get(file, "upload_id") do
                id when is_binary(id) -> MapSet.put(acc, id)
                _ -> acc
              end
            end)
          end)

        add_upload_references(index, person, ids)
      end)

    references =
      Enum.reduce(engine.messages, references, fn {{person, _, _}, record}, index ->
        files = Map.get(Map.get(record, :terminal) || %{}, "files", [])
        ids = for %{"tier" => "upload", "upload_id" => id} <- files, into: MapSet.new(), do: id
        add_upload_references(index, person, ids)
      end)

    # Entries that are parked name their files in the route index.
    references =
      Enum.reduce(AttentionServer.ParkedFeeds.uploads(engine), references, fn
        {{person, _origin}, _seq, %{"files" => files}}, index ->
          add_upload_references(index, person, MapSet.new(files, & &1["upload_id"]))
      end)

    references =
      Enum.reduce(engine.shared_messages, references, fn {_id, record}, index ->
        ids = AttentionServer.ClientAPI.SharedAttachments.upload_ids(record)
        add_upload_references(index, record.sender_person, ids)
      end)

    references =
      Enum.reduce(engine.shared_entries, references, fn {_id, entry}, index ->
        ids = AttentionServer.ClientAPI.SharedAttachments.entry_upload_ids(entry)

        Enum.reduce(ids, index, fn id, acc ->
          upload = Map.fetch!(engine.uploads, id)
          add_upload_references(acc, upload.person, MapSet.new([id]))
        end)
      end)

    references = Enum.reduce(engine.shared_answers, references, fn {_id, answer}, index ->
      ids = MapSet.new(Map.get(answer, "files", []), & &1["upload_id"])
      add_upload_references(index, answer.person, ids)
    end)

    Enum.reduce(engine.uploads, references, fn {_id, upload}, index ->
      add_upload_to_index(index, upload, engine)
    end)
  end

  defp add_upload_to_index(index, upload), do: add_upload_to_index(index, upload, nil)

  defp add_upload_to_index(index, %{person: nil}, _engine), do: index

  defp add_upload_to_index(index, upload, engine) do
    id = upload.id
    group = upload_group(upload)
    index = %{index | ids_by_group: put_index_id(index.ids_by_group, group, id)}

    is_agent =
      case Map.get(upload, :uploader_kind) do
        "agent" -> true
        "client" -> false
        _ when is_map(engine) -> agent_upload?(engine, upload)
        _ -> false
      end

    if is_agent and not referenced_upload?(index, upload.person, id),
      do: %{
        index
        | unsubmitted_agent_upload_ids: MapSet.put(index.unsubmitted_agent_upload_ids, id)
      },
      else: index
  end

  defp remove_uploads_from_index(index, engine, ids) do
    Enum.reduce(ids, index, fn id, current ->
      case Map.get(engine.uploads, id) do
        nil ->
          current

        upload ->
          group = upload_group(upload)

          %{
            current
            | ids_by_group: remove_index_id(current.ids_by_group, group, id),
              unsubmitted_agent_upload_ids:
                MapSet.delete(current.unsubmitted_agent_upload_ids, id)
          }
      end
    end)
  end

  defp removed_upload_ids(old_engine, next_engine, ids) do
    Enum.filter(
      ids,
      &(Map.has_key?(old_engine.uploads, &1) and not Map.has_key?(next_engine.uploads, &1))
    )
  end

  defp put_index_id(index, key, id),
    do: Map.update(index, key, MapSet.new([id]), &MapSet.put(&1, id))

  defp remove_index_id(index, key, id) do
    case Map.get(index, key) do
      nil ->
        index

      ids ->
        remaining = MapSet.delete(ids, id)

        if MapSet.size(remaining) == 0,
          do: Map.delete(index, key),
          else: Map.put(index, key, remaining)
    end
  end

  defp enqueue_socket_write(state, socket, authority, frames, completion, from) do
    job = %{authority: authority, frames: frames, completion: completion, from: from}

    case Map.get(state.socket_writes, socket) do
      nil ->
        start_socket_write(state, socket, job, :queue.new())

      write ->
        put_in(state.socket_writes[socket], %{write | queue: :queue.in(job, write.queue)})
    end
    |> fence_socket_writes()
  end

  defp start_socket_write(state, socket, job, queue) do
    token = make_ref()

    {pid, monitor} =
      AttentionServer.SessionWriter.start(self(), elem(job.from, 0), socket, token, job.frames)

    write = %{pid: pid, monitor: monitor, token: token, job: job, queue: queue}
    put_in(state.socket_writes[socket], write)
  end

  defp start_queued_write(state, socket, queue) do
    case :queue.out(queue) do
      {{:value, job}, rest} -> start_socket_write(state, socket, job, rest)
      {:empty, _} -> state
    end
  end

  defp authorize_socket_write(state, {:owner, person, key, revision}, frame) do
    case Engine.owner_revision(state.store.engine, person, key) do
      {:ok, ^revision} -> {:ok, {:raw, frame}}
      _ -> {:error, :forbidden}
    end
  end

  defp socket_authorized?(state, authority),
    do: match?({:ok, _}, authorize_socket_write(state, authority, ""))

  defp fence_socket_writes(state) do
    Enum.reduce(state.socket_writes, state, fn {socket, write}, acc ->
      if socket_authorized?(acc, write.job.authority),
        do: acc,
        else: cancel_socket_write(acc, socket, {:error, :forbidden})
    end)
  end

  defp cancel_socket_write(state, nil, _result), do: state

  defp cancel_socket_write(state, socket, result) do
    case Map.pop(state.socket_writes, socket) do
      {nil, _} ->
        state

      {write, writes} ->
        Process.demonitor(write.monitor, [:flush])
        Process.exit(write.pid, :kill)
        state = %{state | socket_writes: writes}
        {reply, state} = finish_socket_write(state, write.job, result)
        GenServer.reply(write.job.from, reply)
        fail_queued_writes(state, write.queue, result)
    end
  end

  defp fail_queued_writes(state, queue, result) do
    Enum.reduce(:queue.to_list(queue), state, fn job, acc ->
      {reply, acc} = finish_socket_write(acc, job, result)
      GenServer.reply(job.from, reply)
      acc
    end)
  end

  defp finish_socket_write(state, %{completion: :result}, result), do: {result, state}

  defp agent_connect(state, configuration, operation, request) do
    engine = state.store.engine
    configuration = Map.put(configuration, :native, state.join_configuration)

    case AttentionServer.HostedAgentConnect.execute(
           engine,
           configuration,
           operation,
           request,
           state.clock.()
         ) do
      {:ok, ^engine, response} ->
        {:reply, {:ok, response}, state}

      {:ok, next, response} ->
        person = request["person_id"] || "unassigned"

        event = agent_connect_event(engine, next, operation, request)

        case commit(state.store, next, %{
               person: person,
               actor: "hosted_agent_connect",
               action: "agent_connect_" <> to_string(operation),
               activity: event && activity(state, event, next)
             }) do
          {:ok, store} ->
            next = %{state | store: store}

            next =
              if operation == :approve,
                do: ensure_priority_view_if_missing(next, person),
                else: next

            {:reply, {:ok, response}, next}

          _ ->
            {:reply, {:error, :storage_unavailable}, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end
end
