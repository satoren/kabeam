defmodule Kabeam.MemoryGuard do
  @moduledoc false
  # Kills processes that the target starts when they exceed the memory limit.
  #
  # A process does not inherit the limit of the one that starts it. A default for the whole
  # VM would also count for what a supervisor from `setup/0` starts again. So the VM tells
  # this process about each large heap, and it looks at where that process comes from.

  @doc """
  Starts a guard. The caller gets `{Kabeam.Stray, pids, crash}` for each process that it kills,
  with that process and all that it is known to come from.

  All processes that exist already, and what they start, are left out.
  """
  def start(words)

  # No limit. The VM would take this as the smallest one that it supports.
  def start(0), do: nil

  def start(words) do
    owner = self()
    known = MapSet.new(Process.list())

    pid =
      :erlang.spawn_opt(fn -> loop(owner, known) end, [:link, priority: :high])

    # There is only one per VM, so `stop/1` puts back what was there.
    %{pid: pid, words: words, previous: :erlang.system_monitor(pid, large_heap: words)}
  end

  @doc "Calls `fun` without a limit, and leaves out all processes that are new afterwards, too."
  def pause(nil, fun), do: fun.()

  def pause(guard, fun) do
    :erlang.system_monitor(:undefined)
    before = Process.list()

    try do
      result = fun.()
      # Not only what comes from a known one: the parent of a process may have ended.
      pids = Process.list() -- before
      ref = make_ref()
      send(guard.pid, {:leave_out, self(), ref, pids})
      receive do: (^ref -> result)
    after
      :erlang.system_monitor(guard.pid, large_heap: guard.words)
    end
  end

  def stop(nil), do: :ok

  def stop(guard) do
    # Not if another one has started since then, which is still in use.
    with {pid, _} when pid == guard.pid <- :erlang.system_monitor(), do: restore(guard.previous)
    Process.unlink(guard.pid)
    Process.exit(guard.pid, :kill)
  end

  defp restore(previous) do
    :erlang.system_monitor(previous)
  rescue
    # That process has ended in the meantime.
    ArgumentError -> :erlang.system_monitor(:undefined)
  end

  defp loop(owner, known) do
    receive do
      {:monitor, pid, :large_heap, _info} ->
        origins = all_origins([pid], MapSet.new([owner]))

        # The owner is known, but also starts the process of every input, so that does not count.
        if Enum.all?(origins, &(&1 == owner or &1 not in known)), do: kill(pid, owner, origins)
        loop(owner, known)

      {:leave_out, from, ref, pids} ->
        send(from, ref)
        loop(owner, MapSet.union(known, MapSet.new(pids)))

      _ ->
        loop(owner, known)
    end
  end

  defp kill(pid, owner, origins) do
    # There is none if it has ended already.
    with {:current_stacktrace, stack} <- Process.info(pid, :current_stacktrace) do
      # First, so that the owner has it when it notices the end of the process.
      send(owner, {Kabeam.Stray, MapSet.to_list(origins), {:crash, :killed, :child, stack}})
      Process.exit(pid, :kill)
    end
  end

  # Looks at each process once, as all callers of a nested task have callers in common.
  defp all_origins([], seen), do: seen

  defp all_origins([pid | rest], seen) do
    if pid in seen,
      do: all_origins(rest, seen),
      else: all_origins(origins(pid) ++ rest, MapSet.put(seen, pid))
  end

  # A task below a supervisor from `setup/0` still belongs to the input that asked for it,
  # so its callers come first.
  defp origins(pid) do
    dictionary =
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} -> dictionary
        nil -> []
      end

    case List.keyfind(dictionary, :"$callers", 0) do
      {_, [_ | _] = callers} ->
        pids(callers)

      _ ->
        {_, ancestors} = List.keyfind(dictionary, :"$ancestors", 0, {nil, []})
        parent(pid) ++ pids(ancestors)
    end
  end

  # The only trace of a plain `spawn`.
  defp parent(pid) do
    case Process.info(pid, :parent) do
      {:parent, parent} -> pids([parent])
      _ -> []
    end
  rescue
    # Before OTP 25.
    ArgumentError -> []
  end

  defp pids(list) when is_list(list) do
    for entry <- list,
        pid = if(is_atom(entry), do: Process.whereis(entry), else: entry),
        # Nothing can be asked about one on another node.
        is_pid(pid) and node(pid) == node(),
        do: pid
  end

  defp pids(_), do: []
end
