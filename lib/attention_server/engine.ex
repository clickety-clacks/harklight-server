defmodule AttentionServer.Engine do
  @moduledoc """
  The stable-v3 relay decision core. A caller must supply a
  peer key derived from a verified TLS client certificate; the wire cannot
  select a person or key. `AttentionServer.Relay` serializes state changes.

  The trusted setup functions model provisioned persons, enrolled device keys,
  sender grants and revocation for conformance tests. They are not wire APIs.
  `AttentionServer.Relay` durably commits supported decisions and exposes
  internal replay/ACK sessions when configured with a store path. Authenticated
  transport and owner management are separate modules. Optional APNs bindings
  and provider work are durably committed through the relay.
  """

  alias AttentionServer.{
    APNS,
    BrowserRecipient,
    BounceDecision,
    BouncePolicy,
    Conversation,
    ConversationFiles,
    DeviceIdentity,
    JSON,
    LargeData,
    Message,
    Placement,
    ProgressReminders,
    RouteBIndex,
    SenderNames,
    SharedMessages,
    SharedPush
  }

  alias AttentionServer.ClientAPI.Resources

  @hosted_notice_sender Message.hosted_notice_sender()
  @terminal_states ~w(answered cleared expired superseded)
  @pending_types ~w(resync ack push_register push_remove push_status)
  @push_claim_timeout_ms 30_000
  @push_window_ms 300_000
  # Queued Seen badge work's counts from before the Seen, as
  # `{unresolved, unseen}`. A string key, so the stored binding holds no atom
  # an older Server lacks.
  @badge_before "pending_badge_before"
  @maintainer_scopes MapSet.new(~w(devices senders view_items configure))

  defstruct touched_keys: nil,
            relay_instance_id: nil,
            agent_cursor_key: nil,
            persons: %{},
            people_profiles: %{},
            owners: %{},
            retired_owner_keys: MapSet.new(),
            pending_enrollments: %{},
            pending_history: %{},
            join_invitations: %{},
            browser_sign_ins: %{},
            browser_sign_in_clock_high_water: 0,
            pending_clock_high_water: 0,
            maintainer_grants: %{},
            devices: %{},
            agents: %{},
            sender_grants: %{},
            messages: %{},
            groups: %{},
            hosted_group_refs: %{},
            shared_messages: %{},
            shared_recipients: %{},
            shared_entries: %{},
            shared_seen: %{},
            shared_answers: %{},
            open_default_index: %{},
            events: %{},
            free_order_highs: %{},
            conversation_highs: %{},
            conversation_events: %{},
            chat_read_positions: %{},
            viewed_revisions: %{},
            reply_group_history: %{},
            conversation_cursors: %{},
            conversation_opened: MapSet.new(),
            receipts: %{},
            origin_feeds: %{},
            origin_sessions: %{},
            item_availability: %{},
            origin_receipts: %{},
            origin_actions: %{},
            uploads: %{},
            source_report_grants: %{},
            enrollment_read_grants: %{},
            subscriptions: %{},
            cursors: %{},
            hosted_accounts: %{},
            connector_grants: %{},
            hosted_organizations: %{},
            local_organizations: %{},
            delivery_states: %{},
            algorithm_choices: %{},
            alert_choices: %{},
            jev_endpoint: nil,
            jev_model: nil,
            push_bindings: %{},
            bounce_levels: %{},
            bounce_revisions: %{},
            opened_revisions: MapSet.new(),
            bounce_deadline_index: :gb_trees.empty(),
            bounce_waiting_routes: %{},
            bounce_discussed_messages: MapSet.new(),
            bounce_origin_entries: MapSet.new(),
            advisory_id_index: %{},
            advisory_feeds: %{},
            route_b_index: RouteBIndex.new()

  def new do
    %__MODULE__{
      relay_instance_id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      agent_cursor_key: :crypto.strong_rand_bytes(32)
    }
  end

  @doc false
  def claim_push(%__MODULE__{} = engine, now_ms) when is_integer(now_ms) do
    bindings =
      Map.new(engine.push_bindings, fn {key, binding} ->
        cond do
          binding.state == "sending" and is_integer(binding.claim_at) and
              binding.claim_at + @push_claim_timeout_ms <= now_ms ->
            {key, clear_push_claim(%{binding | state: "waiting_retry", next_at: now_ms})}

          true ->
            {key, binding}
        end
      end)

    next = replace_rows(engine, :push_bindings, bindings)

    candidate =
      next.push_bindings
      |> Enum.filter(fn {{person, _device}, binding} ->
        not delivery_stopped?(next, person) and binding.active and
          push_pending?(binding) and
          binding.state in ["queued", "waiting_retry"] and
          is_integer(binding.next_at) and binding.next_at <= now_ms
      end)
      |> Enum.sort_by(fn {{person, device}, binding} ->
        {binding.next_at, person, device}
      end)
      |> List.first()

    case candidate do
      nil ->
        {:ok, next, nil}

      {{person, device} = key, binding} ->
        claim_id = uuid_v4()
        stream =
          cond do
            binding.pending_high > 0 -> :request
            binding.pending_conversation_high > 0 -> :conversation
            SharedPush.pending?(binding) -> :shared
            true -> :badge
          end

        gathered =
          if stream == :request,
            do: push_gathered_records(next, person, device, binding),
            else: []

        chat =
          if stream == :conversation,
            do: push_chat_reply(next, person, device, binding),
            else: nil

        presentation = if gathered == [] and is_nil(chat), do: :background, else: :alert
        high = if stream == :request, do: binding.pending_high, else: binding.accepted_high

        conversation_high =
          if stream == :conversation,
            do: binding.pending_conversation_high,
            else: binding.accepted_conversation_high

        item_key =
          case {gathered, chat, stream} do
            {[{key, _} | _], _, _} ->
              key

            {_, {key, _, _}, _} ->
              key

            {_, _, :request} ->
              get_in(next.events, [{person, high}, :key])

            {_, _, :conversation} ->
              get_in(next.conversation_events, [{person, conversation_high}, :key])

            {_, _, :shared} -> nil
            {_, _, :badge} -> nil
          end

        claim = %{
          server: engine.relay_instance_id,
          person: person,
          device: device,
          revision: binding.revision,
          binding_id: binding.binding_id,
          profile_id: binding.profile_id,
          address: binding.address,
          high: high,
          conversation_high: conversation_high,
          stream: stream,
          remainder_due:
            case stream do
              :request -> binding.pending_conversation_high > 0 or SharedPush.pending?(binding)
              :conversation -> SharedPush.pending?(binding)
              :shared -> false
              :badge -> false
            end,
          presentation: presentation,
          locator: push_locator(next, item_key, person, device, binding.binding_id, chat),
          # The Seen badge work this claim carries: every claim carries the
          # current badge, so an accepted one settles it.
          badge_work: Map.get(binding, :pending_badge),
          registered_at: binding.registered_at,
          claim_id: claim_id
        }

        claim = put_badge(claim, badge_counts(next, person, binding))

        # A badge-only claim also carries the badge from before the Seen that
        # queued it, so the dispatcher can drop it when the badge the binding
        # is sent would not change.
        claim =
          case {stream, Map.get(binding, @badge_before)} do
            {:badge, {unresolved, unseen}} ->
              Map.put(claim, :badge_before, put_badge(%{}, %{unresolved: unresolved, unseen: unseen}))

            _ ->
              claim
          end

        # Pushes are shaped for the API version the registering build declared.
        claim =
          case Map.get(binding, "api_version") do
            nil -> claim
            api_version -> Map.put(claim, :api_version, api_version)
          end

        claim =
          if gathered != [] and
               Enum.all?(gathered, fn {_key, record} ->
                 not alerts?(next, person, record)
               end) do
            Map.put(claim, :quiet, true)
          else
            claim
          end

        claim =
          case gathered do
            [] ->
              claim

            [selected] ->
              claim
              |> Map.put(:alert, push_alert(selected))
              |> Map.put(:preserve_alert_title, true)
              |> Map.put(:expanded, :single)

            many ->
              {alert, names} = grouped_push_alert(many)

              claim
              |> Map.put(:alert, alert)
              |> Map.put(:grouped_alert_names, names)
              |> Map.put(:preserve_alert_body, true)
              |> Map.put(:expanded, %{
                titles:
                  Enum.map(Enum.reverse(many), fn {_key, record} -> record.message["title"] end),
                total_count: length(many)
              })
          end

        claim =
          case chat do
            {key, record, payload} ->
              alert = push_alert({key, record})
              {preview, truncated?} = push_preview(payload["text"])
              alert = %{alert | "body" => preview, "body_truncated" => truncated?}

              claim
              |> Map.put(:alert, alert)
              |> Map.put(:expanded, :single)

            nil ->
              claim
          end

        claim =
          if Map.get(binding, :shared_messages, false),
            do: Map.put(claim, :revalidate_shared?, true),
            else: claim

        claim =
          if stream == :shared,
            do: shared_push_claim(next, binding, Map.put(claim, :shared_work, SharedPush.pending(binding))),
            else: claim

        claimed = %{
          binding
          | state: "sending",
            attempt_count: binding.attempt_count + 1,
            last_attempt_at: now_ms,
            claim_id: claim_id,
            claim_high: high,
            claim_conversation_high: conversation_high,
            claim_at: now_ms,
            next_at: nil
        }

        claimed =
          case stream do
            :shared -> Map.put(claimed, :claim_shared, true)
            :badge -> Map.put(claimed, :claim_badge, true)
            _ -> claimed
          end
        {:ok, put_row(next, :push_bindings, key, claimed), claim}
    end
  end

  def push_pending?(binding) do
    binding.pending_high > 0 or binding.pending_conversation_high > 0 or SharedPush.pending?(binding) or
      Map.has_key?(binding, :pending_badge)
  end

  def refresh_push_claim(engine, claim, shared?, groups?) do
    case engine.push_bindings[{claim.person, claim.device}] do
      %{active: true, revision: revision, binding_id: id, claim_id: claim_id} = binding
      when revision == claim.revision and id == claim.binding_id and claim_id == claim.claim_id ->
        binding = if shared?, do: binding, else: Map.delete(binding, :shared_messages)
        binding = if groups?, do: binding, else: Map.delete(binding, :groups)

        cond do
          delivery_stopped?(engine, claim.person) -> :skip
          claim.stream == :shared and not Map.get(binding, :shared_messages, false) -> :skip
          claim.stream == :shared ->
            work =
              Map.filter(claim.shared_work, fn {room, value} ->
                SharedPush.pending(binding)[room] == value and
                  SharedPush.deliverable_work?(engine, claim.person, binding, room, value)
              end)
            if work == %{}, do: :skip, else: {:ok, shared_push_claim(engine, binding, %{claim | shared_work: work})}

          true ->
            {:ok, put_badge(claim, badge_counts(engine, claim.person, binding))}
        end

      _ ->
        :skip
    end
  end

  defp shared_push_claim(engine, binding, claim) do
    base =
      claim
      |> Map.drop([:alert, :expanded, :preserve_alert_title])
      |> Map.merge(%{presentation: :background, locator: nil})
      |> put_badge(badge_counts(engine, claim.person, binding))

    case SharedPush.target(engine, claim.person, binding, claim.shared_work) do
      nil ->
        base

      target ->
        locator = %{
          "v" => 2, "binding_id" => binding.binding_id, "person_id" => claim.person,
          "device_id" => claim.device, "item_id" => target.item_id
        }
        locator = if target.chat?, do: Map.put(locator, "target", "chat"), else: locator
        text = if is_binary(target.text), do: target.text, else: LargeData.preview(target.text, 161)
        alert = shared_push_alert(target.title, text)
        Map.merge(base, %{presentation: :alert, locator: locator, alert: alert,
                          expanded: :single, preserve_alert_title: true})
    end
  end

  @doc false
  # The title and body the phone notification shows for one of the person's
  # items; a browser push carries the same text.
  def notification_text(%__MODULE__{} = engine, person, "shared_" <> _ = item) do
    {:ok, record, _recipient} = SharedMessages.recipient_message(engine, person, item)
    {title, text} = SharedPush.request_text(record)

    text = if is_binary(text), do: text, else: LargeData.preview(text, 161)
    Map.take(shared_push_alert(title, text), ["title", "body"])
  end

  def notification_text(%__MODULE__{} = engine, person, item) do
    {:ok, key} = Resources.person_item_key(engine, person, item)
    Map.take(push_alert({key, engine.messages[key]}), ["title", "body"])
  end

  defp shared_push_alert(title, text) do
    {preview, truncated?} = push_preview(text || "")
    %{"title" => title, "body" => preview, "body_truncated" => truncated?}
  end

  @doc false
  def finish_push(%__MODULE__{} = engine, claim, outcome, now_ms) when is_integer(now_ms) do
    key = {claim.person, claim.device}

    case Map.get(engine.push_bindings, key) do
      %{active: true, revision: revision, binding_id: binding_id, claim_id: claim_id} = binding
      when revision == claim.revision and binding_id == claim.binding_id and
             claim_id == claim.claim_id ->
        updated = finish_push_binding(binding, claim, outcome, now_ms)
        {:ok, put_row(engine, :push_bindings, key, updated)}

      _ ->
        {:ok, engine}
    end
  end

  defp push_register(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_no_selectors(frame),
         :ok <- valid_op(frame),
         :ok <- valid_push_revision(frame),
         :ok <- valid_push_address(frame),
         :ok <- valid_push_profile(frame) do
      address = String.downcase(frame["address"])

      semantic = %{
        "type" => "push_register",
        "revision" => frame["revision"],
        "profile_id" => frame["profile_id"],
        "address_kind" => "apns_token",
        "address_sha256" => Base.encode16(:crypto.hash(:sha256, address), case: :lower)
      }

      semantic =
        cond do
          frame[:groups] == true -> Map.put(semantic, "features", ["groups", "shared_messages"])
          frame[:shared_messages] == true -> Map.put(semantic, "features", ["shared_messages"])
          true -> semantic
        end

      semantic =
        if is_binary(frame[:api_version]),
          do: Map.put(semantic, "api_version", frame[:api_version]),
          else: semantic

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, Map.put(reply, "profile_id", frame["profile_id"])}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          register_push_binding(engine, person, device, frame, semantic, address)
      end
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp register_push_binding(engine, person, device, frame, semantic, address) do
    key = {person, device}
    old = Map.get(engine.push_bindings, key)
    revision = frame["revision"]

    cond do
      old && revision <= old.revision ->
        failure("stale_push_binding")

      true ->
        now_ms = AttentionServer.Clock.now_ms()
        high = Map.fetch!(engine.persons, person)
        acknowledged = Map.get(engine.cursors, key, 0)
        pending_high = if high > acknowledged, do: high, else: 0
        conversation_high = Map.get(engine.conversation_highs, person, 0)
        conversation_cursor = Map.get(engine.conversation_cursors, key, 0)

        # A new endpoint starts prospectively for chat alerts. Existing
        # conversation catch-up remains a background hint below this baseline.
        pending_conversation_high =
          if MapSet.member?(engine.conversation_opened, key) and
               conversation_high > conversation_cursor,
             do: conversation_high,
             else: 0

        pending? = pending_high > 0 or pending_conversation_high > 0
        last_attempt_at = if old, do: old.last_attempt_at, else: nil
        open_window_at = if old && is_integer(old.next_at), do: old.next_at, else: nil

        binding = %{
          revision: revision,
          binding_id: uuid_v4(),
          profile_id: frame["profile_id"],
          address: address,
          active: true,
          registered_at: now_ms,
          state: if(pending?, do: "queued", else: "ready"),
          pending_high: pending_high,
          accepted_high: 0,
          pending_conversation_high: pending_conversation_high,
          accepted_conversation_high: conversation_high,
          # The current store validator requires an integer while work is pending.
          # Keep the event timestamp in this legacy field; it is no longer a deadline.
          deadline_at: if(pending?, do: now_ms, else: nil),
          next_at:
            if(pending?,
              do: open_window_at || push_open_at(%{last_attempt_at: last_attempt_at}, now_ms),
              else: nil
            ),
          attempt_count: 0,
          last_attempt_at: last_attempt_at,
          last_outcome: nil,
          claim_id: nil,
          claim_high: nil,
          claim_conversation_high: nil,
          claim_at: nil
        }

        binding =
          if old && old.active && old.address == address &&
               old.profile_id == frame["profile_id"] do
            # Same authorized endpoint: a registration refresh is not a read
            # or provider acceptance, and must not discard either stream.
            pending? = old.pending_high > 0 or old.pending_conversation_high > 0 or
              (frame[:shared_messages] == true and
                 SharedPush.pending_for_scope?(engine, old, frame[:groups] == true))

            old
            |> clear_push_claim()
            |> Map.merge(%{
              revision: revision,
              registered_at: now_ms,
              state: if(pending?, do: "queued", else: "ready"),
              next_at: if(pending?, do: old.next_at || now_ms, else: nil)
            })
          else
            binding
          end

        binding =
          if frame[:shared_messages] == true,
            do: Map.put(binding, :shared_messages, true),
            else: Map.drop(binding, [:shared_messages, :pending_shared])

        binding =
          if frame[:groups] == true do
            Map.put(binding, :groups, true)
          else
            binding
            |> Map.delete(:groups)
            |> SharedPush.retain_named(engine)
          end

        # A registering app sets its own badge, so queued Seen badge work is
        # dropped.
        binding = drop_badge_work(binding)

        # The API version the registering build declared, kept so its pushes
        # are shaped for it. Absent means none was declared. A string key, so
        # the stored binding holds no atom an older Server lacks and earlier
        # Servers can still open the store.
        binding =
          if is_binary(frame[:api_version]),
            do: Map.put(binding, "api_version", frame[:api_version]),
            else: Map.delete(binding, "api_version")

        reply = %{
          "revision" => revision,
          "binding_id" => binding.binding_id,
          "profile_id" => binding.profile_id
        }

        next =
          engine
          |> replace_rows(
            :push_bindings,
            engine.push_bindings |> release_push_address(key, address) |> Map.put(key, binding)
          )
          |> save_receipt(person, device, frame["op_id"], semantic, reply)

        {:ok, next, reply}
    end
  end

  # An installation may register the same APNs address for several accounts.
  # Within one account, a new device still replaces the previous binding.
  defp release_push_address(bindings, {person, _device} = key, address) do
    Map.new(bindings, fn
      {{^person, _device} = other, %{active: true, address: ^address} = old}
      when other != key ->
        {other, canceled_push_binding(old.revision)}

      entry ->
        entry
    end)
  end

  defp push_remove(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_no_selectors(frame),
         :ok <- valid_op(frame),
         :ok <- valid_push_revision(frame) do
      semantic = %{"type" => "push_remove", "revision" => frame["revision"]}

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          key = {person, device}
          old = Map.get(engine.push_bindings, key)
          revision = frame["revision"]

          if old && revision <= old.revision do
            failure("stale_push_binding")
          else
            canceled = canceled_push_binding(revision)
            reply = %{"revision" => revision}

            next =
              engine
              |> put_row(:push_bindings, key, canceled)
              |> save_receipt(person, device, frame["op_id"], semantic, reply)

            {:ok, next, reply}
          end
      end
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp push_status(engine, %{person: person, key: device}, frame) do
    if Enum.all?(Map.keys(frame), &(&1 in ["v", "type", "ref"])) do
      key = {person, device}

      fields =
        case Map.get(engine.push_bindings, key) do
          nil ->
            %{"push" => %{"revision" => 0, "state" => "unconfigured"}}

          binding ->
            status = %{
              "revision" => binding.revision,
              "state" => binding.state,
              "attempt_count" => binding.attempt_count
            }

            status =
              if binding.active do
                Map.merge(status, %{
                  "binding_id" => binding.binding_id,
                  "profile_id" => binding.profile_id
                })
              else
                status
              end

            status = put_status_time(status, "last_attempt_at", binding.last_attempt_at)
            status = put_status_time(status, "next_attempt_at", binding.next_at)

            status =
              if binding.last_outcome,
                do: Map.put(status, "last_outcome", binding.last_outcome),
                else: status

            %{"push" => status}
        end

      {:ok, engine, fields}
    else
      failure("invalid_field")
    end
  end

  defp valid_push_revision(%{"revision" => revision})
       when is_integer(revision) and revision > 0 and revision < 9_223_372_036_854_775_808,
       do: :ok

  defp valid_push_revision(_), do: {:error, "revision"}

  defp valid_push_address(%{"address_kind" => "apns_token", "address" => address})
       when is_binary(address) do
    if Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, address), do: :ok, else: {:error, "address"}
  end

  defp valid_push_address(%{"address_kind" => kind}) when kind != "apns_token",
    do: {:error, "address_kind"}

  defp valid_push_address(_), do: {:error, "address"}

  defp valid_push_profile(%{"profile_id" => profile_id}) do
    if APNS.profile_id?(profile_id), do: :ok, else: {:error, "profile_id"}
  end

  defp valid_push_profile(_), do: {:error, "profile_id"}

  defp put_status_time(status, _field, nil), do: status
  defp put_status_time(status, field, value), do: Map.put(status, field, value)

  defp canceled_push_binding(revision) do
    %{
      revision: revision,
      binding_id: nil,
      profile_id: nil,
      address: nil,
      active: false,
      registered_at: nil,
      state: "canceled",
      pending_high: 0,
      accepted_high: 0,
      pending_conversation_high: 0,
      accepted_conversation_high: 0,
      deadline_at: nil,
      next_at: nil,
      attempt_count: 0,
      last_attempt_at: nil,
      last_outcome: nil,
      claim_id: nil,
      claim_high: nil,
      claim_conversation_high: nil,
      claim_at: nil
    }
  end

  defp clear_push_claim(binding) do
    binding = %{binding | claim_id: nil, claim_high: nil, claim_conversation_high: nil, claim_at: nil}
    Map.drop(binding, [:claim_shared, :claim_badge])
  end

  defp finish_push_binding(binding, %{stream: stream} = claim, %{state: "suppressed"}, now_ms)
       when stream in [:shared, :badge],
       do: complete_push(binding, claim, now_ms)

  defp finish_push_binding(binding, _claim, %{state: "suppressed"}, now_ms),
    do: clear_push_claim(%{binding | state: "waiting_retry", next_at: now_ms})

  defp finish_push_binding(binding, claim, outcome, now_ms) do
    state = Map.get(outcome, :state)
    http_status = Map.get(outcome, :http_status)
    reason = Map.get(outcome, :reason)
    reason = if APNS.safe_reason?(reason), do: reason, else: nil
    retry_after_ms = Map.get(outcome, :retry_after_ms, 0)

    last_outcome =
      %{"provider" => "apns", "state" => state}
      |> maybe_put("http_status", http_status)
      |> maybe_put("reason", reason)
      |> maybe_put("request_id", Map.get(outcome, :request_id))

    base = %{binding | last_outcome: last_outcome}

    case state do
      "provider_accepted" ->
        complete_push(base, claim, now_ms)

      "endpoint_invalid" ->
        invalidated_at = Map.get(outcome, :invalidated_at_ms)

        if is_integer(invalidated_at) and invalidated_at >= binding.registered_at do
          base = base |> Map.delete(:pending_shared) |> drop_badge_work()
          clear_push_claim(%{
            base
            | active: false,
              address: nil,
              state: "endpoint_invalid",
              pending_high: 0,
              pending_conversation_high: 0,
              deadline_at: nil,
              next_at: nil
          })
        else
          blocked_push(base, now_ms)
        end

      "expired" ->
        base = base |> Map.delete(:pending_shared) |> drop_badge_work()
        clear_push_claim(%{
          base
          | state: "expired",
            pending_high: 0,
            pending_conversation_high: 0,
            deadline_at: nil,
            next_at: nil
        })

      "retry" ->
        retry_push(base, now_ms, retry_after_ms)

      _ ->
        blocked_push(base, now_ms)
    end
  end

  defp complete_push(binding, claim, now_ms) do
    binding =
      case claim.stream do
        :shared -> SharedPush.accepted(binding, claim)
        :request ->
          %{binding | accepted_high: max(binding.accepted_high, claim.high),
                      pending_high: if(binding.pending_high <= claim.high, do: 0, else: binding.pending_high)}
        :conversation ->
          %{binding | accepted_conversation_high: max(binding.accepted_conversation_high, claim.conversation_high),
                      pending_conversation_high:
                        if(binding.pending_conversation_high <= claim.conversation_high,
                           do: 0, else: binding.pending_conversation_high)}
        :badge -> binding
      end

    binding =
      case Map.get(claim, :badge_work) do
        nil -> binding
        work -> if Map.get(binding, :pending_badge) == work, do: drop_badge_work(binding), else: binding
      end

    if push_pending?(binding) do
      next = if claim.remainder_due, do: now_ms, else: binding.next_at || now_ms + @push_window_ms
      clear_push_claim(%{binding | state: "queued", next_at: next})
    else
      clear_push_claim(%{binding | state: "ready", deadline_at: nil, next_at: nil})
    end
  end

  defp retry_push(binding, now_ms, retry_after_ms) do
    backoff = min(1_200_000, 1_000 * trunc(:math.pow(2, min(binding.attempt_count - 1, 10))))
    next_at = now_ms + max(0, retry_after_ms) + backoff
    clear_push_claim(%{binding | state: "waiting_retry", next_at: next_at})
  end

  defp blocked_push(binding, _now_ms),
    do: clear_push_claim(%{binding | state: "blocked_configuration", next_at: nil})

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp uuid_v4 do
    <<a::binary-size(6), b::8, c::8, d::8, e::binary-size(7)>> = :crypto.strong_rand_bytes(16)
    b = Bitwise.bor(Bitwise.band(b, 15), 64)
    d = Bitwise.bor(Bitwise.band(d, 63), 128)
    hex = Base.encode16(<<a::binary, b, c, d, e::binary>>, case: :lower)

    Enum.join(
      [
        String.slice(hex, 0, 8),
        String.slice(hex, 8, 4),
        String.slice(hex, 12, 4),
        String.slice(hex, 16, 4),
        String.slice(hex, 20, 12)
      ],
      "-"
    )
  end

  def setup_person(%__MODULE__{} = engine, person)
      when is_binary(person) and person != "" do
    if Map.has_key?(engine.persons, person) do
      {:error, :person_exists}
    else
      {:ok, put_row(engine, :persons, person, 0)}
    end
  end

  def setup_person(_, _), do: {:error, :invalid_person}

  @doc "Local-operator bootstrap; the owner key is a certificate SPKI fingerprint."
  def operator_bootstrap(%__MODULE__{} = engine, person, owner_key) do
    cond do
      not Message.uuid_v4?(person) ->
        {:error, :invalid_person}

      Map.has_key?(engine.persons, person) ->
        {:error, :person_exists}

      not hex_key?(owner_key) or principal_key_used?(engine, owner_key) ->
        {:error, :key_in_use}

      true ->
        {:ok,
         engine
         |> put_row(:persons, person, 0)
         |> put_row(:owners, person, %{key: owner_key, revision: 1})}
    end
  end

  @doc """
  Create or return the one person for a hosted account reference.

  The account's owner authority is a server-held key: a hosted account acts only
  as its own person through that key and gains nothing over any other person.
  Repeating a creation returns the same person; the test designation, once
  recorded, stays.
  """
  def hosted_account_create(%__MODULE__{} = engine, account_ref, test?, person, owner_key)
      when is_boolean(test?) do
    cond do
      not hosted_account_ref?(account_ref) ->
        {:error, :invalid_account_ref}

      Map.has_key?(engine.hosted_accounts, account_ref) ->
        existing = engine.hosted_accounts[account_ref]
        record = %{existing | test: existing.test or test?}

        {:ok, put_row(engine, :hosted_accounts, account_ref, record), record}

      true ->
        with {:ok, next} <- operator_bootstrap(engine, person, owner_key) do
          record = %{person: person, label: nil, test: test?, agent_connected: false}

          {:ok, put_row(next, :hosted_accounts, account_ref, record), record}
        end
    end
  end

  @doc false
  def set_local_organization_member(%__MODULE__{} = engine, person, member?)
      when is_boolean(member?) do
    if Map.has_key?(engine.owners, person) and is_nil(hosted_account(engine, person)) do
      members =
        Map.get_lazy(engine.local_organizations, :default, fn -> local_organization_defaults(engine) end)

      next_members = if member?, do: MapSet.put(members, person), else: MapSet.delete(members, person)
      departing = MapSet.difference(members, next_members)

      {:ok,
       engine
       |> freeze_shared_departures(engine.relay_instance_id, departing)
       |> put_row(:local_organizations, :default, next_members)}
    else
      {:error, :unknown_local_person}
    end
  end

  @doc false
  def initialize_local_organization(engine) do
    if Map.has_key?(engine.local_organizations, :default),
      do: engine,
      else: put_row(engine, :local_organizations, :default, local_organization_defaults(engine))
  end

  defp local_organization_defaults(engine) do
    hosted_people = MapSet.new(Map.values(engine.hosted_accounts), & &1.person)
    MapSet.difference(MapSet.new(Map.keys(engine.owners)), hosted_people)
  end

  @doc false
  def valid_local_organization?(%__MODULE__{} = engine, :default, %MapSet{} = members) do
    hosted_people = MapSet.new(Map.values(engine.hosted_accounts), & &1.person)
    MapSet.disjoint?(members, hosted_people) and Enum.all?(members, &Map.has_key?(engine.owners, &1))
  end

  def valid_local_organization?(_, _, _), do: false

  @doc false
  def replace_hosted_organization(%__MODULE__{} = engine, ref, people, id)
      when is_list(people) do
    record = %{id: get_in(engine.hosted_organizations, [ref, :id]) || id, members: MapSet.new(people)}

    cond do
      not hosted_account_ref?(ref) -> {:error, :invalid_organization}
      not valid_hosted_organization?(engine, ref, record) -> {:error, :invalid_members}
      true ->
        previous = get_in(engine.hosted_organizations, [ref, :members]) || MapSet.new()
        departing = MapSet.difference(previous, record.members)
        {:ok,
         engine
         |> freeze_shared_departures(record.id, departing)
         |> put_row(:hosted_organizations, ref, record)}
    end
  end

  def replace_hosted_organization(%__MODULE__{}, _ref, _people, _id),
    do: {:error, :invalid_members}

  @doc false
  def delete_hosted_organization(%__MODULE__{} = engine, ref) do
    if hosted_account_ref?(ref) do
      next =
        case engine.hosted_organizations[ref] do
          %{id: id, members: people} ->
            engine
            |> freeze_shared_departures(id, people)
            |> AttentionServer.Groups.delete_hosted_business(ref)
            |> delete_row(:hosted_organizations, ref)

          nil ->
            engine
        end

      {:ok, next}
    else
      {:error, :invalid_organization}
    end
  end

  @doc false
  def freeze_shared_departures(engine, organization, departing) do
    if MapSet.size(departing) == 0,
      do: engine,
      else:
        engine
        |> AttentionServer.SharedMessages.freeze_departures(organization, departing)
        |> AttentionServer.Groups.remove_affiliations(organization, departing)
  end

  @doc false
  def valid_hosted_organization?(%__MODULE__{} = engine, ref, %{id: id, members: %MapSet{} = members}) do
    hosted_people = MapSet.new(Map.values(engine.hosted_accounts), & &1.person)
    hosted_account_ref?(ref) and Message.uuid_v4?(id) and MapSet.subset?(members, hosted_people)
  end

  def valid_hosted_organization?(_, _, _), do: false

  @doc "Record the readable label the hosted side supplies for a hosted person."
  def hosted_account_label(%__MODULE__{} = engine, person, label) do
    case hosted_account(engine, person) do
      %{account_ref: ref} = record ->
        if hosted_label?(label) do
          stored = record |> Map.delete(:account_ref) |> Map.put(:label, label)
          {:ok, put_row(engine, :hosted_accounts, ref, stored)}
        else
          {:error, :invalid_label}
        end

      nil ->
        {:error, :not_hosted}
    end
  end

  @doc "The hosted account record owning a person, or nil for every self-hosted person."
  def hosted_account(%__MODULE__{} = engine, person) do
    Enum.find_value(engine.hosted_accounts, fn {ref, record} ->
      if record.person == person, do: Map.put(record, :account_ref, ref)
    end)
  end

  # A connector grant is an agent connection too. Like an agent enrollment it
  # stays counted after revocation. It is read here rather than stored, so
  # accounts connected before this change need no backfill.
  def hosted_agent_connected(%__MODULE__{} = engine, person) do
    case hosted_account(engine, person) do
      account when is_map(account) ->
        if connector_granted?(engine, person),
          do: {:ok, true},
          else: {:ok, Map.get(account, :agent_connected)}

      nil ->
        {:error, :unknown_person}
    end
  end

  defp connector_granted?(engine, person) do
    Enum.any?(engine.connector_grants, fn {_id, grant} -> match?(%{person: ^person}, grant) end)
  end

  defp record_agent_enrollment(engine, _person, "device"), do: engine

  defp record_agent_enrollment(engine, person, kind) do
    case hosted_account(engine, person) do
      %{agent_connected: true} ->
        engine

      %{account_ref: ref} = account ->
        next = if kind == "agent", do: true, else: nil

        if Map.get(account, :agent_connected) == next do
          engine
        else
          account = account |> Map.delete(:account_ref) |> Map.put(:agent_connected, next)
          put_row(engine, :hosted_accounts, ref, account)
        end

      nil ->
        engine
    end
  end

  @doc false
  # While a lock holds the account, delivery stays stopped and the billing state
  # is only remembered, to come back to when the last lock is lifted.
  def set_hosted_delivery_state(%__MODULE__{} = engine, person, target_state)
      when target_state in ["STOPPED", "RESTORED"] do
    case hosted_account(engine, person) do
      %{locks: [_ | _]} = account ->
        {:ok, put_hosted_account(engine, Map.put(account, :billing_stopped, target_state == "STOPPED")),
         target_state}

      %{} ->
        {:ok, set_delivery_state(engine, person, target_state), target_state}

      nil ->
        {:error, :unknown_person}
    end
  end

  def set_hosted_delivery_state(%__MODULE__{}, _person, _target_state),
    do: {:error, :invalid_state}

  @doc false
  def set_delivery_state(%__MODULE__{} = engine, person, target_state)
      when target_state in ["STOPPED", "RESTORED"] do
    if Map.get(engine.delivery_states, person) == target_state,
      do: engine,
      else: put_row(engine, :delivery_states, person, target_state)
  end

  @doc false
  def delivery_stopped?(%__MODULE__{} = engine, person),
    do: Map.get(engine.delivery_states, person) == "STOPPED"

  @doc """
  Whether a person of a self-hosted Server is locked out, so may not sign in by
  any method. Their owner key has no authority until they are let back in. A
  paused hosted account is not locked out: it can still sign in.
  """
  def locked_out?(%__MODULE__{} = engine, person) do
    case hosted_account(engine, person) do
      nil -> delivery_stopped?(engine, person)
      account -> Map.get(account, :locks, []) != []
    end
  end

  @hosted_lock_sources ["administrator", "company"]

  @doc """
  Sets or lifts one source's lock on a hosted account. Each source holds and lifts
  only its own. The account is locked out while any source holds it: it may not
  sign in, and its delivery stops. The billing state is kept apart: lifting the
  last lock restores delivery only when billing has not stopped it.
  """
  def set_hosted_lock(engine, person, source, locked?, contact \\ :unchanged)

  def set_hosted_lock(%__MODULE__{} = engine, person, source, locked?, contact)
      when source in @hosted_lock_sources and is_boolean(locked?) do
    case hosted_account(engine, person) do
      nil ->
        {:error, :unknown_person}

      account ->
        held = Map.get(account, :locks, [])

        next =
          if locked?, do: Enum.uniq(Enum.sort([source | held])), else: List.delete(held, source)

        locked = apply_hosted_lock(engine, person, account, held, next)

        locked =
          if source == "company", do: put_company_contact(locked, person, contact), else: locked

        {:ok, if(locked?, do: withdraw_browser_sign_ins(locked, person), else: locked), next}
    end
  end

  def set_hosted_lock(%__MODULE__{}, _person, _source, _locked?, _contact),
    do: {:error, :invalid_request}

  defp put_company_contact(engine, _person, :unchanged), do: engine

  defp put_company_contact(engine, person, {:replace, contact}) do
    account = hosted_account(engine, person)

    account =
      if contact,
        do: Map.put(account, "company_sign_in_contact", contact),
        else: Map.delete(account, "company_sign_in_contact")

    put_hosted_account(engine, account)
  end

  # Sign-in links issued before a lock do not wait to revive when it lifts.
  defp withdraw_browser_sign_ins(engine, person) do
    engine.browser_sign_ins
    |> Enum.filter(fn {_, item} -> item.person == person end)
    |> Enum.reduce(engine, fn {hash, _}, acc -> delete_row(acc, :browser_sign_ins, hash) end)
  end

  defp apply_hosted_lock(engine, _person, _account, held, held), do: engine

  defp apply_hosted_lock(engine, person, account, [], [_ | _] = next) do
    account
    |> Map.merge(%{locks: next, billing_stopped: delivery_stopped?(engine, person)})
    |> then(&put_hosted_account(engine, &1))
    |> set_delivery_state(person, "STOPPED")
  end

  defp apply_hosted_lock(engine, person, account, _held, []) do
    stopped = Map.get(account, :billing_stopped, false)

    engine
    |> put_hosted_account(Map.drop(account, [:locks, :billing_stopped]))
    |> set_delivery_state(person, if(stopped, do: "STOPPED", else: "RESTORED"))
  end

  defp apply_hosted_lock(engine, _person, account, _held, next),
    do: put_hosted_account(engine, %{account | locks: next})

  @doc "The sources holding a hosted account, sorted, and whether billing has stopped it."
  def hosted_lock_state(%__MODULE__{} = engine, person) do
    case hosted_account(engine, person) do
      nil ->
        {:error, :unknown_person}

      account ->
        locks = Map.get(account, :locks, [])

        billing_stopped =
          if locks == [],
            do: delivery_stopped?(engine, person),
            else: Map.get(account, :billing_stopped, false)

        {:ok, %{locks: locks, billing_stopped: billing_stopped}}
    end
  end

  defp put_hosted_account(engine, %{account_ref: ref} = account),
    do: put_row(engine, :hosted_accounts, ref, Map.delete(account, :account_ref))

  @doc "The server-held owner key a hosted account acts under; nil for any other person."
  def hosted_owner_key(%__MODULE__{} = engine, person) do
    case {hosted_account(engine, person), Map.get(engine.owners, person)} do
      {%{}, %{key: key}} -> key
      _ -> nil
    end
  end

  @doc false
  def set_algorithm_choice(%__MODULE__{} = engine, person, algorithm)
      when algorithm in ["baseline", "jev-set"] do
    if Map.has_key?(engine.persons, person) do
      if Map.get(engine.algorithm_choices, person, "baseline") == algorithm do
        {:ok, engine}
      else
        {:ok, put_row(engine, :algorithm_choices, person, algorithm)}
      end
    else
      {:error, :not_found}
    end
  end

  def set_algorithm_choice(%__MODULE__{}, _person, _algorithm), do: {:error, :unknown_algorithm}

  @doc false
  def set_jev_connection(%__MODULE__{} = engine, endpoint, model) do
    {:ok, engine |> put_field(:jev_endpoint, endpoint) |> put_field(:jev_model, model)}
  end

  @doc """
  Return the designated test person to having no devices, pending requests or
  open invitations. Only a person whose account record is durably marked as the
  test account can be reset; the person, its owner key and its sign-ins remain.
  """
  def hosted_test_reset(%__MODULE__{} = engine, person) do
    case hosted_account(engine, person) do
      %{test: true} ->
        keys =
          engine.devices
          |> Enum.filter(fn {_key, device} -> device.person == person end)
          |> Enum.map(fn {key, _} -> key end)
          |> MapSet.new()

        pending_codes =
          engine.pending_enrollments
          |> Enum.filter(fn {_code, item} -> item.person == person end)
          |> Enum.map(fn {code, _} -> code end)

        history_codes =
          engine.pending_history
          |> Enum.filter(fn {_code, item} -> Map.get(item, :person) == person end)
          |> Enum.map(fn {code, _} -> code end)

        invitations =
          engine.join_invitations
          |> Enum.filter(fn {_hash, invite} -> invite.person == person end)
          |> Enum.map(fn {hash, _} -> hash end)

        retained? = fn
          {^person, key} -> not MapSet.member?(keys, key)
          {^person, key, _} -> not MapSet.member?(keys, key)
          _ -> true
        end

        drop = fn map -> Map.filter(map, fn {k, _} -> retained?.(k) end) end

        cond do
          Enum.any?(engine.agents, fn {_, agent} -> agent.person == person end) or
            Enum.any?(engine.messages, fn {{p, _, _}, _} -> p == person end) or
            Enum.any?(engine.uploads, fn {_, upload} -> upload.person == person end) or
              Enum.any?(engine.origin_feeds, fn {{p, _}, _} -> p == person end) ->
            {:error, :not_resettable}

          true ->
            next =
              engine
              |> replace_rows(:devices, Map.drop(engine.devices, MapSet.to_list(keys)))
              |> replace_rows(
                :pending_enrollments,
                Map.drop(engine.pending_enrollments, pending_codes)
              )
              |> replace_rows(:pending_history, Map.drop(engine.pending_history, history_codes))
              |> replace_rows(:join_invitations, Map.drop(engine.join_invitations, invitations))
              |> replace_rows(:push_bindings, drop.(engine.push_bindings))
              |> replace_rows(:sender_grants, drop.(engine.sender_grants))
              |> replace_rows(:subscriptions, drop.(engine.subscriptions))
              |> replace_rows(:cursors, drop.(engine.cursors))
              |> replace_rows(:conversation_cursors, drop.(engine.conversation_cursors))
              |> replace_members(
                :conversation_opened,
                MapSet.filter(engine.conversation_opened, retained?)
              )
              |> replace_rows(:receipts, drop.(engine.receipts))
              |> replace_rows(:source_report_grants, drop.(engine.source_report_grants))
              |> replace_rows(
                :enrollment_read_grants,
                Map.filter(engine.enrollment_read_grants, fn {_, grant} ->
                  not (grant.person == person and MapSet.member?(keys, grant.connector))
                end)
              )

            {:ok, next, MapSet.to_list(keys)}
        end

      _ ->
        {:error, :not_test_account}
    end
  end

  defp hosted_account_ref?(ref),
    do:
      is_binary(ref) and byte_size(ref) >= 1 and String.valid?(ref) and
        not Regex.match?(~r/[\s\p{C}]/u, ref)

  defp hosted_label?(label),
    do:
      is_binary(label) and byte_size(label) >= 1 and String.valid?(label) and
        String.trim(label) != "" and not Regex.match?(~r/\p{C}/u, label)

  @doc "Local-operator recovery preserves person identity and retires the old key forever."
  def operator_recover(%__MODULE__{} = engine, person, new_key) do
    case Map.get(engine.owners, person) do
      %{key: old_key, revision: revision} = owner ->
        if hex_key?(new_key) and not principal_key_used?(engine, new_key) do
          {:ok,
           engine
           |> put_row(:owners, person, %{owner | key: new_key, revision: revision + 1})
           |> put_member(:retired_owner_keys, old_key)
           |> replace_rows(
             :browser_sign_ins,
             Map.reject(engine.browser_sign_ins, fn {_, sign_in} ->
               Map.get(sign_in, :person) == person
             end)
           )
           |> replace_rows(
             :join_invitations,
             Map.reject(engine.join_invitations, fn {_, invitation} ->
               Map.get(invitation, :person) == person
             end)
           )}
        else
          {:error, :key_in_use}
        end

      _ ->
        {:error, :not_found}
    end
  end

  def owner_revision(%__MODULE__{} = engine, person, key) do
    case Map.get(engine.owners, person) do
      %{key: ^key, revision: revision} ->
        if locked_out?(engine, person), do: {:error, :forbidden}, else: {:ok, revision}

      _ ->
        {:error, :forbidden}
    end
  end

  @doc "Record an inert maintainer grant under the target person's current owner."
  def owner_grant_maintainer(engine, person, owner_key, grant_id, grantee, scopes, now_ms) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         true <-
           Message.uuid_v4?(grant_id) and Map.has_key?(engine.persons, grantee),
         true <-
           is_list(scopes) and scopes != [] and length(scopes) <= 4 and
             Enum.all?(scopes, &MapSet.member?(@maintainer_scopes, &1)) and
             length(Enum.uniq(scopes)) == length(scopes),
         true <- is_integer(now_ms) and now_ms > 0 do
      grant = %{
        target_person: person,
        grantee_person: grantee,
        scopes: MapSet.new(scopes),
        granted_at: now_ms,
        revoked_at: nil,
        granted_by: owner_key,
        revoked_by: nil
      }

      case Map.get(engine.maintainer_grants, grant_id) do
        nil ->
          {:ok, put_row(engine, :maintainer_grants, grant_id, grant)}

        %{target_person: ^person, grantee_person: ^grantee, scopes: existing, revoked_at: nil}
        when existing == grant.scopes ->
          {:ok, engine}

        _ ->
          {:error, :not_found}
      end
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :invalid_grant}
    end
  end

  @doc "Tombstone an inert maintainer grant; its ID is never reusable."
  def owner_revoke_maintainer(engine, person, owner_key, grant_id, now_ms) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         %{target_person: ^person} = grant <- Map.get(engine.maintainer_grants, grant_id),
         true <- is_integer(now_ms) and now_ms >= grant.granted_at do
      if is_integer(grant.revoked_at) do
        {:ok, engine}
      else
        revoked = %{grant | revoked_at: now_ms, revoked_by: owner_key}
        {:ok, put_row(engine, :maintainer_grants, grant_id, revoked)}
      end
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  @doc "Resolve only a current owner public key; retired keys are never owners."
  def owner_identity(%__MODULE__{} = engine, key) do
    case Enum.find(engine.owners, fn {_person, owner} -> owner.key == key end) do
      {person, %{revision: revision}} ->
        if locked_out?(engine, person), do: {:error, :forbidden}, else: {:ok, person, revision}

      _ ->
        {:error, :forbidden}
    end
  end

  defp principal_key_used?(engine, key) do
    Map.has_key?(engine.devices, key) or Map.has_key?(engine.agents, key) or
      MapSet.member?(engine.retired_owner_keys, key) or
      Enum.any?(engine.owners, fn {_person, owner} -> owner.key == key end)
  end

  defp grant_snapshot(revision, actor, read, respond, revoked, action) do
    %{
      revision: revision,
      actor: actor,
      read_grants: read,
      respond_grants: respond,
      revoked: revoked,
      action: action,
      at_ms: AttentionServer.Clock.now_ms()
    }
  end

  @doc "Create a content-free pending request; only the secret hash is persisted. A waiting request does not expire."
  def pending_enroll(%__MODULE__{} = engine, cert_der, label, code, secret_hash, kind \\ nil) do
    with {:ok, key} <- DeviceIdentity.from_certificate(cert_der) do
      cond do
        kind not in [nil, "agent", "device"] or not bounded_text?(label) or not valid_code?(code) or
            not (is_binary(secret_hash) and byte_size(secret_hash) == 32) ->
          {:error, :invalid_request}

        principal_key_used?(engine, key) ->
          {:error, :key_in_use}

        Enum.any?(engine.pending_enrollments, fn {_code, item} ->
          item.key == key and item.state == :pending
        end) ->
          {:error, :key_pending}

        Map.has_key?(engine.pending_enrollments, code) or
          Map.has_key?(engine.pending_history, code) or pending_secret_used?(engine, secret_hash) ->
          {:error, :collision}

        true ->
          item = %{
            key: key,
            certificate: cert_der,
            label: label,
            secret_hash: secret_hash,
            expires_at: nil,
            status_expires_at: nil,
            state: :pending,
            person: nil,
            request_generation: 1
          }

          item = if kind, do: Map.put(item, :enrollment_kind, kind), else: item
          {:ok, put_row(engine, :pending_enrollments, code, item)}
      end
    else
      _ -> {:error, :invalid_request}
    end
  end

  @doc """
  Start again for a key that already has a waiting plain request: the same
  request and approval code are kept, the label is refreshed and the status
  secret is replaced with the new one so the caller can read the request.
  Returns `:none` when the key has no waiting plain request.
  """
  def pending_restart(%__MODULE__{} = engine, cert_der, label, secret_hash) do
    with {:ok, key} <- DeviceIdentity.from_certificate(cert_der),
         true <- bounded_text?(label),
         true <- is_binary(secret_hash) and byte_size(secret_hash) == 32,
         false <- pending_secret_used?(engine, secret_hash),
         {code, item} <-
           Enum.find(engine.pending_enrollments, fn {_code, item} ->
             item.key == key and item.state == :pending and is_nil(item.person) and
               not Map.has_key?(item, :agent_connect)
           end) do
      renewed = %{item | secret_hash: secret_hash, label: label}

      {:ok, put_row(engine, :pending_enrollments, code, renewed), code}
    else
      _ -> :none
    end
  end

  defp pending_secret_used?(engine, secret_hash) do
    Enum.any?(engine.pending_enrollments, fn {_code, item} -> item.secret_hash == secret_hash end) or
      Enum.any?(engine.pending_history, fn {_code, item} -> item.secret_hash == secret_hash end)
  end

  def pending_status(%__MODULE__{} = engine, secret_hash) do
    case find_pending_secret(engine, secret_hash) do
      {code, %{state: :approved, person: person, key: key} = item} ->
        if get_in(engine.devices, [key, :revoked]) == false do
          if Map.get(item, :joined, false) do
            {:ok, pending_response(Map.put(item, :code, code), "approved")}
          else
            {:ok,
             %{
               "state" => "approved",
               "person_id" => person,
               "device_id" => key,
               "request_generation" => Map.get(item, :request_generation, 1)
             }}
          end
        else
          {:ok, %{"state" => "revoked"}}
        end

      {_, %{state: :expired}} ->
        {:ok, %{"state" => "expired"}}

      {_, %{state: state}} when state in [:declined, :cancelled] ->
        {:ok, %{"state" => Atom.to_string(state)}}

      {code, %{state: :pending} = item} ->
        if is_nil(item.person),
          do: {:ok, %{"state" => "pending"}},
          else: {:ok, pending_response(Map.put(item, :code, code), "pending")}

      _ ->
        {:error, :not_found}
    end
  end

  defp pending_response(item, state) do
    base = %{
      "state" => state,
      "approval_code" => item.code,
      "expires_at" => item.expires_at,
      "status_expires_at" => item.status_expires_at,
      "device_id" => item.key,
      "request_generation" => Map.get(item, :request_generation, 1)
    }

    if item.person, do: Map.put(base, "person_id", item.person), else: base
  end

  @doc "Read one original secret-bound guided request again with the same certificate."
  def pending_resume(engine, secret_hash, cert_der) do
    with {:ok, key} <- DeviceIdentity.from_certificate(cert_der),
         {code, item} <- find_pending_secret(engine, secret_hash),
         true <- item.key == key do
      cond do
        Map.get(item, :joined, false) != true or is_nil(item.person) ->
          {:error, :not_found}

        item.state == :expired ->
          {:error, :not_found}

        item.state != :pending ->
          case item.state do
            :approved ->
              if get_in(engine.devices, [key, :revoked]) == false,
                do: {:ok, engine, pending_response(Map.put(item, :code, code), "approved")},
                else: {:ok, engine, %{"state" => "revoked"}}

            state when state in [:cancelled, :declined] ->
              {:ok, engine, %{"state" => Atom.to_string(state)}}

            _ ->
              {:error, :not_found}
          end

        not Map.has_key?(engine.persons, item.person) ->
          {:error, :not_found}

        principal_key_used?(engine, key) ->
          {:error, :conflict}

        true ->
          {:ok, engine, pending_response(Map.put(item, :code, code), "pending")}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  def pending_lookup(%__MODULE__{} = engine, person, owner_key, code) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         item when not is_nil(item) <-
           Map.get(engine.pending_enrollments, code) || Map.get(engine.pending_history, code),
         true <- is_nil(Map.get(item, :person)) or item.person == person do
      case item do
        %{state: :pending} ->
          {:ok,
           %{
             label: item.label,
             key: item.key,
             expires_at: item.expires_at
           }}

        %{state: :approved, person: ^person, approved_by: ^owner_key} ->
          {:ok, %{label: item.label, key: item.key, expires_at: item.expires_at}}

        _ ->
          {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  def pending_approve(
        %__MODULE__{} = engine,
        person,
        owner_key,
        code,
        expected_key,
        expected_expires_at,
        _sender_grants,
        now_ms,
        connection_name \\ nil
      ) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         {:ok, :expected} <-
           if(
             hex_key?(expected_key) and
               (is_nil(expected_expires_at) or is_integer(expected_expires_at)),
             do: {:ok, :expected},
             else: {:error, :invalid_expected_binding}
           ),
         item when not is_nil(item) <-
           Map.get(engine.pending_enrollments, code) || Map.get(engine.pending_history, code) do
      cond do
        not is_nil(Map.get(item, :person)) and item.person != person ->
          {:error, :not_found}

        item.key != expected_key or item.expires_at != expected_expires_at ->
          {:error, :not_found}

        item.state == :approved and get_in(engine.devices, [item.key, :revoked]) == true ->
          {:error, :revoked}

        item.state == :approved and item.person == person and
            item.approved_by == owner_key ->
          {:ok, engine, item.key}

        item.state == :approved ->
          {:error, :not_found}

        item.state == :expired ->
          {:error, :expired}

        item.state in [:declined, :cancelled] ->
          {:error, item.state}

        principal_key_used?(engine, item.key) ->
          {:error, :key_in_use}

        true ->
          label = connection_name(connection_name) || item.label

          with {:ok, enrolled} <- setup_device(engine, person, item.key),
               enrolled <- put_device_metadata(enrolled, item.key, label, now_ms),
               granted <-
                 mark_agent_connection(
                   enrolled,
                   item.key,
                   agent_enrollment?(Map.get(item, :enrollment_kind))
                 ) do
            receipt = %{
              state: :approved,
              secret_hash: item.secret_hash,
              person: person,
              key: item.key,
              label: label,
              expires_at: item.expires_at,
              status_expires_at: item.status_expires_at,
              approved_by: owner_key,
              request_generation: item.request_generation,
              joined: Map.get(item, :joined, false)
            }

            receipt = Map.merge(receipt, Map.take(item, [:agent_connect]))

            {:ok,
             granted
             |> record_agent_enrollment(person, Map.get(item, :enrollment_kind))
             |> delete_row(:pending_enrollments, code)
             |> put_row(:pending_history, code, receipt), item.key}
          end
      end
    else
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, :invalid_expected_binding} -> {:error, :invalid_expected_binding}
      _ -> {:error, :not_found}
    end
  end

  defp find_pending_secret(engine, secret_hash) do
    Enum.find(engine.pending_enrollments, fn {_code, item} -> item.secret_hash == secret_hash end) ||
      Enum.find(engine.pending_history, fn {_code, item} -> item.secret_hash == secret_hash end)
  end

  def pending_decline(engine, person, owner_key, code, expected_key, expected_deadline) do
    with {:ok, _} <- owner_revision(engine, person, owner_key),
         %{state: :pending, person: ^person} = item <- Map.get(engine.pending_enrollments, code),
         true <- item.key == expected_key and item.expires_at == expected_deadline do
      receipt = %{
        state: :declined,
        person: person,
        key: item.key,
        label: item.label,
        secret_hash: item.secret_hash,
        expires_at: item.expires_at,
        status_expires_at: item.status_expires_at,
        declined_by: owner_key,
        joined: Map.get(item, :joined, false)
      }

      receipt = Map.merge(receipt, Map.take(item, [:agent_connect]))

      {:ok,
       engine
       |> delete_row(:pending_enrollments, code)
       |> put_row(:pending_history, code, receipt)}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  @doc "Cancel only the exact secret-bound pending request; an already committed approval wins."
  def pending_cancel(engine, secret_hash, code, expected_key, expected_deadline) do
    with {current_code, item} <- find_pending_secret(engine, secret_hash),
         true <- item.key == expected_key do
      cond do
        item.state == :pending and
            (code != current_code or expected_deadline != item.expires_at) ->
          {:error, :stale_request,
           pending_response(Map.put(item, :code, current_code), "pending")}

        item.state != :pending ->
          cond do
            item.state == :approved and Map.get(item, :joined, false) and
                get_in(engine.devices, [item.key, :revoked]) == false ->
              {:ok, engine, pending_response(Map.put(item, :code, current_code), "approved")}

            item.state == :approved and Map.get(item, :joined, false) ->
              {:ok, engine, %{"state" => "revoked"}}

            item.state in [:cancelled, :declined] and Map.get(item, :joined, false) ->
              {:ok, engine, %{"state" => Atom.to_string(item.state)}}

            true ->
              with {:ok, status} <- pending_status(engine, secret_hash),
                   do: {:ok, engine, status}
          end

        true ->
          receipt =
            Map.take(item, [
              :person,
              :key,
              :label,
              :secret_hash,
              :expires_at,
              :status_expires_at,
              :joined,
              :agent_connect
            ])

          receipt = Map.put(receipt, :state, :cancelled)

          next =
            engine
            |> delete_row(:pending_enrollments, code)
            |> put_row(:pending_history, code, receipt)

          {:ok, next, %{"state" => "cancelled"}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  # The connection name the owner chose at approval: the Devices label and
  # the connection's via label. Blank keeps the name the request sent.
  defp connection_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp connection_name(_name), do: nil

  @agent_marker "agent_connection"

  # Which approvals are agent connections:
  # - The request's enrollment_kind decides when it is present: "agent" is an
  #   agent connection, "device" (phones since 2026-12-01) is not.
  # - A request without a kind is an agent connection. Every Agent CLI up to
  #   0.2.14 sends no kind and must keep working. An older phone build sends
  #   none either, so the Server cannot tell the two apart; before this
  #   marker, such a phone was approved with sender IDs (required under S1)
  #   and was treated as an agent the same way.
  defp agent_enrollment?("device"), do: false
  defp agent_enrollment?(_kind), do: true

  defp mark_agent_connection(engine, _key, false), do: engine

  # The marker is a string key so the stored device term holds no atom an
  # older Server lacks; 0.2.42 and earlier can still open the store.
  defp mark_agent_connection(engine, key, true) do
    case Map.fetch(engine.devices, key) do
      {:ok, %{@agent_marker => true}} -> engine
      {:ok, device} -> put_row(engine, :devices, key, Map.put(device, @agent_marker, true))
      :error -> engine
    end
  end

  @doc """
  The retired `/v2/me` `sender_names` for a connection: an agent connection's
  stored grants if it has any, otherwise `["app:agent/"]`; nothing for other
  connections. Older Agent CLI setup needs a non-empty list; the Server
  attaches no meaning to it.
  """
  def legacy_sender_names(true, grants) do
    case grants |> Enum.uniq() |> Enum.sort() do
      [] -> ["app:agent/"]
      names -> names
    end
  end

  def legacy_sender_names(_agent?, _grants), do: []

  @doc """
  Whether a certificate device was approved as an agent connection. Devices
  approved before the marker existed get it from `backfill_agent_connections/1`.
  """
  def agent_connection?(%__MODULE__{} = engine, person, key) do
    match?(%{:person => ^person, @agent_marker => true}, Map.get(engine.devices, key))
  end

  @doc """
  Marks every device that holds a sender grant as an agent connection. Sender
  grants used to double as that marker; this carries it over once.
  """
  def backfill_agent_connections(%__MODULE__{} = engine) do
    Enum.reduce(engine.sender_grants, engine, fn {{person, key}, patterns}, acc ->
      case Map.get(acc.devices, key) do
        %{person: ^person} = device when not is_map_key(device, @agent_marker) ->
          if MapSet.size(patterns) > 0, do: mark_agent_connection(acc, key, true), else: acc

        _ ->
          acc
      end
    end)
  end

  defp put_device_metadata(engine, key, label, now) do
    device = Map.fetch!(engine.devices, key)

    put_row(engine, :devices, key, Map.merge(device, %{label: label, enrolled_at: now}))
  end

  @doc "A proved TLS device key removes only itself; retained revoked keys support lost-reply retry."
  def device_remove(engine, verified_key) do
    with %{person: person} <- Map.get(engine.devices, verified_key),
         {:ok, next} <- revoke_device(engine, verified_key) do
      {:ok, next,
       %{
         "state" => "removed",
         "person_id" => person,
         "device_id" => verified_key,
         "enrollment_revision" => next.devices[verified_key].enrollment_revision
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  defp valid_code?(code),
    do: is_binary(code) and Regex.match?(~r/\A[A-Z2-7]{10}\z/, code)

  @doc "Owner-scoped device revocation; cross-person and absent keys are indistinguishable."
  def owner_revoke_device(%__MODULE__{} = engine, person, owner_key, device_key) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         %{person: ^person} <- Map.get(engine.devices, device_key) do
      revoke_device(engine, device_key)
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  def owner_set_focus_permissions(
        %__MODULE__{} = engine,
        person,
        owner_key,
        device_key,
        see_focus,
        push_view
      )
      when is_boolean(see_focus) and is_boolean(push_view) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         %{person: ^person, revoked: false} = device <- Map.get(engine.devices, device_key) do
      updated =
        device
        |> Map.put(:see_focus, see_focus)
        |> Map.put(:push_view, push_view)

      {:ok, put_row(engine, :devices, device_key, updated)}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  def owner_set_focus_permissions(_, _, _, _, _, _), do: {:error, :invalid_field}

  def owner_grant_sender(%__MODULE__{} = engine, person, owner_key, device_key, pattern) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         %{person: ^person, revoked: false} <- Map.get(engine.devices, device_key),
         true <- Message.sender_id?(pattern) and pattern != @hosted_notice_sender do
      setup_sender(engine, device_key, pattern)
    else
      {:error, :forbidden} -> {:error, :forbidden}
      false -> {:error, :invalid_sender}
      _ -> {:error, :not_found}
    end
  end

  def owner_revoke_sender(%__MODULE__{} = engine, person, owner_key, device_key, pattern) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         %{person: ^person} <- Map.get(engine.devices, device_key),
         true <- Message.sender_id?(pattern) do
      grants = Map.get(engine.sender_grants, {person, device_key}, MapSet.new())

      if MapSet.member?(grants, pattern) do
        {:ok,
         put_row(engine, :sender_grants, {person, device_key}, MapSet.delete(grants, pattern))}
      else
        {:error, :not_found}
      end
    else
      {:error, :forbidden} -> {:error, :forbidden}
      false -> {:error, :invalid_sender}
      _ -> {:error, :not_found}
    end
  end

  def owner_grant_enrollment_read(
        %__MODULE__{} = engine,
        person,
        owner_key,
        connector,
        grant_id,
        source,
        target
      ) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key) do
      case grant_enrollment_read(engine, person, connector, grant_id, source, target, owner_key) do
        {:ok, next} -> {:ok, next}
        {:error, :grant_conflict} -> {:error, :grant_conflict}
        _ -> {:error, :not_found}
      end
    end
  end

  def owner_revoke_enrollment_read(%__MODULE__{} = engine, person, owner_key, grant_id) do
    with {:ok, _revision} <- owner_revision(engine, person, owner_key),
         do: revoke_enrollment_read(engine, person, grant_id)
  end

  def setup_device(%__MODULE__{} = engine, person, key)
      when is_binary(key) and key != "" do
    cond do
      not Map.has_key?(engine.persons, person) ->
        {:error, :unknown_person}

      principal_key_used?(engine, key) ->
        {:error, :key_in_use}

      true ->
        {:ok,
         engine
         |> put_row(:devices, key, %{
           person: person,
           revoked: false,
           enrollment_revision: 1,
           label: nil,
           enrolled_at: nil,
           see_focus: false,
           push_view: false
         })
         |> put_row(:subscriptions, {person, key}, %{revision: 0, senders: MapSet.new()})
         |> put_row(:cursors, {person, key}, 0)}
    end
  end

  def setup_device(_, _, _), do: {:error, :invalid_device}

  @doc "Trusted local fixture principal for testing historical agent-winner projection only."
  def setup_agent_fixture(%__MODULE__{} = engine, person, id, key, sender_ids) do
    cond do
      not Map.has_key?(engine.persons, person) ->
        {:error, :unknown_person}

      not Message.uuid_v4?(id) ->
        {:error, :invalid_agent_id}

      not (is_binary(key) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key)) ->
        {:error, :invalid_agent_key}

      principal_key_used?(engine, key) ->
        {:error, :key_in_use}

      Enum.any?(engine.agents, fn {_key, agent} -> agent.id == id end) ->
        {:error, :id_in_use}

      not (is_list(sender_ids) and sender_ids != [] and
               Enum.all?(sender_ids, &(Message.sender_id?(&1) and &1 != @hosted_notice_sender))) ->
        {:error, :invalid_senders}

      true ->
        agent = %{
          person: person,
          id: id,
          senders: MapSet.new(sender_ids),
          read_grants: MapSet.new(),
          respond_grants: MapSet.new(),
          grant_revision: 1,
          granted_by: nil,
          grant_history: [grant_snapshot(1, nil, MapSet.new(), MapSet.new(), false, "fixture")],
          revoked: false,
          enrollment_revision: 1
        }

        {:ok, put_row(engine, :agents, key, agent)}
    end
  end

  def fixture_agent_answer(%__MODULE__{} = engine, key, frame) do
    frame = Map.drop(frame, ~w(deliberate intent_ref))

    case Map.get(engine.agents, key) do
      %{person: person, id: id, senders: senders, revoked: false} ->
        target = {person, frame["sender_id"], frame["message_id"]}

        cond do
          frame["type"] != "answer" ->
            failure("invalid_field", "type")

          not MapSet.member?(senders, frame["sender_id"]) ->
            failure("forbidden")

          not (is_integer(frame["acceptance_seq"]) and frame["acceptance_seq"] > 0) ->
            failure("invalid_field", "acceptance_seq")

          get_in(engine.messages, [target, :accepted_seq]) != frame["acceptance_seq"] ->
            failure("stale_target")

          true ->
            terminal(engine, %{person: person, key: key, id: id, kind: :agent}, frame, true)
        end

      _ ->
        failure("forbidden")
    end
  end

  def setup_sender(%__MODULE__{} = engine, key, pattern) do
    with {:ok, %{person: person}} <- principal(engine, key),
         true <- Message.sender_id?(pattern) and pattern != @hosted_notice_sender do
      grants =
        Map.update(
          engine.sender_grants,
          {person, key},
          MapSet.new([pattern]),
          &MapSet.put(&1, pattern)
        )

      {:ok,
       engine
       |> put_row(:sender_grants, {person, key}, Map.fetch!(grants, {person, key}))
       |> mark_agent_connection(key, true)}
    else
      _ -> {:error, :forbidden}
    end
  end

  @doc "Classifies who started an uncommitted file group: an agent connection or a person's client."
  def upload_source(%__MODULE__{} = engine, person, device, sender, message_id) do
    case Map.get(engine.messages, {person, sender, message_id}) do
      %{origin: ^device} ->
        :agent

      %{origin: _other} ->
        :client

      nil ->
        if agent_connection?(engine, person, device) or
             match?(%{person: ^person}, Map.get(engine.agents, device)),
           do: :agent,
           else: :client
    end
  end

  # Removing a connector connection revokes its grant, as revoking the grant
  # removes the connection.
  defp revoke_connector_grant(engine, nil), do: engine

  defp revoke_connector_grant(engine, id) do
    case Map.get(engine.connector_grants, id) do
      %{revoked: false} = grant -> put_row(engine, :connector_grants, id, %{grant | revoked: true})
      _ -> engine
    end
  end

  def revoke_device(%__MODULE__{} = engine, key) do
    case Map.fetch(engine.devices, key) do
      {:ok, device} ->
        if device.revoked do
          {:ok, engine}
        else
          updated = %{device | revoked: true, enrollment_revision: device.enrollment_revision + 1}
          binding_key = {device.person, key}
          binding = Map.get(engine.push_bindings, binding_key)
          revision = if binding, do: binding.revision + 1, else: 1

          {:ok,
           engine
           |> put_row(:devices, key, updated)
           |> put_row(:push_bindings, binding_key, canceled_push_binding(revision))
           |> revoke_connector_grant(AttentionServer.ConnectorGrants.connection_grant(device))}
        end

      :error ->
        {:error, :unknown_device}
    end
  end

  @doc "Trusted local fixture revocation for a registered agent key; not an agent service."
  def revoke_agent_fixture(%__MODULE__{} = engine, key) do
    case Map.fetch(engine.agents, key) do
      {:ok, agent} ->
        if agent.revoked do
          {:ok, engine}
        else
          next_revision = agent.grant_revision + 1

          updated = %{
            agent
            | revoked: true,
              enrollment_revision: agent.enrollment_revision + 1,
              grant_revision: next_revision,
              grant_history:
                agent.grant_history ++
                  [
                    grant_snapshot(
                      next_revision,
                      agent.granted_by,
                      agent.read_grants,
                      agent.respond_grants,
                      true,
                      "fixture_revoke"
                    )
                  ]
          }

          {:ok, put_row(engine, :agents, key, updated)}
        end

      :error ->
        {:error, :unknown_agent}
    end
  end

  @doc "Trusted owner-management fixture: one exact connector/source/target disclosure grant."
  def grant_enrollment_read(
        %__MODULE__{} = engine,
        person,
        connector,
        grant_id,
        source,
        target,
        issuer
      ) do
    proposed = %{
      person: person,
      connector: connector,
      source_instance_id: source,
      target: target,
      issuer: issuer,
      revoked: false
    }

    cond do
      not (Message.uuid_v4?(grant_id) and bounded_text?(source) and bounded_text?(issuer)) ->
        {:error, :invalid_grant}

      not valid_target?(target) ->
        {:error, :invalid_target}

      true ->
        case Map.get(engine.enrollment_read_grants, grant_id) do
          nil ->
            cond do
              not hex_key?(connector) or get_in(engine.devices, [connector, :person]) != person or
                  get_in(engine.devices, [connector, :revoked]) != false ->
                {:error, :invalid_connector}

              not match?({:ok, :active, _}, target_record(engine, person, target)) ->
                {:error, :invalid_target}

              true ->
                {:ok, put_row(engine, :enrollment_read_grants, grant_id, proposed)}
            end

          ^proposed ->
            {:ok, engine}

          _ ->
            {:error, :grant_conflict}
        end
    end
  end

  @doc "Trusted owner-management fixture revocation; a revoked grant ID is never revived."
  def revoke_enrollment_read(%__MODULE__{} = engine, person, grant_id) do
    case Map.get(engine.enrollment_read_grants, grant_id) do
      %{person: ^person, revoked: false} = grant ->
        {:ok, put_row(engine, :enrollment_read_grants, grant_id, %{grant | revoked: true})}

      %{person: ^person, revoked: true} ->
        {:ok, engine}

      _ ->
        {:error, :not_found}
    end
  end

  @doc "Trusted local fixture seam: install a recorded source-owner delegation for one origin."
  def grant_source_report(%__MODULE__{} = engine, person, key, source, senders, delegation_ref) do
    with {:ok, %{person: ^person}} <- principal(engine, key),
         true <- bounded_text?(source) and bounded_text?(delegation_ref),
         true <- is_list(senders) and senders != [] and Enum.all?(senders, &Message.sender_id?/1) do
      grant = %{senders: MapSet.new(senders), delegation_ref: delegation_ref, revoked: false}

      {:ok, put_row(engine, :source_report_grants, {person, key, source}, grant)}
    else
      _ -> {:error, :forbidden}
    end
  end

  def revoke_source_report(%__MODULE__{} = engine, person, key, source) do
    case Map.get(engine.source_report_grants, {person, key, source}) do
      nil ->
        {:error, :not_found}

      grant ->
        {:ok,
         put_row(engine, :source_report_grants, {person, key, source}, %{
           grant
           | revoked: true
         })}
    end
  end

  if Mix.env() == :test do
    @doc """
    Handles one newline-terminated JSON request from a previously verified peer.
    Inactive/unknown keys are refused before parsing, as TLS admission would do.
    """
    def request_line(%__MODULE__{} = engine, key, raw) do
      request_line(engine, key, raw, AttentionServer.Clock.now_ms())
    end

    def request_line(%__MODULE__{} = engine, key, raw, request_at) when is_integer(request_at) do
      with {:ok, principal} <- principal(engine, key) do
        case JSON.decode_line_for_ui1_admission(raw) do
          {:ok, value} ->
            request_value(engine, principal, value, request_at)

          {:error, :bad_frame} ->
            {engine,
             {:ok, JSON.encode!(%{"v" => 1, "type" => "error", "reason" => "bad_frame"}) <> "\n"}}
        end
      else
        _ -> {engine, {:error, :forbidden}}
      end
    end

    @doc false
    def request_line_with_touches(%__MODULE__{} = engine, key, raw, request_at) do
      with_touches(engine, &request_line(&1, key, raw, request_at))
    end
  end

  @doc false
  def with_touches(%__MODULE__{} = engine, transition) do
    {next, reply} = transition.(%{engine | touched_keys: MapSet.new()})
    {%{next | touched_keys: nil}, reply, next.touched_keys}
  end

  @doc false
  def put_row(%__MODULE__{} = engine, field, key, value) do
    rows = Map.fetch!(engine, field)
    next = Map.replace!(engine, field, Map.put(rows, key, value))

    if is_nil(engine.touched_keys) or Map.fetch(rows, key) === {:ok, value},
      do: next,
      else: touch_fact(next, {:row, field, key})
  end

  @doc false
  def delete_row(%__MODULE__{} = engine, field, key) do
    rows = Map.fetch!(engine, field)

    if Map.has_key?(rows, key) do
      engine
      |> Map.replace!(field, Map.delete(rows, key))
      |> touch_fact({:row, field, key})
    else
      engine
    end
  end

  @doc false
  def put_member(%__MODULE__{} = engine, field, key) do
    members = Map.fetch!(engine, field)

    if MapSet.member?(members, key),
      do: engine,
      else:
        engine
        |> Map.replace!(field, MapSet.put(members, key))
        |> touch_fact({:member, field, key})
  end

  @doc false
  # Replaces a whole row field for bulk changes and touches each key whose
  # value changed. The comparison runs only while touches are tracked.
  def replace_rows(%__MODULE__{touched_keys: nil} = engine, field, rows),
    do: Map.replace!(engine, field, rows)

  def replace_rows(%__MODULE__{} = engine, field, rows) do
    old = Map.fetch!(engine, field)

    changed =
      Enum.reduce(rows, MapSet.new(), fn {key, value}, acc ->
        if Map.fetch(old, key) === {:ok, value}, do: acc, else: MapSet.put(acc, key)
      end)

    changed =
      Enum.reduce(old, changed, fn {key, _}, acc ->
        if Map.has_key?(rows, key), do: acc, else: MapSet.put(acc, key)
      end)

    Enum.reduce(changed, Map.replace!(engine, field, rows), &touch_fact(&2, {:row, field, &1}))
  end

  @doc false
  def replace_members(%__MODULE__{touched_keys: nil} = engine, field, members),
    do: Map.replace!(engine, field, members)

  def replace_members(%__MODULE__{} = engine, field, members) do
    old = Map.fetch!(engine, field)
    changed = MapSet.union(MapSet.difference(old, members), MapSet.difference(members, old))

    Enum.reduce(
      changed,
      Map.replace!(engine, field, members),
      &touch_fact(&2, {:member, field, &1})
    )
  end

  @doc false
  def put_field(%__MODULE__{} = engine, field, value) do
    if Map.fetch!(engine, field) === value,
      do: engine,
      else: engine |> Map.replace!(field, value) |> touch_fact({:field, field})
  end

  @doc false
  # Feeds are saved as separate facts: the high position, each entry, and each
  # delivery acknowledgement or advisory receipt. A missing feed starts empty.
  def put_feed_fact(%__MODULE__{} = engine, {family, scope, fact} = address, value) do
    {field, empty} = feed_field(family)
    feeds = Map.fetch!(engine, field)
    feed = Map.get(feeds, scope, empty)
    next = Map.replace!(engine, field, Map.put(feeds, scope, write_fact(feed, family, fact, value)))

    touch_fact(next, address)
  end

  @doc false
  # Removes a whole feed. Facts are only ever removed with their feed.
  def delete_feed(%__MODULE__{} = engine, family, scope) do
    {field, _empty} = feed_field(family)

    case Map.pop(Map.fetch!(engine, field), scope) do
      {nil, _feeds} ->
        engine

      {feed, feeds} ->
        facts =
          [:high] ++
            Enum.map(Map.keys(feed.entries), &{:entry, &1}) ++
            Enum.map(Map.keys(Map.get(feed, :delivery_acks, %{})), &{:delivery_ack, &1}) ++
            Enum.map(Map.get(feed, :receipts, []), &{:receipt, &1})

        Enum.reduce(
          facts,
          Map.replace!(engine, field, feeds),
          &touch_fact(&2, {family, scope, &1})
        )
    end
  end

  defp feed_field(:origin_feed), do: {:origin_feeds, %{high: 0, entries: %{}}}

  defp feed_field(:advisory),
    do: {:advisory_feeds, %{high: 0, entries: %{}, receipts: MapSet.new()}}

  defp write_fact(feed, _family, :high, high), do: %{feed | high: high}

  defp write_fact(feed, :origin_feed, {:entry, seq}, entry) do
    feed = if Map.has_key?(feed.entries, seq), do: feed, else: index_entry(feed, seq, entry)
    %{feed | entries: Map.put(feed.entries, seq, entry)}
  end

  defp write_fact(feed, :advisory, {:entry, seq}, entry),
    do: %{feed | entries: Map.put(feed.entries, seq, entry)}

  defp write_fact(feed, :origin_feed, {:delivery_ack, seq}, stages),
    do: Map.put(feed, :delivery_acks, Map.put(Map.get(feed, :delivery_acks, %{}), seq, stages))

  defp write_fact(feed, :advisory, {:receipt, id}, true),
    do: %{feed | receipts: MapSet.put(feed.receipts, id)}

  # The per-handle lookup is derived (Conversation.index_origin_feeds/1).
  defp index_entry(feed, seq, entry) do
    by_handle =
      feed
      |> Map.get(:entry_seqs_by_handle, %{})
      |> Map.update(entry["session_handle"], MapSet.new([seq]), &MapSet.put(&1, seq))

    Map.put(feed, :entry_seqs_by_handle, by_handle)
  end

  # Private so that a record can only be marked by the helper that writes it.
  defp touch_fact(%__MODULE__{touched_keys: nil} = engine, _address), do: engine

  defp touch_fact(%__MODULE__{} = engine, address) do
    %{engine | touched_keys: MapSet.put(engine.touched_keys, address)}
  end

  @doc false
  def request_command(%__MODULE__{} = engine, key, command, request_at) do
    with {:ok, principal} <- principal(engine, key) do
      run_command(engine, principal, command, request_at)
    else
      _ -> {engine, {:error, :forbidden}}
    end
  end

  @doc false
  def request_connector_command(engine, {person, origin, sender}, %{"type" => type} = command, now)
      when type in ["forward", "conversation_reply"] do
    principal = %{person: person, key: origin, connector_sender: sender}
    run_command(engine, principal, command, now)
  end

  @doc false
  def request_account_retract(engine, key, %{"type" => "conversation_withdraw"} = command, now) do
    case principal(engine, key) do
      {:ok, principal} ->
        run_command(engine, principal, Map.put(command, :account_retract, true), now)

      error ->
        {engine, error}
    end
  end

  defp run_command(engine, principal, command, request_at) do
    engine = sweep_request_defaults(engine, principal.person, command, request_at)
    principal = Map.put(principal, :request_at, request_at)

    case dispatch(engine, principal, command) do
      {:ok, next, fields} -> {next, {:ok, fields}}
      {:error, reason, field, terminal} -> {engine, {:error, reason, field, terminal}}
    end
  end

  if Mix.env() == :test do
    defp request_value(engine, principal, value, request_at) do
      swept = sweep_request_defaults(engine, principal.person, value, request_at)
      {next, frame} = handle_frame(swept, Map.put(principal, :request_at, request_at), value)
      {next, {:ok, JSON.encode_line(frame)}}
    end
  end

  @doc "Commits every due open default using the supplied server time."
  def sweep_due_defaults(%__MODULE__{} = engine, now_ms) when is_integer(now_ms) do
    sweep_due_defaults(engine, now_ms, engine.open_default_index)
  end

  def sweep_due_defaults(%__MODULE__{} = engine, _), do: engine

  @doc false
  def default_index(%__MODULE__{} = engine), do: engine.open_default_index

  @doc false
  def rebuild_default_index(%__MODULE__{} = engine) do
    index =
      Enum.reduce(engine.messages, %{}, fn {key, record}, current ->
        case default_due_at(record) do
          at when is_integer(at) -> Map.put(current, key, at)
          _ -> current
        end
      end)

    %{engine | open_default_index: index}
  end

  @doc false
  def sweep_due_defaults(%__MODULE__{} = engine, now_ms, index)
      when is_integer(now_ms) and is_map(index) do
    due_keys =
      index
      |> Enum.flat_map(fn {key, at} ->
        if is_integer(at) and at <= now_ms, do: [key], else: []
      end)
      |> Enum.sort_by(fn {person, _sender, _id} = key ->
        {person, Map.get(engine.messages[key], :accepted_seq, 0), key}
      end)

    {next, _changed} = commit_due_defaults(engine, due_keys, now_ms)
    next
  end

  defp sweep_request_defaults(engine, person, frame, now_ms) when is_map(frame) do
    keys =
      case frame do
        %{"type" => "answer_no_comment", "request_id" => id} when is_binary(id) ->
          matches = for {{^person, _sender, ^id} = key, _record} <- engine.messages, do: key

          case matches do
            [key] -> [key]
            _ -> []
          end

        %{"type" => "forward", "message" => %{"sender_id" => sender, "supersedes" => ids}}
        when is_binary(sender) and is_list(ids) ->
          Enum.flat_map(ids, fn
            id when is_binary(id) -> [{person, sender, id}]
            _ -> []
          end)

        %{"sender_id" => sender, "message_id" => id} when is_binary(sender) and is_binary(id) ->
          [{person, sender, id}]

        _ ->
          []
      end

    {next, _changed} = commit_due_defaults(engine, Enum.uniq(keys), now_ms)
    next
  end

  defp sweep_request_defaults(engine, _person, _frame, _now_ms), do: engine

  defp commit_due_defaults(engine, keys, now_ms) do
    Enum.reduce(keys, {engine, []}, fn key, {current, changed} ->
      case Map.get(current.messages, key) do
        %{terminal: nil} = record ->
          if due_default?(record, now_ms) do
            next = commit_default_answer(current, key, record, now_ms)
            {next, [key | changed]}
          else
            {current, changed}
          end

        _ ->
          {current, changed}
      end
    end)
  end

  @doc false
  def due_default?(%{terminal: nil} = record, now_ms)
       when not is_map_key(record, "full_bounced_at_ms") do
    accepted_at = Map.get(record, :revision_accepted_at, Map.get(record, :accepted_at))

    case Message.default_answer(record.message, accepted_at) do
      %{at: at} when is_integer(at) -> at <= now_ms
      _ -> false
    end
  end

  def due_default?(_, _), do: false

  defp commit_default_answer(engine, {person, _sender, _id} = key, record, now_ms) do
    {next, seq} = next_seq(engine, person)
    terminal = default_terminal_record(record, seq, now_ms)

    next =
      next
      |> put_message(key, %{record | terminal: terminal})
      |> put_event(person, seq, :lifecycle, key)
      |> queue_push_hint(person, seq)

    {next, terminal_entry} = Conversation.on_terminal(next, person, record, key, terminal)

    if terminal_entry do
      event = next.events[{person, seq}]

      payload = %{
        "event_id" => terminal_entry["event_id"],
        "request_revision" => terminal_entry["request_revision"]
      }

      put_row(next, :events, {person, seq}, Map.put(event, :payload, payload))
    else
      next
    end
  end

  @doc false
  def default_terminal_record(record, seq, now_ms) do
    accepted_at = Map.get(record, :revision_accepted_at, Map.get(record, :accepted_at))
    default = Message.default_answer(record.message, accepted_at)

    %{
      state: "answered",
      by: "default",
      answer_present: true,
      answer: default.value,
      actor: nil,
      actor_id: nil,
      actor_kind: :server,
      op_id: nil,
      seq: seq,
      at: now_ms
    }
  end

  @doc "Projects retained events to one current device, without advancing a cursor."
  def events(%__MODULE__{} = engine, key, since) do
    with {:ok, %{person: person, key: device}} <- principal(engine, key),
         true <- is_integer(since) and since >= 0 and since <= engine.persons[person] do
      high = engine.persons[person]

      projected =
        if since == high do
          []
        else
          Enum.map((since + 1)..high, fn seq ->
            project_event(engine, person, device, seq)
          end)
        end

      {:ok, projected, high}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      false -> {:error, :invalid_cursor}
    end
  end

  @doc "Conversation facts have their own contiguous person sequence and device cursor."
  def conversation_events(%__MODULE__{} = engine, key, since) do
    with {:ok, %{person: person, key: device}} <- principal(engine, key),
         high <- Map.get(engine.conversation_highs, person, 0),
         true <- is_integer(since) and since >= 0 and since <= high do
      projected =
        if since == high do
          []
        else
          Enum.map((since + 1)..high, fn seq ->
            project_conversation_event(engine, person, device, seq)
          end)
        end

      {:ok, projected, high}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      false -> {:error, :invalid_cursor}
    end
  end

  @doc false
  def rebuild_route_b_index(%__MODULE__{} = engine),
    do: %{engine | route_b_index: AttentionServer.RouteBIndex.rebuild(engine)}

  def conversation_cursor(%__MODULE__{} = engine, key) do
    with {:ok, %{person: person, key: device}} <- principal(engine, key) do
      {:ok, Map.get(engine.conversation_cursors, {person, device}, 0)}
    end
  end

  @doc "Records service of authorized conversation resources selected for a v2 feed response."
  def agent_feed_delivered(%__MODULE__{} = engine, person, key, targets, opts \\ []) do
    attempt = opts[:attempt]
    stream? = opts[:stream] == true

    with {:ok, ^person} <- authorized_person(engine, key) do
      next =
        Enum.reduce(targets, engine, fn target, current ->
          case agent_delivery_target(current, person, key, target) do
            %{"author" => "person"} = entry ->
              ensure_delivery_ack1(current, person, key, entry, opts)

            # Non-person answers have no ACK1. Selection for a stream must
            # leave them available to a pending baseline.
            %{"kind" => "terminal", "terminal_state" => "answered", "author" => author} = entry
            when author in ["agent", "server"] and not stream? ->
              Conversation.record_answer_baseline(
                current,
                {person, key},
                entry,
                attempt || "feed"
              )

            _ ->
              current
          end
        end)

      {:ok, next}
    end
  end

  @doc false
  def agent_delivery_target(engine, person, origin, {:entry, position}) do
    with %{key: key, payload: %{"kind" => "discussion"} = entry} <-
           Map.get(engine.conversation_events, {person, position}),
         %{origin: ^origin} <- Map.get(engine.messages, key) do
      entry
    else
      _ -> nil
    end
  end

  def agent_delivery_target(engine, person, origin, {:answer, {person, sender, id} = key}) do
    with %{origin: ^origin, session_handle: session, terminal: %{state: "answered", seq: seq}}
         when is_binary(session) <- Map.get(engine.messages, key),
         %{payload: %{"event_id" => event_id}} <- Map.get(engine.events, {person, seq}),
         {feed_seq, ""} <- Integer.parse(event_id),
         %{
           "kind" => "terminal",
           "sender_id" => ^sender,
           "message_id" => ^id,
           "terminal_seq" => ^seq
         } =
           entry <- get_in(engine.origin_feeds, [{person, origin}, :entries, feed_seq]) do
      entry
    else
      _ -> nil
    end
  end

  def agent_delivery_target(_engine, _person, _origin, _target), do: nil

  @doc "System handoff acknowledgment, independent of the agent's Seen receipt."
  def origin_ack2(%__MODULE__{} = engine, key, feed_seq, frame) do
    with {:ok, person} <- authorized_person(engine, key),
         true <- Message.uuid?(frame["op_id"]),
         true <- valid_delivery_ack2?(frame),
         entry when not is_nil(entry) <-
           get_in(engine.origin_feeds, [{person, key}, :entries, feed_seq]),
         true <- delivery_ack_entry?(entry) do
      semantic =
        frame
        |> Map.take(~w(outcome reason agent rerouted))
        |> Map.merge(%{"type" => "ack2", "event_id" => entry["event_id"]})
        |> then(fn value ->
          if value["outcome"] == "handed", do: Map.put_new(value, "rerouted", false), else: value
        end)

      case receipt(engine, person, key, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, Map.put(reply, "duplicate", true)}

        :conflict ->
          {:error, :operation_conflict}

        :missing ->
          next = ensure_delivery_ack1(engine, person, key, entry)
          prior = delivery_ack_fact(next, person, key, entry, :ack2)
          prior_outcome = if prior, do: prior["outcome"]
          outcome = semantic["outcome"]

          {next, status, effective} =
            cond do
              prior_outcome == outcome ->
                {next, "already_recorded", prior_outcome}

              prior_outcome == "handed" ->
                {next, "superseded", prior_outcome}

              true ->
                fact =
                  delivery_ack_payload(next, key, entry, "ack2", semantic["agent"])
                  |> Map.merge(Map.take(semantic, ~w(outcome reason rerouted)))

                {append_delivery_ack(next, person, key, entry, :ack2, fact), "recorded", outcome}
            end

          reply = %{"status" => status, "stage_outcome" => effective}
          {:ok, save_receipt(next, person, key, frame["op_id"], semantic, reply), reply}
      end
    else
      false -> {:error, :invalid_field}
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp delivery_ack_entry?(%{"kind" => kind, "author" => "person"}),
    do: kind in ["discussion", "terminal"]

  defp delivery_ack_entry?(_), do: false

  defp valid_delivery_ack2?(frame) do
    agent_valid = not Map.has_key?(frame, "agent") or delivery_ack_name?(frame["agent"])

    agent_valid and
      case frame["outcome"] do
        "handed" ->
          not Map.has_key?(frame, "reason") and
            (not Map.has_key?(frame, "rerouted") or is_boolean(frame["rerouted"]))

        "not_handed" ->
          not Map.has_key?(frame, "rerouted") and delivery_ack_name?(frame["reason"])

        _ ->
          false
      end
  end

  defp delivery_ack_name?(value),
    do: is_binary(value) and String.valid?(value) and String.trim(value) != ""

  defp ensure_delivery_ack1(engine, person, origin, entry, opts \\ []) do
    if delivery_ack_fact(engine, person, origin, entry, :ack1) do
      engine
    else
      fact =
        delivery_ack_payload(engine, origin, entry, "ack1", nil)
        |> Map.put("r25_served", true)
        |> put_delivery_option("stream_served", opts[:stream])
        |> put_delivery_option("delivery_baseline_attempt", opts[:attempt])
        |> put_delivery_option(
          "ack2_expected",
          if(entry["kind"] == "discussion", do: opts[:ack2])
        )

      append_delivery_ack(engine, person, origin, entry, :ack1, fact)
    end
  end

  defp put_delivery_option(payload, _member, nil), do: payload
  defp put_delivery_option(payload, member, value), do: Map.put(payload, member, value)

  @doc false
  def confirm_agent_listener_received(engine, person, origin, item, position) do
    with %{key: ^item, payload: %{"kind" => "discussion"} = entry} <-
           Map.get(engine.conversation_events, {person, position}),
         %{origin: ^origin, session_handle: session} <- Map.get(engine.messages, item),
         {seq, ""} <- Integer.parse(entry["event_id"]),
         %{ack1: ack_seq} <-
           get_in(engine.origin_feeds, [{person, origin}, :delivery_acks, seq]),
         %{
           payload: %{
             "session_handle" => ^session,
             "r25_served" => true,
             "ack2_expected" => false
           }
         } =
           ack <- Map.get(engine.conversation_events, {person, ack_seq}) do
      updated = %{ack | payload: Map.put(ack.payload, "listener_received", true)}
      {:ok, put_row(engine, :conversation_events, {person, ack_seq}, updated), ack_seq}
    else
      _ -> {:error, :unsupported}
    end
  end

  # The feed stores journal pointers, separate from the immutable turn and Seen state.
  # Store.commit persists both the pointer and fact in the same SQLite transaction.
  @doc false
  def delivery_ack_fact(engine, person, origin, entry, stage) do
    feed = Map.fetch!(engine.origin_feeds, {person, origin})
    stages = Map.get(Map.get(feed, :delivery_acks, %{}), entry["feed_seq"], %{})

    case Map.get(stages, stage) do
      nil -> nil
      seq -> Map.fetch!(engine.conversation_events, {person, seq}).payload
    end
  end

  defp append_delivery_ack(engine, person, origin, entry, stage, fact) do
    key = {person, entry["sender_id"], entry["message_id"]}
    {next, seq} = append_conversation_fact(engine, person, key, fact)
    feed_key = {person, origin}
    feed = Map.fetch!(next.origin_feeds, feed_key)
    acks = Map.get(feed, :delivery_acks, %{})
    stages = Map.put(Map.get(acks, entry["feed_seq"], %{}), stage, seq)

    put_feed_fact(next, {:origin_feed, feed_key, {:delivery_ack, entry["feed_seq"]}}, stages)
  end

  defp delivery_ack_payload(engine, origin, entry, stage, agent) do
    person = engine.devices[origin].person
    record = engine.messages[{person, entry["sender_id"], entry["message_id"]}]
    sender_display = SenderNames.committed(record, entry["sender_id"])

    system =
      Enum.find(
        [
          Map.get(engine.devices[origin], :label),
          record.message["display_name"],
          if(sender_display, do: sender_display["name"])
        ],
        &delivery_ack_name?/1
      )

    acknowledger = if system, do: %{"system" => system}, else: %{}
    acknowledger = if agent, do: Map.put(acknowledger, "agent", agent), else: acknowledger

    entry
    |> Map.take(~w(event_id op_id terminal_seq session_handle request_revision))
    |> then(&AttentionServer.Mementos.person_event(record, &1))
    |> Map.merge(%{
      "kind" => "delivery_ack",
      "stage" => stage,
      "at_ms" => AttentionServer.Clock.now_ms(),
      "acknowledger" => acknowledger
    })
  end

  @doc false
  def origin_file_report(%__MODULE__{} = engine, key, seq, name, report, op_id) do
    with {:ok, person} <- authorized_person(engine, key),
         {:ok, next, reply} <- Conversation.file_report(engine, person, key, seq, name, report) do
      if next == engine do
        {:ok, next, reply}
      else
        entry = next.origin_feeds[{person, key}].entries[seq]
        message_key = {person, entry["sender_id"], entry["message_id"]}

        payload = %{
          "kind" => "file_use",
          "author" => "origin",
          "event_id" => entry["event_id"],
          "request_revision" => entry["request_revision"],
          "session_handle" => entry["session_handle"],
          "file" => name,
          "status" => reply["use"] || reply["transfer"],
          "op_id" => op_id
        }

        payload = AttentionServer.Mementos.person_event(next.messages[message_key], payload)
        {next, _seq} = append_conversation_fact(next, person, message_key, payload)
        {:ok, next, reply}
      end
    end
  end

  @doc "Session status is origin-key scoped; a handle is a route, not proof of identity."
  def origin_status(%__MODULE__{} = engine, key, handle, listening?) do
    with {:ok, person} <- authorized_person(engine, key) do
      Conversation.status(engine, person, key, handle, listening?)
    end
  end

  def origin_session_gone(%__MODULE__{} = engine, key, handle) do
    with {:ok, person} <- authorized_person(engine, key) do
      Conversation.mark_gone(engine, person, key, handle)
    end
  end

  @doc "A durable same-person availability change for open requests on one origin handle."
  def origin_availability(
        %__MODULE__{} = engine,
        person,
        origin,
        handle,
        status,
        detached_at,
        protocol \\ :all
      )
      when protocol in [:all, :agent_v2] do
    requests =
      engine
      |> origin_availability_requests(person, origin, handle)
      |> Enum.filter(fn {_, record} ->
        protocol == :all or Map.get(record, :agent_api_v2, false)
      end)
      |> Enum.sort_by(fn {_, record} -> record.accepted_seq end)

    write_origin_availability(
      engine,
      {person, origin, handle},
      status,
      detached_at,
      requests,
      %{}
    )
  end

  defp write_origin_availability(
         engine,
         {person, origin, handle},
         status,
         detached_at,
         requests,
         extra
       ) do
    support = get_in(engine.origin_sessions, [{person, origin, handle}, :support])

    next =
      Enum.reduce(requests, engine, fn {message_key, record}, current ->
        {current, seq} = next_conversation_seq(current, person)

        payload = %{
          "kind" => "availability",
          "author" => "server",
          "session_handle" => handle,
          "availability" => status,
          "last_detached_at" => detached_at,
          "listening_support" => support,
          "unsupported_reason" =>
            if(status == "unsupported",
              do:
                if(support,
                  do: support["unsupported_reason"],
                  else: "no listening support recorded"
                ),
              else: nil
            ),
          "request_revision" => Map.get(record, :revision, 1)
        }

        put_conversation_event(current, person, seq, message_key, Map.merge(payload, extra))
      end)

    if next == engine,
      do: next,
      else: queue_conversation_hint(next, person, next.conversation_highs[person])
  end

  defp origin_availability_requests(
         %{route_b_index: %{agent_feed?: true} = index} = engine,
         person,
         origin,
         handle
       ) do
    for key <- AttentionServer.RouteBIndex.session_messages(index, {person, origin, handle}),
        %{terminal: nil} = record <- [Map.get(engine.messages, key)] do
      {key, record}
    end
  end

  defp origin_availability_requests(engine, person, origin, handle) do
    Enum.filter(engine.messages, fn {{request_person, _, _}, record} ->
      request_person == person and record.origin == origin and
        Map.get(record, :session_handle) == handle and is_nil(record.terminal)
    end)
  end

  @doc "Add the current origin-handle status to a newly accepted delivery event."
  def origin_delivery_availability(%__MODULE__{} = engine, person, seq, status, detached_at) do
    put_delivery_availability(engine, person, seq, status, detached_at, %{})
  end

  @doc false
  def agent_feed_delivery_availability(engine, person, seq, listening?) do
    status = if listening?, do: "listening", else: "not_listening"

    put_delivery_availability(engine, person, seq, status, nil, %{
      "availability_source" => "agent_feed"
    })
  end

  defp put_delivery_availability(engine, person, seq, status, detached_at, extra) do
    event = engine.events[{person, seq}]
    payload = Map.merge(extra, %{"availability" => status, "last_detached_at" => detached_at})

    updated = Map.put(event, :payload, Map.merge(Map.get(event, :payload, %{}), payload))
    put_row(engine, :events, {person, seq}, updated)
  end

  @doc false
  def principal(engine, key) do
    case Map.get(engine.devices, key) do
      %{person: person, revoked: false} ->
        {:ok, %{person: person, key: key, kind: :device}}

      _ ->
        case BrowserRecipient.person(key) do
          {:ok, person} when is_map_key(engine.persons, person) ->
            {:ok, %{person: person, key: key, kind: :browser}}

          _ ->
            {:error, :forbidden}
        end
    end
  end

  @doc "The current person for one enrolled, unrevoked device key."
  def authorized_person(%__MODULE__{} = engine, key) do
    case principal(engine, key) do
      {:ok, %{person: person}} -> {:ok, person}
      other -> other
    end
  end

  @doc "The device's durable acknowledged cursor, requiring current authority."
  def acknowledged_cursor(%__MODULE__{} = engine, key) do
    with {:ok, person} <- authorized_person(engine, key) do
      {:ok, Map.get(engine.cursors, {person, key}, 0)}
    end
  end

  @doc "Internal source-status projection; ordinary device wire has no item lookup."
  def source_status(%__MODULE__{} = engine, person, sender, id) do
    case Map.get(engine.messages, {person, sender, id}) do
      nil ->
        {:error, :not_found}

      record ->
        case {Map.get(record, :origin_result), Map.get(record, :source_result)} do
          {%{status: origin_status} = origin_result, source_result}
          when not is_nil(source_result) ->
            {:ok,
             %{
               "source_status" => "source_reported",
               "source_instance_id" => record.source_binding["source_instance_id"],
               "status" => source_result.status,
               "result_ref" => source_result.result_ref,
               "result_revision" => source_result.revision,
               "origin_result" => %{
                 "status" => origin_status,
                 "result_ref" => origin_result.result_ref,
                 "result_revision" => origin_result.revision
               }
             }}

          {%{status: status} = result, _} ->
            {:ok,
             %{
               "source_status" => "source_reported",
               "status" => status,
               "result_ref" => result.result_ref,
               "result_revision" => result.revision
             }}

          {nil, nil} ->
            {:ok, %{"source_status" => "unreported"}}

          {nil, result} ->
            {:ok,
             %{
               "source_status" => "source_reported",
               "source_instance_id" => record.source_binding["source_instance_id"],
               "status" => result.status,
               "result_ref" => result.result_ref,
               "result_revision" => result.revision
             }}
        end
    end
  end

  if Mix.env() == :test do
    defp handle_frame(engine, _principal, value) when not is_map(value) or is_struct(value),
      do: {engine, %{"v" => 1, "type" => "error", "reason" => "bad_frame"}}

    # No comment stays payload-free and is bound to the revision displayed by the app.
    # Resolve its request against the authenticated person's retained messages.
    defp handle_frame(engine, principal, %{"type" => "answer_no_comment"} = frame) do
      case dispatch(engine, principal, frame) do
        {:ok, next, fields} -> {next, Map.merge(base("ok", nil), fields)}
        {:error, reason, field, terminal} -> {engine, error(reason, nil, field, terminal)}
      end
    end

    defp handle_frame(engine, principal, frame) do
      ref = Map.get(frame, "ref")

      cond do
        Map.has_key?(frame, "ref") and not is_binary(ref) ->
          {engine, error("invalid_field", nil, "ref")}

        frame["v"] != 1 or not is_integer(frame["v"]) ->
          {engine, error("unsupported_version", ref)}

        not is_binary(frame["type"]) ->
          {engine, error("invalid_field", ref, "type")}

        true ->
          command =
            if frame["type"] in ["levels_get", "levels_set", "alerts_set"],
              do: Map.drop(frame, ["v", "ref"]),
              else: frame

          case dispatch(engine, principal, command) do
            {:ok, next, fields} ->
              {next, Map.merge(base("ok", ref), fields)}

            {:error, {:typed_message, code, reason}, field, terminal} ->
              {engine, error(reason, ref, field, terminal) |> Map.put("code", code)}

            {:error, reason, field, terminal} ->
              {engine, error(reason, ref, field, terminal)}
          end
      end
    end
  end

  defp dispatch(engine, principal, %{"type" => "forward"} = frame),
    do: forward(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "message_open"} = frame),
    do: message_open(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "levels_get"} = frame),
    do: levels_get(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "levels_set"} = frame),
    do: levels_set(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "alerts_set"} = frame),
    do: alerts_set(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "discussion"} = frame),
    do: discussion(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "conversation_read"} = frame),
    do: conversation_read(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "conversation_reply"} = frame),
    do: conversation_reply(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "conversation_revise"} = frame),
    do: conversation_revise(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "conversation_withdraw"} = frame),
    do: conversation_withdraw(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "conversation_result"} = frame),
    do: conversation_result(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "answer_no_comment"} = command) do
    expected = ["request_id", "request_revision", "type"]

    cond do
      not Map.has_key?(command, "request_revision") ->
        failure("invalid_field", "request_revision")

      Enum.sort(Map.keys(command)) != expected ->
        failure("invalid_field")

      not (is_integer(command["request_revision"]) and command["request_revision"] > 0) ->
        failure("invalid_field", "request_revision")

      true ->
        answer_no_comment(engine, principal, command["request_id"], command["request_revision"])
    end
  end

  defp dispatch(engine, principal, %{"type" => "answer"} = frame),
    do: terminal(engine, principal, frame, true)

  defp dispatch(engine, principal, %{"type" => "lifecycle"} = frame),
    do: terminal(engine, principal, frame, false)

  defp dispatch(engine, principal, %{"type" => "subscribe_remote"} = frame),
    do: subscribe_remote(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "enrollment_readback"} = frame),
    do: enrollment_readback(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "source_bind"} = frame),
    do: source_bind(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "source_result"} = frame),
    do: source_result(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "push_register"} = frame),
    do: push_register(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "push_remove"} = frame),
    do: push_remove(engine, principal, frame)

  defp dispatch(engine, principal, %{"type" => "push_status"} = frame),
    do: push_status(engine, principal, frame)

  defp dispatch(_engine, _principal, %{"type" => kind}) when kind in @pending_types,
    do: failure("not_supported")

  defp dispatch(_engine, _principal, _frame), do: failure("unknown_type")

  defp levels_get(engine, %{person: person}, frame) do
    with :ok <- valid_settings_fields(frame, ~w(type)) do
      {:ok, engine, %{"levels" => BounceDecision.levels(engine, person)}}
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp levels_set(engine, %{person: person, key: device, request_at: now_ms}, frame) do
    with :ok <- valid_settings_fields(frame, ~w(type op_id levels)),
         :ok <- valid_op(frame),
         {:ok, levels} <- BouncePolicy.normalize_levels(frame["levels"]) do
      semantic = levels_semantic(levels)

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          case BounceDecision.configure_levels(engine, person, levels, now_ms) do
            {:ok, next, config} ->
              reply = %{
                "op_id" => frame["op_id"],
                "levels" => BouncePolicy.public_levels(config.levels)
              }

              next = save_receipt(next, person, device, frame["op_id"], semantic, reply)
              {:ok, next, reply}

            _ ->
              failure("storage_unavailable")
          end
      end
    else
      {:error, :invalid_levels} -> failure("invalid_field", "levels")
      {:error, field} -> failure("invalid_field", field)
      _ -> failure("invalid_field", "levels")
    end
  end

  defp alerts_set(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_settings_fields(frame, ~w(type op_id alerts)),
         :ok <- valid_op(frame),
         alerts when alerts in ["important", "all"] <- frame["alerts"] do
      op = frame["op_id"]
      semantic = %{"type" => "alerts_set", "alerts" => alerts}

      case receipt(engine, person, device, op, semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          next =
            case alerts do
              "all" -> put_row(engine, :alert_choices, person, "all")
              "important" -> delete_row(engine, :alert_choices, person)
            end

          reply = %{"op_id" => op, "alerts" => alerts}
          {:ok, save_receipt(next, person, device, op, semantic, reply), reply}
      end
    else
      {:error, field} -> failure("invalid_field", field)
      _ -> failure("invalid_field", "alerts")
    end
  end

  defp valid_settings_fields(frame, expected) do
    selectors = ~w(person_id device_id agent_id principal_id origin actor account_id)

    with nil <- Enum.find(selectors, &Map.has_key?(frame, &1)),
         nil <- Enum.find(Map.keys(frame), &(&1 not in expected)),
         nil <- Enum.find(expected, &(not Map.has_key?(frame, &1))) do
      :ok
    else
      field when is_binary(field) -> {:error, field}
      _ -> {:error, "field"}
    end
  end

  @doc false
  def levels_semantic(levels) do
    %{
      "type" => "levels_set",
      "levels" =>
        Enum.map(levels, fn level ->
          %{
            "name" => level["name"],
            "lower_bound_ratio" => Tuple.to_list(level["lower_ratio"]),
            "bounce_after_days_ratio" => ratio_list(level["bounce_after_days"])
          }
        end)
    }
  end

  defp ratio_list(nil), do: nil

  defp ratio_list(value) do
    {:ok, ratio} = BouncePolicy.number_ratio(value)
    Tuple.to_list(ratio)
  end

  defp enrollment_readback(engine, %{person: person, key: connector}, frame) do
    grant_id = frame["grant_id"]
    source = frame["source_instance_id"]
    target = frame["target"]

    cond do
      frame["proof_version"] != 1 ->
        failure("unsupported_version")

      valid_no_selectors(frame) != :ok ->
        failure("invalid_field", "principal")

      not Message.uuid_v4?(grant_id) ->
        failure("invalid_field", "grant_id")

      not bounded_text?(source) ->
        failure("invalid_field", "source_instance_id")

      not valid_target?(target) ->
        failure("invalid_field", "target")

      true ->
        case Map.get(engine.enrollment_read_grants, grant_id) do
          %{
            person: ^person,
            connector: ^connector,
            source_instance_id: ^source,
            target: ^target,
            revoked: false
          } ->
            case target_record(engine, person, target) do
              {:ok, state, revision} ->
                proof = %{
                  "proof_version" => 1,
                  "relay_instance_id" => engine.relay_instance_id,
                  "person_id" => person,
                  "source_instance_id" => source,
                  "grant_id" => grant_id,
                  "connector_device_id" => connector,
                  "target" => target,
                  "state" => Atom.to_string(state),
                  "enrollment_revision" => revision,
                  "observed_at" => DateTime.utc_now() |> DateTime.add(AttentionServer.Clock.offset_ms(), :millisecond) |> DateTime.to_iso8601()
                }

                {:ok, engine, %{"proof" => proof}}

              _ ->
                failure("not_found")
            end

          _ ->
            failure("not_found")
        end
    end
  end

  defp valid_target?(target) when is_map(target) do
    Enum.sort(Map.keys(target)) == ~w(id key_fingerprint kind) and
      hex_key?(target["key_fingerprint"]) and
      case target["kind"] do
        "device" -> hex_key?(target["id"])
        "agent" -> Message.uuid_v4?(target["id"])
        _ -> false
      end
  end

  defp valid_target?(_), do: false

  defp hex_key?(value),
    do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp target_record(
         engine,
         person,
         %{"kind" => "device", "id" => id, "key_fingerprint" => key}
       ) do
    if id == key do
      case Map.get(engine.devices, id) do
        %{person: ^person, revoked: revoked, enrollment_revision: revision} ->
          {:ok, if(revoked, do: :revoked, else: :active), revision}

        _ ->
          :not_found
      end
    else
      :not_found
    end
  end

  defp target_record(engine, person, %{"kind" => "agent", "id" => id, "key_fingerprint" => key}) do
    case Map.get(engine.agents, key) do
      %{person: ^person, id: ^id, revoked: revoked, enrollment_revision: revision} ->
        {:ok, if(revoked, do: :revoked, else: :active), revision}

      _ ->
        :not_found
    end
  end

  defp source_bind(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         :ok <- valid_no_selectors(frame),
         :ok <- valid_source_binding_fields(frame),
         :ok <- report_allowed(engine, person, device, frame) do
      semantic =
        Map.take(
          frame,
          ~w(type sender_id message_id acceptance_seq source_instance_id request_id request_revision)
        )

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_source_bind(engine, person, device, frame, semantic)
      end
    else
      {:error, :forbidden} -> failure("forbidden")
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp commit_source_bind(engine, person, device, frame, semantic) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{origin: ^device, accepted_seq: accepted} = record ->
        if accepted != frame["acceptance_seq"] do
          failure("stale_target")
        else
          binding =
            Map.take(frame, ~w(source_instance_id request_id request_revision acceptance_seq))

          case {Map.get(record, :source_binding),
                source_tuple_bound_elsewhere?(engine, key, binding)} do
            {nil, false} ->
              reply = %{
                "source_instance_id" => frame["source_instance_id"],
                "acceptance_seq" => accepted
              }

              next =
                engine
                |> put_message(key, Map.put(record, :source_binding, binding))
                |> save_receipt(person, device, frame["op_id"], semantic, reply)

              {:ok, next, reply}

            {^binding, false} ->
              reply = %{
                "source_instance_id" => frame["source_instance_id"],
                "acceptance_seq" => accepted
              }

              {:ok, save_receipt(engine, person, device, frame["op_id"], semantic, reply), reply}

            _ ->
              failure("source_binding_conflict")
          end
        end

      _ ->
        failure("not_found")
    end
  end

  defp source_tuple_bound_elsewhere?(engine, target, binding) do
    tuple = Map.take(binding, ~w(source_instance_id request_id request_revision))

    Enum.any?(engine.messages, fn {key, record} ->
      key != target and
        match?(%{}, Map.get(record, :source_binding)) and
        Map.take(record.source_binding, ~w(source_instance_id request_id request_revision)) ==
          tuple
    end)
  end

  defp source_result(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         :ok <- valid_no_selectors(frame),
         :ok <- valid_source_result_fields(frame),
         :ok <- report_allowed(engine, person, device, frame) do
      semantic =
        Map.take(
          frame,
          ~w(type sender_id message_id terminal_seq source_instance_id request_id request_revision result_revision status result_ref reason)
        )

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_source_result(engine, person, device, frame, semantic)
      end
    else
      {:error, :forbidden} -> failure("forbidden")
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp commit_source_result(engine, person, device, frame, semantic) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{origin: ^device, terminal: nil} ->
        failure("pending")

      %{origin: ^device, terminal: %{seq: seq}} = record ->
        binding = Map.get(record, :source_binding)

        cond do
          seq != frame["terminal_seq"] ->
            failure("stale_target")

          is_nil(binding) or
              Enum.any?(~w(source_instance_id request_id request_revision), fn field ->
                binding[field] != frame[field]
              end) ->
            failure("source_binding_conflict")

          true ->
            commit_source_result_revision(engine, person, device, key, record, frame, semantic)
        end

      _ ->
        failure("not_found")
    end
  end

  defp commit_source_result_revision(engine, person, device, key, record, frame, semantic) do
    current = Map.get(record, :source_result)
    revision = frame["result_revision"]

    proposed = %{
      status: frame["status"],
      result_ref: frame["result_ref"],
      reason: Map.get(frame, "reason"),
      terminal_seq: frame["terminal_seq"]
    }

    cond do
      current && revision <= current.revision ->
        failure("stale_result")

      current && current.status in ~w(applied refused) &&
          Map.take(current, [:status, :result_ref, :reason, :terminal_seq]) != proposed ->
        failure("receipt_conflict")

      current && current.status == "received" && frame["status"] == "received" &&
          Map.take(current, [:status, :result_ref, :reason, :terminal_seq]) != proposed ->
        failure("receipt_conflict")

      current && current.status in ~w(applied refused) ->
        reply = source_result_reply(current)
        {:ok, save_receipt(engine, person, device, frame["op_id"], semantic, reply), reply}

      true ->
        outcome = %{
          status: frame["status"],
          result_ref: frame["result_ref"],
          reason: Map.get(frame, "reason"),
          terminal_seq: frame["terminal_seq"],
          revision: revision
        }

        reply = source_result_reply(outcome)

        next =
          engine
          |> put_message(key, Map.put(record, :source_result, outcome))
          |> save_receipt(person, device, frame["op_id"], semantic, reply)

        {:ok, next, reply}
    end
  end

  defp source_result_reply(outcome),
    do: %{
      "source_status" => "source_reported",
      "status" => outcome.status,
      "result_revision" => outcome.revision,
      "result_ref" => outcome.result_ref
    }

  defp report_allowed(engine, person, device, frame) do
    source = frame["source_instance_id"]

    case Map.get(engine.source_report_grants, {person, device, source}) do
      %{revoked: false, senders: senders} ->
        if MapSet.member?(senders, frame["sender_id"]), do: :ok, else: {:error, :forbidden}

      _ ->
        {:error, :forbidden}
    end
  end

  defp valid_source_binding_fields(frame) do
    cond do
      not (is_integer(frame["acceptance_seq"]) and frame["acceptance_seq"] > 0) ->
        {:error, "acceptance_seq"}

      true ->
        Enum.find_value(~w(source_instance_id request_id request_revision), :ok, fn field ->
          if bounded_text?(frame[field]), do: false, else: {:error, field}
        end)
    end
  end

  @source_reasons ~w(ineligible_value unmapped_actor source_closed source_revoked stale_revision integrity_refusal source_unavailable other)
  defp valid_source_result_fields(frame) do
    cond do
      not (is_integer(frame["terminal_seq"]) and frame["terminal_seq"] > 0) ->
        {:error, "terminal_seq"}

      not (is_integer(frame["result_revision"]) and frame["result_revision"] > 0) ->
        {:error, "result_revision"}

      frame["status"] not in ~w(received applied refused) ->
        {:error, "status"}

      Map.has_key?(frame, "reason") and frame["reason"] not in @source_reasons ->
        {:error, "reason"}

      true ->
        Enum.find_value(
          ~w(source_instance_id request_id request_revision result_ref),
          :ok,
          fn field ->
            if bounded_text?(frame[field]), do: false, else: {:error, field}
          end
        )
    end
  end

  defp valid_no_selectors(frame) do
    if Enum.any?(
         ~w(person_id device_id agent_id principal_id origin actor),
         &Map.has_key?(frame, &1)
       ),
       do: {:error, "principal"},
       else: :ok
  end

  defp bounded_text?(value), do: is_binary(value) and byte_size(value) >= 1

  defp subscribe_remote(engine, %{person: person, key: device}, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_revision(frame),
         :ok <- valid_sender_ids(frame) do
      revision = frame["revision"]
      senders = frame["sender_ids"]
      accepted = Map.get(engine.subscriptions, {person, device}, %{revision: 0})

      semantic = %{
        "type" => "subscribe_remote",
        "revision" => revision,
        "sender_ids" => Enum.sort(Enum.uniq(senders))
      }

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing when revision <= accepted.revision ->
          failure("stale_subscription")

        :missing ->
          next =
            engine
            |> put_row(:subscriptions, {person, device}, %{
              revision: revision,
              senders: MapSet.new(senders)
            })
            |> save_receipt(person, device, frame["op_id"], semantic, %{"revision" => revision})

          {:ok, next, %{"revision" => revision}}
      end
    else
      {:error, field} ->
        failure("invalid_field", field)
    end
  end

  defp valid_revision(%{"revision" => revision}) when is_integer(revision) and revision > 0,
    do: :ok

  defp valid_revision(_), do: {:error, "revision"}

  defp valid_sender_ids(%{"sender_ids" => senders}) when is_list(senders) do
    if Enum.all?(senders, &Message.sender_id?/1), do: :ok, else: {:error, "sender_ids"}
  end

  defp valid_sender_ids(_), do: {:error, "sender_ids"}

  @doc false
  def hosted_notice(engine, person, request, now) do
    with {:ok, key, content} <- hosted_notice_content(request),
         true <- Map.has_key?(engine.persons, person) do
      sender = @hosted_notice_sender

      case receipt(engine, person, sender, key, content) do
        {:duplicate, %{"seq" => seq}} ->
          {:ok, engine, %{item_id: Resources.item_id(%{accepted_seq: seq}), created: false}}

        :conflict ->
          {:error, :key_conflict}

        :missing ->
          id = uuid_v4()

          body =
            case content["link"] do
              nil -> content["body"]
              link -> content["body"] <> "\n\n" <> link
            end

          message = %{
            "sender_id" => sender,
            "message_id" => id,
            "display_name" => "Harklight",
            "message_type" => "fyi",
            "answer_ui" => Message.seen_descriptor(),
            "created_at" => now,
            "title" => content["title"],
            "body" => body
          }

          message =
            Enum.reduce([{"kind", "message_kind"}, {"importance", "urgency"}], message, fn
              {field, member}, message ->
                case Map.fetch(content, field) do
                  {:ok, value} -> Map.put(message, member, value)
                  :error -> message
                end
            end)

          {:ok, next, %{"seq" => seq}} =
            commit_forward(engine, person, sender, key, content, message, %{}, [], nil, now, [])

          {:ok, next, %{item_id: Resources.item_id(%{accepted_seq: seq}), created: true}}
      end
    else
      false -> {:error, :unknown_person}
      {:error, :invalid_notice} = error -> error
    end
  end

  defp hosted_notice_content(%{"title" => title, "body" => body, "key" => key} = request)
       when is_binary(body) do
    valid_link? =
      case Map.fetch(request, "link") do
        :error ->
          true

        {:ok, link} when is_binary(link) ->
          case URI.new(link) do
            {:ok, %URI{scheme: "https", host: host}} when is_binary(host) and host != "" -> true
            _ -> false
          end

        _ ->
          false
      end

    valid_fields? =
      Enum.all?(request, fn
        {"kind", value} -> Message.valid_message_kind?(value)
        {"importance", value} -> Message.valid_urgency?(value)
        {field, _value} -> field in ~w(title body link key)
      end)

    if SenderNames.nonblank?(title) and SenderNames.nonblank?(key) and valid_link? and valid_fields? do
      {:ok, key, Map.delete(request, "key")}
    else
      {:error, :invalid_notice}
    end
  end

  defp hosted_notice_content(_), do: {:error, :invalid_notice}

  defp forward(engine, %{person: person, key: device} = principal, frame) do
    original_message = Map.get(frame, "message")

    with :ok <- Message.validate_present_message_type(original_message),
         :ok <- valid_message(original_message),
         :ok <- Message.validate_typed_message(original_message),
         :ok <- valid_op(frame),
         :ok <- valid_conversation_send_fields(frame),
         {:ok, support} <- Conversation.support_from_frame(frame),
         {:ok, files} <- ConversationFiles.normalize(frame, engine, person, device),
         :ok <-
           if(files == [] or is_binary(frame["session_handle"]),
             do: :ok,
             else: {:error, "files"}
           ) do
      accepted_at = Map.get(principal, :request_at, AttentionServer.Clock.now_ms())
      {message, field_warnings} = Message.normalize_optional_fields(original_message, accepted_at)

      semantic =
        %{"type" => "forward", "message" => Message.without_duplicate_markers(original_message)}
        |> Map.merge(Map.take(frame, ~w(session_handle vendor_session_id)))
        |> Map.put("files", files)
        |> then(fn value -> if support, do: Map.put(value, "support", support), else: value end)

      op = frame["op_id"]

      case receipt(engine, person, device, op, semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          names = Enum.map(files, & &1["name"])

          cond do
            delivery_stopped?(engine, person) ->
              failure("inactive_account")

            (refused = v2_answer_ui(frame, message, names)) != :ok ->
              refused

            true ->
              {message, screen_warnings} = Message.admit_answer_ui(message, names)

              message = if frame[:agent_api_v2], do: Message.type_seen_only(message), else: message
              message = Message.normalize_kind(message)

              commit_forward(
                engine,
                person,
                device,
                op,
                semantic,
                message,
                frame,
                files,
                support,
                accepted_at,
                field_warnings ++ screen_warnings
              )
          end
      end
    else
      {:error, {:typed_message, code, reason}} -> failure({:typed_message, code, reason})
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp commit_forward(
         engine,
         person,
         device,
         op,
         semantic,
         message,
         frame,
         files,
         support,
         accepted_at,
         field_warnings
       ) do
    key = {person, message["sender_id"], message["message_id"]}

    case Map.get(engine.messages, key) do
      nil ->
        {next, seq} = next_seq(engine, person)
        {next, arrival} = next_free_order(next, person)

        origin_target =
          first_open_supersede_target(
            engine,
            person,
            {message["sender_id"], message["message_id"]},
            message
          )

        {placement_seq, group_thread, placement_origin_target} =
          case origin_target do
            {target_key, target} ->
              {Map.get(target, :placement_seq, target.accepted_seq),
               Message.valid_thread(message) || Placement.thread(engine, target_key, target),
               target_key}

            nil ->
              {seq, Message.valid_thread(message), nil}
          end

        # An agent API send with no thread of its own or inherited from a
        # superseded message gets a new one, kept as the record's thread and
        # returned to the agent. People's clients see it only once another
        # message joins it (Placement.person_thread/3).
        {group_thread, field_warnings} =
          if is_nil(group_thread) and frame[:agent_api_v2] == true do
            {Message.assigned_thread(key, seq),
             Enum.reject(field_warnings, &(&1["field"] == "thread"))}
          else
            {group_thread, field_warnings}
          end

        message =
          case origin_target do
            {_, target} -> Map.merge(Map.take(target.message, ["ask"]), message)
            nil -> message
          end

        record = %{
          message: message,
          origin: device,
          accepted_seq: seq,
          free_order: arrival,
          accepted_at: accepted_at,
          placement_seq: placement_seq,
          group_thread: group_thread,
          placement_origin_target: placement_origin_target,
          terminal: nil,
          source_binding: nil,
          source_result: nil,
          origin_result: nil,
          send_op_id: op,
          field_warnings: field_warnings,
          session_handle: Map.get(frame, "session_handle"),
          vendor_session_id: Map.get(frame, "vendor_session_id"),
          support: support,
          revision: 1,
          revisions: %{1 => message},
          revision_accepted_at: accepted_at,
          files_by_revision: %{1 => files}
        }

        record =
          if frame[:agent_api_v2] == true,
            do: Map.put(record, :agent_api_v2, true),
            else: record

        record = ProgressReminders.put_update(record, frame[:progress_due], accepted_at)

        fields =
          if record.session_handle,
            do: %{"seq" => seq, "revision" => 1, "session_handle" => record.session_handle},
            else: %{"seq" => seq}

        next =
          next
          |> join_assigned_thread(key, group_thread)
          |> put_message(key, record)
          |> BounceDecision.record_initial(key, record)
          |> put_event(person, seq, :delivery, key)
          |> queue_push_hint(person, seq, record)

        next =
          if record.session_handle do
            {next, feed_entry} = Conversation.on_send(next, person, device, record, key)
            event = next.events[{person, seq}]

            support =
              get_in(next.origin_sessions, [{person, device, record.session_handle}, :support])

            payload = %{
              "event_id" => feed_entry["event_id"],
              "listening_support" => support
            }

            put_row(next, :events, {person, seq}, Map.put(event, :payload, payload))
          else
            next
          end

        {next, warnings} =
          supersede_listed_targets(next, person, device, op, key, message, accepted_at)

        fields =
          if warnings == [],
            do: fields,
            else: Map.put(fields, "supersedes_warnings", warnings)

        fields = put_field_warnings(fields, field_warnings)

        fields =
          if is_map(support) and Map.has_key?(support, "origin_listener") do
            Map.put(
              fields,
              "listening_support",
              get_in(next.origin_sessions, [{person, device, record.session_handle}, :support])
            )
          else
            fields
          end

        next = save_receipt(next, person, device, op, semantic, fields)
        {:ok, next, fields}

      record ->
        message =
          case Map.get(engine.messages, Map.get(record, :placement_origin_target)) do
            %{message: inherited} -> Map.merge(Map.take(inherited, ["ask"]), message)
            _ -> message
          end


        if Map.get(frame, "session_handle") != Map.get(record, :session_handle) or
             Map.get(frame, "vendor_session_id") != Map.get(record, :vendor_session_id) or
             (not is_nil(support) and Map.get(record, :support) != support) or
             (Map.has_key?(frame, "session_handle") and
                (record.message != message or
                   Map.get(record, :files_by_revision, %{})[1] != files)) do
          failure("request_conflict")
        else
          reply =
            if Map.get(record, :session_handle),
              do: %{
                "seq" => record.accepted_seq,
                "revision" => Map.get(record, :revision, 1),
                "session_handle" => record.session_handle,
                "duplicate" => true
              },
              else: %{"seq" => record.accepted_seq, "duplicate" => true}

          reply = put_field_warnings(reply, Map.get(record, :field_warnings, field_warnings))
          {:ok, save_receipt(engine, person, device, op, semantic, reply), reply}
        end
    end
  end

  # A message that joins a thread assigned to an earlier message, alone in it
  # until now, changes that message so people's clients receive its thread.
  defp join_assigned_thread(engine, {person, sender, _} = key, thread) do
    with seq when is_integer(seq) <- Message.assigned_thread_seq(thread),
         %{key: {^person, ^sender, _} = first} when first != key <- engine.events[{person, seq}],
         %{} = record <- engine.messages[first],
         true <- Placement.lone_assigned_thread?(first, record, thread) do
      put_message(engine, first, Map.put(record, :thread_joined, true))
    else
      _ -> engine
    end
  end

  # A revision that moves a message into a thread assigned to an earlier
  # message joins it the same way a new message does.
  defp join_revised_thread(engine, key) do
    join_assigned_thread(engine, key, Placement.thread(engine, key, Map.fetch!(engine.messages, key)))
  end

  defp supersede_listed_targets(engine, person, device, op, new_key, message, accepted_at) do
    case Map.fetch(message, "supersedes") do
      :error ->
        {engine, []}

      {:ok, listed} when is_list(listed) ->
        {next, warnings, _seen} =
          Enum.reduce(listed, {engine, [], MapSet.new()}, fn id, {state, warnings, seen} ->
            if is_binary(id) and MapSet.member?(seen, id) do
              {state, warnings, seen}
            else
              seen = if is_binary(id), do: MapSet.put(seen, id), else: seen

              cond do
                not is_binary(id) or id == "" or id == elem(new_key, 2) ->
                  {state, [%{"message_id" => id, "reason" => "invalid"} | warnings], seen}

                true ->
                  target_key = {person, elem(new_key, 1), id}

                  case Map.get(state.messages, target_key) do
                    nil ->
                      {state, [%{"message_id" => id, "reason" => "unknown"} | warnings], seen}

                    %{terminal: terminal} = record
                    when not is_nil(terminal) or is_map_key(record, "full_bounced_at_ms") ->
                      {state, [%{"message_id" => id, "reason" => "closed"} | warnings], seen}

                    record ->
                      {supersede_target(
                         state,
                         person,
                         device,
                         op,
                         target_key,
                         record,
                         accepted_at
                       ), warnings, seen}
                  end
              end
            end
          end)

        {next, Enum.reverse(warnings)}

      {:ok, _other} ->
        {engine, [%{"reason" => "invalid"}]}
    end
  end

  defp first_open_supersede_target(engine, person, {sender, new_id}, message) do
    case Map.get(message, "supersedes") do
      listed when is_list(listed) ->
        listed
        |> Enum.reduce_while(MapSet.new(), fn id, seen ->
          cond do
            not is_binary(id) or id == "" or id == new_id or MapSet.member?(seen, id) ->
              {:cont, seen}

            true ->
              key = {person, sender, id}
              seen = MapSet.put(seen, id)

              case Map.get(engine.messages, key) do
                %{terminal: nil} = record -> {:halt, {:target, key, record}}
                _ -> {:cont, seen}
              end
          end
        end)
        |> case do
          {:target, key, record} -> {key, record}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp put_field_warnings(fields, []), do: fields

  defp put_field_warnings(fields, warnings),
    do: Map.put(fields, "field_warnings", warnings)

  defp supersede_target(engine, person, device, op, key, record, accepted_at) do
    {next, seq} = next_seq(engine, person)

    terminal = %{
      state: "superseded",
      at: accepted_at,
      by: nil,
      answer_present: false,
      answer: nil,
      actor: device,
      actor_id: device,
      actor_kind: :device,
      op_id: op,
      seq: seq
    }

    next =
      next
      |> put_message(key, %{record | terminal: terminal})
      |> put_event(person, seq, :lifecycle, key)
      |> then(fn state ->
        if is_binary(Map.get(record, :session_handle)),
          do: queue_push_hint(state, person, seq),
          else: state
      end)

    {next, terminal_entry} = Conversation.on_terminal(next, person, record, key, terminal)

    if terminal_entry do
      event = next.events[{person, seq}]

      payload = %{
        "event_id" => terminal_entry["event_id"],
        "request_revision" => terminal_entry["request_revision"]
      }

      put_row(next, :events, {person, seq}, Map.put(event, :payload, payload))
    else
      next
    end
  end

  defp terminal(engine, %{person: person, key: actor, kind: kind} = principal, frame, answer?) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         :ok <- valid_terminal_fields(frame, answer?) do
      semantic =
        terminal_semantic(frame, answer?)
        |> then(fn value ->
          if kind == :agent,
            do: Map.merge(value, Map.take(frame, ~w(acceptance_seq))),
            else: value
        end)

      op = frame["op_id"]

      case receipt(engine, person, actor, op, semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          case valid_answer_revision(engine, person, frame, answer?) do
            :ok ->
              commit_terminal(
                engine,
                person,
                actor,
                Map.get(principal, :id, actor),
                kind,
                op,
                semantic,
                frame,
                answer?,
                Map.get(principal, :request_at, AttentionServer.Clock.now_ms())
              )

            {:error, current} ->
              failure("stale_revision", "request_revision", %{"current_revision" => current})
          end
      end
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp commit_terminal(
         engine,
         person,
         actor,
         actor_id,
         kind,
         op,
         semantic,
         frame,
         answer?,
         committed_at
       ) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      nil ->
        failure("unknown_message")

      %{origin: origin}
      when not answer? and origin != actor and not is_map_key(frame, :account_retract) ->
        failure("not_origin")

      %{"full_bounced_at_ms" => _} when answer? ->
        failure("unknown_message")

      %{"full_bounced_at_ms" => _} when :erlang.map_get("state", frame) != "retracted" ->
        failure("closed")

      %{terminal: %{state: "retracted"} = terminal} when answer? ->
        failure("retracted", nil, retracted_terminal_snapshot(terminal))

      %{terminal: terminal} = record when not is_nil(terminal) ->
        failure("closed", nil, project_terminal(record, key, actor))

      record ->
        {next, seq} = next_seq(engine, person)

        terminal = terminal_record(frame, answer?, %{key: actor, id: actor_id, kind: kind}, op, seq, committed_at)

        reply =
          %{"seq" => seq}
          |> then(fn fields ->
            if terminal.state == "retracted",
              do: Map.merge(fields, %{"state" => "retracted", "retracted_at" => terminal.at}),
              else: fields
          end)

        next =
          next
          |> put_message(key, %{record | terminal: terminal})
          |> put_event(person, seq, :lifecycle, key)
          |> then(fn state ->
            if answer? or is_binary(Map.get(record, :session_handle)),
              do: queue_push_hint(state, person, seq),
              else: state
          end)
          |> save_receipt(person, actor, op, semantic, reply)

        {next, terminal_entry} = Conversation.on_terminal(next, person, record, key, terminal)

        next =
          if terminal_entry do
            event = next.events[{person, seq}]

            updated =
              Map.put(event, :payload, %{
                "event_id" => terminal_entry["event_id"],
                "request_revision" => terminal_entry["request_revision"]
              })

            put_row(next, :events, {person, seq}, updated)
          else
            next
          end

        next =
          if terminal_entry && terminal.state == "retracted" do
            {state, _conversation_seq} =
              append_conversation_fact(next, person, key, %{
                "kind" => "retraction",
                "author" => "origin",
                "event_id" => terminal_entry["event_id"],
                "request_revision" => terminal_entry["request_revision"],
                "session_handle" => record.session_handle,
                "terminal_seq" => seq,
                "terminal_state" => "retracted",
                "retracted_at" => terminal.at
              })

            state
          else
            next
          end

        {:ok, next, reply}
    end
  end

  @doc false
  def terminal_record(frame, answer?, actor, op, seq, committed_at) do
    terminal = %{
      state: if(answer?, do: "answered", else: frame["state"]),
      at: if(answer?, do: committed_at, else: frame["at"]),
      by: if(answer?, do: "answer", else: Map.get(frame, "by")),
      answer_present: answer?,
      answer: if(answer?, do: frame["answer"], else: nil),
      actor: actor.key,
      actor_id: actor.id,
      actor_kind: actor.kind,
      op_id: op,
      seq: seq
    }

    # Preserve the choice value independently of its optional path and note.
    if answer? do
      Enum.reduce([{:answer_path, frame["answer_path"]}, {:answer_note, frame["answer_note"]}],
        terminal, fn
          {key, value}, acc when is_binary(value) -> Map.put(acc, key, value)
          _, acc -> acc
        end)
      |> Map.put("answer_author", answer_author(actor.kind))
      |> AttentionServer.AnswerInput.put(AttentionServer.AnswerInput.from_frame(frame))
      |> put_selections(frame["answer_selections"])
      |> put_answer_groups(frame["answer_groups"])
    else
      terminal
    end
  end

  defp answer_author(kind) when kind in [:device, :browser], do: "person"
  defp answer_author(:agent), do: "agent"
  defp answer_author(_kind), do: "unknown"

  # UI/1 selections are kept under a string key, so the stored terminal holds
  # no atom an older Server lacks.
  defp put_selections(terminal, selections) when is_list(selections),
    do: Map.put(terminal, "selections", selections)

  defp put_selections(terminal, _selections), do: terminal

  # A grouped answer's per-group outcomes (docs/grouped-choices.md), also under
  # a string key.
  defp put_answer_groups(terminal, groups) when is_list(groups),
    do: Map.put(terminal, "answer_groups", groups)

  defp put_answer_groups(terminal, _groups), do: terminal

  defp answer_no_comment(engine, principal, request_id, request_revision),
    do: answer_no_comment(engine, principal, request_id, request_revision, nil)

  defp answer_no_comment(
         engine,
         %{person: person, key: _actor, kind: kind} = principal,
         request_id,
         request_revision,
         op_id
       ) do
    if kind in [:device, :browser] and Message.nonempty?(request_id) do
      matches =
        for {{^person, _sender, ^request_id} = key, record} <- engine.messages,
            BounceDecision.person_visible?(record),
            do: {key, record}

      case matches do
        [{key, record}] ->
          case no_comment_decision(record, key, principal, request_revision, op_id) do
            :commit ->
              commit_no_comment(
                engine,
                person,
                principal,
                key,
                record,
                op_id,
                Map.get(principal, :request_at, AttentionServer.Clock.now_ms())
              )

            {:duplicate, reply} -> {:ok, engine, reply}
            error -> error
          end

        _ ->
          failure("not_found")
      end
    else
      failure("invalid_field", "request_id")
    end
  end

  defp answer_no_comment(_engine, _principal, _request_id, _request_revision, _op_id),
    do: failure("forbidden")

  @doc false
  def no_comment_decision(record, key, %{key: actor, kind: kind}, revision, op_id \\ nil) do
    case valid_no_comment_revision(record, revision) do
      {:error, current} ->
        failure("stale_revision", "request_revision", %{"current_revision" => current})

      :ok ->
        case record.terminal do
          nil -> :commit
          %{kind: "no_comment", seq: seq} = terminal ->
            if distinct_no_comment_operation?(terminal, actor, kind, op_id) do
              failure("closed", nil, project_terminal(record, key, actor))
            else
              {:duplicate, %{"seq" => seq, "terminal_kind" => "no_comment", "duplicate" => true}}
            end

          _ -> failure("closed", nil, project_terminal(record, key, actor))
        end
    end
  end

  defp valid_no_comment_revision(record, supplied) do
    if is_nil(record.terminal) do
      current = Map.get(record, :revision, 1)
      # Revisions start at one and advance contiguously for this bound message.
      # No comment may arrive after a revision without changing its authored bytes.
      if is_integer(supplied) and supplied > 0 and supplied <= current,
        do: :ok,
        else: {:error, current}
    else
      :ok
    end
  end

  defp distinct_no_comment_operation?(
         %{actor: committed_actor, actor_kind: :device},
         actor,
         :device,
         _op_id
       )
       when is_binary(committed_actor) and committed_actor != actor,
       do: true

  defp distinct_no_comment_operation?(%{actor: actor, op_id: committed_op}, actor, _kind, op_id)
       when not is_nil(committed_op) and not is_nil(op_id),
       do: committed_op != op_id

  # Browser session changes and absent IDs do not prove a new operation.
  # Keep compatible recovery, including a direct retry after reconciliation.
  defp distinct_no_comment_operation?(_terminal, _actor, _kind, _op_id), do: false

  @doc false
  def no_comment_terminal(%{key: actor, kind: kind} = principal, op_id, seq, committed_at) do
    %{
      "answer_author" => answer_author(kind),
      state: "answered",
      kind: "no_comment",
      at: committed_at,
      by: "answer_no_comment",
      answer_present: false,
      answer: nil,
      actor: actor,
      actor_id: Map.get(principal, :id, actor),
      actor_kind: kind,
      op_id: op_id,
      seq: seq
    }
  end

  defp commit_no_comment(engine, person, principal, key, record, op_id, committed_at) do
    {next, seq} = next_seq(engine, person)
    terminal = no_comment_terminal(principal, op_id, seq, committed_at)

    next =
      next
      |> put_message(key, %{record | terminal: terminal})
      |> put_event(person, seq, :lifecycle, key)
      |> queue_push_hint(person, seq)

    {next, terminal_entry} = Conversation.on_terminal(next, person, record, key, terminal)

    next =
      if terminal_entry do
        event = next.events[{person, seq}]

        updated =
          Map.put(event, :payload, %{
            "event_id" => terminal_entry["event_id"],
            "request_revision" => terminal_entry["request_revision"]
          })

        put_row(next, :events, {person, seq}, updated)
      else
        next
      end

    {:ok, next, %{"seq" => seq, "terminal_kind" => "no_comment"}}
  end

  defp valid_message(message) do
    case Message.validate(message) do
      :ok -> :ok
      error -> error
    end
  end

  defp valid_answer_revision(_engine, _person, _frame, false), do: :ok

  defp valid_answer_revision(engine, person, frame, true) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{session_handle: handle, terminal: nil} = record when is_binary(handle) ->
        current = record.revision
        supplied = Map.get(frame, "request_revision")

        if (current == 1 and is_nil(supplied)) or supplied == current,
          do: :ok,
          else: {:error, current}

      _ ->
        :ok
    end
  end

  defp message_open(engine, %{person: person, key: device, kind: kind} = principal, frame)
       when kind in [:device, :browser] do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         :ok <- valid_no_selectors(frame),
         true <- is_integer(frame["request_revision"]) and frame["request_revision"] > 0 do
      semantic = open_semantic(frame)

      case receipt(engine, person, device, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          key = {person, frame["sender_id"], frame["message_id"]}

          case Map.get(engine.messages, key) do
            nil ->
              failure("not_found")

            record ->
              if Map.has_key?(
                   Map.get(record, :revisions, %{1 => record.message}),
                   frame["request_revision"]
                 ) do
                case BounceDecision.open_at(
                       engine,
                       key,
                       record,
                       frame["request_revision"],
                       principal.request_at
                     ) do
                  {:ok, next, _substantive_revision} ->
                    reply = open_reply(frame)

                    {:ok, save_receipt(next, person, device, frame["op_id"], semantic, reply),
                     reply}

                  {:error, :invalid_revision} ->
                    failure("invalid_field", "request_revision")
                end
              else
                failure("invalid_field", "request_revision")
              end
          end
      end
    else
      false -> failure("invalid_field", "request_revision")
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp message_open(_engine, _principal, _frame), do: failure("forbidden")

  @doc false
  def open_semantic(frame),
    do: frame |> Map.take(~w(sender_id message_id request_revision)) |> Map.put("type", "message_open")

  @doc false
  def open_reply(frame),
    do: frame |> Map.take(~w(op_id sender_id message_id request_revision)) |> Map.put("opened", true)

  defp conversation_read(engine, %{person: person, key: actor}, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame) do
      semantic = Map.take(frame, ~w(type sender_id message_id read_through_conversation_seq))
      op = frame["op_id"]

      case receipt(engine, person, actor, op, semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_conversation_read(engine, person, actor, frame, semantic)
      end
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  # Current per-reply values let a partial read update the retained maximum in
  # the very same durable transition as its read position. An empty aggregate
  # leaves the last valid group score intact, including on the final read.
  def retain_reply_scores(engine, person, entries) do
    scores =
      Enum.reduce(entries, %{}, fn
        %{"sender_id" => sender, "message_id" => id, "conversation_seq" => seq, "score" => score},
        acc
        when is_number(score) and score >= 0 and score <= 1 ->
          Map.update(acc, {person, sender, id}, %{seq => score}, &Map.put(&1, seq, score))

        _, acc ->
          acc
      end)

    previous_keys = RouteBIndex.scored_reply_items(engine.route_b_index, person)
    keys = Enum.into(Map.keys(scores), MapSet.new(previous_keys))

    {history, index, changed_entries} =
      Enum.reduce(
        keys,
        {engine.reply_group_history, engine.route_b_index, []},
        fn key, {history, index, changed_entries} ->
          current = Map.get(scores, key, %{})
          prior = Map.get(history, key, %{scores: %{}})

          changed_entries =
            AttentionServer.ReplyPriority.changed_score_entries(person, prior.scores, current) ++
              changed_entries

          had_scores? = map_size(prior.scores) > 0
          has_scores? = map_size(current) > 0

          index =
            if had_scores? != has_scores?,
              do: RouteBIndex.put_reply_scores(index, key, current),
              else: index

          {Map.put(history, key, update_reply_aggregate(prior, current)), index, changed_entries}
        end
      )

    engine =
      Enum.reduce(keys, %{engine | route_b_index: index}, fn key, acc ->
        put_row(acc, :reply_group_history, key, Map.fetch!(history, key))
      end)

    {engine, changed_entries}
  end

  defp retain_read_group_score(engine, key, position) do
    case Map.fetch(engine.reply_group_history, key) do
      {:ok, prior} ->
        remaining = Map.reject(prior.scores, fn {seq, _} -> seq <= position end)

        index = RouteBIndex.put_reply_scores(engine.route_b_index, key, remaining)

        put_row(
          %{engine | route_b_index: index},
          :reply_group_history,
          key,
          update_reply_aggregate(prior, remaining)
        )

      :error ->
        engine
    end
  end

  defp update_reply_aggregate(prior, scores) do
    next = Map.put(prior, :scores, scores)
    if map_size(scores) == 0, do: next, else: Map.put(next, :score, Enum.max(Map.values(scores)))
  end

  defp commit_conversation_read(engine, person, actor, frame, semantic) do
    key = {person, frame["sender_id"], frame["message_id"]}
    position = frame["read_through_conversation_seq"]

    case Map.get(engine.messages, key) do
      nil ->
        failure("not_found")

      %{origin: ^actor} ->
        failure("not_person")

      _record ->
        case Map.get(engine.conversation_events, {person, position}) do
          %{key: ^key, payload: %{"kind" => "reply", "author" => "origin"}} ->
            current = Map.get(engine.chat_read_positions, key, 0)

            if position <= current do
              fields = %{"read_through_conversation_seq" => current}
              next = save_receipt(engine, person, actor, frame["op_id"], semantic, fields)
              {:ok, next, fields}
            else
              {next, seq} = next_conversation_seq(engine, person)
              # Origin-feed IDs are decimal strings; this prefix keeps read events distinct.
              event_id = "read:" <> Integer.to_string(seq)

              payload = %{
                "kind" => "read_position",
                "event_id" => event_id,
                "read_through_conversation_seq" => position
              }

              fields = %{
                "read_through_conversation_seq" => position,
                "seq" => seq,
                "event_id" => event_id
              }

              next =
                next
                |> then(fn state ->
                  put_row(state, :chat_read_positions, key, position)
                end)
                |> retain_read_group_score(key, position)
                |> put_conversation_event(person, seq, key, payload)
                |> queue_conversation_hint(person, seq)
                |> save_receipt(person, actor, frame["op_id"], semantic, fields)

              {:ok, next, fields}
            end

          _ ->
            failure("invalid_field", "read_through_conversation_seq")
        end
    end
  end

  defp discussion(engine, %{person: person, key: actor} = principal, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         {:ok, files} <- ConversationFiles.normalize(frame, engine, person, actor),
         {:ok, frame} <- conversation_text(frame, files),
         true <- is_integer(frame["request_revision"]) and frame["request_revision"] >= 1 do
      semantic =
        frame
        |> Map.take(~w(type sender_id message_id request_revision text))
        |> Map.put("files", files)

      op = frame["op_id"]

      case receipt(engine, person, actor, op, semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_discussion(engine, person, actor, frame, semantic, files, request_now(principal))
      end
    else
      {:error, field} -> failure("invalid_field", field)
      false -> failure("invalid_field", "request_revision")
    end
  end

  defp commit_discussion(engine, person, actor, frame, semantic, files, now) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{session_handle: handle, origin: origin} = record
      when is_binary(handle) and actor != origin and not is_map_key(record, "full_bounced_at_ms") ->
        cond do
          # Chat closes 10 minutes after the item closes.
          AttentionServer.ChatWindow.record_closed?(record, now) ->
            failure("chat_closed")

          frame["request_revision"] <= record.revision ->
          {next, seq} = next_conversation_seq(engine, person)

          entry =
            %{
              "kind" => "discussion",
              "author" => "person",
              "delivery_acks" => true,
              "sender_id" => frame["sender_id"],
              "message_id" => frame["message_id"],
              "session_handle" => handle,
              "request_revision" => frame["request_revision"],
              "op_id" => frame["op_id"],
              "text" => frame["text"]
            }
            |> ConversationFiles.put_entry(files)

          {next, feed_entry} = Conversation.append_entry(next, person, origin, entry)
          fields = %{"seq" => seq, "event_id" => feed_entry["event_id"]}

          next =
            next
            |> put_conversation_event(person, seq, key, feed_entry)
            |> queue_conversation_hint(person, seq)
            |> save_receipt(person, actor, frame["op_id"], semantic, fields)

          {:ok, next, fields}

          true ->
            failure("invalid_field", "request_revision")
        end

      %{origin: ^actor} ->
        failure("not_person")

      _ ->
        failure("not_found")
    end
  end

  defp conversation_reply(engine, %{person: person, key: actor} = principal, frame) do
    record = Map.get(engine.messages, {person, frame["sender_id"], frame["message_id"]}, %{})
    frame = if frame[:agent_api_v2], do: frame, else: Map.update(frame, "request_revision", nil, &AttentionServer.Mementos.person_revision(record, &1))

    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         {:ok, files} <- ConversationFiles.normalize(frame, engine, person, actor),
         {:ok, frame} <- conversation_text(frame, files),
         true <- valid_reply_target?(frame),
         true <- is_integer(frame["request_revision"]) and frame["request_revision"] > 0 do
      semantic =
        frame
        |> Map.take(~w(type sender_id message_id in_reply_to request_revision text))
        |> Map.put("files", files)

      case receipt(engine, person, actor, frame["op_id"], semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_conversation_reply(engine, person, actor, frame, semantic, files, request_now(principal))
      end
    else
      {:error, field} -> failure("invalid_field", field)
      false -> failure("invalid_field", "in_reply_to")
    end
  end

  defp commit_conversation_reply(engine, person, actor, frame, semantic, files, now) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{origin: origin} when origin != actor ->
        failure("not_origin")

      %{"full_bounced_at_ms" => _} ->
        failure("closed")

      %{origin: ^actor, session_handle: handle} = record when is_binary(handle) ->
        revision = frame["request_revision"]

        # Chat closes 10 minutes after the item closes.
        with false <- AttentionServer.ChatWindow.record_closed?(record, now),
             {:ok, acted, acted_turn} <- reply_target(engine, person, actor, key, frame) do
          {next, seq} = next_conversation_seq(acted, person)
          {next, arrival} = next_free_order(next, person)

          entry =
            %{
              "kind" => "reply",
              "author" => "origin",
              "sender_id" => frame["sender_id"],
              "message_id" => frame["message_id"],
              "session_handle" => handle,
              "request_revision" => revision,
              "op_id" => frame["op_id"],
              "text" => frame["text"]
            }
            |> ConversationFiles.put_entry(files)
            |> then(fn entry ->
              if is_integer(frame["in_reply_to"]),
                do: Map.put(entry, "in_reply_to", Integer.to_string(frame["in_reply_to"])),
                else: entry
            end)

          {next, feed_entry} = Conversation.append_entry(next, person, actor, entry)
          fields = %{"seq" => seq, "event_id" => feed_entry["event_id"]}

          next =
            next
            |> put_conversation_event(person, seq, key, feed_entry)
            |> put_reply_free_order(person, seq, arrival)
            |> queue_conversation_hint(person, seq)
            |> save_receipt(person, actor, frame["op_id"], semantic, fields)

          # Further replies to the same person event are accepted; only the
          # first one records the event as acted on.
          next =
            if acted_turn do
              {next, _acted_seq} =
                append_acted_fact(
                  next,
                  person,
                  key,
                  acted_turn["event_id"],
                  feed_entry["event_id"],
                  revision,
                  handle
                )

              next
            else
              next
            end

          {:ok, next, fields}
        else
          true -> failure("chat_closed")
          {:error, :stale_revision} -> failure("stale_revision")
          {:error, :inactive_account} -> failure("inactive_account")
          _ -> failure("not_found")
        end

      %{origin: _} ->
        failure("not_origin")

      _ ->
        failure("not_found")
    end
  end

  defp valid_reply_target?(%{agent_api_v2: true} = frame)
       when not is_map_key(frame, "in_reply_to"),
       do: true

  defp valid_reply_target?(%{"in_reply_to" => seq}), do: is_integer(seq) and seq > 0
  defp valid_reply_target?(_), do: false

  defp reply_target(engine, person, _actor, _key, %{agent_api_v2: true} = frame)
       when not is_map_key(frame, "in_reply_to") do
    with :ok <- delivery_allowed(engine, person), do: {:ok, engine, nil}
  end

  defp reply_target(engine, person, actor, key, frame) do
    seq = frame["in_reply_to"]

    with {:ok, %{"kind" => "discussion"} = turn} <-
           Conversation.person_entry(engine, person, actor, seq, key),
         {:ok, acted, first?} <-
           conversation_act_for_reply(engine, person, actor, seq, frame["op_id"]) do
      {:ok, acted, if(first?, do: turn)}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  # A turn needs text or files; a turn with files may leave the text empty or absent.
  defp conversation_text(%{"text" => text} = frame, files) when is_binary(text) do
    if String.valid?(text) and (text != "" or files != []),
      do: {:ok, frame},
      else: {:error, "text"}
  end

  defp conversation_text(frame, files) when files != [] and not is_map_key(frame, "text"),
    do: {:ok, Map.put(frame, "text", "")}

  defp conversation_text(_frame, _files), do: {:error, "text"}

  defp conversation_revise(engine, %{person: person, key: actor} = principal, frame) do
    with :ok <- Message.validate_present_message_type(frame["message"]),
         :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         :ok <- valid_revision_message(engine, person, frame["message"]),
         {:ok, uploaded} <- ConversationFiles.normalize(frame, engine, person, actor),
         {:ok, files} <- revision_files(frame, uploaded),
         true <- is_integer(frame["base_revision"]) and frame["base_revision"] > 0,
         true <-
           frame["message"]["sender_id"] == frame["sender_id"] and
             frame["message"]["message_id"] == frame["message_id"] do
      semantic =
        frame
        |> Map.take(~w(type sender_id message_id base_revision in_reply_to message))
        |> Map.update("message", nil, &Message.without_duplicate_markers/1)
        |> Map.put("files", files)

      case receipt(engine, person, actor, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          commit_conversation_revise(
            engine,
            person,
            actor,
            frame,
            semantic,
            files,
            uploaded,
            Map.get(principal, :request_at, AttentionServer.Clock.now_ms())
          )
      end
    else
      {:error, {:typed_message, code, reason}} -> failure({:typed_message, code, reason})
      {:error, field} -> failure("invalid_field", field)
      false -> failure("invalid_field", "base_revision")
    end
  end

  defp revision_files(%{agent_file_order: order}, uploaded) do
    {files, []} =
      Enum.map_reduce(order, uploaded, fn
        {:carried, file}, remaining -> {file, remaining}
        :uploaded, [file | remaining] -> {file, remaining}
      end)

    names = Enum.map(files, & &1["name"])
    if length(names) == length(Enum.uniq(names)), do: {:ok, files}, else: {:error, "file_ids"}
  end

  defp revision_files(_frame, uploaded), do: {:ok, uploaded}

  defp commit_conversation_revise(
         engine,
         person,
         actor,
         frame,
         semantic,
         files,
         uploaded,
         accepted_at
       ) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{"full_bounced_at_ms" => _, origin: ^actor} ->
        failure("closed")

      %{origin: ^actor, session_handle: handle, terminal: nil} = record
      when is_binary(handle) ->
        revised_message = effective_revised_message(record.message, frame["message"])

        names = record.files_by_revision |> Map.get(1, []) |> Enum.map(& &1["name"])

        with :ok <- valid_message(revised_message),
             :ok <- Message.validate_typed_message(revised_message),
             :ok <- v2_answer_ui(frame, revised_message, names) do
          {revised_message, screen_warnings} = Message.admit_answer_ui(revised_message, names)

          if AttentionServer.Mementos.agent_revision(record) != frame["base_revision"] do
            failure("stale_revision", "base_revision", %{
              "current_revision" => AttentionServer.Mementos.agent_revision(record)
            })
          else
            previous_files = get_in(record, [:files_by_revision, record.revision]) || []

            if not Map.get(frame, :progress_due_explicit, false) and AttentionServer.Mementos.only?(
                 record.message,
                 previous_files,
                 revised_message,
                 files
               ) do
              # Keep the same canonical kind as sends and visible revisions;
              # legacy FYI Progress must not look like a person content change.
              revised_message = Message.normalize_kind(revised_message)

              updated =
                record
                |> Map.put(:message, revised_message)
                |> Map.put(
                  :revisions,
                  Map.put(
                    Map.get(record, :revisions, %{1 => record.message}),
                    record.revision,
                    revised_message
                  )
                )
                |> then(&AttentionServer.Mementos.advance(record, &1, true))

              {next, entry} =
                Conversation.append_entry(engine, person, actor, %{
                  "kind" => "revision",
                  "author" => "origin",
                  "sender_id" => elem(key, 1),
                  "message_id" => elem(key, 2),
                  "session_handle" => handle,
                  "request_revision" => AttentionServer.Mementos.agent_revision(updated),
                  "agent_request_revision" => AttentionServer.Mementos.agent_revision(updated),
                  "op_id" => frame["op_id"],
                  "message" => revised_message
                })

              fields = %{
                "revision" => AttentionServer.Mementos.agent_revision(updated),
                "event_id" => entry["event_id"]
              }

              next =
                next
                |> put_message(key, updated)
                |> join_revised_thread(key)
                |> save_receipt(person, actor, frame["op_id"], semantic, fields)

              {:ok, next, fields}
            else
              case maybe_act_person_entry_for_delivery(engine, person, actor, key, frame) do
                {:ok, acted} ->
                  {next, seq} = next_conversation_seq(acted, person)
                  revision = record.revision + 1
                  revisions = Map.get(record, :revisions, %{1 => record.message})

                  {message, normalized_warnings} =
                    Message.normalize_optional_fields(revised_message, accepted_at)

                  message =
                    if frame[:agent_api_v2], do: Message.type_seen_only(message), else: message

                  message = Message.normalize_kind(message)
                  field_warnings = normalized_warnings ++ screen_warnings

                  updated =
                    Map.merge(record, %{
                      message: message,
                      revision: revision,
                      revisions: Map.put(revisions, revision, message),
                      revision_accepted_at: accepted_at,
                      field_warnings: field_warnings,
                      files_by_revision:
                        Map.put(Map.get(record, :files_by_revision, %{}), revision, files)
                    })

                  updated = AttentionServer.Mementos.advance(record, updated, false)

                  updated =
                    if Map.has_key?(updated, :progress_dismissed_revision) and
                         (not Message.progress_message?(message) or
                            BounceDecision.progress_changed?(record.message, message)),
                       do: Map.delete(updated, :progress_dismissed_revision),
                       else: updated

                  updated = ProgressReminders.put_update(updated, frame[:progress_due], accepted_at)

                  entry =
                    %{
                      "kind" => "revision",
                      "author" => "origin",
                      "sender_id" => frame["sender_id"],
                      "message_id" => frame["message_id"],
                      "session_handle" => handle,
                      "request_revision" => revision,
                      "op_id" => frame["op_id"],
                      "message" => message
                    }
                    |> then(fn entry ->
                      if AttentionServer.Mementos.agent_revision(updated) != revision,
                        do: Map.put(entry, "agent_request_revision", AttentionServer.Mementos.agent_revision(updated)), else: entry
                    end)
                    |> then(fn entry ->
                      if is_integer(frame["in_reply_to"]),
                        do: Map.put(entry, "in_reply_to", Integer.to_string(frame["in_reply_to"])),
                        else: entry
                    end)
                    |> ConversationFiles.put_entry(uploaded)
                    |> then(fn entry ->
                      if Map.has_key?(frame, :agent_file_order),
                        do: Map.put(entry, "agent_api_v2_files", true),
                        else: entry
                    end)

                  {next, feed_entry} = Conversation.append_entry(next, person, actor, entry)

                  fields =
                    %{
                      "seq" => seq,
                      "event_id" => feed_entry["event_id"],
                      "revision" => AttentionServer.Mementos.agent_revision(updated)
                    }
                    |> put_field_warnings(field_warnings)

                  {next, _substantive_revision, _changed?} =
                    BounceDecision.record_revision(
                      next,
                      key,
                      record,
                      revision,
                      message,
                      files,
                      accepted_at,
                      seq,
                      in_reply_to: frame["in_reply_to"]
                    )

                  next =
                    next
                    |> put_message(key, updated)
                    |> join_revised_thread(key)
                    |> BounceDecision.hold_timing(key)
                    |> put_conversation_event(person, seq, key, feed_entry)
                    |> queue_conversation_hint(person, seq)
                    |> save_receipt(person, actor, frame["op_id"], semantic, fields)

                  next =
                    if is_integer(frame["in_reply_to"]) do
                      acted_turn =
                        engine.origin_feeds[{person, actor}].entries[frame["in_reply_to"]]

                      {state, _acted_seq} =
                        append_acted_fact(
                          next,
                          person,
                          key,
                          acted_turn["event_id"],
                          feed_entry["event_id"],
                          revision,
                          handle
                        )

                      state
                    else
                      next
                    end

                  {:ok, next, fields}

                {:error, reason} ->
                  failure(Atom.to_string(reason))
              end
            end
          end
        else
          {:error, {:answer_ui_invalid, _}, _, _} = refused ->
            refused

          {:error, {:typed_message, code, reason}} ->
            failure({:typed_message, code, reason})

          {:error, field} ->
            failure("invalid_field", field)
        end

      %{terminal: terminal} when not is_nil(terminal) ->
        failure("closed")

      %{origin: _} ->
        failure("not_origin")

      _ ->
        failure("not_found")
    end
  end

  defp effective_revised_message(stored, revised) do
    revised = Map.merge(Map.take(stored, ["mementos", "thread", "ask"]), revised)
    revised =
      if Message.alarm?(stored), do: Map.put_new(revised, "alarm", true), else: revised

    # An inferred historical FYI may have a noncanonical Seen action. Its
    # original action remains usable, and untyped edits retain their admission rules.
    carry_type? =
      Map.has_key?(stored, "message_type") and
        (stored["message_type"] != "fyi" or Message.validate_typed_message(stored) == :ok)

    # Preserve legacy untyped revisions that intentionally remove Progress.
    carried_type =
      if stored["message_type"] == "progress" and not Map.has_key?(revised, "progress"),
        do: "fyi",
        else: stored["message_type"]

    revised =
      if not Map.has_key?(revised, "message_type") and carry_type?,
        do: Map.put(revised, "message_type", carried_type),
        else: revised

    if Map.has_key?(revised, "message_type") and not Map.has_key?(revised, "answer_ui") and
         Map.has_key?(stored, "answer_ui"),
       do:
         revised
         |> Map.put("answer_ui", stored["answer_ui"])
         |> then(fn carried ->
           if Map.has_key?(stored, "answer_ui_unavailable"),
             do: Map.put(carried, "answer_ui_unavailable", stored["answer_ui_unavailable"]),
             else: carried
         end),
       else: revised
  end

  defp valid_revision_message(engine, person, message)
       when is_map(message) and not is_struct(message) do
    key = {person, Map.get(message, "sender_id"), Map.get(message, "message_id")}

    case Map.get(engine.messages, key) do
      %{message: stored} when is_map(stored) ->
        if Map.has_key?(message, "message_type") or Map.has_key?(stored, "message_type") do
          with :ok <- Message.validate_revision_base(message),
               revised <- effective_revised_message(stored, message),
               :ok <- Message.validate_typed_message(revised) do
            :ok
          end
        else
          valid_message(message)
        end

      _ ->
        with :ok <- valid_message(message),
             :ok <- Message.validate_typed_message(message) do
          :ok
        end
    end
  end

  defp valid_revision_message(_engine, _person, message), do: valid_message(message)

  # Replies to one person event are not limited to one: a later reply leaves the
  # event's acted record as it is. Duplicate operations are caught earlier by
  # their receipt.
  defp conversation_act_for_reply(engine, person, actor, event_id, op_id) do
    if Map.has_key?(engine.origin_actions, {person, actor, event_id}) do
      with :ok <- delivery_allowed(engine, person), do: {:ok, engine, false}
    else
      with {:ok, acted} <- conversation_act_for_delivery(engine, person, actor, event_id, op_id),
           do: {:ok, acted, true}
    end
  end

  defp conversation_act_for_delivery(engine, person, actor, event_id, op_id) do
    with {:ok, acted} <- Conversation.act(engine, person, actor, event_id, op_id),
         :ok <- delivery_allowed(engine, person) do
      {:ok, acted}
    end
  end

  defp maybe_act_person_entry_for_delivery(engine, person, origin, key, frame) do
    with {:ok, acted} <- maybe_act_person_entry(engine, person, origin, key, frame),
         :ok <- delivery_allowed(engine, person) do
      {:ok, acted}
    end
  end

  defp delivery_allowed(engine, person) do
    if delivery_stopped?(engine, person), do: {:error, :inactive_account}, else: :ok
  end

  defp maybe_act_person_entry(engine, _person, _origin, _key, %{"in_reply_to" => nil}),
    do: {:ok, engine}

  defp maybe_act_person_entry(engine, _person, _origin, _key, frame)
       when not is_map_key(frame, "in_reply_to"),
       do: {:ok, engine}

  defp maybe_act_person_entry(engine, person, origin, key, frame) do
    seq = frame["in_reply_to"]

    with true <- is_integer(seq) and seq > 0,
         {:ok, _entry} <- Conversation.person_entry(engine, person, origin, seq, key) do
      Conversation.act(engine, person, origin, seq, frame["op_id"])
    else
      _ -> {:error, :not_found}
    end
  end

  defp conversation_withdraw(engine, %{person: person, key: actor} = principal, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame) do
      semantic = Map.take(frame, ~w(type sender_id message_id in_reply_to))

      case receipt(engine, person, actor, frame["op_id"], semantic) do
        {:duplicate, reply} ->
          {:ok, engine, reply}

        :conflict ->
          failure("operation_conflict")

        :missing ->
          commit_conversation_withdraw(
            engine,
            person,
            principal,
            frame,
            semantic,
            Map.get(principal, :request_at, AttentionServer.Clock.now_ms())
          )
      end
    else
      {:error, field} -> failure("invalid_field", field)
    end
  end

  defp commit_conversation_withdraw(
         engine,
         person,
         %{key: actor, kind: kind} = principal,
         frame,
         semantic,
         request_at
       ) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{origin: origin} when origin != actor and not is_map_key(frame, :account_retract) ->
        failure("not_origin")

      %{origin: origin} when origin != actor and is_map_key(frame, "in_reply_to") ->
        failure("not_origin")

      %{session_handle: handle, terminal: nil}
      when is_binary(handle) or is_map_key(frame, :account_retract) or
             (is_nil(handle) and frame.agent_api_v2 == true) ->
        with {:ok, acted} <- maybe_act_person_entry(engine, person, actor, key, frame) do
          terminal_frame =
            frame
            |> Map.put("state", "retracted")
            |> Map.put("at", request_at)
            |> Map.put("by", "origin_withdrawal")

          case commit_terminal(
                 acted,
                 person,
                 actor,
                 Map.get(principal, :id, actor),
                 kind,
                 frame["op_id"],
                 semantic,
                 terminal_frame,
                 false,
                 request_at
               ) do
            {:ok, next, fields} ->
              if is_integer(frame["in_reply_to"]) do
                acted_turn = engine.origin_feeds[{person, actor}].entries[frame["in_reply_to"]]
                feed = next.origin_feeds[{person, actor}]
                acting_turn = feed.entries[feed.high]

                {next, _acted_seq} =
                  append_acted_fact(
                    next,
                    person,
                    key,
                    acted_turn["event_id"],
                    acting_turn["event_id"],
                    next.messages[key].revision,
                    handle
                  )

                {:ok, next, fields}
              else
                {:ok, next, fields}
              end

            other ->
              other
          end
        else
          {:error, reason} -> failure(Atom.to_string(reason))
        end

      %{terminal: %{state: "retracted"} = terminal} ->
        failure("already_retracted", nil, retracted_terminal_snapshot(terminal))

      %{terminal: terminal} when not is_nil(terminal) ->
        failure("closed")

      %{origin: _} ->
        failure("not_origin")

      _ ->
        failure("not_found")
    end
  end

  defp conversation_result(engine, %{person: person, key: actor}, frame) do
    with :ok <- valid_op(frame),
         :ok <- valid_global_id(frame),
         true <- is_integer(frame["in_reply_to"]) and frame["in_reply_to"] > 0,
         true <- frame["status"] in ~w(received applied refused) do
      semantic = Map.take(frame, ~w(type sender_id message_id in_reply_to status))

      case receipt(engine, person, actor, frame["op_id"], semantic) do
        {:duplicate, reply} -> {:ok, engine, reply}
        :conflict -> failure("operation_conflict")
        :missing -> commit_conversation_result(engine, person, actor, frame, semantic)
      end
    else
      {:error, field} -> failure("invalid_field", field)
      false -> failure("invalid_field", "status")
    end
  end

  defp commit_conversation_result(engine, person, actor, frame, semantic) do
    key = {person, frame["sender_id"], frame["message_id"]}

    case Map.get(engine.messages, key) do
      %{origin: ^actor, session_handle: handle, terminal: %{state: "answered"} = terminal} =
          record
      when is_binary(handle) ->
        with {:ok, %{"kind" => "terminal", "terminal_state" => "answered"}} <-
               Conversation.person_entry(engine, person, actor, frame["in_reply_to"], key),
             true <-
               terminal.seq ==
                 terminal_entry_relay_seq(engine, person, actor, frame["in_reply_to"]) do
          prior = Map.get(record, :origin_result)

          cond do
            prior && prior.status in ~w(applied refused) ->
              failure("receipt_conflict")

            prior && prior.status == frame["status"] ->
              failure("receipt_conflict")

            prior && frame["status"] == "received" ->
              failure("receipt_conflict")

            true ->
              with {:ok, acted} <- act_answer_once(engine, person, actor, frame, prior) do
                {next, seq} = next_conversation_seq(acted, person)

                outcome = %{
                  status: frame["status"],
                  result_ref: frame["op_id"],
                  terminal_seq: terminal.seq,
                  revision: if(prior, do: prior.revision + 1, else: 1)
                }

                entry = %{
                  "kind" => "result",
                  "author" => "origin",
                  "sender_id" => frame["sender_id"],
                  "message_id" => frame["message_id"],
                  "session_handle" => handle,
                  "request_revision" => record.revision,
                  "in_reply_to" => Integer.to_string(frame["in_reply_to"]),
                  "op_id" => frame["op_id"],
                  "status" => frame["status"]
                }

                {next, feed_entry} = Conversation.append_entry(next, person, actor, entry)

                fields = %{
                  "seq" => seq,
                  "event_id" => feed_entry["event_id"],
                  "status" => frame["status"],
                  "result_revision" => outcome.revision
                }

                next =
                  next
                  |> put_message(key, Map.put(record, :origin_result, outcome))
                  |> put_conversation_event(person, seq, key, feed_entry)
                  |> queue_conversation_hint(person, seq)
                  |> save_receipt(person, actor, frame["op_id"], semantic, fields)

                next =
                  if is_nil(prior) do
                    acted_turn =
                      engine.origin_feeds[{person, actor}].entries[frame["in_reply_to"]]

                    {state, _acted_seq} =
                      append_acted_fact(
                        next,
                        person,
                        key,
                        acted_turn["event_id"],
                        feed_entry["event_id"],
                        record.revision,
                        handle
                      )

                    state
                  else
                    next
                  end

                {:ok, next, fields}
              else
                {:error, reason} -> failure(Atom.to_string(reason))
              end
          end
        else
          _ -> failure("not_found")
        end

      %{origin: ^actor, terminal: nil} ->
        failure("not_answered")

      %{origin: ^actor} ->
        failure("not_answered")

      %{origin: _} ->
        failure("not_origin")

      _ ->
        failure("not_found")
    end
  end

  defp act_answer_once(engine, _person, _origin, _frame, prior) when not is_nil(prior),
    do: {:ok, engine}

  defp act_answer_once(engine, person, origin, frame, nil),
    do: Conversation.act(engine, person, origin, frame["in_reply_to"], frame["op_id"])

  defp terminal_entry_relay_seq(engine, person, origin, feed_seq) do
    engine.origin_feeds[{person, origin}].entries[feed_seq]["terminal_seq"]
  end

  # Only first acceptance calls this allocator; migration and replay never do.
  # The counter and arrival are part of the same committed Engine snapshot.
  defp next_free_order(engine, person) do
    order = Map.get(engine.free_order_highs, person, 0) + 1
    {put_row(engine, :free_order_highs, person, order), order}
  end

  defp put_reply_free_order(engine, person, seq, order) do
    event = Map.fetch!(engine.conversation_events, {person, seq})
    put_row(engine, :conversation_events, {person, seq}, Map.put(event, :free_order, order))
  end

  defp put_conversation_event(engine, person, seq, key, payload) do
    event = %{kind: :conversation, key: key, payload: payload}

    route_b_index =
      AttentionServer.RouteBIndex.put_conversation_event(
        engine.route_b_index,
        person,
        seq,
        key,
        payload
      )

    discussed =
      if payload["kind"] == "discussion" and payload["author"] == "person",
        do: MapSet.put(engine.bounce_discussed_messages, key),
        else: engine.bounce_discussed_messages

    engine = %{engine | route_b_index: route_b_index, bounce_discussed_messages: discussed}
    put_row(engine, :conversation_events, {person, seq}, event)
  end

  defp append_conversation_fact(engine, person, key, payload) do
    {next, seq} = next_conversation_seq(engine, person)

    next =
      next
      |> put_conversation_event(person, seq, key, payload)
      |> queue_conversation_hint(person, seq)

    {next, seq}
  end

  defp append_acted_fact(engine, person, key, acted_event_id, acting_event_id, revision, handle) do
    append_conversation_fact(engine, person, key, %{
      "kind" => "acted",
      "author" => "origin",
      "event_id" => acted_event_id,
      "acting_event_id" => acting_event_id,
      "request_revision" => revision,
      "session_handle" => handle
    })
  end

  defp valid_op(%{"op_id" => value}) do
    if Message.uuid?(value), do: :ok, else: {:error, "op_id"}
  end

  defp valid_op(_), do: {:error, "op_id"}

  defp valid_conversation_send_fields(frame) do
    handle = Map.get(frame, "session_handle")
    vendor = Map.get(frame, "vendor_session_id")

    cond do
      is_nil(handle) and is_nil(vendor) and
          not Enum.any?(~w(route cli_version unsupported_reason), &Map.has_key?(frame, &1)) ->
        :ok

      is_nil(handle) ->
        {:error, "session_handle"}

      not Conversation.valid_session?(handle, vendor) ->
        {:error, "session_handle"}

      true ->
        :ok
    end
  end

  defp valid_global_id(frame) do
    cond do
      not Message.sender_id?(frame["sender_id"]) -> {:error, "sender_id"}
      not Message.nonempty?(frame["message_id"]) -> {:error, "message_id"}
      true -> :ok
    end
  end

  @answer_paths ~w(result comment choice groups)

  defp valid_terminal_fields(frame, true) do
    cond do
      not Map.has_key?(frame, "answer") -> {:error, "answer"}
      Map.get(frame, "answer_path", "result") not in @answer_paths -> {:error, "answer_path"}
      Map.has_key?(frame, "answer_note") and
          not (is_binary(frame["answer_note"]) and frame["answer_note"] != "" and
                 frame["answer_path"] == "choice") ->
        {:error, "answer_note"}

      Map.has_key?(frame, "answer_selections") and
          not (is_list(frame["answer_selections"]) and frame["answer_path"] == "result") ->
        {:error, "answer_selections"}

      Map.has_key?(frame, "answer_groups") != (frame["answer_path"] == "groups") or
          (Map.has_key?(frame, "answer_groups") and not is_list(frame["answer_groups"])) ->
        {:error, "answer_groups"}

      true -> :ok
    end
  end

  defp valid_terminal_fields(frame, false) do
    cond do
      frame["state"] not in @terminal_states ->
        {:error, "state"}

      not is_integer(frame["at"]) ->
        {:error, "at"}

      Map.has_key?(frame, "by") and not (is_nil(frame["by"]) or is_binary(frame["by"])) ->
        {:error, "by"}

      true ->
        :ok
    end
  end

  @doc false
  def terminal_semantic(frame, true) do
    %{
      "type" => "answer",
      "sender_id" => frame["sender_id"],
      "message_id" => frame["message_id"],
      "answer" => frame["answer"]
    }
    |> Map.merge(Map.take(frame, ~w(request_revision answer_path answer_note answer_selections answer_groups)))
  end

  def terminal_semantic(frame, false) do
    base = %{
      "type" => "lifecycle",
      "sender_id" => frame["sender_id"],
      "message_id" => frame["message_id"],
      "state" => frame["state"],
      "at" => frame["at"]
    }

    if is_binary(Map.get(frame, "by")), do: Map.put(base, "by", frame["by"]), else: base
  end


  defp receipt(engine, person, device, op, semantic) do
    case Map.get(engine.receipts, {person, device, op}) do
      nil ->
        :missing

      %{semantic: stored, reply: reply} ->
        if stored == JSON.canonical(semantic),
          do: {:duplicate, Map.put(reply, "duplicate", true)},
          else: :conflict
    end
  end

  defp save_receipt(engine, person, device, op, semantic, reply) do
    item = %{semantic: JSON.canonical(semantic), reply: reply}
    put_row(engine, :receipts, {person, device, op}, item)
  end

  defp next_seq(engine, person) do
    seq = engine.persons[person] + 1
    {put_row(engine, :persons, person, seq), seq}
  end

  defp next_conversation_seq(engine, person) do
    seq = Map.get(engine.conversation_highs, person, 0) + 1
    {put_row(engine, :conversation_highs, person, seq), seq}
  end

  @doc false
  def put_message(engine, key, record) do
    previous = Map.get(engine.messages, key)

    open_default_index =
      case default_due_at(record) do
        at when is_integer(at) -> Map.put(engine.open_default_index, key, at)
        _ -> Map.delete(engine.open_default_index, key)
      end

    route_b_index =
      AttentionServer.RouteBIndex.put_message(engine.route_b_index, key, previous, record)

    engine = %{engine | open_default_index: open_default_index, route_b_index: route_b_index}
    put_row(engine, :messages, key, record)
  end

  defp default_due_at(record) do
    if BounceDecision.inbox_open?(record) do
      accepted_at = Map.get(record, :revision_accepted_at, Map.get(record, :accepted_at))

      case Message.default_answer(Map.get(record, :message), accepted_at) do
        %{at: at} when is_integer(at) -> at
        _ -> nil
      end
    end
  end

  defp put_event(engine, person, seq, kind, key),
    do: put_row(engine, :events, {person, seq}, %{kind: kind, key: key})

  # When a push for this binding may next go out: now, unless a push started
  # less than one window ago, in which case at the end of that window.
  defp push_open_at(%{last_attempt_at: last}, now_ms)
       when is_integer(last) and now_ms < last + @push_window_ms,
       do: last + @push_window_ms

  defp push_open_at(_binding, now_ms), do: now_ms

  def alert_choice(%__MODULE__{} = engine, person),
    do: Map.get(engine.alert_choices, person, "important")

  @doc false
  def alerts?(engine, person, record) do
    # A revision can edit importance, but the push is about the accepted delivery.
    message = get_in(record, [:revisions, 1]) || record.message

    alert_choice(engine, person) == "all" or Message.request_for_alert?(message) or
      Message.effective_urgency(message) in ["high", "now"]
  end

  defp recent_alerting_delivery?(engine, person, seq, cutoff) do
    # Walk this person's delivery sequence backwards through the open window.
    # Lifecycle events are not deliveries and do not start a new window.
    if seq > 1 do
      Enum.reduce_while((seq - 1)..1//-1, false, fn prior_seq, _found ->
        case engine.events[{person, prior_seq}] do
          %{kind: :delivery, key: key} ->
            record = Map.fetch!(engine.messages, key)

            case Map.get(record, :accepted_at) do
              accepted_at when is_integer(accepted_at) and accepted_at <= cutoff ->
                {:halt, false}

              accepted_at when is_integer(accepted_at) ->
                if alerts?(engine, person, record), do: {:halt, true}, else: {:cont, false}

              _ ->
                {:cont, false}
            end

          _ ->
            {:cont, false}
        end
      end)
    else
      false
    end
  end

  defp queue_push_hint(engine, person, high, delivery \\ nil) do
    now_ms = if delivery, do: delivery.accepted_at, else: AttentionServer.Clock.now_ms()

    immediate? =
      not is_nil(delivery) and alerts?(engine, person, delivery) and
        not recent_alerting_delivery?(engine, person, high, now_ms - @push_window_ms)

    bindings =
      Map.new(engine.push_bindings, fn
        {{^person, _device} = key, %{active: true} = binding} ->
          if high > Map.get(engine.cursors, key, 0) do
            {key, queue_push_binding(binding, high, now_ms, immediate?)}
          else
            {key, binding}
          end

        {key, binding} ->
          {key, binding}
      end)

    replace_rows(engine, :push_bindings, bindings)
  end

  @doc false
  def queue_push_binding(binding, high, now_ms, immediate?) do
    fresh = binding.pending_high == 0 and binding.pending_conversation_high == 0

    # The first unsent item is eligible at once. Items arriving within five
    # minutes of the last push, or during an in-flight push, share a window.
    opens_window? =
      immediate? or fresh or
        (binding.state == "sending" and high > binding.pending_high and is_nil(binding.next_at))

    deadline_at = if opens_window?, do: now_ms, else: binding.deadline_at

    next_at =
      cond do
        immediate? -> min(binding.next_at || now_ms, now_ms)
        opens_window? -> push_open_at(binding, now_ms)
        true -> binding.next_at
      end

    state =
      cond do
        binding.state in ["sending", "blocked_configuration"] -> binding.state
        fresh -> "queued"
        true -> binding.state
      end

    %{binding | pending_high: max(binding.pending_high, high), deadline_at: deadline_at,
                next_at: next_at, state: state}
  end

  defp queue_conversation_hint(engine, person, high) do
    now_ms = AttentionServer.Clock.now_ms()

    bindings =
      Map.new(engine.push_bindings, fn
        {{^person, _device} = key, %{active: true} = binding} ->
          reply? =
            case Map.get(engine.conversation_events, {person, high}) do
              %{key: message_key, payload: %{"kind" => "reply", "author" => "origin"}} ->
                engine.messages[message_key].origin != elem(key, 1)

              _ ->
                false
            end

          if (reply? and high > binding.accepted_conversation_high) or
               (MapSet.member?(engine.conversation_opened, key) and
                  high > Map.get(engine.conversation_cursors, key, 0)) do
            fresh =
              binding.pending_high == 0 and binding.pending_conversation_high == 0

            opens_window? =
              fresh or
                (binding.state == "sending" and high > binding.pending_conversation_high and
                   is_nil(binding.next_at))

            deadline_at = if opens_window?, do: now_ms, else: binding.deadline_at

            next_at = if opens_window?, do: push_open_at(binding, now_ms), else: binding.next_at

            state =
              cond do
                binding.state in ["sending", "blocked_configuration"] -> binding.state
                fresh -> "queued"
                true -> binding.state
              end

            {key,
             %{
               binding
               | pending_conversation_high: max(binding.pending_conversation_high, high),
                 deadline_at: deadline_at,
                 next_at: next_at,
                 state: state
             }}
          else
            {key, binding}
          end

        {key, binding} ->
          {key, binding}
      end)

    replace_rows(engine, :push_bindings, bindings)
  end

  # Unresolved deliveries gathered since the last push this device accepted
  # (or synced), newest first. One push covers all of them.
  defp push_gathered_records(engine, person, device, binding) do
    floor = max(binding.accepted_high, Map.get(engine.cursors, {person, device}, 0))
    high = binding.pending_high

    if floor < high do
      Range.new(high, floor + 1, -1)
      |> Enum.flat_map(fn seq ->
        case Map.get(engine.events, {person, seq}) do
          %{kind: :delivery, key: key} ->
            case Map.get(engine.messages, key) do
              %{terminal: nil} = record when not is_map_key(record, "full_bounced_at_ms") ->
                [{key, record}]

              _ -> []
            end

          _ ->
            []
        end
      end)
      |> Enum.uniq_by(fn {key, _record} -> key end)
    else
      []
    end
  end

  defp push_chat_reply(engine, person, device, binding) do
    engine.conversation_events
    |> Enum.filter(fn
      {{^person, seq}, %{payload: %{"kind" => "reply", "author" => "origin"}}} ->
        seq > binding.accepted_conversation_high and seq <= binding.pending_conversation_high

      _ ->
        false
    end)
    |> Enum.sort_by(fn {{_, seq}, _} -> seq end, :desc)
    |> Enum.find_value(fn {_, %{key: key, payload: payload}} ->
      case Map.get(engine.messages, key) do
        %{origin: origin, accepted_seq: seq} = record
        when origin != device and is_integer(seq) and seq > 0 and
               not is_map_key(record, "full_bounced_at_ms") ->
          {key, record, payload}

        _ ->
          nil
      end
    end)
  end

  # Both badge numbers for one of the person's push bindings: `unresolved`,
  # the open (not settled, not fully bounced) items that are not Progress, and
  # `unseen`, those of them whose current request revision the person has not
  # seen. A binding that receives shared messages adds their badge count to
  # both.
  defp badge_counts(engine, person, binding) do
    {open, unseen} = inbox_badges(engine, person)

    shared =
      if Map.get(binding, :shared_messages, false),
        do: SharedMessages.badge_count(engine, person, %{groups?: Map.get(binding, :groups, false)}),
        else: 0

    %{unresolved: open + shared, unseen: unseen + shared}
  end

  # A push carries the unseen count as its badge, and both counts so that the
  # push dispatcher can shape it for its binding.
  defp put_badge(claim, counts), do: Map.merge(claim, %{badge: counts.unseen, badge_counts: counts})

  # Drops queued Seen badge work with its counts from before the Seen.
  defp drop_badge_work(binding), do: Map.drop(binding, [:pending_badge, @badge_before])

  defp inbox_badges(engine, person) do
    engine
    |> RouteBIndex.open_messages(person)
    |> Enum.reduce({0, 0}, fn {key, record}, {open, unseen} ->
      cond do
        not badge_counted?(record) -> {open, unseen}
        viewed?(engine, key, record) -> {open + 1, unseen}
        true -> {open + 1, unseen + 1}
      end
    end)
  end

  defp badge_counted?(%{message: message} = record),
    do: BounceDecision.inbox_open?(record) and not Message.progress_message?(message)

  defp badge_counted?(_record), do: false

  @doc """
  Whether the item counts as unseen (`Counts.unseen`, docs/progress-seen.md
  "Badges and counts"): open, not Progress, and its current request revision
  not seen.
  """
  def unseen?(%__MODULE__{} = engine, key, record),
    do: badge_counted?(record) and not viewed?(engine, key, record)

  @doc "The person's own items that count as unseen (`Counts.unseen` without shared items)."
  def unseen_count(%__MODULE__{} = engine, person),
    do: engine |> inbox_badges(person) |> elem(1)

  @doc """
  Whether the person has seen (viewed) the item's current request revision
  (docs/progress-seen.md "Seen").
  """
  def viewed?(%__MODULE__{} = engine, key, record),
    do: Map.get(engine.viewed_revisions, key) == Map.get(record, :revision, 1)

  @doc """
  Records that the person has seen the item's current request revision. When
  this lowers the person's unseen count, each of their active push bindings is
  queued a badge-only push carrying the counts from before it; the push
  dispatcher drops one whose badge number would not change.
  """
  def put_viewed(%__MODULE__{} = engine, {person, _sender, _id} = key, revision, now_ms) do
    record = Map.fetch!(engine.messages, key)
    lowered? = badge_counted?(record) and not viewed?(engine, key, record)
    next = put_row(engine, :viewed_revisions, key, revision)

    if lowered? and viewed?(next, key, record),
      do: queue_viewed_badges(engine, next, person, now_ms),
      else: next
  end

  @doc "Clears the person's viewed revision and queues existing badge-change work."
  def delete_viewed(%__MODULE__{} = engine, {person, _sender, _id} = key, now_ms) do
    record = Map.fetch!(engine.messages, key)
    next = delete_row(engine, :viewed_revisions, key)

    if badge_counted?(record) and viewed?(engine, key, record),
      do: queue_viewed_badges(engine, next, person, now_ms),
      else: next
  end

  defp queue_viewed_badges(before, engine, person, now_ms) do
    work = uuid_v4()

    Enum.reduce(engine.push_bindings, engine, fn
      {{^person, _device} = key, %{active: true} = binding}, next ->
        %{unresolved: unresolved, unseen: unseen} = badge_counts(before, person, binding)
        put_row(next, :push_bindings, key, queue_badge(binding, work, {unresolved, unseen}, now_ms))

      _, next ->
        next
    end)
  end

  # As SharedPush queues shared badge work: a binding mid-send keeps its
  # claim and sends again as soon as it completes; a blocked one stays blocked.
  defp queue_badge(binding, work, before, now_ms) do
    binding = binding |> Map.put(:pending_badge, work) |> Map.put(@badge_before, before)

    case binding.state do
      "sending" -> %{binding | next_at: binding.next_at || now_ms}
      "blocked_configuration" -> binding
      _ -> %{binding | state: "queued", next_at: binding.next_at || now_ms,
                       deadline_at: binding.deadline_at || now_ms}
    end
  end

  defp grouped_push_alert(gathered) do
    names =
      gathered
      |> Enum.reverse()
      |> Enum.map(fn {{_, sender, _}, record} ->
        case Map.get(record.message, "display_name") do
          name when is_binary(name) ->
            name

          _ ->
            case SenderNames.committed(record, sender) do
              %{"name" => name} -> name |> String.split() |> Enum.join(" ")
              nil -> sender
            end
        end
      end)
      |> Enum.uniq()

    alert = %{"title" => "#{length(gathered)} new requests"}
    {Map.put(alert, "body", Enum.join(names, ", ")), names}
  end

  defp push_alert({{_, sender, _}, record}) do
    message = record.message
    body = Map.get(message, "body")

    preview =
      cond do
        is_binary(body) and String.trim(body) != "" -> body
        LargeData.ref?(body) -> LargeData.preview(body, 161)
        LargeData.ref?(message["title"]) -> LargeData.preview(message["title"], 161)
        true -> message["title"]
      end

    {bounded_preview, truncated?} = push_preview(preview)

    display_name =
      case Map.get(message, "display_name") do
        name when is_binary(name) -> name
        _ -> sender
      end

    %{"title" => display_name, "body" => bounded_preview, "body_truncated" => truncated?}
  end

  defp push_preview(preview) do
    normalized = preview |> String.split() |> Enum.join(" ")
    {graphemes, _remaining} = take_graphemes(normalized, 161, [])

    if length(graphemes) > 160 do
      {(Enum.take(graphemes, 159) ++ ["…"]) |> Enum.join(), true}
    else
      {Enum.join(graphemes), false}
    end
  end

  defp push_locator(_engine, nil, _person, _device, _binding_id, _chat), do: nil

  defp push_locator(engine, key, person, device, binding_id, chat) do
    case Resources.removed_item_id(engine, key) do
      {:ok, item_id} ->
        locator = %{
          "v" => 2,
          "binding_id" => binding_id,
          "person_id" => person,
          "device_id" => device,
          "item_id" => item_id
        }

        if chat, do: Map.put(locator, "target", "chat"), else: locator

      {:error, :not_found} ->
        nil
    end
  end

  defp take_graphemes(rest, 0, acc), do: {Enum.reverse(acc), rest}

  defp take_graphemes(rest, remaining, acc) do
    case String.next_grapheme(rest) do
      nil -> {Enum.reverse(acc), ""}
      {grapheme, tail} -> take_graphemes(tail, remaining - 1, [grapheme | acc])
    end
  end

  defp project_event(engine, person, device, seq) do
    %{kind: kind, key: key} = event = engine.events[{person, seq}]
    record = engine.messages[key]

    projected = case kind do
      :delivery ->
        {_, sender, id} = key

        original_message =
          case Map.get(record, :revisions) do
            %{1 => message} -> message
            _ -> record.message
          end

        base = %{
          "v" => 1,
          "type" => "delivery",
          "seq" => seq,
          "sender_id" => sender,
          "message_id" => id,
          "origin" => record.origin
        }

        base =
          if is_binary(Map.get(record, :session_handle)) do
            base
            |> Map.put("request_revision", 1)
            |> Map.put("session_handle", record.session_handle)
            |> Map.merge(Map.get(event, :payload, %{}))
          else
            base
          end

        if device == record.origin do
          base
        else
          subscription = Map.get(engine.subscriptions, {person, device})

          mode =
            if subscription && MapSet.member?(subscription.senders, sender),
              do: "message",
              else: "knock"

          files = Map.get(record, :files_by_revision, %{}) |> Map.get(1, [])

          base
          |> Map.merge(%{"as" => mode, "message" => Message.for_person(original_message)})
          |> ConversationFiles.put_entry(files)
          |> project_delivery_retraction(record)
        end

      :lifecycle ->
        Map.merge(project_terminal(record, key, device), Map.get(event, :payload, %{}))
    end
    if device == record.origin, do: AttentionServer.Mementos.agent_entry(record, projected), else: projected
  end

  defp project_delivery_retraction(delivery, %{terminal: %{state: "retracted", at: at}}),
    do: Map.merge(delivery, %{"state" => "retracted", "retracted_at" => at})

  defp project_delivery_retraction(delivery, _record), do: delivery

  defp project_conversation_event(engine, person, device, seq) do
    event = engine.conversation_events[{person, seq}]
    key = event.key
    record = engine.messages[key]
    {_, sender, id} = key

    base = %{
      "v" => 1,
      "type" => "conversation",
      "conversation_seq" => seq,
      "sender_id" => sender,
      "message_id" => id,
      "origin" => record.origin,
      "kind" => event.payload["kind"],
      "request_revision" => event.payload["request_revision"]
    }

    if event.payload["kind"] == "read_position" do
      base
      |> Map.delete("request_revision")
      |> Map.merge(Map.take(event.payload, ~w(event_id read_through_conversation_seq)))
    else
      if device == record.origin do
        Map.merge(
          base,
          Map.take(
            event.payload,
            ~w(author event_id acting_event_id in_reply_to availability last_detached_at session_handle listening_support unsupported_reason delivered acted file_transfers file status reason op_id terminal_seq terminal_state retracted_at delivery_acks stage at_ms acknowledger ack2_expected outcome rerouted)
          )
        )
        |> then(&AttentionServer.Mementos.agent_entry(record, &1, event.payload["agent_request_revision"]))
      else
        Map.merge(
          base,
          Map.drop(
            event.payload,
            ~w(sender_id message_id feed_seq r25_served stream_served delivery_baseline_attempt listener_received agent_request_revision)
          )
          |> then(fn payload -> if is_map(payload["message"]), do: Map.update!(payload, "message", &Message.for_person/1), else: payload end)
        )
      end
    end
  end

  @doc false
  def project_terminal(record, {_, sender, id}, device) do
    terminal = record.terminal

    frame = %{
      "v" => 1,
      "type" => "lifecycle",
      "seq" => terminal.seq,
      "sender_id" => sender,
      "message_id" => id,
      "origin" => record.origin,
      # Installed clients recognize only the four original lifecycle states.
      # The canonical retraction stays distinct in the origin feed and receipt.
      "state" => if(terminal.state == "retracted", do: "cleared", else: terminal.state),
      "at" => terminal.at
    }

    frame =
      if terminal.state == "retracted",
        do:
          frame
          |> Map.put("terminal_reason", "retracted")
          |> Map.put("retracted_at", terminal.at),
        else: frame

    frame =
      if Map.get(terminal, :kind) == "no_comment",
        do: Map.put(frame, "terminal_kind", "no_comment"),
        else: frame

    frame =
      if is_binary(Map.get(record, :session_handle)),
        do: Map.put(frame, "author", Conversation.terminal_author(record, terminal)),
        else: frame

    frame = if is_binary(terminal.by), do: Map.put(frame, "by", terminal.by), else: frame

    frame =
      case {Map.get(terminal, :kind), terminal.by, terminal.answer_present, terminal.answer} do
        {"no_comment", _, _, _} ->
          Map.put(frame, "answer_outcome", %{"kind" => "no_comment"})

        {_, "default", true, answer} ->
          accepted_at = Map.get(record, :revision_accepted_at, Map.get(record, :accepted_at))
          default = Message.default_answer(record.message, accepted_at)
          text = if default, do: default.text, else: nil

          Map.put(
            frame,
            "answer_outcome",
            %{"kind" => "default", "value" => answer, "text" => text}
          )

        {_, "answer", true, nil} ->
          Map.put(frame, "answer_outcome", %{"kind" => "seen"})

        {_, "answer", true, answer} when is_binary(answer) ->
          Map.put(frame, "answer_outcome", %{"kind" => "reply", "text" => answer})

        {_, "answer", true, %AttentionServer.LargeData.Ref{} = answer} ->
          Map.put(frame, "answer_outcome", %{"kind" => "reply", "text" => answer})

        _ ->
          frame
      end

    frame =
      if terminal.answer_present and device == record.origin,
        do: Map.put(frame, "answer", terminal.answer),
        else: frame

    if terminal.answer_present and device == record.origin and
         is_binary(Map.get(terminal, :answer_note)),
       do: Map.put(frame, "answer_note", terminal.answer_note),
       else: frame
  end

  defp retracted_terminal_snapshot(%{state: "retracted", at: at, seq: seq}) do
    %{"state" => "retracted", "retracted_at" => at, "terminal_seq" => seq}
  end

  if Mix.env() == :test do
    defp base(type, nil), do: %{"v" => 1, "type" => type}
    defp base(type, ref), do: %{"v" => 1, "type" => type, "ref" => ref}

    defp error(reason, ref, field \\ nil, terminal \\ nil) do
      base("error", ref)
      |> Map.put("reason", reason)
      |> then(fn frame -> if field, do: Map.put(frame, "field", field), else: frame end)
      |> then(fn frame ->
        case terminal do
          %{"current_revision" => _} -> Map.merge(frame, terminal)
          nil -> frame
          _ -> Map.put(frame, "terminal", terminal)
        end
      end)
    end
  end

  defp request_now(principal), do: Map.get(principal, :request_at) || AttentionServer.ChatWindow.now()

  # The /v2 agent API refuses a UI/1 screen that cannot be shown, with the
  # exact problem; device-protocol frames keep replacing it with the plain Reply.
  defp v2_answer_ui(%{agent_api_v2: true}, message, names) do
    case Message.answer_ui_problem(message, names) do
      nil -> :ok
      detail -> failure({:answer_ui_invalid, detail}, "answer_ui")
    end
  end

  defp v2_answer_ui(_frame, _message, _names), do: :ok

  defp failure(reason, field \\ nil, terminal \\ nil), do: {:error, reason, field, terminal}
end
