defmodule AttentionServer.HostedPersonDeletion do
  @moduledoc false

  alias AttentionServer.{BounceDecision, Engine, SharedMessages}
  alias AttentionServer.ClientAPI.SharedAttachments

  @person_rows ~w(persons owners people_profiles free_order_highs conversation_highs
                  delivery_states algorithm_choices alert_choices bounce_levels)a
  @scoped_rows ~w(sender_grants messages events conversation_events chat_read_positions
                  viewed_revisions reply_group_history conversation_cursors receipts
                  origin_sessions item_availability origin_receipts origin_actions
                  source_report_grants subscriptions cursors push_bindings bounce_revisions
                  bounce_waiting_routes)a
  @owned_rows ~w(hosted_accounts devices agents pending_enrollments pending_history
                 join_invitations browser_sign_ins maintainer_grants enrollment_read_grants
                 connector_grants)a

  def prepare(engine, person) do
    Engine.with_touches(engine, fn current ->
      next =
        current
        |> leave_local_organization(person)
        |> leave_organizations(person)
        |> remove_shared_history(person)
        |> remove_account_rows(person)
        |> remove_feeds(person)
        |> remove_uploads(person)
        |> Engine.rebuild_default_index()
        |> BounceDecision.rebuild_indexes()
        |> Engine.rebuild_route_b_index()

      {next, :deleted}
    end)
  end

  # A person of a self-hosted Server. Their owner key never works again.
  defp leave_local_organization(engine, person) do
    case Engine.set_local_organization_member(engine, person, false) do
      {:ok, next} -> Engine.put_member(next, :retired_owner_keys, engine.owners[person].key)
      {:error, :unknown_local_person} -> engine
    end
  end

  defp leave_organizations(engine, person) do
    departing = MapSet.new([person])

    next =
      Enum.reduce(engine.hosted_organizations, engine, fn
        {ref, %{id: id, members: members} = organization}, current ->
          if MapSet.member?(members, person) do
            current
            |> Engine.freeze_shared_departures(id, departing)
            |> Engine.put_row(:hosted_organizations, ref, %{
              organization
              | members: MapSet.delete(members, person)
            })
          else
            current
          end
      end)

    Enum.reduce(next.hosted_group_refs, next, fn
      {ref, %{roster: roster} = record}, current ->
        Engine.put_row(current, :hosted_group_refs, ref, %{
          record
          | roster: MapSet.delete(roster, person)
        })

      {_ref, :deleted}, current ->
        current
    end)
  end

  defp remove_shared_history(engine, person) do
    recipients =
      Map.reject(engine.shared_recipients, fn {{_, recipient}, _} -> recipient == person end)

    remaining_ids = MapSet.new(recipients, fn {{id, _}, _} -> id end)

    removed =
      for {id, %{sender_person: sender}} <- engine.shared_messages,
          sender == person or not Map.has_key?(engine.persons, sender),
          not MapSet.member?(remaining_ids, id),
          into: MapSet.new(),
          do: id

    next =
      engine
      |> Engine.replace_rows(:shared_recipients, recipients)
      |> drop_rows(:shared_messages, fn id, _ -> MapSet.member?(removed, id) end)
      |> drop_rows(:shared_entries, fn _, entry -> MapSet.member?(removed, entry.shared_id) end)
      |> drop_rows(:shared_seen, fn _, seen ->
        seen.person == person or MapSet.member?(removed, seen.shared_id)
      end)
      |> drop_rows(:shared_answers, fn _, answer ->
        answer.person == person or MapSet.member?(removed, answer.shared_id)
      end)

    # A sender may already have left the organization when the account is deleted.
    # Any retained sender copy must carry the departure cutoff before we remove access.
    retained =
      for {id, %{sender_person: ^person} = record} <- next.shared_messages, do: {id, record}

    departing = MapSet.new([person])

    next =
      retained
      |> MapSet.new(fn {_, record} -> record.organization_id end)
      |> Enum.reduce(next, fn organization, current ->
        SharedMessages.freeze_departures(current, organization, departing)
      end)

    Enum.reduce(retained, next, fn {id, record}, current ->
      frozen =
        Map.put(current.shared_messages[id], "departed_via", SharedMessages.via(engine, record))

      Engine.put_row(current, :shared_messages, id, frozen)
    end)
  end

  defp remove_account_rows(engine, person) do
    next = Enum.reduce(@person_rows, engine, &Engine.delete_row(&2, &1, person))

    next =
      Enum.reduce(@scoped_rows, next, fn field, current ->
        drop_rows(current, field, fn key, _ -> person_scope?(key, person) end)
      end)

    next =
      Enum.reduce(@owned_rows, next, fn field, current ->
        drop_rows(current, field, fn _, row ->
          Map.get(row, :person) == person or Map.get(row, :target_person) == person or
            Map.get(row, :grantee_person) == person
        end)
      end)

    Enum.reduce([:opened_revisions, :conversation_opened], next, fn field, current ->
      Engine.replace_members(
        current,
        field,
        MapSet.reject(Map.fetch!(current, field), &person_scope?(&1, person))
      )
    end)
  end

  defp remove_feeds(engine, person) do
    engine
    |> remove_feed_rows(:origin_feeds, :origin_feed, person)
    |> remove_feed_rows(:advisory_feeds, :advisory, person)
  end

  defp remove_feed_rows(engine, field, family, person) do
    feeds = Map.fetch!(engine, field)

    Enum.reduce(feeds, engine, fn {scope, feed}, current ->
      if person_scope?(scope, person) do
        facts =
          [{family, scope, :high}] ++
            Enum.map(Map.keys(feed.entries), &{family, scope, {:entry, &1}}) ++
            Enum.map(
              Map.keys(Map.get(feed, :delivery_acks, %{})),
              &{family, scope, {:delivery_ack, &1}}
            ) ++
            Enum.map(Map.get(feed, :receipts, []), &{family, scope, {:receipt, &1}})

        Enum.reduce(
          facts,
          Map.update!(current, field, &Map.delete(&1, scope)),
          &Engine.touch_fact(&2, &1)
        )
      else
        current
      end
    end)
  end

  defp remove_uploads(engine, person) do
    shared_ids =
      engine.shared_messages
      |> Map.values()
      |> Enum.flat_map(&SharedAttachments.upload_ids/1)
      |> Enum.concat(
        Enum.flat_map(Map.values(engine.shared_entries), &SharedAttachments.entry_upload_ids/1)
      )
      |> MapSet.new()

    Enum.reduce(engine.uploads, engine, fn
      {id, %{person: ^person} = upload}, current ->
        if MapSet.member?(shared_ids, id) do
          Engine.put_row(
            current,
            :uploads,
            id,
            upload |> Map.drop([:staged_file_id]) |> Map.merge(%{person: nil, uploader: nil})
          )
        else
          Engine.delete_row(current, :uploads, id)
        end

      {id, %{person: nil}}, current ->
        if MapSet.member?(shared_ids, id),
          do: current,
          else: Engine.delete_row(current, :uploads, id)

      _, current ->
        current
    end)
  end

  defp person_scope?(key, person), do: is_tuple(key) and elem(key, 0) == person

  defp drop_rows(engine, field, remove?) do
    rows = Map.reject(Map.fetch!(engine, field), fn {key, row} -> remove?.(key, row) end)
    Engine.replace_rows(engine, field, rows)
  end
end
