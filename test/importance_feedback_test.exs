defmodule AttentionServer.ImportanceFeedbackTest do
  # Not pressing, Buried and the trace, end to end through a running hosted
  # Server: Hosted's listener sets the switch, browsers tap and read, and an
  # agent's connection sends. A synthetic ranker supplies the scores.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AttentionServer.{
    BrowserAuth,
    ClientAPIFeedClient,
    ConversationFiles,
    JSON,
    Relay,
    Server,
    TLSFixtures
  }

  alias AttentionServer.Store.RecordTable

  @origin "https://app.example.test"
  @list %{"via" => "list", "order" => "priority", "position" => 1, "waiting_above" => 0}

  setup_all do
    certs = TLSFixtures.create!()
    on_exit(fn -> File.rm_rf!(certs) end)
    %{certs: certs}
  end

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "importance-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    key = Path.join(dir, "synthetic-ranking-key")
    File.write!(key, "synthetic\n")
    previous = System.get_env("ATTENTION_SERVER_JEV_KEY_PATH")
    System.put_env("ATTENTION_SERVER_JEV_KEY_PATH", key)

    on_exit(fn ->
      if previous,
        do: System.put_env("ATTENTION_SERVER_JEV_KEY_PATH", previous),
        else: System.delete_env("ATTENTION_SERVER_JEV_KEY_PATH")

      File.rm_rf!(dir)
    end)

    {:ok, scores} = Agent.start_link(fn -> %{} end)
    c = start_server(Map.merge(ctx, %{dir: dir, scores: scores}))
    admin = account(c, "synthetic-admin")
    other = account(c, "synthetic-other")
    Map.merge(c, %{admin: admin, other: other})
  end

  test "a tap moves one message for every client of that person, and Undo returns it", c do
    items =
      send_ranked(c, c.admin, [
        {"first", 0.95},
        {"second", 0.75},
        {"third", 0.6},
        {"fourth", 0.5},
        {"fifth", 0.2}
      ])

    {first, fourth, fifth} = {items["first"], items["fourth"], items["fifth"]}
    assert {200, %{"person_id" => person, "enabled" => true}} = switch(c, c.admin, true)
    assert person == c.admin.person
    assert {200, %{"features" => %{"importance_feedback" => true}}} = get(c, c.admin, "/v2/me")
    original = order(c, c.admin)
    assert original == ~w(first second third fourth fifth)
    timing = return_timing(c, c.admin, "first")
    assert timing["level_name"] == "Urgent"

    # Not pressing: served and timed as an ordinary message, with the write's own answer.
    assert {200, %{"item" => item, "rev" => rev}} = mark(c, c.admin, first, "not_pressing")
    assert %{"importance_mark" => "not_pressing", "rank" => %{"score" => 0.45}} = item
    assert is_integer(rev)
    assert order(c, c.admin) == ~w(second third fourth first fifth)
    assert return_timing(c, c.admin, "first")["level_name"] == "Normal"

    # The person's other client, on the API version before this, reads the same
    # item and order.
    old = %{
      c.admin
      | cookie: browser_cookie(c, c.admin.person),
        headers: [{"harklight-api-version", "2026-12-09"}]
    }

    assert {200, %{"item" => %{"rank" => rank}}} = get(c, old, "/v2/items/#{first}")
    assert rank == item["rank"]
    assert order(c, old) == ~w(second third fourth first fifth)

    # A repeat converges and records nothing more.
    assert {200, %{"item" => ^item}} = mark(c, c.admin, first, "not_pressing")

    # Ranking again keeps the mark.
    Agent.update(c.scores, &Map.put(&1, "first", 0.97))
    send_ranked(c, c.admin, [{"sixth", 0.1}])
    assert order(c, c.admin) == ~w(second third fourth first fifth sixth)
    assert return_timing(c, c.admin, "first")["level_name"] == "Normal"

    # Buried: served as a High message; its return timing is unchanged.
    before = return_timing(c, c.admin, "fifth")

    assert {200, %{"item" => %{"importance_mark" => "buried", "rank" => %{"score" => 0.8}}}} =
             mark(c, c.admin, fifth, "buried")

    assert order(c, c.admin) == ~w(fifth second third fourth first sixth)
    assert return_timing(c, c.admin, "fifth") == before

    # Undo puts each where the ranker has it.
    assert {200, %{"item" => undone}} = mark(c, c.admin, fifth, "none")
    refute Map.has_key?(undone, "importance_mark")
    assert {200, _} = mark(c, c.admin, first, "none")
    assert order(c, c.admin) == ~w(first second third fourth fifth sixth)
    assert return_timing(c, c.admin, "first") == timing
    state = :sys.get_state(c.relay)

    assert Process.read_timer(state.bounce_deadline_timer) <=
             timing["due_at_ms"] - state.clock.() + 1_000

    assert [
             %{"event" => "not_pressing", "score" => 0.95, "rank_place" => 1, "context" => @list} =
               row,
             %{"event" => "buried", "score" => 0.2, "rank_place" => 5},
             %{"event" => "undo", "undone" => "buried", "score" => 0.2, "rank_place" => 1},
             %{"event" => "undo", "undone" => "not_pressing", "score" => 0.97, "rank_place" => 4}
           ] = trace(c, c.admin)

    assert %{"sender_id" => _, "message_id" => _, "request_revision" => 1, "at_ms" => _} = row

    # Writes the contract refuses.
    assert {409, %{"error" => "stale_request"}} = mark(c, c.admin, fourth, "buried", 2)
    assert {404, %{"error" => "not_found"}} = mark(c, c.admin, "i999", "buried")

    assert {400, %{"error" => "invalid_field", "field" => "mark"}} =
             mark(c, c.admin, fourth, "high")

    for context <- [
          %{},
          %{"via" => "list", "note" => "text"},
          %{"via" => "agent", "position" => 1}
        ] do
      assert {400, %{"error" => "invalid_field", "field" => "context"}} =
               post(c, c.admin, "/v2/items/#{fourth}/opened", %{
                 "request_revision" => 1,
                 "context" => context
               })
    end

    assert length(trace(c, c.admin)) == 4
  end

  test "a mark holds through a revision and a restart, and ends when the message closes", c do
    %{"first" => first} = send_ranked(c, c.admin, [{"first", 0.95}, {"second", 0.6}])
    switch(c, c.admin, true)
    assert {200, _} = mark(c, c.admin, first, "not_pressing")

    assert {200, _} =
             agent(
               c,
               c.admin,
               "PUT",
               "/v2/agent/messages/#{first}",
               %{
                 "message" => "first" |> message(2) |> Map.put("body", "Revised words")
               },
               [{"if-match", "\"1\""}]
             )

    ranked(c, c.admin)
    assert order(c, c.admin) == ~w(second first)
    assert return_timing(c, c.admin, "first")["level_name"] == "Normal"

    Supervisor.stop(c.server)
    c = start_server(c)
    ranked(c, c.admin)

    assert {200, %{"item" => %{"importance_mark" => "not_pressing", "request_revision" => 2}}} =
             get(c, c.admin, "/v2/items/#{first}")

    assert order(c, c.admin) == ~w(second first)

    assert {200, %{"item" => item}} =
             post(c, c.admin, "/v2/items/#{first}/answer", %{
               "request_revision" => 2,
               "comment" => "Private reply"
             })

    refute Map.has_key?(item, "importance_mark")
    assert {409, %{"error" => "already_closed"}} = mark(c, c.admin, first, "buried", 2)

    assert [
             %{"event" => "not_pressing"},
             %{"event" => "answered", "answer_kind" => "reply", "request_revision" => 2}
           ] =
             trace(c, c.admin)
  end

  test "a person who is switched off gets unknown routes and leaves no trace", c do
    %{"plain" => item} = send_ranked(c, c.other, [{"plain", 0.9}])
    %{"own" => own} = send_ranked(c, c.admin, [{"own", 0.9}])
    switch(c, c.admin, true)

    assert {200, %{"features" => features}} = get(c, c.other, "/v2/me")
    refute Map.has_key?(features, "importance_feedback")
    unknown = post(c, c.other, "/v2/items/#{item}/no-such-route", %{})
    assert {404, %{"error" => "not_found"} = expected} = unknown

    for {route, body} <- [
          {"importance-mark", %{"mark" => "buried", "request_revision" => 1, "context" => @list}},
          {"importance-mark", %{"not" => "valid"}},
          {"opened", %{"request_revision" => 1, "context" => @list}}
        ] do
      assert {404, answer} = post(c, c.other, "/v2/items/#{item}/#{route}", body)
      assert Map.delete(answer, "request_id") == Map.delete(expected, "request_id")
    end

    assert {200, _} =
             post(c, c.other, "/v2/items/#{item}/answer", %{
               "request_revision" => 1,
               "comment" => "Private reply"
             })

    assert trace(c, c.other) == []

    # Someone else's item is unknown to a switched-on person, and stays theirs.
    assert {404, _} = mark(c, c.admin, "i999", "buried")
    assert {200, _} = opened(c, c.admin, own)
    assert [%{"event" => "opened"}] = trace(c, c.admin)
    assert trace(c, c.other) == []

    # Only Hosted's listener can set the switch, and only with its two states.
    assert {400, %{"error" => "invalid_state"}} =
             hosted(c, "POST", "/importance-feedback", %{
               "person_id" => c.admin.person,
               "enabled" => "yes"
             })

    assert {404, %{"error" => "unknown_person"}} =
             hosted(c, "POST", "/importance-feedback", %{
               "person_id" => "nobody",
               "enabled" => true
             })

    assert {404, _} =
             post(c, c.other, "/v2/importance-feedback", %{
               "person_id" => c.other.person,
               "enabled" => true
             })
  end

  test "two switched-on people each keep only their own rows, with no message text", c do
    secret = "Confidential heading"
    %{"mine" => mine} = send_ranked(c, c.admin, [{"mine", 0.9}], secret)
    %{"theirs" => theirs} = send_ranked(c, c.other, [{"theirs", 0.8}, {"waiting", 0.3}], secret)
    for person <- [c.admin, c.other], do: assert({200, _} = switch(c, person, true))

    assert {200, %{"rev" => _}} = opened(c, c.admin, mine)
    assert {200, _} = opened(c, c.admin, mine)
    assert {200, _} = opened(c, c.other, theirs)
    assert {200, _} = mark(c, c.other, theirs, "not_pressing")

    for {who, item} <- [{c.admin, mine}, {c.other, theirs}] do
      assert {200, _} =
               post(c, who, "/v2/items/#{item}/answer", %{
                 "request_revision" => 1,
                 "comment" => "Confidential answer"
               })
    end

    assert Enum.map(trace(c, c.admin), & &1["event"]) == ~w(opened opened answered)
    assert Enum.map(trace(c, c.other), & &1["event"]) == ~w(opened not_pressing answered)
    assert [id] = c |> trace(c.admin) |> Enum.map(& &1["message_id"]) |> Enum.uniq()
    refute Enum.any?(trace(c, c.other), &(&1["message_id"] == id))

    text = read_command(c, ["--person", c.admin.person])
    assert [heading | rows] = String.split(text, "\n", trim: true)
    assert heading == "Importance trace for person #{c.admin.person}"
    assert length(rows) == 3
    refute text =~ "Confidential"
    refute text =~ c.other.person

    for arguments <- [[], ["--person", c.admin.person, "--person", c.other.person]] do
      assert_raise RuntimeError, fn -> read_command(c, arguments) end
    end

    # Deleting the account deletes its rows and nobody else's.
    assert {200, %{"status" => "deleted"}} =
             hosted(c, "DELETE", "/persons/#{c.admin.person}", nil)

    assert_raise AttentionServer.CLI.CommandFailure, ~r/unknown_person/, fn ->
      read_command(c, ["--person", c.admin.person])
    end

    assert {:ok, [[0]]} =
             RecordTable.select(
               :sys.get_state(c.relay).store.db,
               "SELECT COUNT(*) FROM harklight_importance_trace WHERE person_id = ?",
               [c.admin.person]
             )

    assert length(trace(c, c.other)) == 3
    db = :sys.get_state(c.relay).store.db

    assert {:ok, [[person]]} =
             RecordTable.select(db, "SELECT person_id FROM harklight_importance_people")

    assert person == c.other.person
  end

  test "switching off stops marks and recording; switching on again applies them", c do
    %{"first" => first} = send_ranked(c, c.admin, [{"first", 0.95}, {"second", 0.6}])
    switch(c, c.admin, true)
    timing = return_timing(c, c.admin, "first")
    assert {200, _} = mark(c, c.admin, first, "not_pressing")
    assert order(c, c.admin) == ~w(second first)

    assert {200, %{"enabled" => false}} = switch(c, c.admin, false)
    assert order(c, c.admin) == ~w(first second)
    assert return_timing(c, c.admin, "first") == timing
    assert {200, %{"item" => item}} = get(c, c.admin, "/v2/items/#{first}")
    refute Map.has_key?(item, "importance_mark")
    assert {404, _} = opened(c, c.admin, first)
    assert length(trace(c, c.admin)) == 1

    # The switch outlives a restart.
    Supervisor.stop(c.server)
    c = start_server(c)
    ranked(c, c.admin)
    assert {404, _} = opened(c, c.admin, first)
    assert {200, %{"enabled" => true}} = switch(c, c.admin, true)
    assert order(c, c.admin) == ~w(second first)

    assert {200, %{"item" => %{"importance_mark" => "not_pressing"}}} =
             get(c, c.admin, "/v2/items/#{first}")
  end

  test "nothing an agent reads changes with a mark or the trace", c do
    %{"first" => first, "third" => third} =
      send_ranked(c, c.admin, [{"first", 0.95}, {"second", 0.6}, {"third", 0.2}])

    switch(c, c.admin, true)

    surfaces = fn ->
      for path <- [
            "/v2/me",
            "/v2/agent/messages",
            "/v2/agent/messages/#{first}",
            "/v2/agent/messages/#{first}/entries"
          ] do
        {200, body} = agent(c, c.admin, "GET", path, nil)
        body
      end
    end

    before = surfaces.()
    log = agent_log(c)

    for mark <- ~w(not_pressing none buried none not_pressing) do
      assert {200, _} = mark(c, c.admin, first, mark)
    end

    assert {200, _} = opened(c, c.admin, first)
    switch(c, c.admin, false)
    switch(c, c.admin, true)
    assert surfaces.() == before
    assert agent_log(c) == log

    # Even through the person's own API, an agent's connection sees no mark and
    # no routes.
    for path <- ["/v2/items/#{first}", "/v2/inbox", "/v2/changes?after=0"] do
      marked = fn {200, body} -> JSON.encode!(body) =~ "importance_mark" end
      assert marked.(get(c, c.admin, path))
      refute marked.(agent(c, c.admin, "GET", path, nil))
    end

    # There it reads the ranker's own scores and order, as if nothing were
    # marked, while the person's browser reads the marked ones.
    assert {200, _} = mark(c, c.admin, third, "buried")
    browser = &get(c, c.admin, &1)
    connection = &agent(c, c.admin, "GET", &1, nil)
    marked = [{"third", 0.8}, {"second", 0.6}, {"first", 0.45}]
    ranker = [{"first", 0.95}, {"second", 0.6}, {"third", 0.2}]

    for {read, expected} <- [{browser, marked}, {connection, ranker}] do
      assert served(read) == expected
      assert {200, %{"changes" => changes}} = read.("/v2/changes?after=0")
      assert ranked_items(for %{"kind" => "item", "data" => item} <- changes, do: item) == expected
      assert {200, %{"item" => item}} = read.("/v2/items/#{first}")
      assert {"first", item["rank"]["score"]} in expected
    end

    assert {404, _} =
             agent(c, c.admin, "POST", "/v2/items/#{first}/opened", %{
               "request_revision" => 1,
               "context" => @list
             })
  end

  test "acknowledgements and shared answers are recorded; only open ordinary requests take a mark",
       c do
    for person <- [c.admin, c.other], do: assert({200, _} = switch(c, person, true))

    send = fn who, message, rest ->
      body =
        Map.merge(%{"sender" => "app:test", "message" => Map.put(message, "created_at", 1)}, rest)

      {200, %{"message" => %{"item_id" => item}}} =
        agent(c, who, "POST", "/v2/agent/messages", body)

      item
    end

    Agent.update(c.scores, &Map.merge(&1, %{"Note" => 0.5}))
    note = send.(c.admin, %{"title" => "Note"}, %{})

    progress =
      send.(
        c.admin,
        %{
          "title" => "Work",
          "message_type" => "progress",
          "progress" => %{"percent" => 5},
          "answer_ui" => AttentionServer.Message.seen_descriptor()
        },
        %{}
      )

    assert {400, %{"error" => "unsupported"}} = mark(c, c.admin, progress, "buried")
    assert {200, _} = opened(c, c.admin, progress)
    assert {200, _} = post(c, c.admin, "/v2/items/#{note}/acknowledge", %{})

    assert {204, _} =
             hosted(c, "PUT", "/organizations/team/members", %{
               "person_ids" => [c.admin.person, c.other.person]
             })

    sharing = %{c.admin | headers: [{"harklight-features", "shared_messages"}]}

    recipients = %{
      "recipients" => %{"kind" => "people", "people" => [c.admin.person]},
      "answer_policy" => %{"kind" => "everyone"}
    }

    {200, _} =
      agent(
        c,
        c.other,
        "POST",
        "/v2/agent/messages",
        Map.merge(recipients, %{"sender" => "app:test", "message" => message("Together", 1)}),
        sharing.headers
      )

    {200, %{"items" => items}} = get(c, sharing, "/v2/inbox")
    %{"item_id" => shared} = Enum.find(items, &String.starts_with?(&1["item_id"], "shared_"))
    assert {400, %{"error" => "unsupported"}} = mark(c, sharing, shared, "buried")
    assert {200, _} = opened(c, sharing, shared)

    assert {200, _} =
             post(c, sharing, "/v2/items/#{shared}/answer", %{
               "request_revision" => 1,
               "choice" => "go"
             })

    assert [
             %{"event" => "opened", "score" => nil, "rank_place" => nil},
             %{"event" => "answered", "answer_kind" => "acknowledged"},
             %{"event" => "opened", "score" => nil},
             %{"event" => "answered", "answer_kind" => "choice", "rank_place" => nil}
           ] = trace(c, c.admin)

    assert trace(c, c.other) == []
  end

  ## The stack

  defp start_server(c) do
    {:ok, server} =
      Server.start_link(
        store_path: store(c),
        certfile: Path.join(c.certs, "server.pem"),
        keyfile: Path.join(c.certs, "server.key"),
        cacertfile: Path.join(c.certs, "ca.pem"),
        deployment_mode: :saas,
        public_base_url: @origin,
        port: 0,
        enrollment_enabled: false,
        sign_in_s1: true,
        shared_messages: true,
        progress_seen: true,
        hosted_port: 0,
        jev_endpoint: "https://provider.example.test",
        jev_model: "synthetic",
        dashboard: [port: 0, ip: {127, 0, 0, 1}, skill_path: Path.join(c.dir, "SKILL.md")],
        relay_name: :"importance_#{System.unique_integer([:positive])}"
      )

    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Supervisor.stop(server) end)
    relay = Server.relay(server)
    scores = c.scores

    # A message is scored by the number the test gave its title.
    :sys.replace_state(relay, fn state ->
      evaluate = fn request ->
        known = Agent.get(scores, & &1)
        messages = :sys.get_state(relay).store.engine.messages

        {:ok,
         for {{_person, sender, id}, record} <- messages,
             {sender, id} in request.candidates,
             into: %{} do
           {{sender, id}, Map.fetch!(known, record.message["title"])}
         end}
      end

      %{state | priority_evaluator: evaluate}
    end)

    Map.merge(c, %{server: server, relay: relay})
  end

  defp store(c), do: Path.join(c.dir, "state.sqlite3")

  defp account(c, ref) do
    {200, %{"person_id" => person}} = hosted(c, "POST", "/accounts", %{"account_ref" => ref})
    grant = ConversationFiles.new_upload_id()

    {200, _} =
      hosted(c, "POST", "/connector-grants", %{
        "account_ref" => ref,
        "grant_id" => grant,
        "label" => "Agent"
      })

    %{person: person, grant: grant, cookie: browser_cookie(c, person), headers: []}
  end

  defp switch(c, who, enabled),
    do:
      hosted(c, "POST", "/importance-feedback", %{"person_id" => who.person, "enabled" => enabled})

  # Sends each message and waits until the ranker has scored them all.
  defp send_ranked(c, who, messages, prefix \\ "") do
    items =
      for {name, score} <- messages, into: %{} do
        title = String.trim("#{prefix} #{name}")
        Agent.update(c.scores, &Map.put(&1, title, score))

        {200, %{"message" => %{"item_id" => item}}} =
          agent(c, who, "POST", "/v2/agent/messages", %{
            "sender" => "app:test",
            "session" => ConversationFiles.new_upload_id(),
            "message" => message(title, 1)
          })

        {name, item}
      end

    ranked(c, who)
    items
  end

  defp message(title, created_at) do
    actions = [%{"id" => "go", "label" => "Go", "kind" => "value", "value" => "go"}]

    %{
      "title" => title,
      "created_at" => created_at,
      "message_type" => "request",
      "answer_ui" => %{"schema" => "attention-client.actions/1", "actions" => actions}
    }
  end

  # Waits until every open message has the score the test gave it.
  defp ranked(c, who, attempts \\ 200) do
    state = :sys.get_state(c.relay)
    scores = Agent.get(c.scores, & &1)

    expected =
      for {{person, sender, id}, %{terminal: nil} = record} <- state.store.engine.messages,
          person == who.person,
          into: %{},
          do: {{sender, id}, scores[record.message["title"]]}

    view = state.priority_views[who.person]

    shown =
      for entry <- view[:engine_entries] || [],
          into: %{},
          do: {{entry["sender_id"], entry["message_id"]}, entry["score"]}

    cond do
      shown == expected -> :ok
      attempts == 0 -> flunk("not ranked: #{inspect(shown)}, expected #{inspect(expected)}")
      true -> Process.sleep(25) && ranked(c, who, attempts - 1)
    end
  end

  defp order(c, who) do
    {200, %{"items" => items}} = get(c, who, "/v2/inbox")
    items |> Enum.sort_by(& &1["rank"]["key"]) |> Enum.map(& &1["message"]["title"])
  end

  # The inbox read one item a page, so the paging is checked too.
  defp served(read, page \\ nil) do
    {200, body} = read.("/v2/inbox?limit=1" <> if(page, do: "&page=#{page}", else: ""))
    rest = if body["next_page"], do: served(read, body["next_page"]), else: []
    Enum.map(body["items"], &{&1["message"]["title"], &1["rank"]["score"]}) ++ rest
  end

  defp ranked_items(items) do
    items
    |> Enum.sort_by(& &1["rank"]["key"])
    |> Enum.map(&{&1["message"]["title"], &1["rank"]["score"]})
  end

  defp return_timing(c, who, title) do
    engine = :sys.get_state(c.relay).store.engine

    {key, _} =
      Enum.find(engine.messages, fn {{person, _, _}, record} ->
        person == who.person and record.message["title"] == title
      end)

    state = engine.bounce_revisions[key]
    state.revisions[state.current_substantive_revision].selection
  end

  defp agent_log(c) do
    db = :sys.get_state(c.relay).store.db

    {:ok, rows} =
      RecordTable.select(db, "SELECT resource_id, rev FROM agent_changes ORDER BY resource_id")

    {:ok, account} =
      RecordTable.select(
        db,
        "SELECT resource_id, rev FROM agent_account_changes ORDER BY resource_id"
      )

    {rows, account}
  end

  defp mark(c, who, item, mark, revision \\ 1) do
    body = %{"mark" => mark, "request_revision" => revision, "context" => @list}
    post(c, who, "/v2/items/#{item}/importance-mark", body)
  end

  defp opened(c, who, item),
    do:
      post(c, who, "/v2/items/#{item}/opened", %{
        "request_revision" => 1,
        "context" => %{"via" => "notification"}
      })

  # The rows as the operator command prints them while the Server runs.
  defp trace(c, who) do
    [_heading | rows] =
      c |> read_command(["--person", who.person]) |> String.split("\n", trim: true)

    for row <- rows do
      {:ok, row} = JSON.decode_line(row <> "\n")
      plain(row)
    end
  end

  defp read_command(c, arguments) do
    capture_io(fn ->
      AttentionServer.CLI.run(["operator", "importance-trace", "--store", store(c)] ++ arguments)
    end)
  end

  ## Requests

  defp browser_cookie(c, person) do
    transaction = BrowserAuth.new_secret()
    {:ok, grant} = Relay.hosted_browser_grant(c.relay, person, transaction, "email_code")
    {:ok, %{cookie: cookie}} = Relay.redeem_hosted_browser_grant(c.relay, grant, transaction)
    cookie
  end

  defp get(c, who, path), do: web(c, who, "GET", path, nil)

  defp post(c, who, path, body), do: web(c, who, "POST", path, body)

  defp web(c, who, method, path, body) do
    {:dashboard_https, dashboard, _, _} =
      List.keyfind(Supervisor.which_children(c.server), :dashboard_https, 0)

    {:dashboard_listener, listener, _, _} =
      List.keyfind(Supervisor.which_children(dashboard), :dashboard_listener, 0)

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)

    headers = [
      {"host", "app.example.test"},
      {"origin", @origin},
      {"cookie", "__Host-harklight=" <> who.cookie},
      {"idempotency-key", ConversationFiles.new_upload_id()}
      | who.headers
    ]

    port
    |> ClientAPIFeedClient.connect(c.certs, nil, :http1)
    |> request(method, path, headers, body)
  end

  defp agent(c, who, method, path, body, headers \\ []) do
    headers = [
      {"harklight-connector-grant", who.grant},
      {"idempotency-key", ConversationFiles.new_upload_id()}
      | headers
    ]

    hosted(c, method, path, body, headers)
  end

  defp hosted(c, method, path, body, headers \\ []) do
    {:ok, conn} =
      Mint.HTTP.connect(:http, "127.0.0.1", Server.hosted_port(c.server), mode: :passive)

    request(conn, method, path, headers, body)
  end

  defp request(conn, method, path, headers, body) do
    body = if body, do: JSON.encode!(body)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        method,
        path,
        [{"content-type", "application/json"} | headers],
        body
      )

    {conn, response} = ClientAPIFeedClient.collect(conn, ref)
    Mint.HTTP.close(conn)

    case JSON.decode_line(response.body <> "\n") do
      {:ok, decoded} -> {response.status, plain(decoded)}
      _ -> {response.status, nil}
    end
  end

  # Decimals as floats, to compare scores by value.
  defp plain(%JSON.DecimalToken{raw: raw}), do: raw |> Float.parse() |> elem(0)
  defp plain(%{} = map), do: Map.new(map, fn {key, value} -> {key, plain(value)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value
end
