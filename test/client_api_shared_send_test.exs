defmodule AttentionServer.ClientAPISharedSendTest do
  use ExUnit.Case, async: false

  alias AttentionServer.{ClientAPIFeedClient, JSON, Relay, Server, TLSFixtures}

  @moduletag :tmp_dir
  @key "10000000-0000-4000-8000-000000000001"
  @another_key "10000000-0000-4000-8000-000000000002"

  setup %{tmp_dir: dir} do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)

    server_opts = [
      store_path: Path.join(dir, "relay.sqlite3"),
      certfile: Path.join(certs, "server.pem"),
      keyfile: Path.join(certs, "server.key"),
      cacertfile: Path.join(certs, "ca.pem"),
      port: 0,
      enrollment_enabled: false,
      ip: {127, 0, 0, 1}
    ]

    %{certs: certs, server_opts: server_opts}
  end

  test "a shared item found by its ID follows the search page rules", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, person, other} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, person, other])
    headers = [{"harklight-features", "shared_messages"}]
    assert {200, _, _} = send_request(ctx, server, @key, body([person]), true)
    assert {200, %{"items" => [%{"item_id" => shared_id}]}, _} = get_request(ctx, server, "a2", "/v2/inbox", headers)

    # An ordinary item in the same account quotes the shared ID.
    assert {:ok, own} = AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))
    assert :ok = Relay.setup_sender(relay, own, "app:own")
    quote = %{"sender" => "app:own", "message" => %{"title" => "About #{shared_id}", "created_at" => 2}}
    assert {200, _, _} = write_request(ctx, server, "a2", "POST", "/v2/agent/messages", @another_key, quote, [])

    path = "/v2/search?limit=1&q=" <> shared_id
    assert {200, %{"items" => [%{"item_id" => ^shared_id}], "next_page" => page}, _} =
             get_request(ctx, server, "a2", path, headers)
    assert {200, %{"items" => [%{"message" => %{"title" => title}}]} = last, _} =
             get_request(ctx, server, "a2", path <> "&page=" <> page, headers)
    assert title == "About #{shared_id}"
    refute Map.has_key?(last, "next_page")

    assert {200, %{"items" => [%{"item_id" => ^shared_id}, %{"message" => %{"title" => ^title}}]} = both, _} =
             get_request(ctx, server, "a2", "/v2/search?q=" <> shared_id, headers)
    refute Map.has_key?(both, "next_page")
  end

  test "shared message mementos remain on agent reads and revisions only", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, person, other} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, person, other])
    headers = [{"harklight-features", "shared_messages"}]
    content = put_in(body([person])["message"]["mementos"], ["topline:shared", "", "topline:shared"])
    content = put_in(content["message"]["thread"], "idea")
    assert {200, %{"message" => %{"item_id" => id, "message" => %{"mementos" => values}}}, _} =
      send_request(ctx, server, @key, content, true)
    assert values == ["topline:shared", "", "topline:shared"]
    assert {200, %{"revision" => %{"message" => %{"mementos" => ^values}}}, _} =
      get_request(ctx, server, "a1", "/v2/agent/messages/" <> id <> "/revisions/1", headers)
    assert {200, %{"items" => [item], "rev" => head, "continuation" => continuation}, _} = get_request(ctx, server, "a2", "/v2/inbox", headers)
    refute Map.has_key?(item["message"], "mementos")
    shared_id = item["item_id"]
    assert {200, %{"items" => [%{"item_id" => ^shared_id, "shared" => %{}}]}, _} =
             get_request(ctx, server, "a2", "/v2/search?q=" <> URI.encode_www_form(" #{shared_id} "), headers)
    assert {200, %{"revision" => revision}, _} =
      get_request(ctx, server, "a2", "/v2/items/" <> item["item_id"] <> "/revisions/1", headers)
    refute Map.has_key?(revision["message"], "mementos")
    person_path = "/v2/items/" <> item["item_id"]
    before = get_request(ctx, server, "a2", person_path, headers)
    update = %{"message" => Map.put(content["message"], "mementos", ["shared:after"])}
    assert {200, %{"message" => %{"revision" => 2}}, _} =
      write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> id, @another_key, update, [{"if-match", "1"} | headers])
    assert {200, before_body, _} = before
    assert {200, ^before_body, _} = get_request(ctx, server, "a2", person_path, headers)
    assert {200, %{"changes" => [], "rev" => ^head}, _} =
      get_request(ctx, server, "a2", "/v2/changes?after=#{head}", [{"harklight-continuation", continuation} | headers])
    assert {200, %{"revision" => %{"message" => %{"mementos" => ["shared:after"]}}}, _} =
      get_request(ctx, server, "a1", "/v2/agent/messages/" <> id <> "/revisions/2", headers)
    visible = put_in(update["message"]["title"], "Visible shared content")
    visible = %{visible | "message" => Map.delete(visible["message"], "thread")}
    assert {200, %{"message" => %{"revision" => 3}}, _} =
      write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> id, op_key(90), visible, [{"if-match", "2"} | headers])
    assert {200, %{"rev" => agent_head, "continuation" => agent_token}, _} =
      get_request(ctx, server, "a1", "/v2/agent/delivery-baseline", headers)
    assert {200, _, _} =
      write_request(ctx, server, "a2", "POST", person_path <> "/answer", op_key(91),
        %{"request_revision" => 2, "comment" => "Done"}, headers)
    assert {200, %{"changes" => changes}, _} =
      get_request(ctx, server, "a1", "/v2/agent/changes?after=#{agent_head}", [{"harklight-continuation", agent_token} | headers])
    answer = Enum.find(changes, &(&1["kind"] == "answer"))["data"]
    assert answer["request_revision"] == 3
    assert {200, %{"revision" => %{"message" => %{"title" => "Visible shared content"}}}, _} =
      get_request(ctx, server, "a1", "/v2/agent/messages/" <> id <> "/revisions/#{answer["request_revision"]}", headers)
    # The revision left the thread out, and the message is answered: both sides keep it.
    assert {200, %{"item" => %{"thread" => "idea", "terminal" => %{"state" => "answered"}}}, _} =
      get_request(ctx, server, "a2", person_path, headers)
    assert {200, %{"message" => %{"thread" => "idea"}}, _} =
      get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)
  end

  test "people manage accepted group membership and Agents only see their own joined group IDs", ctx do
    server = start_supervised!({Server, [shared_messages: true, groups: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    [manager, invitee, outsider] =
      for {owner, device} <- [{"expired", "a1"}, {"future", "a2"}, {"unknown", "b1"}] do
        {:ok, person} = Relay.operator_bootstrap(relay, TLSFixtures.certificate_der!(ctx.certs, owner))
        {:ok, _key} =
          Relay.setup_device_certificate(relay, person, TLSFixtures.certificate_der!(ctx.certs, device))
        person
      end

    options = [{"harklight-features", "groups, shared_messages"}]
    assert {404, _, _} = get_request(ctx, server, "a1", "/v2/groups", [])
    assert {200, %{"groups" => [], "invitations" => []}, _} =
             get_request(ctx, server, "a1", "/v2/groups", options)

    assert {400, %{"error" => "invalid_field", "field" => "name"}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/groups", op_key(84), %{"name" => " "}, options)
    create = %{"name" => "Planning"}
    assert {200, %{"group" => %{"id" => group_id, "manager" => %{"id" => ^manager}, "member" => true}}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/groups", op_key(40), create, options)
    group = "/v2/groups/" <> group_id
    assert {400, %{"error" => "invalid_field", "field" => "muted"}, _} =
             write_request(ctx, server, "a1", "PUT", group <> "/mute", op_key(85), %{"muted" => "yes"}, options)

    assert {200, %{"features" => %{"shared_messages" => true, "groups" => true}}, _} =
             get_request(ctx, server, "a1", "/v2/me", [])
    shared_only = [{"harklight-features", "shared_messages"}]
    assert {200, %{"rev" => before}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", options)
    assert {200, %{"continuation" => shared_token}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", shared_only)
    assert {410, %{"error" => "cursor_expired"}, _} =
             get_request(ctx, server, "a1", "/v2/changes?after=#{before}",
               [{"harklight-continuation", shared_token} | options])
    sse = [{"accept", "text/event-stream"} | options]
    event_path = "/v2/changes?after=#{before}&features=shared_messages%2Cgroups&continuation=#{shared_token}"
    assert {410, %{"error" => "cursor_expired"}, _} = get_request(ctx, server, "a1", event_path, sse)
    assert {400, %{"error" => "invalid_field", "field" => "features"}, _} =
             get_request(ctx, server, "a1", event_path <> "&features=shared_messages%2Cgroups", sse)

    assert {:ok, actor} =
             AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "b1"))
    assert :ok = Relay.setup_sender(relay, actor, "app:group")
    assert :ok = Relay.enable_push(relay)
    registration = %{"token" => String.duplicate("ab", 32), "environment" => "production",
                     "revision" => 1, "features" => ["shared_messages", "groups"]}
    push_path = "/v2/devices/me/push"
    assert {200, _, _} = write_request(ctx, server, "a1", "PUT", push_path, op_key(73), registration, [])
    named_only = %{registration | "token" => String.duplicate("cd", 32), "features" => ["shared_messages"]}
    assert {200, _, _} = write_request(ctx, server, "a2", "PUT", push_path, op_key(74), named_only, [])
    assert {200, %{"rev" => before, "continuation" => token}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", options)
    assert {200, %{"continuation" => shared_token}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", shared_only)

    bytes = "Shared group file"
    upload_headers = [
      {"content-type", "text/plain"},
      {"content-disposition", "attachment; filename*=UTF-8''group.txt"},
      {"idempotency-key", op_key(50)}
    ]
    assert %{status: 201, body: staged} =
             raw_request(ctx, server, "b1", "POST", "/v2/files", upload_headers, bytes)
    assert {:ok, %{"file_id" => handle}} = JSON.decode_line(staged <> "\n")
    send = %{"sender" => "app:group", "message" => %{"title" => "Shared planning", "created_at" => 1},
             "file_ids" => [handle], "recipients" => %{"kind" => "group", "name" => "planning"}}
    assert {404, %{"error" => "not_found"}, _} =
             write_request(ctx, server, "b1", "POST", "/v2/agent/messages", op_key(47), send, shared_only)
    assert {200, %{"message" => %{"item_id" => room, "shared" => %{"group" => %{"id" => ^group_id}},
                                  "files" => [%{"file_id" => file_id}]},
                   "recipients" => %{"group_id" => ^group_id, "kind" => "group"}} = sent, _} =
             write_request(ctx, server, "b1", "POST", "/v2/agent/messages", op_key(47), send, options)
    sender_path = "/v2/agent/messages/" <> room
    now = System.system_time(:millisecond) + 5_000
    assert {:ok, %{person: ^manager, badge: 1, presentation: :alert} = group_alert} = Relay.claim_push(relay, now)
    assert :ok = Relay.finish_push(relay, group_alert, %{state: "provider_accepted"}, now)

    baseline_path = "/v2/agent/delivery-baseline"
    assert {200, %{"shared_events" => true, "next_page" => group_page}, _} =
             get_request(ctx, server, "b1", baseline_path, options)
    assert {410, %{"error" => "cursor_expired"}, _} =
             get_request(ctx, server, "b1", baseline_path <> "?page=" <> group_page, shared_only)
    assert {404, _, _} = get_request(ctx, server, "b1", sender_path, shared_only)
    download = "/v2/files/" <> file_id
    assert %{status: 404} = raw_request(ctx, server, "a1", "GET", download, shared_only, nil)
    assert %{status: 404} = raw_request(ctx, server, "a2", "GET", download, options, nil)
    assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a1", "GET", download, options, nil)
    assert {200, %{"entry" => _}, _} =
             write_request(ctx, server, "b1", "POST", sender_path <> "/replies", op_key(48),
               %{"text" => "Before the invitation."}, options)
    assert {:ok, %{person: ^manager, locator: %{"target" => "chat"}} = chat_alert} = Relay.claim_push(relay, now)
    assert {200, _, _} =
             write_request(ctx, server, "a1", "PUT", group <> "/mute", op_key(75), %{"muted" => true}, options)
    assert :skip = Relay.refresh_push_claim(relay, chat_alert)
    assert :ok = Relay.finish_push(relay, chat_alert, %{state: "suppressed"}, now)
    assert {200, _, _} =
             write_request(ctx, server, "a1", "PUT", group <> "/mute", op_key(76), %{"muted" => false}, options)
    assert {:ok, nil} = Relay.claim_push(relay, now)

    assert {200, %{"items" => [], "counts" => %{"unresolved" => 0}}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", shared_only)
    assert {200, %{"items" => [%{"item_id" => manager_item}], "counts" => %{"unresolved" => 1}}, _} =
             get_request(ctx, server, "a1", "/v2/inbox", options)
    assert {404, _, _} = get_request(ctx, server, "a1", "/v2/items/" <> manager_item, shared_only)
    # Search finds a group item by its visible ID, under the same visibility.
    assert {200, %{"items" => [%{"item_id" => ^manager_item, "message" => %{"title" => "Shared planning"}}]}, _} =
             get_request(ctx, server, "a1", "/v2/search?q=" <> manager_item, options)
    assert {200, %{"items" => []}, _} =
             get_request(ctx, server, "a1", "/v2/search?q=" <> manager_item, shared_only)
    assert {200, %{"items" => []}, _} = get_request(ctx, server, "a1", "/v2/search?q=" <> manager_item, [])
    assert {200, %{"changes" => shared_changes}, _} =
             get_request(ctx, server, "a1", "/v2/changes?after=#{before}",
               [{"harklight-continuation", shared_token} | shared_only])
    assert Enum.all?(shared_changes, &match?(%{"kind" => "settings"}, &1))
    assert {200, %{"changes" => group_changes}, _} =
             get_request(ctx, server, "a1", "/v2/changes?after=#{before}",
               [{"harklight-continuation", token} | options])
    assert Enum.any?(group_changes, &match?(%{"kind" => "entry"}, &1))

    assert {200, %{"invitation" => %{"id" => invitation}}, _} =
             write_request(ctx, server, "a1", "POST", group <> "/invitations", op_key(41),
               %{"person_id" => invitee}, options)
    accept = "/v2/group-invitations/" <> invitation <> "/accept"
    assert {404, _, _} = write_request(ctx, server, "b1", "POST", accept, op_key(42), %{}, options)
    assert {200, %{"groups" => [], "invitations" => [%{"id" => ^invitation}]}, _} =
             get_request(ctx, server, "a2", "/v2/groups", options)
    assert {200, %{"groups" => []}, _} = get_request(ctx, server, "a2", "/v2/agent/groups", options)

    assert {200, %{"group" => %{"id" => ^group_id, "member" => true}} = accepted, _} =
             write_request(ctx, server, "a2", "POST", accept, op_key(43), %{}, options)
    assert {200, ^accepted, replay_headers} =
             write_request(ctx, server, "a2", "POST", accept, op_key(43), %{}, options)
    assert {"idempotent-replayed", "true"} in replay_headers
    assert {200, ^sent, send_replay} =
             write_request(ctx, server, "b1", "POST", "/v2/agent/messages", op_key(47), send, options)
    assert {"idempotent-replayed", "true"} in send_replay
    assert {200, %{"items" => [%{"item_id" => invitee_item}]}, _} =
             get_request(ctx, server, "a2", "/v2/inbox", options)
    assert {200, %{"entries" => [%{"text" => "Before the invitation."}]}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> invitee_item <> "/entries", options)
    assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a2", "GET", download, options, nil)

    assert {200, %{"entry" => %{"shared_entry_id" => turn}}, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> invitee_item <> "/replies",
               op_key(51), %{"text" => "New member reply."}, options)
    assert {200, %{"next_page" => named_page}, _} = get_request(ctx, server, "b1", baseline_path, shared_only)
    assert {200, %{"changes" => []}, _} =
             get_request(ctx, server, "b1", baseline_path <> "?page=" <> named_page, shared_only)
    assert {200, %{"next_page" => new_page}, _} = get_request(ctx, server, "b1", baseline_path, options)
    assert {200, %{"changes" => [%{"kind" => "entry", "data" => %{"entry_id" => ^turn}}]}, _} =
             get_request(ctx, server, "b1", baseline_path <> "?page=" <> new_page, options)

    assert {200, %{"groups" => [%{"id" => ^group_id} = discovery]}, _} =
             get_request(ctx, server, "a2", "/v2/agent/groups", options)
    refute Map.has_key?(discovery, "members")
    assert {200, %{"groups" => []}, _} = get_request(ctx, server, "b1", "/v2/agent/groups", options)
    assert outsider != invitee

    assert {404, _, _} =
             write_request(ctx, server, "a2", "PATCH", group, op_key(44), %{"name" => "New name"}, options)
    assert {200, %{"group" => %{"muted" => true}}, _} =
             write_request(ctx, server, "a2", "PUT", group <> "/mute", op_key(45), %{"muted" => true}, options)
    assert {200, %{"groups" => [%{"muted" => false}]}, _} =
             get_request(ctx, server, "a1", "/v2/groups", options)

    assert {200, %{"rev" => _}, _} =
             write_request(ctx, server, "a1", "POST", group <> "/leave", op_key(46), %{}, options)
    assert {200, %{"groups" => [%{"member" => false, "members" => [%{"id" => ^invitee}]}]}, _} =
             get_request(ctx, server, "a1", "/v2/groups", options)
    assert {200, %{"groups" => []}, _} = get_request(ctx, server, "a1", "/v2/agent/groups", options)
    assert {200, %{"entry" => _}, _} =
             write_request(ctx, server, "b1", "POST", sender_path <> "/replies", op_key(49),
               %{"text" => "After departure."}, options)
    assert {200, %{"entries" => [%{"text" => "Before the invitation."}, %{"text" => "New member reply."}]}, _} =
             get_request(ctx, server, "a1", "/v2/items/" <> manager_item <> "/entries", options)
    assert {200, %{"entries" => [%{}, %{}, %{}]}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> invitee_item <> "/entries", options)

    assert {200, %{"rev" => prior, "continuation" => agent_token}, _} =
             get_request(ctx, server, "b1", baseline_path, options)
    assert {200, %{"continuation" => agent_shared_token}, _} =
             get_request(ctx, server, "b1", baseline_path, shared_only)
    next_send = send |> Map.delete("file_ids") |> put_in(["message", "title"], "Another group request")
    assert {200, %{"message" => %{"item_id" => second_room}}, _} =
             write_request(ctx, server, "b1", "POST", "/v2/agent/messages", op_key(77), next_send, options)
    engine = :sys.get_state(relay).store.engine
    assert is_nil(AttentionServer.SharedReminders.next_deadline(engine))
    due = engine.shared_recipients[{second_room, invitee}].reminder.selection["due_at_ms"]
    state = :sys.replace_state(relay, &%{&1 | clock: fn -> due end})
    send(relay, {:bounce_due, state.bounce_deadline_generation})
    _ = :sys.get_state(relay)

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "b1", "/v2/agent/changes?after=#{prior}",
               [{"harklight-continuation", agent_token} | options])
    assert [%{"data" => %{"item_id" => ^second_room, "advisory" => %{"people" => [%{"id" => ^invitee}]}}}] =
             Enum.filter(changes, &(&1["kind"] == "advisory"))
    assert {200, %{"changes" => []}, _} =
             get_request(ctx, server, "b1", "/v2/agent/changes?after=#{prior}",
               [{"harklight-continuation", agent_shared_token} | shared_only])
  end

  test "a shared send takes any sender label and replays after a grant is revoked", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    plain = body([first])
    handle = stage_attachment(ctx, server, "a1", 80, "message.txt", "fixture")
    with_file = Map.put(plain, "file_ids", [handle])
    assert {200, sent, _} = send_request(ctx, server, @key, plain, true)
    assert {200, _, _} = send_request(ctx, server, @another_key, with_file, true)

    owner = AttentionServer.Engine.hosted_owner_key(:sys.get_state(relay).store.engine, sender)
    assert {:ok, device} =
             AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a1"))
    assert %{"message" => %{"via" => %{"kind" => "device", "id" => ^device}}} = sent
    assert :ok = Relay.owner_revoke_sender(relay, sender, owner, device, "app:test")

    assert {200, ^sent, _} = send_request(ctx, server, @key, plain, true)
    assert {200, _, _} = send_request(ctx, server, @another_key, with_file, true)

    labeled = Map.put(body([second]), "sender", "Claude Code")
    assert {200, %{"message" => %{"sender" => "Claude Code"}}, _} =
             send_request(ctx, server, op_key(90), labeled, true)
  end

  test "retained terminal uses the same retraction and clear projection after departure", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    recipients = body([first, second])
    assert {200, %{"message" => %{"item_id" => retracted}}, _} =
             send_request(ctx, server, @key, recipients, true)
    {first_path, _} = recipient_paths(relay, retracted, first, second)
    answer = %{"request_revision" => 1, "comment" => "Done"}
    assert {200, _, _} = write_request(ctx, server, "a2", "POST", first_path <> "/answer", op_key(81), answer, headers)
    assert {200, _, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> retracted <> "/retract", op_key(82), %{}, headers)

    assert {200, %{"message" => %{"item_id" => cleared}}, _} =
             send_request(ctx, server, @another_key, Map.put(recipients, "answer_policy", %{"kind" => "everyone"}), true)
    {clear_path, _} = recipient_paths(relay, cleared, first, second)
    assert {200, _, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> cleared <> "/lifecycle",
               op_key(83), %{"action" => "cleared"}, headers)
    assert {200, %{"item" => %{"terminal" => %{"state" => "retracted"} = retracted_terminal}}, _} =
             get_request(ctx, server, "a2", first_path, headers)
    assert {200, %{"item" => %{"terminal" => %{"state" => "cleared", "by_this_person" => false} = cleared_terminal}}, _} =
             get_request(ctx, server, "a2", clear_path, headers)

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    assert {200, %{"item" => %{"terminal" => ^retracted_terminal}}, _} =
             get_request(ctx, server, "a2", first_path, headers)
    assert {200, %{"item" => %{"terminal" => ^cleared_terminal}}, _} =
             get_request(ctx, server, "a2", clear_path, headers)
  end

  test "shared send binds one organization, commits once and replays the original result", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    body = body([first, second, first])

    assert {400, %{"error" => "unsupported"}, _} =
             send_request(ctx, server, @key, body, false)

    assert :ok = Relay.replace_hosted_organization(relay, "org-a", [sender, first, second])
    assert :ok = Relay.replace_hosted_organization(relay, "org-b", [sender, first, second])

    assert {:ok, %{"principal" => %{"profile" => %{"handle" => "sam"}}}} =
             set_profile(relay, first, "Sam", "sam")

    assert {:error, :invalid_field, "handle"} =
             set_profile(relay, second, "Other Sam", "sam")

    headers = [{"harklight-features", "shared_messages"}]
    assert {200, %{"features" => %{"shared_messages" => true}}, _} =
             get_request(ctx, server, "a2", "/v2/me", [])

    assert {200, %{"items" => [], "rev" => baseline, "continuation" => continuation}, _} =
             get_request(ctx, server, "a2", "/v2/inbox", headers)

    baseline_path = "/v2/agent/delivery-baseline"

    assert {200, %{"rev" => agent_baseline, "continuation" => agent_continuation,
                  "shared_events" => true, "next_page" => shared_page}, _} =
             get_request(ctx, server, "a1", baseline_path, headers)

    assert {200, %{"rev" => ^agent_baseline, "changes" => []}, _} =
             get_request(ctx, server, "a1", baseline_path <> "?page=" <> shared_page, headers)

    assert {410, %{"error" => "cursor_expired"}, _} =
             get_request(ctx, server, "a1", baseline_path <> "?page=" <> shared_page, [])

    assert {200, %{"rev" => ^agent_baseline, "answers" => "all"} = legacy, _} =
             get_request(ctx, server, "a1", baseline_path, [])

    refute Map.has_key?(legacy, "shared_events")
    refute Map.has_key?(legacy, "continuation")

    assert {409, %{"error" => "organization_required", "organization_ids" => ids}, _} =
             send_request(ctx, server, @key, body, true)

    assert [organization, _] = ids
    selected = put_in(body, ["recipients", "organization_id"], organization)

    assert {200, committed, _} = send_request(ctx, server, @key, selected, true)
    assert %{
             "rev" => 1,
             "message" => %{"item_id" => id, "shared" => %{"organization_id" => ^organization}},
             "recipients" => [
               %{"person_id" => ^first, "status" => "reached"},
               %{"person_id" => ^second, "status" => "reached"}
             ]
           } = committed

    item_id = :sys.get_state(relay).store.engine.shared_recipients[{id, first}].item_id
    path = "/v2/items/" <> item_id
    headers = [{"harklight-features", "shared_messages"}]

    assert {200, %{"item" => %{"item_id" => ^item_id, "shared" => %{"shared_id" => ^id}}}, _} =
             get_request(ctx, server, "a2", path, headers)

    assert {200, %{"item" => %{"shared" => %{"members" => roster}}}, _} =
             get_request(ctx, server, "a2", path, headers)

    assert Enum.any?(roster, &match?(%{"person" => %{"id" => ^first, "handle" => "sam"}}, &1))

    assert {404, _, _} = get_request(ctx, server, "a2", path, [])
    assert {404, _, _} = get_request(ctx, server, "b1", path, headers)

    assert {200, %{"revision" => %{"request_revision" => 1}}, _} =
             get_request(ctx, server, "a2", path <> "/revisions/1", headers)

    assert {200, %{"entries" => [], "older" => false}, _} =
             get_request(ctx, server, "a2", path <> "/entries", headers)

    assert {200, %{"message" => %{"item_id" => ^id}}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)

    feed_path = "/v2/changes?after=#{baseline}"
    feed_headers = [{"harklight-continuation", continuation} | headers]

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a2", feed_path, feed_headers)

    assert Enum.any?(changes, &match?(%{"kind" => "item", "data" => %{"item_id" => ^item_id}}, &1))
    assert {410, %{"error" => "cursor_expired"}, _} =
             get_request(ctx, server, "b1", feed_path, feed_headers)

    assert {200, %{"items" => [%{"item_id" => ^item_id}]}, _} =
             get_request(ctx, server, "a2", "/v2/inbox", headers)

    assert {200, %{"items" => []}, _} = get_request(ctx, server, "a2", "/v2/inbox", [])

    agent_feed = "/v2/agent/changes?after=#{agent_baseline}"
    agent_headers = [{"harklight-continuation", agent_continuation} | headers]

    assert {200, %{"changes" => [%{"kind" => "message", "data" => %{"item_id" => ^id}}]}, _} =
             get_request(ctx, server, "a1", agent_feed, agent_headers)

    assert {200, %{"changes" => [], "rev" => 1}, _} =
             get_request(ctx, server, "a1", agent_feed, [])

    assert {410, %{"error" => "cursor_expired"}, _} =
             get_request(ctx, server, "a1", agent_feed, headers)

    {ref, _} =
      Enum.find(:sys.get_state(relay).store.engine.hosted_organizations, fn {_, org} ->
        org.id == organization
      end)

    assert {200, %{"rev" => other_before}, _} =
             get_request(ctx, server, "b1", "/v2/inbox", headers)

    assert :ok = Relay.replace_hosted_organization(relay, ref, [sender, second])

    assert {200, %{"item" => %{"rank" => %{"section" => "resolved"},
                              "shared" => %{"chat_writable" => false, "can_answer" => false}}}, _} =
             get_request(ctx, server, "a2", path, headers)

    assert {200, %{"rev" => ^other_before}, _} =
             get_request(ctx, server, "b1", "/v2/inbox", headers)

    assert :ok = Relay.replace_hosted_organization(relay, ref, [sender, first, second])

    assert {200, %{"item" => %{"shared" => %{"chat_writable" => false}}}, _} =
             get_request(ctx, server, "a2", path, headers)

    assert :ok = Relay.delete_hosted_organization(relay, "org-a")
    assert :ok = Relay.delete_hosted_organization(relay, "org-b")
    assert {200, ^committed, headers} = send_request(ctx, server, @key, selected, true)
    assert {"idempotent-replayed", "true"} in headers
    assert {409, %{"error" => "idempotency_conflict"}, _} =
             send_request(ctx, server, @key, body, true)

    engine = :sys.get_state(relay).store.engine
    assert Map.keys(engine.shared_messages) == [id]
    assert Enum.sort(Map.keys(engine.shared_recipients)) == Enum.sort([{id, first}, {id, second}])
  end

  test "cross-organization refusal has no outcomes and creates no shared rows", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org-a", [sender, first])
    assert :ok = Relay.replace_hosted_organization(relay, "org-b", [sender, second])

    assert {403, %{"error" => "recipient_refused"} = error, _} =
             send_request(ctx, server, @another_key, body([first, second]), true)
    refute Map.has_key?(error, "recipients")
    assert :sys.get_state(relay).store.engine.shared_messages == %{}
    assert :sys.get_state(relay).store.engine.shared_recipients == %{}
  end

  test "only the sender can revise, close or retract, and frozen history keeps its cutoff", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    engine = :sys.get_state(relay).store.engine
    frozen_path = "/v2/items/" <> engine.shared_recipients[{id, first}].item_id
    active_path = "/v2/items/" <> engine.shared_recipients[{id, second}].item_id
    authority = [{"harklight-features", "shared_messages"}]
    sender_path = "/v2/agent/messages/" <> id
    patch = %{"message" => %{"title" => "Revised", "created_at" => 2}}

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])

    assert {404, _, _} =
             write_request(ctx, server, "b1", "PUT", sender_path, @another_key, patch,
               [{"if-match", "1"} | authority])

    assert {412, %{"error" => "precondition_failed"}, _} =
             write_request(ctx, server, "a1", "PUT", sender_path, @another_key, patch,
               [{"if-match", "3"} | authority])

    revision_headers = [{"if-match", ~s("1")} | authority]

    assert {200, %{"message" => %{"revision" => 2}} = revised, _} =
             write_request(ctx, server, "a1", "PUT", sender_path, @another_key, patch, revision_headers)

    assert {200, ^revised, replay} =
             write_request(ctx, server, "a1", "PUT", sender_path, @another_key, patch, revision_headers)

    assert {"idempotent-replayed", "true"} in replay

    assert {200, %{"revision" => %{"message" => %{"title" => "Launch"}}}, _} =
             get_request(ctx, server, "b1", active_path <> "/revisions/1", authority)

    assert {404, _, _} = get_request(ctx, server, "a2", frozen_path <> "/revisions/2", authority)

    close_key = "10000000-0000-4000-8000-000000000003"
    retract_key = "10000000-0000-4000-8000-000000000004"

    assert {200, %{"message" => %{"shared" => %{"chat_open" => false}, "chat" => %{"closed" => true}}}, _} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/chat/close", close_key, %{}, authority)

    assert {200, %{"message" => %{"terminal" => %{"state" => "retracted"}}}, _} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/retract", retract_key, %{}, authority)

    assert {200, %{"item" => %{"terminal" => nil, "request_revision" => 1}}, _} =
             get_request(ctx, server, "a2", frozen_path, authority)

    assert {200, %{"item" => %{"terminal" => %{"state" => "retracted"}, "request_revision" => 2}}, _} =
             get_request(ctx, server, "b1", active_path, authority)
  end

  test "only the originating client can correlate identical shared Chat replies", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert {:ok, _} =
             Relay.setup_device_certificate(relay, first, TLSFixtures.certificate_der!(ctx.certs, "unknown"))
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    engine = :sys.get_state(relay).store.engine
    first_path = "/v2/items/" <> engine.shared_recipients[{id, first}].item_id
    second_path = "/v2/items/" <> engine.shared_recipients[{id, second}].item_id
    assert {200, %{"rev" => before, "continuation" => cursor}, _} =
             get_request(ctx, server, "a2", "/v2/inbox", headers)
    query = "?after=#{before}&features=shared_messages&continuation=#{cursor}"

    feed_conn = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, "a2")
    {feed_conn, feed} = ClientAPIFeedClient.open_feed(feed_conn, query)
    {feed_conn, feed} = ClientAPIFeedClient.await_open(feed_conn, feed)
    assert feed.status == 200

    payload = %{"text" => "Same prompt"}
    keys = [op_key(91), op_key(92)]
    pending =
      for key <- keys do
        conn = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, "a2")
        request_headers = [{"content-type", "application/json"}, {"idempotency-key", key} | headers]
        assert {:ok, conn, ref} =
                 Mint.HTTP.request(conn, "POST", first_path <> "/replies", request_headers, JSON.encode!(payload))
        {conn, ref}
      end

    {feed_conn, _, streamed} = ClientAPIFeedClient.reply_entries(feed_conn, feed, 2)
    Mint.HTTP.close(feed_conn)
    assert MapSet.new(Enum.map(streamed, & &1["client_operation_id"])) == MapSet.new(keys)

    for {{conn, ref}, key} <- Enum.zip(pending, keys) do
      {conn, response} = ClientAPIFeedClient.collect(conn, ref)
      Mint.HTTP.close(conn)
      assert response.status == 200
      assert {:ok, %{"entry" => %{"client_operation_id" => ^key} = entry}} =
               JSON.decode_line(response.body <> "\n")
      assert entry in streamed
    end

    assert {200, %{"entries" => ^streamed}, _} =
             get_request(ctx, server, "a2", first_path <> "/entries", headers)
    assert {200, %{"changes" => batch}, _} =
             get_request(ctx, server, "a2", "/v2/changes?after=#{before}",
               [{"harklight-continuation", cursor} | headers])
    assert (for %{"kind" => "entry", "data" => entry} <- batch, do: entry) == streamed

    reconnected = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, "a2")
    {reconnected, feed} = ClientAPIFeedClient.open_feed(reconnected, query)
    {reconnected, _, ^streamed} = ClientAPIFeedClient.reply_entries(reconnected, feed, 2)
    Mint.HTTP.close(reconnected)

    for {device, path} <- [{"unknown", first_path}, {"b1", second_path}, {"a1", "/v2/agent/messages/" <> id}] do
      assert {200, %{"entries" => [_, _] = entries}, _} =
               get_request(ctx, server, device, path <> "/entries", headers)
      refute Enum.any?(entries, &Map.has_key?(&1, "client_operation_id"))
    end

    key = hd(keys)
    original = Enum.find(streamed, &(&1["client_operation_id"] == key))
    assert {200, %{"entry" => ^original}, replay_headers} =
             write_request(ctx, server, "a2", "POST", first_path <> "/replies", key, payload, headers)
    assert {"idempotent-replayed", "true"} in replay_headers
    assert {200, %{"entry" => sibling}, replay_headers} =
             write_request(ctx, server, "unknown", "POST", first_path <> "/replies", key, payload, headers)
    assert {"idempotent-replayed", "true"} in replay_headers
    assert sibling == Map.delete(original, "client_operation_id")
    assert {200, %{"entries" => ^streamed}, _} =
             get_request(ctx, server, "a2", first_path <> "/entries", headers)

    assert :ok = stop_supervised(Server)
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    assert {200, %{"entries" => ^streamed}, _} =
             get_request(ctx, server, "a2", first_path <> "/entries", headers)
    assert {200, %{"entry" => ^sibling}, replay_headers} =
             write_request(ctx, server, "unknown", "POST", first_path <> "/replies", key, payload, headers)
    assert {"idempotent-replayed", "true"} in replay_headers
  end

  test "shared Chat is replayable and recoverable with a stable speaker and receipt", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    baseline_path = "/v2/agent/delivery-baseline"

    assert {200, %{"rev" => before, "continuation" => continuation}, _} =
             get_request(ctx, server, "a1", baseline_path, headers)

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    engine = :sys.get_state(relay).store.engine
    first_path = "/v2/items/" <> engine.shared_recipients[{id, first}].item_id
    second_path = "/v2/items/" <> engine.shared_recipients[{id, second}].item_id
    sender_path = "/v2/agent/messages/" <> id
    text = %{"text" => "Thursday works."}

    assert {200, %{"entry" => %{"entry_id" => own_id, "shared_entry_id" => turn}} = accepted, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/replies", @another_key, text, headers)

    assert {200, ^accepted, replay_headers} =
             write_request(ctx, server, "a2", "POST", first_path <> "/replies", @another_key, text, headers)

    assert {"idempotent-replayed", "true"} in replay_headers

    assert {200, %{"entries" => [%{"entry_id" => local_id, "shared_entry_id" => ^turn,
                                   "speaker" => %{"kind" => "person", "id" => ^first}}]}, _} =
             get_request(ctx, server, "b1", second_path <> "/entries", headers)

    assert own_id != local_id

    assert {200, %{"item" => %{"chat" => %{"unread_replies" => 1, "last_origin_reply" => nil}}}, _} =
             get_request(ctx, server, "b1", second_path, headers)

    assert {200, %{"item" => %{"chat" => %{"unread_replies" => 0, "read_position" => ^local_id}}}, _} =
             write_request(ctx, server, "b1", "PUT", second_path <> "/read-position", @another_key,
               %{"entry_id" => local_id}, headers)

    receipt_key = "10000000-0000-4000-8000-000000000009"
    receipt_path = sender_path <> "/entries/" <> turn <> "/receipt"
    receipt = %{"outcome" => "handed"}

    assert {409, %{"error" => "not_answered"}, _} =
             write_request(ctx, server, "a1", "POST", receipt_path, receipt_key, receipt, headers)

    feed_headers = [{"harklight-continuation", continuation} | headers]
    feed_path = "/v2/agent/changes?after=#{before}"

    assert {200, %{"changes" => changes}, _} = get_request(ctx, server, "a1", feed_path, feed_headers)
    assert Enum.any?(changes, &match?(%{"kind" => "entry", "data" => %{"entry_id" => ^turn}}, &1))

    assert {200, %{"shared_events" => true, "next_page" => page}, _} =
             get_request(ctx, server, "a1", baseline_path, headers)

    assert {200, %{"changes" => [%{"kind" => "entry", "data" => %{"entry_id" => ^turn,
                         "request_revision" => 1, "speaker" => %{"id" => ^first}}}]}, _} =
             get_request(ctx, server, "a1", baseline_path <> "?page=" <> page, headers)

    assert {200, %{"status" => "recorded", "stage_outcome" => "handed"} = recorded, _} =
             write_request(ctx, server, "a1", "POST", receipt_path, receipt_key, receipt, headers)

    assert {200, ^recorded, headers_replay} =
             write_request(ctx, server, "a1", "POST", receipt_path, receipt_key, receipt, headers)
    assert {"idempotent-replayed", "true"} in headers_replay

    assert {200, %{"changes" => []}, _} =
             get_request(ctx, server, "a1", baseline_path <> "?page=" <> page, headers)

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    reply_key = "10000000-0000-4000-8000-000000000010"

    assert {200, %{"entry" => %{"entry_id" => sender_turn, "speaker" => %{"kind" => "sender"}}}, _} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/replies", reply_key,
               %{"text" => "Thanks", "notify_person_id" => second}, headers)

    assert {200, %{"entries" => [%{"shared_entry_id" => ^turn}]}, _} =
             get_request(ctx, server, "a2", first_path <> "/entries", headers)

    assert {200, %{"entries" => [%{"shared_entry_id" => ^turn}, %{"shared_entry_id" => ^sender_turn}]}, _} =
             get_request(ctx, server, "b1", second_path <> "/entries", headers)

    assert {200, %{"changes" => []}, _} = get_request(ctx, server, "a1", feed_path, [])
  end

  test "shared Chat stays open 10 minutes after retraction and tells the agent the minutes left", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]

    assert {200, %{"rev" => before, "continuation" => continuation}, _} =
             get_request(ctx, server, "a1", "/v2/agent/delivery-baseline", headers)

    assert {200, %{"message" => %{"item_id" => open}}, _} =
             send_request(ctx, server, op_key(201), body([first]), true)

    assert {200, %{"message" => %{"item_id" => late}}, _} =
             send_request(ctx, server, op_key(202), body([first]), true)

    {open_path, _} = recipient_paths(relay, open, first, first)
    {late_path, _} = recipient_paths(relay, late, first, first)

    assert {200, %{"message" => %{"terminal" => %{"state" => "retracted", "at_ms" => retracted_at}}}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> open <> "/retract",
               op_key(203), %{}, headers)

    closes_at = retracted_at + 600_000
    sender_chat = %{"closes_at_ms" => closes_at, "closed" => false}

    assert {200, %{"message" => %{"chat" => ^sender_chat, "shared" => %{"chat_open" => true}}}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> open, headers)

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a1", "/v2/agent/changes?after=#{before}",
               [{"harklight-continuation", continuation} | headers])

    assert %{"data" => %{"chat" => ^sender_chat}} =
             changes
             |> Enum.filter(&(&1["kind"] == "message" and &1["data"]["item_id"] == open))
             |> List.last()

    assert {200, %{"item" => %{"chat" => chat, "shared" => %{"chat_writable" => true}}}, _} =
             get_request(ctx, server, "a2", open_path, headers)

    assert %{"closes_at_ms" => ^closes_at} = chat
    refute Map.has_key?(chat, "closed")

    assert {200, %{"entry" => %{"shared_entry_id" => turn}}, _} =
             write_request(ctx, server, "a2", "POST", open_path <> "/replies", op_key(204),
               %{"text" => "One more thing"}, headers)

    assert {200, %{"entries" => entries}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> open <> "/entries", headers)

    assert %{"chat_window" => %{"closes_at_ms" => ^closes_at, "minutes_left" => left}} =
             Enum.find(entries, &(&1["entry_id"] == turn))

    assert left in 9..10

    assert {200, %{"entry" => entry}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> open <> "/replies",
               op_key(205), %{"text" => "Noted"}, headers)

    refute Map.has_key?(entry, "chat_window")

    # A retraction more than 10 minutes ago has closed Chat both ways.
    past = System.system_time(:millisecond) - 600_001
    clock = :sys.get_state(relay).clock
    :sys.replace_state(relay, &%{&1 | clock: fn -> past end})

    assert {200, _, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> late <> "/retract",
               op_key(206), %{}, headers)

    :sys.replace_state(relay, &%{&1 | clock: clock})

    assert {200, %{"item" => %{"chat" => %{"closed" => true}, "shared" => %{"chat_writable" => false}}}, _} =
             get_request(ctx, server, "a2", late_path, headers)

    assert {200, %{"message" => %{"chat" => %{"closed" => true, "closes_at_ms" => _}, "shared" => %{"chat_open" => false}}}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> late, headers)

    assert {409, %{"error" => "already_closed"}, _} =
             write_request(ctx, server, "a2", "POST", late_path <> "/replies", op_key(207),
               %{"text" => "Too late"}, headers)

    assert {409, %{"error" => "already_closed"}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> late <> "/replies",
               op_key(208), %{"text" => "Too late"}, headers)
  end

  test "a shared send refuses a UI/1 screen that cannot be shown, with its exact problem", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, _second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first])

    screen = %{
      "schema" => "attention-client.ui/1",
      "requires" => ["scene/1"],
      "illustrations" => [],
      "inputs" => [%{"kind" => "text", "id" => "reply", "label" => "Reply"}],
      "open" => %{"kind" => "input", "id" => "reply", "layout" => "editor"},
      "resolved" => %{"kind" => "text", "text" => "Done", "style" => "body"},
      "submission" => %{"label" => "Send", "result" => %{"kind" => "input", "id" => "reply"}}
    }

    shared = put_in(body([first]), ["message", "answer_ui"], screen)

    assert {400, %{"error" => "invalid_field", "field" => "answer_ui", "reason" => "answer_ui_invalid",
                   "message" => detail}, _} = send_request(ctx, server, op_key(301), shared, true)

    assert detail =~ "attention-client.ui/1"
    assert :sys.get_state(relay).store.engine.shared_messages == %{}
  end

  test "answer files remain independent of explicit and expired Chat closure", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    screen = %{"schema" => "attention-client.actions/1", "actions" => [
      %{"id" => "reply", "label" => "Reply", "kind" => "text"}]}
    content = body([first, second]) |> Map.put("answer_policy", %{"kind" => "first"})
      |> Map.put("message", %{"title" => "Open request", "created_at" => 1,
                               "message_type" => "request", "answer_ui" => screen})

    # Explicit Chat closure does not close an unanswered Request, with or without files.
    for {n, with_files?} <- [{450, true}, {460, false}] do
      assert {200, %{"message" => %{"item_id" => id}}, _} =
        send_request(ctx, server, op_key(n), content, true)
      {person_path, _} = recipient_paths(relay, id, first, second)
      assert {200, _, _} = write_request(ctx, server, "a1", "POST",
        "/v2/agent/messages/" <> id <> "/chat/close", op_key(n + 1), %{}, headers)
      answer = %{"request_revision" => 1, "comment" => "Still answering the Request"}
      answer = if with_files? do
        staged = stage_attachment(ctx, server, "a2", n + 2, "note.txt", "answer note")
        Map.put(answer, "file_ids", [staged])
      else
        answer
      end
      assert {200, %{"item" => %{"terminal" => terminal}}, _} =
        write_request(ctx, server, "a2", "POST", person_path <> "/answer", op_key(n + 3), answer, headers)
      assert terminal["answer"]["text"] == answer["comment"]
      assert Map.has_key?(terminal, "files") == with_files?
    end

    # After a first-policy answer's Chat window expires, conflicts still return the winner.
    assert {200, %{"message" => %{"item_id" => id}}, _} =
      send_request(ctx, server, op_key(470), content, true)
    {first_path, second_path} = recipient_paths(relay, id, first, second)
    winner_file = stage_attachment(ctx, server, "a2", 471, "winner.txt", "winning attachment")
    winner = %{"request_revision" => 1, "comment" => "Winning answer", "file_ids" => [winner_file]}
    assert {200, %{"item" => %{"terminal" => terminal}}, _} =
      write_request(ctx, server, "a2", "POST", first_path <> "/answer", op_key(472), winner, headers)
    later = terminal["at_ms"] + AttentionServer.ChatWindow.window_ms() + 1
    :sys.replace_state(relay, &%{&1 | clock: fn -> later end})
    losing_file = stage_attachment(ctx, server, "b1", 473, "later.txt", "later attachment")
    base = %{"request_revision" => 1, "comment" => "Later answer"}
    winner_id = terminal["answer_id"]
    assert {409, %{"error" => "already_answered", "terminal" => conflict}, _} =
      write_request(ctx, server, "b1", "POST", second_path <> "/answer", op_key(474),
        Map.put(base, "file_ids", [losing_file]), headers)
    assert conflict["answer_id"] == winner_id
    assert conflict["files"] == terminal["files"]
    assert {409, %{"error" => "already_answered", "terminal" => ^conflict}, _} =
      write_request(ctx, server, "b1", "POST", second_path <> "/answer", op_key(475), base, headers)
  end

  test "shared answer attachments survive replay, agent events, download and restart", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    assert {200, %{"rev" => baseline, "continuation" => continuation}, _} =
      get_request(ctx, server, "a1", "/v2/agent/delivery-baseline", headers)
    for {n, fields} <- [{400, %{"comment" => "Written reply"}},
                       {410, %{"choice" => "yes", "comment" => "With a file in the note"}}] do
      screen = %{"schema" => "attention-client.actions/1", "actions" => [
        %{"id" => "yes", "label" => "Yes", "kind" => "value", "value" => %{"ok" => true}},
        %{"id" => "reply", "label" => "Reply", "kind" => "text"}]}
      content = body([first]) |> Map.put("answer_policy", %{"kind" => "first"})
        |> Map.put("message", %{"title" => "Attachments", "created_at" => n, "message_type" => "request", "answer_ui" => screen})
      assert {200, %{"message" => %{"item_id" => id}}, _} = send_request(ctx, server, op_key(n), content, true)
      {person_path, _} = recipient_paths(relay, id, first, first)
      bytes = "file bytes #{n}"
      staged = stage_attachment(ctx, server, "a2", n + 1, "answer.txt", bytes)
      answer = fields |> Map.put("request_revision", 1) |> Map.put("file_ids", [staged])
      assert {200, %{"item" => %{"terminal" => terminal}} = result, _} =
        write_request(ctx, server, "a2", "POST", person_path <> "/answer", op_key(n + 2), answer, headers)
      assert [%{"file_id" => file, "name" => "answer.txt"}] = terminal["files"]
      assert {200, ^result, _} = write_request(ctx, server, "a2", "POST", person_path <> "/answer", op_key(n + 2), answer, headers)
      assert {200, %{"message" => %{"terminal" => %{"files" => [%{"file_id" => ^file}]}}}, _} =
        get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)
      assert {200, %{"changes" => changes}, _} = get_request(ctx, server, "a1", "/v2/agent/changes?after=#{baseline}",
        [{"harklight-continuation", continuation} | headers])
      event = Enum.find(changes, &(&1["kind"] == "answer" and &1["data"]["item_id"] == id))
      assert event["data"]["terminal"]["files"] == terminal["files"]
      assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a1", "GET", "/v2/files/" <> file, headers, nil)
    end
    files = :sys.get_state(relay).store.engine.shared_answers |> Map.values() |> Enum.flat_map(& &1["files"])
    stop_supervised!(Server)
    restarted = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    for file <- files do
      assert %{status: 200} = raw_request(ctx, restarted, "a1", "GET", "/v2/files/" <> file["file_id"], headers, nil)
    end
  end

  test "shared attachments have one durable copy and retain the frozen recipient access", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    opt_in = [{"harklight-features", "shared_messages"}]
    bytes = "shared attachment contents"
    headers = [
      {"content-type", "text/plain"},
      {"content-disposition", "attachment; filename*=UTF-8''scope.txt"},
      {"idempotency-key", @another_key}
    ]

    assert %{status: 201, body: staged} = raw_request(ctx, server, "a1", "POST", "/v2/files", headers, bytes)
    assert {:ok, %{"file_id" => handle}} = JSON.decode_line(staged <> "\n")
    body = Map.put(body([first]), "file_ids", [handle])

    assert {200, %{"message" => %{"item_id" => id, "files" => [%{"file_id" => file_id, "name" => "scope.txt"}]}}, _} =
             send_request(ctx, server, @key, body, true)

    store = :sys.get_state(relay).store
    assert map_size(store.engine.uploads) == 1
    [upload] = Map.values(store.engine.uploads)
    assert upload.staged_file_id == handle

    path = "/v2/files/" <> file_id
    assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a2", "GET", path, opt_in, nil)
    assert %{status: 404} = raw_request(ctx, server, "a2", "GET", path, [], nil)
    assert %{status: 404} = raw_request(ctx, server, "b1", "GET", path, opt_in, nil)
    assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a1", "GET", path, opt_in, nil)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    revision = %{"message" => %{"title" => "Clear attachment", "created_at" => 2}, "file_ids" => []}
    revision_key = "10000000-0000-4000-8000-000000000006"
    assert {200, %{"message" => %{"files" => [], "revision" => 2}}, _} =
             write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> id, revision_key,
               revision, [{"if-match", "1"} | opt_in])

    assert %{status: 200, body: ^bytes} = raw_request(ctx, server, "a2", "GET", path, opt_in, nil)
    assert %{status: 404} = raw_request(ctx, server, "b1", "GET", path, opt_in, nil)
  end

  test "revision and Chat attachments survive replay and use separate departure fences", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    opt_in = [{"harklight-features", "shared_messages"}]

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    sender_path = "/v2/agent/messages/" <> id
    revision_bytes = "new revision attachment"
    handle = stage_attachment(ctx, server, "a1", 20, "revision.txt", revision_bytes)
    revision = %{"message" => %{"title" => "Updated", "created_at" => 2}, "file_ids" => [handle]}
    revise_headers = [{"if-match", "1"} | opt_in]
    assert {200, %{"message" => %{"revision" => 2, "files" => [%{"file_id" => file_id}]}}
                = revision_result, _} =
             write_request(ctx, server, "a1", "PUT", sender_path, op_key(21), revision, revise_headers)
    assert {200, ^revision_result, replay_headers} =
             write_request(ctx, server, "a1", "PUT", sender_path, op_key(21), revision, revise_headers)
    assert {"idempotent-replayed", "true"} in replay_headers
    assert %{status: 200, body: ^revision_bytes} =
             raw_request(ctx, server, "a2", "GET", "/v2/files/" <> file_id, opt_in, nil)

    {first_path, second_path} = recipient_paths(relay, id, first, second)
    person_bytes = "first chat attachment"
    person_handle = stage_attachment(ctx, server, "a2", 22, "prior.txt", person_bytes)
    reply_body = %{"text" => "Before departure", "file_ids" => [person_handle]}
    assert {200, %{"entry" => %{"files" => [%{"file_id" => prior_id}]}} = reply_result, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/replies", op_key(23), reply_body, opt_in)
    assert {200, ^reply_result, headers} =
             write_request(ctx, server, "a2", "POST", first_path <> "/replies", op_key(23), reply_body, opt_in)
    assert {"idempotent-replayed", "true"} in headers
    assert %{status: 200, body: ^person_bytes} =
             raw_request(ctx, server, "a1", "GET", "/v2/files/" <> prior_id, opt_in, nil)

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    later_bytes = "second chat attachment"
    later_handle = stage_attachment(ctx, server, "a1", 24, "later.txt", later_bytes)
    later_body = %{"text" => "After departure", "file_ids" => [later_handle]}
    assert {200, %{"entry" => %{"request_revision" => 2, "files" => [%{"file_id" => later_id}]}}, _} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/replies", op_key(25), later_body, opt_in)

    assert %{status: 200, body: ^person_bytes} =
             raw_request(ctx, server, "a2", "GET", "/v2/files/" <> prior_id, opt_in, nil)
    assert %{status: 404} = raw_request(ctx, server, "a2", "GET", "/v2/files/" <> later_id, opt_in, nil)
    assert %{status: 404} = raw_request(ctx, server, "b1", "GET", "/v2/files/" <> later_id, [], nil)
    assert %{status: 200, body: ^later_bytes} =
             raw_request(ctx, server, "b1", "GET", "/v2/files/" <> later_id, opt_in, nil)
    assert {200, _, _} = get_request(ctx, server, "b1", second_path, opt_in)

    assert map_size(:sys.get_state(relay).store.engine.uploads) == 3
    assert :ok = stop_supervised(Server)
    restarted = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    assert %{status: 200, body: ^later_bytes} =
             raw_request(ctx, restarted, "b1", "GET", "/v2/files/" <> later_id, opt_in, nil)
    assert %{status: 404} =
             raw_request(ctx, restarted, "a2", "GET", "/v2/files/" <> later_id, opt_in, nil)
  end

  defp stage_attachment(ctx, server, device, key, name, bytes) do
    headers = [
      {"content-type", "text/plain"},
      {"content-disposition", "attachment; filename*=UTF-8''" <> name},
      {"idempotency-key", op_key(key)}
    ]
    assert %{status: 201, body: staged} = raw_request(ctx, server, device, "POST", "/v2/files", headers, bytes)
    assert {:ok, %{"file_id" => handle}} = JSON.decode_line(staged <> "\n")
    handle
  end

  test "push capability belongs to one binding revision, including downgrade and token rebind", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, _second} = people(ctx, relay)
    assert :ok = Relay.enable_push(relay)
    assert {:ok, sibling} =
             Relay.setup_device_certificate(relay, first, TLSFixtures.certificate_der!(ctx.certs, "unknown"))
    assert {:ok, opted_in} =
             AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))

    path = "/v2/devices/me/push"
    token = String.duplicate("ab", 32)
    registration = %{"token" => token, "environment" => "production", "revision" => 1}
    feature_registration = Map.put(registration, "features", ["shared_messages"])
    assert {400, %{"error" => "unsupported"}, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(30), feature_registration, [])

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first])
    assert {200, shared_result, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(30), feature_registration, [])
    assert {200, ^shared_result, replay_headers} =
             write_request(ctx, server, "a2", "PUT", path, op_key(30), feature_registration, [])
    assert {"idempotent-replayed", "true"} in replay_headers
    assert {409, %{"error" => "idempotency_conflict"}, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(30), registration, [])
    assert {412, %{"error" => "precondition_failed"}, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(31), registration, [])

    legacy = %{registration | "token" => String.duplicate("cd", 32)}
    assert {200, _, _} = write_request(ctx, server, "unknown", "PUT", path, op_key(32), legacy, [])
    bindings = :sys.get_state(relay).store.engine.push_bindings
    assert bindings[{first, opted_in}].shared_messages
    refute bindings[{first, sibling}][:shared_messages]

    assert {200, _, _} = send_request(ctx, server, @key, body([first]), true)

    assert :ok = Relay.setup_sender(relay, opted_in, "app:individual")
    individual = %{
      "sender" => "app:individual",
      "message" => %{"title" => "Individual request", "created_at" => 1}
    }
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", "/v2/agent/messages", op_key(36), individual, [])

    now = System.system_time(:millisecond) + 1_000
    claims = for _ <- 1..2 do
      assert {:ok, %{device: device, badge: badge} = claim} = Relay.claim_push(relay, now)
      assert :ok = Relay.finish_push(relay, claim, %{state: "provider_accepted"}, now)
      {device, badge}
    end
    assert Map.new(claims) == %{opted_in => 2, sibling => 1}

    assert {200, _, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(33), %{registration | "revision" => 2}, [])
    refute :sys.get_state(relay).store.engine.push_bindings[{first, opted_in}][:shared_messages]

    assert {200, _, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(34), %{feature_registration | "revision" => 3}, [])
    assert {200, _, _} =
             write_request(ctx, server, "unknown", "PUT", path, op_key(35), %{registration | "revision" => 2}, [])

    bindings = :sys.get_state(relay).store.engine.push_bindings
    refute bindings[{first, opted_in}].active
    refute bindings[{first, opted_in}][:shared_messages]
    assert bindings[{first, sibling}].active
    refute bindings[{first, sibling}][:shared_messages]
  end

  test "shared pushes survive restart and drop claimed alerts on departure", ctx do
    opts = [shared_messages: true] ++ ctx.server_opts
    server = start_supervised!({Server, opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    assert :ok = Relay.enable_push(relay)
    headers = [{"harklight-features", "shared_messages"}]
    path = "/v2/devices/me/push"
    registration = %{"token" => String.duplicate("ab", 32), "environment" => "production",
                     "revision" => 1, "features" => ["shared_messages"]}
    assert {200, _, _} =
             write_request(ctx, server, "a2", "PUT", path, op_key(52), registration, [])
    legacy = registration |> Map.delete("features") |> Map.put("token", String.duplicate("cd", 32))
    assert {200, _, _} =
             write_request(ctx, server, "b1", "PUT", path, op_key(53), legacy, [])

    assert {200, %{"message" => %{"item_id" => room}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)
    assert :ok = stop_supervised(Server)
    server = start_supervised!({Server, opts})
    relay = Server.relay(server)
    {first_path, second_path} = recipient_paths(relay, room, first, second)
    first_item = List.last(String.split(first_path, "/"))

    now = System.system_time(:millisecond) + 1_000
    assert {:ok, %{stream: :shared, badge: 1, person: ^first, locator: %{"item_id" => ^first_item}} = request} =
             Relay.claim_push(relay, now)
    assert {:ok, %{locator: %{"item_id" => ^first_item}, badge: 1}} = Relay.refresh_push_claim(relay, request)
    assert :ok = Relay.finish_push(relay, request, %{state: "provider_accepted"}, now)
    assert {:ok, nil} = Relay.claim_push(relay, now)

    assert {200, _, _} =
             write_request(ctx, server, "b1", "POST", second_path <> "/replies", op_key(54),
               %{"text" => "Shared reply"}, headers)
    assert {:ok, %{stream: :shared, badge: 1, locator: %{"target" => "chat", "item_id" => ^first_item}} = chat} =
             Relay.claim_push(relay, now)
    assert {:ok, %{locator: %{"target" => "chat", "item_id" => ^first_item}}} = Relay.refresh_push_claim(relay, chat)
    assert %{"attention" => %{"locator" => %{"target" => "chat"}}} = AttentionServer.APNS.request_payload(chat)

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    assert :skip = Relay.refresh_push_claim(relay, chat)
    assert :ok = Relay.finish_push(relay, chat, %{state: "suppressed"}, now)
    assert_departure_badge(relay, first, now)
  end

  test "departure clears a badge even when the original alert is already accepted", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    assert :ok = Relay.enable_push(relay)
    binding = %{"token" => String.duplicate("ab", 32), "environment" => "production",
                "revision" => 1, "features" => ["shared_messages"]}
    assert {200, _, _} =
             write_request(ctx, server, "a2", "PUT", "/v2/devices/me/push", op_key(86), binding, [])
    assert {200, _, _} = send_request(ctx, server, @key, body([first]), true)
    now = System.system_time(:millisecond) + 1_000
    assert {:ok, %{badge: 1, presentation: :alert} = request} = Relay.claim_push(relay, now)
    assert :ok = Relay.finish_push(relay, request, %{state: "provider_accepted"}, now)
    assert {:ok, nil} = Relay.claim_push(relay, now)

    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, second])
    assert_departure_badge(relay, first, now)
  end

  defp assert_departure_badge(relay, person, now) do
    assert {:ok, %{stream: :shared, person: ^person, badge: 0, presentation: :background,
                   locator: nil} = refresh} = Relay.claim_push(relay, now)
    assert {:ok, current} = Relay.refresh_push_claim(relay, refresh)
    assert %{"aps" => %{"badge" => 0}, "attention" => data} = AttentionServer.APNS.request_payload(current)
    refute Map.has_key?(data, "locator")
    assert :ok = Relay.finish_push(relay, refresh, %{state: "provider_accepted"}, now)
    assert {:ok, nil} = Relay.claim_push(relay, now)
  end

  test "restart applies the cutoff to original acceptance even after a substantive revision", ctx do
    opts = [shared_messages: true] ++ ctx.server_opts
    server = start_supervised!({Server, opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    assert {200, %{"message" => %{"item_id" => room}}, _} =
             send_request(ctx, server, @key, body([first]), true)
    engine = :sys.get_state(relay).store.engine
    %{"created_at_ms" => accepted} = engine.shared_messages[room]
    revised_at = accepted + 60_000
    :sys.replace_state(relay, &%{&1 | clock: fn -> revised_at end})
    headers = [{"harklight-features", "shared_messages"}, {"if-match", "1"}]
    patch = %{"message" => %{"title" => "Revised launch", "created_at" => 2}}
    assert {200, %{"message" => %{"revision" => 2}}, _} =
             write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> room, @another_key, patch, headers)

    engine = :sys.get_state(relay).store.engine
    due = revised_at + 3 * 86_400_000
    assert %{revision: 2, accepted_at_ms: ^revised_at, selection: %{"due_at_ms" => ^due}} =
             engine.shared_recipients[{room, first}].reminder
    set_cutoff(accepted + 30_000)
    assert :ok = stop_supervised(Server)

    restarted = start_supervised!({Server, opts})
    relay = Server.relay(restarted)
    assert :sys.get_state(relay).bounce_deadline_timer == nil
    state = :sys.replace_state(relay, &%{&1 | clock: fn -> due end})
    send(relay, {:bounce_due, state.bounce_deadline_generation})
    engine = :sys.get_state(relay).store.engine
    refute Map.has_key?(engine.shared_recipients[{room, first}].reminder, :outcome)
    refute Map.has_key?(engine.shared_messages[room], :shared_advisories)
  end

  defp set_cutoff(at) do
    env = "ATTENTION_SERVER_BOUNCE_NOT_BEFORE"
    previous = System.get_env(env)
    on_exit(fn -> if previous, do: System.put_env(env, previous), else: System.delete_env(env) end)
    System.put_env(env, at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601())
  end

  test "due reminders group unseen people and preserve the separate opened reminder", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    baseline = "/v2/agent/delivery-baseline"
    assert {200, %{"rev" => prior, "continuation" => token}, _} =
             get_request(ctx, server, "a1", baseline, headers)
    assert {200, %{"message" => %{"item_id" => room}}, _} =
             send_request(ctx, server, @key, body([sender, first, second]), true)
    {first_path, second_path} = recipient_paths(relay, room, first, second)
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/seen", op_key(62),
               %{"request_revision" => 1}, headers)
    engine = :sys.get_state(relay).store.engine
    due = AttentionServer.SharedReminders.next_deadline(engine)
    assert is_integer(due)
    state = :sys.replace_state(relay, &%{&1 | clock: fn -> due end})
    send(relay, {:bounce_due, state.bounce_deadline_generation})
    state = :sys.get_state(relay)
    assert AttentionServer.SharedReminders.next_deadline(state.store.engine) == nil

    sender_path = "/v2/agent/messages/" <> room
    assert {200, %{"message" => %{"advisories" => advisories}}, _} =
             get_request(ctx, server, "a1", sender_path, headers)
    by_reason = Map.new(advisories, &{&1["advisory_type"], &1})
    assert %{"people" => [%{"id" => ^first}]} = by_reason["soft_bounce"]
    assert %{"people" => unseen, "advisory_id" => advisory_id} = by_reason["unseen_interval_elapsed"]
    assert MapSet.new(unseen, & &1["id"]) == MapSet.new([sender, second])
    assert {200, %{"item" => %{"rank" => %{"section" => "resolved"}}}, _} =
             get_request(ctx, server, "b1", second_path, headers)

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a1", "/v2/agent/changes?after=#{prior}",
               [{"harklight-continuation", token} | headers])
    assert Enum.count(changes, &(&1["kind"] == "advisory")) == 2
    ack = %{"advisory_id" => advisory_id}
    assert {200, %{"advisory_id" => ^advisory_id, "rev" => _, "delivered" => true} = acknowledged, _} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/advisories/ack", op_key(63), ack, headers)
    assert {200, ^acknowledged, replay} =
             write_request(ctx, server, "a1", "POST", sender_path <> "/advisories/ack", op_key(63), ack, headers)
    assert {"idempotent-replayed", "true"} in replay
  end

  test "shared Progress report revisions keep each step snapshot", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    initial = %{"visit_at" => "2026-12-25T12:00:00Z", "reported_percent" => 10}
    message = %{"title" => "Working", "created_at" => 1, "message_type" => "progress",
      "progress" => %{"percent" => 10, "segments" => [initial]},
      "answer_ui" => AttentionServer.Message.seen_descriptor()}
    send = Map.merge(body([first, second]), %{"message" => message,
      "progress_plan" => %{"current_step" => "Import"}})
    assert {200, %{"message" => %{"item_id" => id} = sent}, _} =
      send_request(ctx, server, @key, send, true)
    stamped = Map.merge(initial, %{"step" => "Import", "plan_revision" => 1})
    assert sent["message"]["progress"]["segments"] == [initial]
    assert {200, %{"message" => read}, _} =
      get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)
    assert read["message"]["progress"]["segments"] == [stamped]
    next = %{"visit_at" => "2026-12-25T12:01:00Z", "reported_percent" => 30}
    message = put_in(message["progress"], %{"percent" => 30, "segments" => [initial, next]})
    assert {200, %{"message" => updated}, _} = write_request(ctx, server, "a1", "PUT",
      "/v2/agent/messages/" <> id, @another_key,
      %{"message" => message, "progress_plan" => %{"current_step" => "Verify"}},
      [{"if-match", "1"} | headers])
    assert updated["message"]["progress"]["segments"] ==
      [stamped, Map.merge(next, %{"step" => "Verify", "plan_revision" => 2})]
  end

  test "shared Progress dismissal survives reopen and stays local to each recipient", ctx do
    opts = [shared_messages: true] ++ ctx.server_opts
    server = start_supervised!({Server, opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    message = %{"title" => "Working", "created_at" => 1, "message_type" => "fyi",
                "progress" => %{"percent" => 10}, "answer_ui" => AttentionServer.Message.seen_descriptor()}
    send = Map.merge(body([first, second]), %{"message" => message, "session" => op_key(10)})

    assert {200, %{"message" => %{"item_id" => id} = origin_before}, _} =
             send_request(ctx, server, @key, send, true)

    {first_path, second_path} = recipient_paths(relay, id, first, second)
    assert {200, %{"item" => %{"item_id" => first_id}, "rev" => first_head}, _} =
             get_request(ctx, server, "a2", first_path, headers)
    assert {200, %{"item" => %{"item_id" => second_id} = second_before, "rev" => second_head}, _} =
             get_request(ctx, server, "b1", second_path, headers)
    refute second_before["progress_dismissed"]

    assert {200, %{"rev" => ^first_head, "continuation" => first_token}, _} =
             get_request(ctx, server, "a2", "/v2/inbox", headers)
    assert {200, %{"rev" => ^second_head, "continuation" => second_token}, _} =
             get_request(ctx, server, "b1", "/v2/inbox", headers)

    first_dismiss = first_path <> "/dismiss"
    body = %{"request_revision" => 1}
    assert {404, %{"error" => "not_found"}, _} =
             write_request(ctx, server, "b1", "POST", first_dismiss, @another_key, body, headers)
    assert {404, %{"error" => "not_found"}, _} =
             write_request(ctx, server, "a2", "POST", first_dismiss, @another_key, body, [])
    assert {200, %{"item" => %{"item_id" => ^first_id, "seen" => false, "progress_dismissed" => true} = dismissed}, _} =
             write_request(ctx, server, "a2", "POST", first_dismiss, @another_key, body, headers)

    for {device, prior, token, expected} <- [
          {"a2", first_head, first_token, [%{"kind" => "item", "data" => dismissed}]},
          {"b1", second_head, second_token, []}
        ] do
      assert {200, %{"changes" => changes}, _} =
               get_request(ctx, server, device, "/v2/changes?after=#{prior}",
                 [{"harklight-continuation", token} | headers])
      assert Enum.map(changes, &Map.take(&1, ~w(kind data))) == expected
    end

    assert {200, %{"item" => ^second_before, "rev" => ^second_head}, _} =
             get_request(ctx, server, "b1", second_path, headers)
    assert {200, %{"message" => ^origin_before}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(first_id, 1)], headers)
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/seen", op_key(190), %{"request_revision" => 1}, headers)
    assert {200, %{"item" => %{"seen" => true, "progress_dismissed" => true}}, _} =
             get_request(ctx, server, "a2", first_path, headers)

    assert {200, %{"message" => %{"item_id" => ordinary}}, _} =
             send_request(ctx, server, op_key(25), %{"sender" => "app:test", "message" => message}, false)
    ordinary_path = "/v2/items/#{ordinary}"
    ordinary_dismiss = ordinary_path <> "/dismiss"
    ordinary_key = op_key(26)
    assert {200, %{"item" => %{"progress_dismissed" => true}}, _} =
             write_request(ctx, server, "a1", "POST", ordinary_dismiss, ordinary_key, body, [])

    assert :ok = stop_supervised(Server)
    server = start_supervised!({Server, opts})
    assert {200, %{"item" => %{"item_id" => ^first_id, "progress_dismissed" => true}}, replay_headers} =
             write_request(ctx, server, "a2", "POST", first_dismiss, @another_key, body, headers)
    assert {"idempotent-replayed", "true"} in replay_headers

    assert {200, %{"item" => %{"progress_dismissed" => true, "seen" => false}}, _} =
             get_request(ctx, server, "a1", ordinary_path, [])
    assert {200, %{"item" => %{"item_id" => ^ordinary, "progress_dismissed" => true}}, replay_headers} =
             write_request(ctx, server, "a1", "POST", ordinary_dismiss, ordinary_key, body, [])
    assert {"idempotent-replayed", "true"} in replay_headers

    for {revision, update, dismissed?} <- [
          {1, Map.put(message, "created_at", 2), true},
          {2, Map.put(message, "progress", %{"percent" => 20}), false}
        ] do
      assert {200, _, _} =
               write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> id, op_key(11 + revision),
                 %{"message" => update}, [{"if-match", Integer.to_string(revision)} | headers])
      assert {200, %{"item" => %{"item_id" => ^first_id, "request_revision" => current} = first_item}, _} =
               get_request(ctx, server, "a2", first_path, headers)
      assert current == revision + 1
      assert Map.get(first_item, "progress_dismissed", false) == dismissed?
      assert {200, %{"item" => %{"item_id" => ^second_id} = second_item}, _} =
               get_request(ctx, server, "b1", second_path, headers)
      refute second_item["progress_dismissed"]
    end

    assert {200, %{"item" => %{"item_id" => ^first_id, "request_revision" => 3} = replayed}, _} =
             write_request(ctx, server, "a2", "POST", first_dismiss, @another_key, body, headers)
    refute replayed["progress_dismissed"]

    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", first_dismiss, op_key(20),
               %{"request_revision" => 3}, headers)

    assert :ok = Relay.replace_hosted_organization(Server.relay(server), "org", [sender, second])
    assert {403, %{"error" => "forbidden"}, _} =
             write_request(ctx, server, "a2", "POST", first_dismiss, op_key(21),
               %{"request_revision" => 3}, headers)

    assert {200, _, _} =
             write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> id, op_key(22),
               %{"message" => Map.put(message, "progress", %{"percent" => 30})}, [{"if-match", "3"} | headers])
    assert {200, %{"item" => %{"request_revision" => 3, "progress_dismissed" => true}}, _} =
             get_request(ctx, server, "a2", first_path, headers)
    assert {200, %{"item" => %{"request_revision" => 4} = live}, _} =
             get_request(ctx, server, "b1", second_path, headers)
    refute live["progress_dismissed"]
  end

  test "bulk Seen applies the displayed device snapshot over TLS and safely retries", ctx do
    opts = [shared_messages: true] ++ ctx.server_opts
    server = start_supervised!({Server, opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    assert {200, %{"features" => %{"bulk_seen" => true}}, _} =
             get_request(ctx, server, "a2", "/v2/me", [])
    assert {200, %{"features" => %{"bulk_seen" => true}}, _} =
             get_request(ctx, server, "a2", "/v2/me", headers)

    assert {200, %{"rev" => feed_before, "continuation" => continuation}, _} =
             get_request(ctx, server, "a1", "/v2/agent/delivery-baseline", headers)

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    assert {200, %{"message" => %{"item_id" => fresh}}, _} =
             send_request(ctx, server, op_key(90), body([first]), true)

    assert {200, %{"message" => %{"item_id" => removed}}, _} =
             send_request(ctx, server, op_key(94), body([first]), true)

    assert {200, %{"message" => %{"terminal" => %{"state" => "retracted"}}}, _} =
             write_request(ctx, server, "a1", "POST", "/v2/agent/messages/" <> removed <> "/retract",
               op_key(95), %{}, headers)

    assert {200, %{"message" => %{"revision" => 2}}, _} =
             write_request(ctx, server, "a1", "PUT", "/v2/agent/messages/" <> fresh,
               op_key(96), %{"message" => %{"title" => "Revised", "created_at" => 2}}, [{"if-match", "1"} | headers])

    assert {:ok, reader} =
             AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))

    assert :ok = Relay.setup_sender(relay, reader, "app:bulk")

    for {name, number, extra} <- [
          {"legacy", 91, %{}},
          {"overlap", 97, %{}},
          {"single-flag", 102, %{}},
          {"partial", 99, %{}},
          {"partial-typed", 101, %{"message_type" => "fyi", "answer_ui" => AttentionServer.Message.seen_descriptor()}},
          {"typed", 92, %{"message_type" => "fyi", "answer_ui" => AttentionServer.Message.seen_descriptor()}},
          {"request", 93, %{"answer_ui" => %{"schema" => "attention-client.actions/1",
             "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]}}}
        ] do
      message = Map.merge(%{"sender_id" => "app:bulk", "message_id" => name, "title" => name,
                            "created_at" => 1}, extra)
      command = %{"v" => 1, "type" => "forward", "op_id" => op_key(number), "message" => message,
                  "session_handle" => op_key(number)}
      assert {:ok, line} = Relay.request_line(relay, reader, JSON.encode!(command) <> "\n")
      assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
    end

    engine = :sys.get_state(relay).store.engine
    own = engine.shared_recipients[{id, first}].item_id
    foreign = engine.shared_recipients[{id, second}].item_id
    other = engine.shared_recipients[{fresh, first}].item_id
    retracted = engine.shared_recipients[{removed, first}].item_id
    assert {200, %{"items" => displayed}, _} = get_request(ctx, server, "a2", "/v2/inbox", headers)
    ordinary = Map.new(displayed, &{&1["message"]["message_id"], &1["item_id"]})
    legacy = Map.fetch!(ordinary, "legacy")
    typed = Map.fetch!(ordinary, "typed")
    request = Map.fetch!(ordinary, "request")
    overlap = Map.fetch!(ordinary, "overlap")
    single_flag = Map.fetch!(ordinary, "single-flag")
    partial = Map.fetch!(ordinary, "partial")
    partial_typed = Map.fetch!(ordinary, "partial-typed")
    assert Enum.uniq([own, foreign, other, retracted, legacy, typed, request, overlap]) ==
             [own, foreign, other, retracted, legacy, typed, request, overlap]
    snapshot = [seen_row(own, 1), seen_row(foreign, 1), seen_row(other, 1), seen_row(own, 1),
                seen_row(legacy, 1), seen_row(typed, 1), seen_row(request, 1), seen_row(retracted, 1)]

    assert {400, _} = bulk_seen(ctx, server, [seen_row(own, 1), seen_row(other, 0)], headers)
    tasks = for _ <- 1..2, do: Task.async(fn -> bulk_seen(ctx, server, snapshot, headers) end)

    [first_outcomes, second_outcomes] =
      Enum.map(tasks, fn task ->
        assert {200, %{"results" => results}} = Task.await(task)
        assert Enum.map(results, &Map.delete(&1, "outcome")) == snapshot
        Enum.map(results, & &1["outcome"])
      end)

    for {left, right, index} <-
          Enum.zip(first_outcomes, second_outcomes) |> Enum.with_index(fn {a, b}, i -> {a, b, i} end) do
      if index in [0, 4, 5] do
        assert Enum.sort([left, right]) == ~w(already_seen marked)
      else
        assert left == right
        assert left == Enum.at(~w(marked ineligible stale already_seen marked marked ineligible ineligible), index)
      end
    end
    assert {200, %{"item" => %{"seen" => true, "terminal" => nil}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> legacy, [])
    assert {200, %{"item" => %{"seen" => false, "terminal" => %{"answer" => %{"kind" => "seen"}}}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> typed, [])

    initial = bulk_seen_effects(relay, first)
    assert {200, %{"results" => [%{"outcome" => "marked"}]}} =
             bulk_seen(ctx, server, [seen_row(overlap, 1)], [])
    flagged = bulk_seen_effects(relay, first)
    assert_bulk_seen_delta(relay, first, {first, "app:bulk", "overlap"}, initial, flagged, 1)
    assert {200, %{"item" => %{"seen" => true}}, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> overlap <> "/seen",
               op_key(98), %{}, [])
    after_single = bulk_seen_effects(relay, first)
    # The unchanged single route retains its own operation receipt even if
    # the bulk call already wrote the marker. It emits no second item change.
    assert_bulk_seen_delta(relay, first, {first, "app:bulk", "overlap"}, flagged, after_single, 0,
      item_changes: 0)
    assert {200, %{"results" => [%{"outcome" => "already_seen"}]}} =
             bulk_seen(ctx, server, [seen_row(overlap, 1)], [])
    assert bulk_seen_effects(relay, first) == after_single

    initial = bulk_seen_effects(relay, first)
    assert {200, %{"item" => %{"seen" => true}}, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> single_flag <> "/seen",
               op_key(103), %{}, [])
    before = bulk_seen_effects(relay, first)
    assert_bulk_seen_delta(relay, first, {first, "app:bulk", "single-flag"}, initial, before, 1)
    assert {200, %{"results" => [%{"outcome" => "already_seen"}]}} =
             bulk_seen(ctx, server, [seen_row(single_flag, 1)], [])
    assert bulk_seen_effects(relay, first) == before

    before = bulk_seen_effects(relay, first)
    tasks = for _ <- 1..2, do: Task.async(fn -> bulk_seen(ctx, server, snapshot, headers) end)
    for task <- tasks do
      assert {200, %{"results" => replayed}} = Task.await(task)
      assert Enum.map(replayed, & &1["outcome"]) ==
               ~w(already_seen ineligible stale already_seen already_seen already_seen ineligible ineligible)
    end
    assert bulk_seen_effects(relay, first) == before

    message = :sys.get_state(relay).store.engine.messages[{first, "app:bulk", "legacy"}].message
    revise = %{"v" => 1, "type" => "conversation_revise", "op_id" => op_key(100),
               "sender_id" => "app:bulk", "message_id" => "legacy", "base_revision" => 1,
               "message" => Map.put(message, "title", "Substantively revised")}
    assert {:ok, line} = Relay.request_line(relay, reader, JSON.encode!(revise) <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
    assert {200, %{"results" => [%{"outcome" => "stale"}]}} =
             bulk_seen(ctx, server, [seen_row(legacy, 1)], [])
    assert {200, %{"item" => %{"request_revision" => 2, "seen" => false}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> legacy, [])

    digest = :crypto.hash(:sha256, :erlang.term_to_binary({fresh, first, 2}))
    event_id = "seen_" <> Base.url_encode64(digest, padding: false)
    blocked_key =
      {:row, :shared_seen, event_id}
      |> AttentionServer.Store.RecordCodec.encode_key()
      |> Base.encode16()

    :sys.replace_state(relay, fn state ->
      assert :ok = Exqlite.Sqlite3.execute(state.store.db, """
      CREATE TRIGGER refuse_bulk_seen BEFORE INSERT ON relay_records
      WHEN NEW.key = X'#{blocked_key}'
      BEGIN SELECT RAISE(ABORT, 'fixture refused record'); END;
      """)
      state
    end)

    retry = [seen_row(partial, 1), seen_row(partial_typed, 1), seen_row(other, 2)]
    # Drop the response before decoding it. Only the committed projection is
    # visible to this client when it sends the original snapshot again.
    assert %{status: 200} = discard_bulk_seen_response(ctx, server, retry, headers)
    assert {200, %{"item" => %{"seen" => true}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> partial, [])
    before_retry = bulk_seen_effects(relay, first)
    assert {200, %{"results" => [%{"outcome" => "already_seen"}, %{"outcome" => "already_seen"},
                                %{"outcome" => "retryable"}]}} =
             bulk_seen(ctx, server, retry, headers)
    assert bulk_seen_effects(relay, first) == before_retry

    :sys.replace_state(relay, fn state ->
      assert :ok = Exqlite.Sqlite3.execute(state.store.db, "DROP TRIGGER refuse_bulk_seen")
      state
    end)

    assert {200, %{"results" => [%{"outcome" => "already_seen"}, %{"outcome" => "already_seen"},
                                %{"outcome" => "marked"}]}} =
             bulk_seen(ctx, server, retry, headers)

    assert {200, %{"item" => %{"seen" => false}}, _} =
             get_request(ctx, server, "b1", "/v2/items/" <> foreign, headers)

    assert Enum.count(:sys.get_state(relay).store.engine.shared_seen) == 2

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a1", "/v2/agent/changes?after=#{feed_before}",
               [{"harklight-continuation", continuation} | headers])

    assert Enum.sort(for %{"kind" => "seen", "data" => data} <- changes, do: data["request_revision"]) ==
             [1, 2]

    # At API version 2026-12-12 the same changes are kind `acknowledged`, and
    # the bytes differ from the baseline's only in the Acknowledged names.
    split = [{"harklight-api-version", "2026-12-12"}]
    feed_headers = [{"harklight-continuation", continuation} | headers]
    path = "/v2/agent/changes?after=#{feed_before}"
    baseline = raw_request(ctx, server, "a1", "GET", path, feed_headers, nil)
    renamed = raw_request(ctx, server, "a1", "GET", path, split ++ feed_headers, nil)
    assert {:ok, %{"changes" => split_changes} = split_body} = JSON.decode_line(renamed.body <> "\n")
    assert Enum.count(split_changes, &(&1["kind"] == "acknowledged")) == 2
    refute Enum.any?(split_changes, &(&1["kind"] == "seen"))

    assert baseline.body == JSON.encode!(%{split_body | "changes" => unsplit(split_changes)})

    # A shared item's checkmark is `acknowledged` at 2026-12-12 and `seen`
    # before it; shared items are outside the viewed Seen in every version.
    assert {200, %{"item" => %{"acknowledged" => true} = item}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> other, split ++ headers)
    refute Map.has_key?(item, "seen")
    assert {200, %{"item" => %{"seen" => true} = old_item}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> other, headers)
    refute Map.has_key?(old_item, "acknowledged")

    assert %{status: 200} = repeated =
             raw_request(ctx, server, "a2", "POST", "/v2/items/acknowledge",
               [{"content-type", "application/json"} | split ++ headers],
               JSON.encode!(%{"items" => [seen_row(other, 2)]}))
    assert {:ok, %{"results" => [%{"outcome" => "already_acknowledged"}]}} =
             JSON.decode_line(repeated.body <> "\n")
  end

  # Renames 2026-12-12's Acknowledged names back to the earlier `seen`.
  defp unsplit(list) when is_list(list), do: Enum.map(list, &unsplit/1)

  defp unsplit(map) when is_map(map),
    do:
      Map.new(map, fn
        {"acknowledged", value} -> {"seen", value}
        {"kind", "acknowledged"} -> {"kind", "seen"}
        {key, value} -> {key, unsplit(value)}
      end)

  defp unsplit(value), do: value

  defp bulk_seen_effects(relay, person) do
    store = :sys.get_state(relay).store
    {:ok, head} = AttentionServer.ChangeLog.head(store, person)
    engine = store.engine
    {head, engine.opened_revisions, engine.shared_seen, engine.receipts, engine.messages}
  end

  defp assert_bulk_seen_delta(relay, person, key, before, after_write, opened_delta, opts \\ []) do
    {head, opened, _, receipts, _} = before
    {_, next_opened, _, next_receipts, _} = after_write
    assert MapSet.size(next_opened) - MapSet.size(opened) == opened_delta
    assert map_size(next_receipts) - map_size(receipts) == Keyword.get(opts, :receipts, 1)
    store = :sys.get_state(relay).store
    {:ok, changes, _, _} = AttentionServer.ChangeLog.read(store, person, head, 100)
    resource = AttentionServer.ChangeLog.item_resource(key)
    assert Enum.count(changes, &(&1.kind == :item and &1.resource_id == resource)) ==
             Keyword.get(opts, :item_changes, 1)
  end

  defp seen_row(item, revision), do: %{"item_id" => item, "request_revision" => revision}

  defp bulk_seen(ctx, server, items, headers) do
    response = discard_bulk_seen_response(ctx, server, items, headers)
    assert {:ok, body} = JSON.decode_line(response.body <> "\n")
    {response.status, body}
  end

  defp discard_bulk_seen_response(ctx, server, items, headers) do
    raw_request(ctx, server, "a2", "POST", "/v2/items/seen",
      [{"content-type", "application/json"} | headers], JSON.encode!(%{"items" => items}))
  end

  test "Progress never enters bulk Seen; explicit Seen and revisions retain their lifecycle", ctx do
    server = start_supervised!({Server, ctx.server_opts})
    relay = Server.relay(server)
    {_, person, _} = people(ctx, relay)
    {:ok, reader} =
      AttentionServer.DeviceIdentity.from_certificate(TLSFixtures.certificate_der!(ctx.certs, "a2"))
    assert :ok = Relay.setup_sender(relay, reader, "app:progress")

    for {id, percent, op} <- [{"running", 40, 110}, {"finished", 100, 111}, {"single-first", 100, 114}] do
      progress = %{"percent" => percent, "segments" => []}
      message = %{
        "sender_id" => "app:progress", "message_id" => id, "title" => id, "created_at" => 1,
        "message_type" => if(id == "finished", do: "progress", else: "fyi"),
        "answer_ui" => AttentionServer.Message.seen_descriptor(),
        "progress" => progress
      }
      command = %{"type" => "forward", "op_id" => op_key(op), "message" => message,
                  "session_handle" => op_key(op)}
      ordinary_progress_command(relay, reader, command)
    end

    assert {200, %{"items" => items}, _} = get_request(ctx, server, "a2", "/v2/inbox", [])
    ids = Map.new(items, &{&1["message"]["message_id"], &1["item_id"]})
    running = Map.fetch!(ids, "running")
    finished = Map.fetch!(ids, "finished")
    single_first = Map.fetch!(ids, "single-first")
    assert {200, %{"item" => %{"message" => %{"message_type" => "fyi"}}}, legacy_headers} =
             get_request(ctx, server, "a2", "/v2/items/" <> running, [])
    native_headers = [{"harklight-features", "progress_kind"}]
    assert {200, %{"item" => %{"message" => %{"message_type" => "progress"}}}, progress_headers} =
             get_request(ctx, server, "a2", "/v2/items/" <> running, native_headers)
    refute List.keyfind(legacy_headers, "etag", 0) == List.keyfind(progress_headers, "etag", 0)
    assert {200, %{"features" => %{"progress_kind" => true}}, _} =
             get_request(ctx, server, "a2", "/v2/me", [])
    assert :sys.get_state(relay).store.engine.messages[{person, "app:progress", "running"}].message["message_type"] == "progress"
    answer = %{"request_revision" => 1, "choice" => "seen"}
    initial = bulk_seen_effects(relay, person)
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> single_first <> "/answer",
               op_key(115), answer, [])
    before = bulk_seen_effects(relay, person)
    assert_bulk_seen_delta(relay, person, {person, "app:progress", "single-first"}, initial, before, 0)
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(single_first, 1)], [])
    assert bulk_seen_effects(relay, person) == before

    initial = bulk_seen_effects(relay, person)
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(finished, 1)], [])
    assert bulk_seen_effects(relay, person) == initial
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> finished <> "/answer",
               op_key(191), answer, [])
    typed = bulk_seen_effects(relay, person)
    assert_bulk_seen_delta(relay, person, {person, "app:progress", "finished"}, initial, typed, 0)
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(running, 1)], [])
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> running <> "/seen",
               op_key(192), %{}, [])
    assert {200, %{"item" => %{"seen" => true, "terminal" => nil}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> running, [])
    assert {200, %{"item" => %{"seen" => false, "terminal" => %{"answer" => %{"kind" => "seen"}}}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> finished, [])
    before = bulk_seen_effects(relay, person)
    assert {409, %{"error" => "already_answered"}, _} =
             write_request(ctx, server, "a2", "POST", "/v2/items/" <> finished <> "/answer",
               op_key(116), answer, [])
    assert bulk_seen_effects(relay, person) == before
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(finished, 1)], [])
    assert bulk_seen_effects(relay, person) == before

    message = :sys.get_state(relay).store.engine.messages[{person, "app:progress", "running"}].message
    updated = Map.merge(message, %{"created_at" => 2, "progress" => %{"percent" => 100, "segments" => []}})
    command = %{"type" => "conversation_revise", "op_id" => op_key(112), "sender_id" => "app:progress",
                "message_id" => "running", "base_revision" => 1, "message" => updated}
    ordinary_progress_command(relay, reader, command)
    assert {200, %{"results" => [%{"outcome" => "ineligible"}, %{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(running, 1), seen_row(running, 2)], [])
    assert {200, %{"item" => %{"seen" => true, "terminal" => nil}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> running, [])

    substantive = Map.put(updated, "title", "New work")
    ordinary_progress_command(relay, reader,
      Map.merge(command, %{"op_id" => op_key(113), "base_revision" => 2, "message" => substantive}))
    assert {200, %{"results" => [%{"outcome" => "ineligible"}]}} =
             bulk_seen(ctx, server, [seen_row(running, 2)], [])
    assert {200, %{"item" => %{"request_revision" => 3, "seen" => false, "terminal" => nil}}, _} =
             get_request(ctx, server, "a2", "/v2/items/" <> running, [])
  end

  defp ordinary_progress_command(relay, reader, command) do
    body = command |> Map.put("v", 1) |> JSON.encode!()
    assert {:ok, line} = Relay.request_line(relay, reader, body <> "\n")
    assert {:ok, %{"type" => "ok"}} = JSON.decode_line(line)
  end

  test "Seen is per person and revision, with one attributed Agent event", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]

    assert {200, %{"rev" => before, "continuation" => continuation}, _} =
             get_request(ctx, server, "a1", "/v2/agent/delivery-baseline", headers)

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    engine = :sys.get_state(relay).store.engine
    first_path = "/v2/items/" <> engine.shared_recipients[{id, first}].item_id
    second_path = "/v2/items/" <> engine.shared_recipients[{id, second}].item_id

    assert {409, %{"error" => "stale_request"}, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/seen", @another_key,
               %{"request_revision" => 2}, headers)

    seen = %{"request_revision" => 1}
    assert {200, %{"item" => %{"seen" => true}}, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/seen", @another_key, seen, headers)

    retry_key = "10000000-0000-4000-8000-000000000003"
    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/seen", retry_key, seen, headers)

    assert {200, %{"item" => %{"seen" => false, "shared" => %{"members" => members}}}, _} =
             get_request(ctx, server, "b1", second_path, headers)

    assert Enum.any?(members, &match?(%{"person" => %{"id" => ^first}, "seen_revision" => 1}, &1))
    assert {200, %{"message" => %{"seen" => true}}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a1", "/v2/agent/changes?after=#{before}",
               [{"harklight-continuation", continuation} | headers])

    assert [%{"data" => %{"request_revision" => 1, "speaker" => %{"id" => ^first}}}] =
             Enum.filter(changes, &(&1["kind"] == "seen"))
  end

  test "one first answer settles the request, survives replay and leaves Chat open", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]
    baseline_path = "/v2/agent/delivery-baseline"
    assert {200, %{"rev" => before, "continuation" => token}, _} =
             get_request(ctx, server, "a1", baseline_path, headers)

    assert {200, %{"message" => %{"item_id" => id}}, _} =
             send_request(ctx, server, @key, body([first, second]), true)

    {first_path, second_path} = recipient_paths(relay, id, first, second)
    body = %{"request_revision" => 1, "comment" => "Thursday"}

    replies =
      [{first, "a2", first_path}, {second, "b1", second_path}]
      |> Task.async_stream(fn {person, device, path} ->
        {person, device, path,
         write_request(ctx, server, device, "POST", path <> "/answer", @another_key, body, headers)}
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert {answerer, device, path, {200, saved, _}} = Enum.find(replies, &(elem(elem(&1, 3), 0) == 200))
    assert %{"item" => %{"terminal" => %{"answer_id" => answer_id, "by_this_person" => true},
                         "shared" => %{"chat_writable" => true}}} = saved
    assert {_, other_device, other_path,
            {409, %{"error" => "already_answered",
                    "terminal" => %{"answer_id" => ^answer_id, "by_this_person" => false,
                                    "speaker" => %{"id" => ^answerer}}}, _}} =
             Enum.find(replies, &(elem(elem(&1, 3), 0) == 409))

    assert {200, ^saved, response_headers} =
             write_request(ctx, server, device, "POST", path <> "/answer", @another_key, body, headers)
    assert {"idempotent-replayed", "true"} in response_headers

    chat_key = op_key(3)
    assert {200, %{"entry" => %{"shared_entry_id" => after_answer}}, _} =
             write_request(ctx, server, other_device, "POST", other_path <> "/replies",
               chat_key, %{"text" => "Can we confirm?"}, headers)

    assert {200, %{"changes" => changes}, _} =
             get_request(ctx, server, "a1", "/v2/agent/changes?after=#{before}",
               [{"harklight-continuation", token} | headers])
    assert [%{"data" => %{"answer_id" => ^answer_id, "request_revision" => 1,
                         "terminal" => %{"speaker" => %{"id" => ^answerer}}}}] =
             Enum.filter(changes, &(&1["kind"] == "answer"))
    assert Enum.any?(changes, &match?(%{"kind" => "entry", "data" => %{"entry_id" => ^after_answer}}, &1))

    assert {200, %{"next_page" => page}, _} = get_request(ctx, server, "a1", baseline_path, headers)
    assert {200, %{"changes" => [%{"kind" => "answer", "data" => %{"answer_id" => ^answer_id}},
                                %{"kind" => "entry", "data" => %{"entry_id" => ^after_answer}}]}, _} =
             get_request(ctx, server, "a1", baseline_path <> "?page=" <> page, headers)

    receipt = "/v2/agent/messages/" <> id <> "/answers/" <> answer_id <> "/receipt"
    handoff = %{"outcome" => "handed"}
    assert {200, %{"status" => "recorded", "stage_outcome" => "handed"} = acknowledged, _} =
             write_request(ctx, server, "a1", "POST", receipt, op_key(4), handoff, headers)
    assert {200, ^acknowledged, replay_headers} =
             write_request(ctx, server, "a1", "POST", receipt, op_key(4), handoff, headers)
    assert {"idempotent-replayed", "true"} in replay_headers
  end

  test "named and everyone policies preserve decision authority and personal answers", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]

    named = Map.put(body([first, second]), "answer_policy", %{"kind" => "named", "people" => [first]})
    assert {200, %{"message" => %{"item_id" => named_id}}, _} =
             send_request(ctx, server, @key, named, true)
    {named_first, named_second} = recipient_paths(relay, named_id, first, second)

    answer = %{"request_revision" => 1, "comment" => "Accepted"}
    assert {403, %{"error" => "forbidden"}, _} =
             write_request(ctx, server, "b1", "POST", named_second <> "/answer", @another_key, answer, headers)
    assert {200, %{"item" => %{"terminal" => %{"speaker" => %{"id" => ^first}}}}, _} =
             write_request(ctx, server, "a2", "POST", named_first <> "/answer", @another_key, answer, headers)

    everyone = Map.put(body([first, second]), "answer_policy", %{"kind" => "everyone"})
    assert {200, %{"message" => %{"item_id" => everyone_id}}, _} =
             send_request(ctx, server, op_key(3), everyone, true)
    {everyone_first, everyone_second} = recipient_paths(relay, everyone_id, first, second)

    assert {200, %{"item" => %{"terminal" => %{"by_this_person" => true}}}, _} =
             write_request(ctx, server, "a2", "POST", everyone_first <> "/answer", op_key(4), answer, headers)
    assert {200, %{"item" => %{"terminal" => nil,
                              "shared" => %{"can_answer" => true, "answers" => [%{"person_id" => ^first}]}}}, _} =
             get_request(ctx, server, "b1", everyone_second, headers)

    clear_path = "/v2/agent/messages/" <> everyone_id <> "/lifecycle"
    assert {200, %{"message" => %{"terminal" => %{"state" => "cleared"}}}, _} =
             write_request(ctx, server, "a1", "POST", clear_path, op_key(5), %{"action" => "cleared"}, headers)
    assert {200, %{"item" => %{"terminal" => %{"state" => "answered"}}}, _} =
             get_request(ctx, server, "a2", everyone_first, headers)
    assert {200, %{"item" => %{"terminal" => %{"state" => "cleared", "by_this_person" => false},
                              "shared" => %{"chat_writable" => true}}}, _} =
             get_request(ctx, server, "b1", everyone_second, headers)
  end

  test "shared answers say whether each person selected or wrote, as the Agent reads them", ctx do
    server = start_supervised!({Server, [shared_messages: true] ++ ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])
    headers = [{"harklight-features", "shared_messages"}]

    ask =
      body([first, second])
      |> Map.put("answer_policy", %{"kind" => "everyone"})
      |> update_in(["message"], fn message ->
        Map.merge(message, %{
          "message_type" => "request",
          "answer_ui" => %{
            "schema" => "attention-client.actions/1",
            "actions" => [%{"id" => "ok", "label" => "OK", "kind" => "value", "value" => "ok"}]
          }
        })
      end)

    assert {200, %{"message" => %{"item_id" => id}}, _} = send_request(ctx, server, @key, ask, true)
    {first_path, second_path} = recipient_paths(relay, id, first, second)

    assert {200, _, _} =
             write_request(ctx, server, "a2", "POST", first_path <> "/answer", op_key(2),
               %{"request_revision" => 1, "choice" => "ok"}, headers)

    assert {200, _, _} =
             write_request(ctx, server, "b1", "POST", second_path <> "/answer", op_key(3),
               %{"request_revision" => 1, "comment" => "ok"}, headers)

    assert {200, %{"message" => %{"shared" => %{"answers" => answers}}}, _} =
             get_request(ctx, server, "a1", "/v2/agent/messages/" <> id, headers)

    inputs = Map.new(answers, &{&1["person_id"], get_in(&1, ["terminal", "answer_input"])})
    assert inputs == %{first => "selection", second => "written"}
  end

  test "the default-off setting refuses the path while preserving legacy sends", ctx do
    server = start_supervised!({Server, ctx.server_opts})
    relay = Server.relay(server)
    {sender, first, second} = people(ctx, relay)
    assert :ok = Relay.replace_hosted_organization(relay, "org", [sender, first, second])

    body = body([first, second])
    assert {400, %{"error" => "unsupported"}, _} = send_request(ctx, server, @key, body, true)
    assert {200, %{"message" => message}, _} =
             send_request(ctx, server, @key, Map.delete(body, "recipients"), false)
    refute Map.has_key?(message, "shared")
  end

  defp set_profile(relay, person, name, handle) do
    engine = :sys.get_state(relay).store.engine
    key = AttentionServer.Engine.hosted_owner_key(engine, person)
    {:ok, revision} = AttentionServer.Engine.owner_revision(engine, person, key)
    principal = %{kind: :browser, person: person, key: key,
                  owner_revision: revision, session_id: "fixture-browser"}
    body = %{"display_name" => name, "handle" => handle}

    GenServer.call(relay, {:client_api, AttentionServer.ClientAPI.PeopleProfiles, {principal, body}})
  end

  defp recipient_paths(relay, id, first, second) do
    rows = :sys.get_state(relay).store.engine.shared_recipients
    {"/v2/items/" <> rows[{id, first}].item_id, "/v2/items/" <> rows[{id, second}].item_id}
  end

  defp op_key(number) do
    "10000000-0000-4000-8000-" <> String.pad_leading(to_string(number), 12, "0")
  end

  defp people(ctx, relay) do
    assert {:ok, sender} = Relay.hosted_account_create(relay, "account-sender")
    assert {:ok, first} = Relay.hosted_account_create(relay, "account-first")
    assert {:ok, second} = Relay.hosted_account_create(relay, "account-second")
    for {person, name} <- [{sender, "a1"}, {first, "a2"}, {second, "b1"}] do
      assert {:ok, key} =
               Relay.setup_device_certificate(relay, person, TLSFixtures.certificate_der!(ctx.certs, name))

      if person == sender, do: assert(:ok = Relay.setup_sender(relay, key, "app:test"))
    end

    {sender, first, second}
  end

  defp body(recipients) do
    %{
      "sender" => "app:test",
      "message" => %{"title" => "Launch", "created_at" => 1},
      "recipients" => %{"kind" => "people", "people" => recipients}
    }
  end

  defp raw_request(ctx, server, device, method, path, headers, body) do
    conn = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, device)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    response
  end

  defp get_request(ctx, server, device, path, headers) do
    conn = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, device)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    assert {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {response.status, decoded, response.headers}
  end

  defp send_request(ctx, server, key, body, shared?) do
    headers = if shared?, do: [{"harklight-features", "shared_messages"}], else: []
    write_request(ctx, server, "a1", "POST", "/v2/agent/messages", key, body, headers)
  end

  defp write_request(ctx, server, device, method, path, key, body, headers) do
    headers = [{"content-type", "application/json"}, {"idempotency-key", key} | headers]
    conn = ClientAPIFeedClient.connect(Server.port(server), ctx.certs, device)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, JSON.encode!(body))
    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)
    assert {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {response.status, decoded, response.headers}
  end
end
