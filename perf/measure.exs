defmodule HarklightPerf.Measure do
  @moduledoc false

  alias Exqlite.Sqlite3

  @sql_calls [{Sqlite3, :execute, 2}, {Sqlite3, :step, 2}, {Sqlite3, :fetch_all, 2}]
  @sample_interval_ms 100

  def elapsed(start), do: microseconds(System.monotonic_time() - start)

  def journey(path, name, writes?, work) do
    IO.puts("Running #{name}")
    starter = vm_sample()
    sampler = Task.async(fn -> sample_vm([starter]) end)
    tracer = start_sql_trace()
    scheduler_start = scheduler_times()
    started = System.monotonic_time()

    result =
      try do
        {:ok, work.()}
      catch
        kind, reason -> {:failed, kind, reason, __STACKTRACE__}
      end

    duration = elapsed(started)
    scheduler = scheduler_samples(scheduler_start, scheduler_times())
    send(sampler.pid, :stop)

    case result do
      {:ok, {requests, value}} ->
        sql = stop_sql_trace(tracer)
        vm = Task.await(sampler)

        append(
          path,
          name,
          requests ++ sql ++ vm ++ scheduler ++ [{"journey_elapsed", "us", duration}]
        )

        verify_samples(name, writes?, requests, sql)
        value

      {:failed, kind, reason, stacktrace} ->
        try do
          sql = stop_sql_trace(tracer)
          append(path, name, sql ++ Task.await(sampler) ++ scheduler)
        after
          :erlang.raise(kind, reason, stacktrace)
        end
    end
  end

  defp verify_samples(name, writes?, requests, sql) do
    if requests == [], do: raise("#{name} recorded no latency samples")
    metrics = MapSet.new(sql, fn {metric, _, _} -> metric end)

    unless MapSet.member?(metrics, "db_query") do
      raise "#{name} recorded no SQLite execution samples"
    end

    if writes? and
         not MapSet.subset?(MapSet.new(["db_write_lock_acquire", "db_write_lock_hold"]), metrics) do
      raise "#{name} recorded no complete SQLite write lock measurements"
    end
  end

  def profile(path, work) do
    modules = [
      AttentionServer.Relay,
      AttentionServer.Store,
      AttentionServer.Store.RecordTable,
      Exqlite.Sqlite3
    ]

    targets =
      for module <- modules, {function, arity} <- module.module_info(:functions) do
        {module, function, arity}
      end

    Enum.each(targets, &:erlang.trace_pattern(&1, true, [:call_count]))

    try do
      work.()
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__

        try do
          write_profile(path, targets)
        after
          :erlang.raise(kind, reason, stacktrace)
        end
    end

    if write_profile(path, targets) == [], do: raise("OTP call-count profiler recorded no calls")
  end

  defp write_profile(path, targets) do
    rows =
      try do
        for {module, function, arity} = target <- targets,
            {:call_count, count} <- [:erlang.trace_info(target, :call_count)],
            is_integer(count) and count > 0 do
          [
            inspect(module),
            "\t",
            Atom.to_string(function),
            "\t",
            Integer.to_string(arity),
            "\t",
            Integer.to_string(count),
            "\n"
          ]
        end
      after
        Enum.each(targets, &:erlang.trace_pattern(&1, false, [:call_count]))
      end

    File.write!(path, ["module\tfunction\tarity\tcalls\n" | rows])
    rows
  end

  defp append(path, name, samples) do
    rows =
      Enum.map(samples, fn {metric, unit, value} ->
        [name, "\t", metric, "\t", unit, "\t", to_string(value), "\n"]
      end)

    File.write!(path, rows, [:append])
  end

  defp sample_vm(samples) do
    receive do
      :stop -> List.flatten([vm_sample() | samples])
    after
      @sample_interval_ms -> sample_vm([vm_sample() | samples])
    end
  end

  defp vm_sample do
    [
      {"beam_memory_total", "bytes", :erlang.memory(:total)},
      {"beam_memory_processes", "bytes", :erlang.memory(:processes)},
      {"beam_process_count", "count", :erlang.system_info(:process_count)},
      {"beam_run_queue", "count", :erlang.statistics(:run_queue)}
    ]
  end

  defp scheduler_times do
    Map.new(:erlang.statistics(:scheduler_wall_time), fn {id, active, total} ->
      {id, {active, total}}
    end)
  end

  defp scheduler_samples(before, after_times) do
    normal = :erlang.system_info(:schedulers)

    for {id, {active, total}} <- after_times,
        {active_before, total_before} = Map.fetch!(before, id),
        total > total_before do
      kind = if id <= normal, do: "normal", else: "dirty_cpu"

      {"beam_scheduler_#{kind}_utilization", "ratio",
       (active - active_before) / (total - total_before)}
    end
  end

  defp start_sql_trace do
    {:module, Sqlite3} = Code.ensure_loaded(Sqlite3)
    tracer = spawn_link(fn -> collect_sql(%{}, %{}, []) end)

    for call <- @sql_calls do
      1 = :erlang.trace_pattern(call, [{:_, [], [{:return_trace}]}], [:local])
    end

    :erlang.trace(:all, true, [:call, :monotonic_timestamp, {:tracer, tracer}])
    tracer
  end

  defp stop_sql_trace(tracer) do
    :erlang.trace(:all, false, [:call])
    token = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^token} -> :ok
    after
      5_000 -> raise "SQLite trace did not drain"
    end

    Enum.each(@sql_calls, &:erlang.trace_pattern(&1, false, [:local]))
    send(tracer, {:finish, self()})

    receive do
      {:sqlite_samples, ^tracer, samples} -> samples
    after
      5_000 -> raise "SQLite trace collector did not return samples"
    end
  end

  defp collect_sql(pending, locks, samples) do
    receive do
      {:trace_ts, pid, :call, {Sqlite3, function, args}, time} ->
        call = {time, operation(function, args)}
        collect_sql(Map.put(pending, {pid, function}, call), locks, samples)

      {:trace_ts, pid, :return_from, {Sqlite3, function, _arity}, result, time} ->
        case Map.pop(pending, {pid, function}) do
          {nil, pending} ->
            collect_sql(pending, locks, samples)

          {{started, operation}, pending} ->
            duration = microseconds(time - started)
            {locks, samples} = record_sql(operation, result, pid, time, duration, locks, samples)
            collect_sql(pending, locks, samples)
        end

      {:finish, caller} ->
        send(caller, {:sqlite_samples, self(), Enum.reverse(samples)})
    end
  end

  defp operation(:execute, [_, "BEGIN IMMEDIATE"]), do: :begin
  defp operation(:execute, [_, "COMMIT"]), do: :end
  defp operation(:execute, [_, "ROLLBACK"]), do: :end
  defp operation(_, _), do: :query

  defp record_sql(:begin, :ok, pid, time, duration, locks, samples),
    do: {Map.put(locks, pid, time), [{"db_write_lock_acquire", "us", duration} | samples]}

  defp record_sql(:begin, _error, _pid, _time, duration, locks, samples),
    do: {locks, [{"db_write_lock_failed_attempt", "us", duration} | samples]}

  defp record_sql(:end, :ok, pid, time, duration, locks, samples) do
    samples = [{"db_transaction_finish", "us", duration} | samples]

    case Map.pop(locks, pid) do
      {nil, locks} ->
        {locks, samples}

      {acquired, locks} ->
        {locks, [{"db_write_lock_hold", "us", microseconds(time - acquired)} | samples]}
    end
  end

  defp record_sql(:end, _error, _pid, _time, duration, locks, samples),
    do: {locks, [{"db_transaction_finish_failed", "us", duration} | samples]}

  defp record_sql(:query, _result, _pid, _time, duration, locks, samples),
    do: {locks, [{"db_query", "us", duration} | samples]}

  defp microseconds(native), do: native / :erlang.convert_time_unit(1, :microsecond, :native)
end
