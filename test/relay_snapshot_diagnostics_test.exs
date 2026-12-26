defmodule AttentionServer.RelaySnapshotDiagnosticsTest do
  use ExUnit.Case, async: false

  alias AttentionServer.Diagnostics

  @collector_name AttentionServer.Diagnostics.RelaySnapshotCollector
  @starting_name AttentionServer.Diagnostics.RelaySnapshotStarting
  @cooldown_ms 60_000

  test "relay diagnostics exclude private process data and frame locations" do
    frames =
      for _ <- 1..12 do
        {:erlang, :process_info, 2, [file: "ignored.ex", line: 1]}
      end

    info = [
      status: :waiting,
      current_function: {:erlang, :process_info, 2},
      current_stacktrace: frames,
      message_queue_len: 3,
      reductions: 123,
      memory: 456,
      heap_size: 78,
      garbage_collection: [minor_gcs: 4, major_gcs: 2, fullsweep_after: 99],
      messages: [:not_emitted],
      dictionary: [not_emitted: :value]
    ]

    {snapshot, message} = Diagnostics.relay_snapshot_message(info, 1_234_567)

    allowed =
      ~w(timestamp alive status current_function mfa_frames queue_length reductions memory heap gc_counters)

    assert snapshot |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             Enum.sort(allowed)

    refute message =~ "messages="
    refute message =~ "dictionary="
    refute message =~ "not_emitted"
    refute message =~ "fullsweep_after"
    refute message =~ "ignored.ex"
    refute message =~ "line="
  end

  test "Relay-boundary request returns while the named collector is blocked" do
    parent = self()

    # A prior test may leave a detached collector and its admission owner.
    # Synchronize with their exits, not a polling interval. Do not unregister a
    # live owner's slot; the unchanged test timeout exposes leaked owners.
    stop_collector(@collector_name)
    await_previous_snapshot_owner()
    assert Process.whereis(@collector_name) == nil
    assert Process.whereis(@starting_name) == nil

    blocked_target =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :erlang.suspend_process(blocked_target)

    collect_fun = fn _target ->
      send(parent, {:collector_blocked, self()})

      receive do
        :release -> :ok
      end
    end

    assert :started =
             Diagnostics.start_relay_snapshot(
               blocked_target,
               @collector_name,
               @cooldown_ms,
               collect_fun
             )

    try do
      assert_receive {:collector_blocked, collector}, 1_000

      task =
        Task.async(fn ->
          Diagnostics.failure(
            :origin_https,
            :relay_boundary,
            :timeout,
            :outcome_unknown,
            nil,
            blocked_target
          )
        end)

      assert {:ok, :ok} = Task.yield(task, 500)
      assert Process.whereis(@collector_name) == collector
    after
      if collector = Process.whereis(@collector_name), do: send(collector, :release)
      stop_collector(@collector_name)
      :erlang.resume_process(blocked_target)
      Process.exit(blocked_target, :kill)
    end
  end

  defp await_previous_snapshot_owner do
    case Process.whereis(@starting_name) do
      nil ->
        :ok

      owner ->
        monitor = Process.monitor(owner)

        receive do
          {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
        end
    end
  end

  defp stop_collector(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) ->
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

      _ ->
        :ok
    end
  end
end
