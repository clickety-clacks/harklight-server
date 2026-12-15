Code.require_file("../support/tls_fixtures.ex", __DIR__)
Code.require_file("../support/client_api_feed_client.ex", __DIR__)
Code.require_file("measure.exs", __DIR__)

defmodule HarklightPerf.Server do
  alias AttentionServer.{ChangeLog, ClientAPI.Listener, JSON, Relay, TLSFixtures}
  alias AttentionServer.ClientAPIFeedClient, as: Client
  alias HarklightPerf.Measure

  @person "perf-account"
  @sender "app:perf"
  @session "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @inbox_size 240
  @chat_size 320
  @fanout 12
  @fanout_sends 20
  @burst_clients 8
  @burst_per_client 24
  @catchup_limit 32
  @catchup_repeats 4
  @chat_limit 50
  @chat_clients 4
  @chat_repeats 5
  @chat_text String.duplicate("Synthetic chat text. ", 12)
  @timeout 30_000

  def run(output, scratch, profile?) do
    raw = Path.join(output, "raw")
    certs = TLSFixtures.create!()
    {:ok, relay} = Relay.start_link(store_path: Path.join(scratch, "state.sqlite3"))
    :ok = Relay.setup_person(relay, @person)

    {:ok, sender} =
      Relay.setup_device_certificate(relay, @person, TLSFixtures.certificate_der!(certs, "a1"))

    {:ok, _reader} =
      Relay.setup_device_certificate(relay, @person, TLSFixtures.certificate_der!(certs, "a2"))

    :ok = Relay.setup_sender(relay, sender, @sender)

    {:ok, listener} =
      Listener.start_link(
        relay: relay,
        certfile: Path.join(certs, "server.pem"),
        keyfile: Path.join(certs, "server.key"),
        cacertfile: Path.join(certs, "ca.pem")
      )

    ctx = %{port: Listener.port(listener), certs: certs}
    print_fixture(raw, profile?)
    IO.puts("Seeding disposable SQLite database")
    {chat, chat_ids, seed_items} = seed(ctx)
    samples = Path.join(output, "samples.tsv")

    :erlang.system_flag(:scheduler_wall_time, true)
    cursor = head(relay)
    fanout_items = Measure.journey(samples, "sse_fanout", true, fn -> fanout(ctx, cursor) end)
    burst_items = Measure.journey(samples, "message_burst", true, fn -> burst(ctx, 2_000) end)
    expected_items = MapSet.new(seed_items ++ fanout_items ++ burst_items)
    expected_head = head(relay)

    Measure.journey(samples, "catchup_pagination", false, fn ->
      {catchup(ctx, expected_head, expected_items), :ok}
    end)

    Measure.journey(samples, "long_chat_read", false, fn ->
      {read_chat(ctx, chat, chat_ids), :ok}
    end)

    if profile? do
      # A separate burst keeps the profiler out of the percentile samples.
      Measure.profile(Path.join(raw, "call-profile.tsv"), fn -> burst(ctx, 3_000) end)
    end
  end

  defp print_fixture(raw, profile?) do
    fixture = %{
      "database" => "sqlite-format32",
      "http" => "HTTP/2 over loopback mTLS",
      "otp" => System.otp_release(),
      "elixir" => System.version(),
      "schedulers_online" => :erlang.system_info(:schedulers_online),
      "profile" => profile?,
      "seed_inbox_messages" => @inbox_size,
      "seed_chat_entries" => @chat_size,
      "seed_chat_payload_bytes" => byte_size(@chat_text),
      "sse_fanout" => %{"streams" => @fanout, "writes" => @fanout_sends, "writers" => 1},
      "message_burst" => %{"writers" => @burst_clients, "writes_per_writer" => @burst_per_client},
      "catchup_pagination" => %{
        "page_limit" => @catchup_limit,
        "passes" => @catchup_repeats,
        "readers" => 1
      },
      "long_chat_read" => %{
        "page_limit" => @chat_limit,
        "passes_per_reader" => @chat_repeats,
        "readers" => @chat_clients
      }
    }

    File.write!(Path.join(raw, "fixture.json"), JSON.encode!(fixture) <> "\n")
  end

  defp seed(ctx) do
    with_client(ctx, "a1", fn conn ->
      {seed_items, conn} =
        Enum.map_reduce(1..@inbox_size, conn, fn n, conn ->
          {conn, id, _elapsed} = send_message(conn, n, "Seed inbox #{n}")
          {id, conn}
        end)

      {_conn, chat, _elapsed} = send_message(conn, 500, "Synthetic long chat")

      ids =
        with_client(ctx, "a2", fn reader ->
          {ids, _reader} =
            Enum.map_reduce(1..@chat_size, reader, fn n, reader ->
              {reader, %{"entry" => %{"entry_id" => id}}, _} =
                json(
                  reader,
                  "POST",
                  "/v2/items/#{chat}/replies",
                  %{"text" => @chat_text},
                  500 + n
                )

              {id, reader}
            end)

          ids
        end)

      {chat, ids, [chat | seed_items]}
    end)
  end

  defp fanout(ctx, cursor) do
    parent = self()

    readers =
      for _ <- 1..@fanout do
        Task.async(fn ->
          with_client(ctx, "a2", fn conn ->
            {conn, feed} = Client.open_feed(conn, "?after=#{cursor}")
            {conn, %{status: 200} = feed} = Client.await_open(conn, feed)
            send(parent, {:ready, self()})

            Enum.reduce(1..@fanout_sends, {conn, feed}, fn _, {conn, feed} ->
              {title, started} = receive_sample()
              {conn, feed, id} = read_delivery(conn, feed, title)
              send(parent, {:delivered, self(), id, Measure.elapsed(started)})
              {conn, feed}
            end)
          end)
        end)
      end

    Enum.each(readers, &receive_ready(&1.pid))

    {ids, observations} =
      with_client(ctx, "a1", fn conn ->
        {observations, _} =
          Enum.map_reduce(1..@fanout_sends, conn, fn n, conn ->
            title = "Fan-out #{n}"
            started = System.monotonic_time()
            Enum.each(readers, &send(&1.pid, {:observe, title, started}))
            {conn, id, _elapsed} = send_message(conn, 1_000 + n, title)
            deliveries = Enum.map(readers, &receive_delivery(&1.pid, id))
            {{id, deliveries}, conn}
          end)

        Enum.unzip(observations)
      end)

    Task.await_many(readers, @timeout)
    {List.flatten(observations), ids}
  end

  defp receive_ready(pid) do
    receive do
      {:ready, ^pid} -> :ok
    after
      @timeout -> raise "subscriber did not open"
    end
  end

  defp receive_sample do
    receive do
      {:observe, title, started} -> {title, started}
    after
      @timeout -> raise "subscriber did not receive the next write marker"
    end
  end

  defp receive_delivery(pid, id) do
    receive do
      {:delivered, ^pid, ^id, elapsed} -> {"delivery_latency", "us", elapsed}
      {:delivered, ^pid, _other, _elapsed} -> raise "subscriber received the wrong item"
    after
      @timeout -> raise "subscriber did not receive the committed item"
    end
  end

  defp read_delivery(conn, feed, title) do
    case Client.events(conn, feed, 1) do
      {conn, feed,
       [%{event: "item", data: %{"item_id" => id, "message" => %{"title" => ^title}}}]} ->
        {conn, feed, id}

      {_conn, _feed, [%{event: "closing"}]} ->
        raise "SSE stream closed before the expected item"

      {conn, feed, [_other]} ->
        read_delivery(conn, feed, title)
    end
  end

  defp burst(ctx, first) do
    results =
      concurrent(ctx, "a1", @burst_clients, fn conn, client ->
        {results, _conn} =
          Enum.map_reduce(1..@burst_per_client, conn, fn n, conn ->
            op = first + client * @burst_per_client + n
            {conn, id, elapsed} = send_message(conn, op, "Burst #{op}")
            {{id, elapsed}, conn}
          end)

        results
      end)

    {ids, times} = results |> List.flatten() |> Enum.unzip()
    true = MapSet.size(MapSet.new(ids)) == @burst_clients * @burst_per_client
    {Enum.map(times, &{"request_latency", "us", &1}), ids}
  end

  defp catchup(ctx, expected_head, expected_items) do
    with_client(ctx, "a2", fn conn ->
      {samples, _conn} =
        Enum.map_reduce(1..@catchup_repeats, conn, fn _, conn ->
          {conn, cursor, ids, samples} = changes(conn, 0, [], [])
          true = cursor == expected_head
          true = length(samples) > 1
          actual = MapSet.new(ids)

          unless actual == expected_items and length(ids) == MapSet.size(expected_items) do
            raise "catch-up did not return each expected item exactly once"
          end

          {samples, conn}
        end)

      List.flatten(samples)
    end)
  end

  defp changes(conn, cursor, ids, samples) do
    {conn, %{"changes" => changes, "more" => more?, "rev" => next}, elapsed} =
      json(conn, "GET", "/v2/changes?after=#{cursor}&limit=#{@catchup_limit}")

    ids =
      Enum.reduce(changes, ids, fn
        %{"kind" => "item", "data" => %{"item_id" => id}}, acc -> [id | acc]
        _change, acc -> acc
      end)

    samples = [{"request_latency", "us", elapsed} | samples]

    if more? do
      true = next > cursor
      changes(conn, next, ids, samples)
    else
      {conn, next, ids, samples}
    end
  end

  defp read_chat(ctx, item, expected_ids) do
    concurrent(ctx, "a2", @chat_clients, fn conn, _client ->
      {samples, _conn} =
        Enum.map_reduce(1..@chat_repeats, conn, fn _, conn ->
          {conn, ids, samples} = entries(conn, item, "", [], [])
          true = ids == expected_ids
          {samples, conn}
        end)

      List.flatten(samples)
    end)
    |> List.flatten()
  end

  defp entries(conn, item, before, ids, samples) do
    {conn, %{"entries" => entries, "older" => older?}, elapsed} =
      json(conn, "GET", "/v2/items/#{item}/entries?limit=#{@chat_limit}#{before}")

    page_ids = Enum.map(entries, &Map.fetch!(&1, "entry_id"))
    ids = page_ids ++ ids
    samples = [{"request_latency", "us", elapsed} | samples]

    if older? do
      next = "&before=" <> URI.encode_www_form(hd(page_ids))
      true = next != before
      entries(conn, item, next, ids, samples)
    else
      {conn, ids, samples}
    end
  end

  defp concurrent(ctx, device, count, work) do
    parent = self()

    workers =
      for index <- 0..(count - 1) do
        Task.async(fn ->
          with_client(ctx, device, fn conn ->
            send(parent, {:ready, self()})

            receive do
              :start -> work.(conn, index)
            after
              @timeout -> raise "concurrent client missed the start signal"
            end
          end)
        end)
      end

    Enum.each(workers, &receive_ready(&1.pid))
    Enum.each(workers, &send(&1.pid, :start))
    Task.await_many(workers, @timeout)
  end

  defp with_client(ctx, device, work) do
    conn = Client.connect(ctx.port, ctx.certs, device)

    try do
      work.(conn)
    after
      Mint.HTTP.close(conn)
    end
  end

  defp send_message(conn, op, title) do
    body = %{
      "sender" => @sender,
      "session" => @session,
      "message" => %{"title" => title, "created_at" => System.system_time(:millisecond)}
    }

    {conn, %{"message" => %{"item_id" => id}}, elapsed} =
      json(conn, "POST", "/v2/agent/messages", body, op)

    {conn, id, elapsed}
  end

  defp json(conn, method, path, body \\ nil, operation \\ nil) do
    headers = [{"accept", "application/json"}]

    {headers, payload} =
      if operation do
        key =
          "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(operation), 12, "0")

        {[{"idempotency-key", key}, {"content-type", "application/json"} | headers],
         JSON.encode!(body)}
      else
        {headers, nil}
      end

    start = System.monotonic_time()
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, payload)
    {conn, response} = Client.collect(conn, ref)
    elapsed = Measure.elapsed(start)

    if response.status != 200 do
      raise "#{method} #{path} returned HTTP #{response.status}: #{response.body}"
    end

    {:ok, decoded} = JSON.decode_line(response.body <> "\n")
    {conn, decoded, elapsed}
  end

  defp head(relay) do
    {:ok, head} = ChangeLog.head(:sys.get_state(relay).store, @person)
    head
  end
end

HarklightPerf.Server.run(
  System.fetch_env!("PERF_OUTPUT"),
  System.fetch_env!("PERF_FIXTURE"),
  System.fetch_env!("PERF_PROFILE") == "1"
)
