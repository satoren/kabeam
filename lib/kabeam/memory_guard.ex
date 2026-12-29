defmodule Kabeam.MemoryGuard do
  @moduledoc false
  # Kills processes that the target starts when they exceed the memory limit.
  #
  # A process does not inherit the limit of the one that starts it. A default for the whole
  # VM would also count for what a supervisor from `setup/0` starts again. So the VM tells
  # this process about each large heap, and it looks at where that process comes from.

  @doc "Starts a guard. All processes that exist already, and what they start, are left out."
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
    :erlang.system_monitor(guard.previous)
    Process.unlink(guard.pid)
    Process.exit(guard.pid, :kill)
  end

  defp loop(owner, known) do
    receive do
      {:monitor, pid, :large_heap, _info} ->
        unless left_out?(pid, owner, known), do: Process.exit(pid, :kill)
        loop(owner, known)

      {:leave_out, from, ref, pids} ->
        send(from, ref)
        loop(owner, MapSet.union(known, MapSet.new(pids)))

      _ ->
        loop(owner, known)
    end
  end

  # Whether it is known, or comes from one that is. The owner is known, but also starts the
  # process of every input, so that does not count.
  defp left_out?(pid, owner, known),
    do: pid in known or comes_from?(origins(pid), known, MapSet.new([owner]))

  # Looks at each process once, as all callers of a nested task have callers in common.
  defp comes_from?([], _known, _seen), do: false

  defp comes_from?([pid | rest], known, seen) do
    cond do
      pid in seen -> comes_from?(rest, known, seen)
      pid in known -> true
      true -> comes_from?(origins(pid) ++ rest, known, MapSet.put(seen, pid))
    end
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
