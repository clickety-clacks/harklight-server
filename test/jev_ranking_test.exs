defmodule AttentionServer.JevRankingTest do
  use ExUnit.Case, async: true

  alias AttentionServer.{JSON, JevClient, JevRanking, LargeData, Placement}

  @endpoint "https://example.com/v1/systemone"
  @model "jev-latest"
  @now 1_793_290_000_000

  defp item(n, body, options \\ %{}) do
    %{
      identity: {"sender", Integer.to_string(n)},
      accepted_seq: n,
      revision: Map.get(options, :revision, 1),
      origin_target: Map.get(options, :origin_target),
      message:
        %{
          "title" => Map.get(options, :title, "Item #{n}"),
          "body" => body,
          "urgency" => Map.get(options, :urgency, "normal")
        }
        |> then(fn message ->
          case Map.get(options, :due) do
            nil -> message
            due -> Map.put(message, "by_when", due)
          end
        end)
    }
  end

  defp scoring(notify \\ nil, score \\ 0.3) do
    fn request ->
      if notify, do: send(notify, {:request, self(), request})
      {:ok, Map.new(request.candidates, &{&1, score})}
    end
  end

  test "time fields use UTC, whole signed minutes, and deadline classes change only at thresholds" do
    due = @now + 10 * 60_000 + 30_000
    assert {:ok, request} = JevClient.compose([item(1, "", %{due: due})], @endpoint, @model, @now)
    assert {:ok, %{"state" => state}} = JSON.decode_line(request.body <> "\n")

    assert state["now"] ==
             DateTime.from_unix!(@now, :millisecond)
             |> DateTime.truncate(:second)
             |> DateTime.to_iso8601()

    assert hd(state["pending_items"])["due_in_minutes"] == 10

    assert hd(state["pending_items"])["by_when"] ==
             DateTime.from_unix!(due, :millisecond)
             |> DateTime.truncate(:second)
             |> DateTime.to_iso8601()

    assert {:ok, past} =
             JevClient.compose([item(1, "", %{due: @now - 1})], @endpoint, @model, @now)

    assert {:ok, %{"state" => %{"pending_items" => [past_item]}}} =
             JSON.decode_line(past.body <> "\n")

    assert past_item["due_in_minutes"] == -1

    deadline = item(2, "", %{due: @now + 3_600_000})
    assert JevRanking.deadline_class(deadline, @now - 1) == 3
    assert JevRanking.deadline_class(deadline, @now) == 2
    assert JevRanking.next_deadline([deadline], @now - 1) == @now
  end

  test "requests stay within both budgets, large items are unsent, and clipped items remain ordered" do
    items = Enum.map(1..210, &item(&1, String.duplicate("x", 1_200)))
    oversized = item(211, String.duplicate("z", 40_000), %{urgency: "now"})
    parent = self()
    result = JevRanking.run([oversized | items], %{}, @endpoint, @model, @now, scoring(parent))

    assert length(result.considered) > 0
    assert length(result.clipped) > 0
    assert Enum.any?(result.clipped, &(&1.identity == oversized.identity))
    assert length(result.considered) + length(result.clipped) == length(items) + 1

    requests = receive_requests([])
    assert length(requests) == result.sent

    assert Enum.all?(requests, fn request ->
             byte_size(request.body) <= 48_000 and
               request.state_bytes + request.largest_question_bytes <= 24_000 and
               oversized.identity not in request.candidates
           end)

    entries =
      Placement.place(
        "jev-set",
        [oversized | items],
        [],
        {:ranked, result.scores, result.overflow}
      )

    assert length(entries) == length(items) + 1
    assert Enum.any?(entries, &(&1["message_id"] == "211"))
  end

  test "disk-backed title stays clipped by the existing ranking budget without materializing it" do
    title = String.duplicate("t", 2 * 1024 * 1024 + 1)

    path =
      Path.join(
        System.tmp_dir!(),
        "attention-ranking-large-title-#{System.unique_integer([:positive])}"
      )

    File.write!(path, title)
    on_exit(fn -> File.rm(path) end)
    hash = Base.encode16(:crypto.hash(:sha256, title), case: :lower)
    ref = %LargeData.Ref{id: hash, size: byte_size(title), sha256: hash, path: path}

    assert {:error, :request_too_large} =
             JevClient.compose([item(1, "", %{title: ref})], @endpoint, @model, @now)
  end

  test "deadline class change re-scores one batch and finals preserve every score without a count cap" do
    due = @now + 3_600_000

    items =
      Enum.map(1..110, fn n ->
        item(n, String.duplicate("x", 650), if(n == 1, do: %{due: due}, else: %{}))
      end)

    first = JevRanking.run(items, %{}, @endpoint, @model, @now - 1, scoring(nil, 0.8))
    assert first.sent > 1
    assert first.finals_sent
    assert MapSet.size(first.overflow) > 0

    unchanged = JevRanking.run(items, first.cache, @endpoint, @model, @now - 1, scoring(nil, 0.8))
    assert unchanged.sent == 0

    changed = JevRanking.run(items, first.cache, @endpoint, @model, @now, scoring(nil, 0.8))
    assert changed.sent >= 1

    entries = Placement.place("jev-set", items, [], {:ranked, changed.scores, changed.overflow})
    assert Enum.all?(entries, &(&1["score"] == 0.8))
    refute Enum.any?(entries, &Map.has_key?(&1, "priority"))

    baseline =
      Placement.place(
        "baseline",
        Enum.map(items, fn item -> put_in(item.message["urgency"], "now") end),
        [],
        nil
      )

    assert length(baseline) == 110

    assert Enum.all?(
             baseline,
             &(not Map.has_key?(&1, "score") and not Map.has_key?(&1, "priority"))
           )
  end

  test "failed requests keep successful batch scores and recover without rescoring them" do
    items = Enum.map(1..110, &item(&1, String.duplicate("x", 650)))
    failed_id = {"sender", "1"}

    failing = fn request ->
      if failed_id in request.candidates,
        do: {:error, :unavailable},
        else: {:ok, Map.new(request.candidates, &{&1, 0.3})}
    end

    first = JevRanking.run(items, %{}, @endpoint, @model, @now, failing)
    assert first.failed == 1
    assert map_size(first.scores) > 0
    assert length(Enum.filter(first.cache.batches, &is_nil(&1.scores))) == 1

    next = JevRanking.run(items, first.cache, @endpoint, @model, @now, scoring())
    assert next.sent == 1
    assert next.failed == 0
    assert map_size(next.scores) == length(items)
  end

  test "finals replace valid answers and preserve invalid, missing, and overflow scores" do
    items = Enum.map(1..60, &item(&1, String.duplicate("x", 1_200)))
    probe = JevRanking.run(items, %{}, @endpoint, @model, @now, scoring())
    batch_count = length(probe.cache.batches)
    assert batch_count > 1
    calls = :atomics.new(1, [])

    evaluator = fn request ->
      call = :atomics.add_get(calls, 1, 1)

      if call <= batch_count do
        {:ok, Map.new(request.candidates, &{&1, 0.8})}
      else
        # Exercise the real answer parser: one valid low final, one invalid answer,
        # and the rest omitted. Only the valid final replaces its first-round score.
        answers = %{
          "candidate_1" => %{"type" => "score", "score" => 0.8},
          "candidate_2" => %{"type" => "score", "score" => 5}
        }

        JevClient.rank_response(
          JSON.encode!(%{"answers" => answers}),
          request.question_identities,
          request.candidates
        )
      end
    end

    result = JevRanking.run(items, %{}, @endpoint, @model, @now, evaluator)
    assert result.finals_sent
    assert MapSet.size(result.overflow) > 0
    assert Enum.count(result.scores, fn {_, score} -> score == 0.2 end) == 1
    assert Enum.all?(result.overflow, &(result.scores[&1] == 0.8))
    assert Enum.count(result.scores, fn {_, score} -> score == 0.8 end) == length(items) - 1
    entries = Placement.place("jev-set", items, [], {:ranked, result.scores, result.overflow})
    assert List.last(entries)["score"] == 0.2
    assert Enum.all?(entries, &(&1["score"] == result.scores[Placement.identity(&1)]))
  end

  test "finalists include the midpoint and fit highest scores first with basic-order ties" do
    items = Enum.map(1..60, &item(&1, String.duplicate("x", 1_200)))

    batch_count =
      length(JevRanking.run(items, %{}, @endpoint, @model, @now, scoring()).cache.batches)

    assert batch_count > 1
    calls = :atomics.new(1, [])
    parent = self()

    evaluator = fn request ->
      if :atomics.add_get(calls, 1, 1) <= batch_count do
        {:ok,
         Map.new(request.candidates, fn {_, id} = identity ->
           score =
             case rem(String.to_integer(id), 3) do
               0 -> 0.9
               1 -> 0.5
               2 -> 0.499
             end

           {identity, score}
         end)}
      else
        send(parent, {:finals, request})
        {:ok, Map.new(request.candidates, &{&1, 0.6})}
      end
    end

    result = JevRanking.run(items, %{}, @endpoint, @model, @now, evaluator)
    assert result.finals_sent
    assert_receive {:finals, request}

    expected =
      Enum.map(
        Enum.to_list(60..3//-3) ++ Enum.to_list(58..1//-3),
        &{"sender", Integer.to_string(&1)}
      )

    assert request.candidates == Enum.take(expected, length(request.candidates))
    assert MapSet.new(expected -- request.candidates) == result.overflow
    assert Enum.all?(request.candidates, &(result.scores[&1] == 0.6))
    assert result.scores[{"sender", "2"}] == 0.499
  end

  test "unscored substitute keys order entries but never become wire scores" do
    items = [
      item(1, ""),
      item(2, "", %{urgency: "high"}),
      item(3, "", %{urgency: "normal"}),
      item(4, "")
    ]

    entries =
      Placement.place(
        "jev-set",
        items,
        [],
        {:scored, %{{"sender", "1"} => 0.93, {"sender", "4"} => 0.12}}
      )

    assert Enum.map(entries, & &1["message_id"]) == ["1", "2", "3", "4"]
    assert Enum.map(entries, & &1["score"]) == [0.93, nil, nil, 0.12]
    refute Enum.any?(entries, &Map.has_key?(&1, "priority"))
    successor = item(5, "", %{origin_target: {"sender", "1"}})
    retained = Placement.place("jev-set", [successor | tl(items)], entries, nil)
    assert hd(retained)["message_id"] == "5"
    assert hd(retained)["score"] == 0.93
  end

  defp receive_requests(acc) do
    receive do
      {:request, _pid, request} -> receive_requests([request | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
