defmodule AttentionServer.Store.Persistence do
  @moduledoc false

  alias AttentionServer.Repository.CommittedRead
  require CommittedRead

  @snapshot {__MODULE__, :committed}
  @local {__MODULE__, :local}

  # Only Relay installs this scope. Standalone Store users retain their blocking
  # API. It is deliberately not a second reader of SQLite: these replies use the
  # last committed in-memory engine, never the worker's proposed state.
  def with_reads(engine, fun) do
    previous = Process.put(@snapshot, engine)

    try do
      fun.()
    after
      if previous, do: Process.put(@snapshot, previous), else: Process.delete(@snapshot)
    end
  end

  def committed(engine) do
    if Process.get(@snapshot), do: Process.put(@snapshot, engine)
    :ok
  end

  def run(fun) do
    task = Task.async(fun)

    if Process.get(@snapshot) do
      await(task, nil, true)
    else
      Task.await(task, :infinity)
    end
  end

  # The worker receives a copy of everything its function refers to. A commit
  # step that reads an Engine therefore stays with the caller, which already
  # holds it: `fun` receives `ask`, and `ask.(request)` runs `local.(request)`
  # in the calling process at that point of the worker's transaction and
  # returns its result. A raise in `local` is raised in the worker, as it was
  # when the step ran there.
  def run(fun, local) when is_function(fun, 1) and is_function(local, 1) do
    owner = self()
    task = Task.async(fn -> fun.(&ask(owner, &1)) end)
    await(task, local, Process.get(@snapshot) != nil)
  end

  defp ask(owner, request) do
    ref = make_ref()
    send(owner, {@local, self(), ref, request})

    receive do
      {^ref, {:ok, result}} -> result
      {^ref, {kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp answer(local, request) do
    {:ok, local.(request)}
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end

  # Mutations, timers, session/socket changes and store-reading requests remain
  # in the mailbox in arrival order. Their callback must not run against the
  # pending generation. Pure engine reads can linearize before this commit.
  # The linked worker dying fails the owner rather than acknowledging an
  # uncertain commit; restart reloads SQLite using the normal recovery path.
  defp await(%Task{ref: ref, pid: pid} = task, local, reads?) do
    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        exit({reason, {__MODULE__, :await}})

      {@local, ^pid, step, request} when is_function(local, 1) ->
        send(pid, {step, answer(local, request)})
        await(task, local, reads?)

      {:"$gen_call", from, request} when reads? and CommittedRead.supported?(request) ->
        GenServer.reply(from, CommittedRead.execute(Process.get(@snapshot), request))
        await(task, local, reads?)
    end
  end
end
