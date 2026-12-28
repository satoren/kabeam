defmodule Kabeam.MemoryGuard do
  @moduledoc false
  # Kills processes that the target starts when they exceed the memory limit.
  #
  # A process does not inherit the limit of the one that starts it. A default for the whole
  # VM would also count for what a supervisor from `setup/0` starts again. So the VM tells
  # this process about each large heap, and it looks at where that process comes from.

  # Callers of callers to look at.
  @depth 8

  @doc "Starts a guard. All processes that exist already, and what they start, are left out."
  def start(words) do
    known = MapSet.new(Process.list())

    pid =
      :erlang.spawn_opt(fn -> loop(known) end, [:link, priority: :high])

    # There is only one per VM, so `stop/1` puts back what was there.
    %{pid: pid, words: words, previous: :erlang.system_monitor(pid, large_heap: words)}
  end

  @doc "Calls `fun`, which returns more processes to leave out, without a limit."
  def pause(guard, fun) do
    :erlang.system_monitor(:undefined)

    try do
      {result, pids} = fun.()
      ref = make_ref()
      send(guard.pid, {:leave_out, self(), ref, pids})
      receive do: (^ref -> result)
    after
      :erlang.system_monitor(guard.pid, large_heap: guard.words)
    end
  end

  def stop(guard) do
    :erlang.system_monitor(guard.previous)
    Process.unlink(guard.pid)
    Process.exit(guard.pid, :kill)
  end

  defp loop(known) do
    receive do
      {:monitor, pid, :large_heap, _info} ->
        unless known?(pid, known, @depth), do: Process.exit(pid, :kill)
        loop(known)

      {:leave_out, from, ref, pids} ->
        send(from, ref)
        loop(MapSet.union(known, MapSet.new(pids)))

      _ ->
        loop(known)
    end
  end

  defp known?(_pid, _known, 0), do: false

  defp known?(pid, known, depth) do
    pid in known or
      case origin(pid) do
        {:callers, pids} -> Enum.any?(pids, &known?(&1, known, depth - 1))
        {:ancestors, pids} -> Enum.any?(pids, &(&1 in known))
      end
  end

  # A task below a supervisor from `setup/0` still belongs to the input that asked for it.
  defp origin(pid) do
    dictionary =
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} -> dictionary
        nil -> []
      end

    case {dictionary[:"$callers"], dictionary[:"$ancestors"]} do
      {[_ | _] = callers, _} -> {:callers, pids(callers)}
      {_, [_ | _] = ancestors} -> {:ancestors, pids(ancestors)}
      _ -> {:ancestors, []}
    end
  end

  defp pids(list) do
    for entry <- list,
        pid = if(is_atom(entry), do: Process.whereis(entry), else: entry),
        is_pid(pid),
        do: pid
  end
end
