defmodule Kabeam.Setup do
  @moduledoc false
  # Keeps what the target's `setup/0` starts alive between runs.
  #
  # `setup/0` runs in a process of its own. A server it starts with `start_link`
  # is linked to that process, so when an input crashes the server, the fuzzer
  # survives, can report the input, and calls `setup/0` again for the next one.
  #
  # The same happens if a server is still busy after a hang. It would let every other
  # input hang as well, also while the finding is minimized.

  alias Kabeam.{MemoryGuard, Runner}

  # How long processes have to end by themselves, in milliseconds. As long as a supervisor
  # gives its children.
  @patience 5_000
  # The same if one of them is busy, which may never end.
  @grace 200

  # Where a server waits for messages.
  @behaviours [:gen_server, :gen_statem, :gen_event]

  defstruct [:target, :allow, :after_setup, :guard, :pid, :ref, links: []]

  @doc """
  Calls `setup/0`, if the target has it, then `fun`. Inside `fun`, use `run/3`
  instead of `Kabeam.Runner.run/3`. `after_setup` follows every call of `setup/0`.

  The option `:memory` also limits every process that starts in the meantime, as the
  target may start some. Only `setup/0` and what it starts, also later, are left out.
  """
  def with_setup(target, opts, after_setup, fun) do
    allow = Runner.allowed(target)
    state = start(%__MODULE__{target: target, allow: allow, after_setup: after_setup})
    guard = MemoryGuard.start(Runner.heap_limit(opts).size)
    put(%{state | guard: guard})

    try do
      fun.()
    after
      MemoryGuard.stop(guard)
      stop(Process.delete(__MODULE__))
    end
  end

  @doc """
  Like `Kabeam.Runner.run/3`, and also detects a crash of what `setup/0` started.
  If that is still busy after a hang, it is ended and started again by the next run.
  """
  def run(target, data, opts) do
    state = started()
    result = Runner.run(target, data, [allow: state.allow] ++ opts)

    case settle(state, unfinished?(result)) do
      {:down, reason} when result == :ok -> Runner.exited(reason, state.allow)
      _ -> result
    end
  end

  @doc """
  What the target's `describe/1` says about `data`, or why it failed, as text. nil if it has
  none. It can use what `setup/0` starts, also after a crash or a hang.
  """
  def describe(target, data, opts) do
    if function_exported?(target, :describe, 1) do
      with :ok <- ready() do
        {status, text} = Runner.describe(target, data, opts)
        # It may do the same to a server as the input that it describes.
        settle(Process.get(__MODULE__), status == :failed)
        text
      end
    end
  end

  @doc "Like `describe/3`, but outside of `with_setup/4`."
  def describe_alone(target, data, opts) do
    if function_exported?(target, :describe, 1) do
      try do
        with_setup(target, opts, fn -> :ok end, fn -> describe(target, data, opts) end)
      catch
        kind, reason -> failure(kind, reason, __STACKTRACE__)
      end
    end
  end

  @doc """
  Calls `setup/0` again if that is needed. Returns `:ok`, or a message if it failed, as a
  finding must be reported in any case. The next run then raises the error.
  """
  def ready do
    started()
    :ok
  catch
    kind, reason -> failure(kind, reason, __STACKTRACE__)
  end

  defp failure(kind, reason, stack),
    do: "(setup/0 failed: #{Exception.format_banner(kind, reason, stack)})"

  defp started do
    state = Process.get(__MODULE__)
    if state.pid, do: state, else: put(restart(state))
  end

  # Must follow everything that may use a server, so that the next one finds it in order:
  # one that has crashed or `busy?` is gone when this returns. It is started again only
  # when it is needed, after the caller has collected the coverage.
  # Returns `:ok`, or `{:down, reason}` if something that `setup/0` started has crashed.
  defp settle(state, busy?) do
    # `setup/0` can be slow, so leave servers alone that have nothing to do with the hang.
    # What is not linked would not be started again.
    if busy? and is_pid(state.pid) and state.links != [] and
         Enum.any?(state.links ++ descendants(state.pid), &busy?/1) do
      finish(state, true)
      :ok
    else
      with {:down, reason} <- exit_reason(state) do
        finish(state, timeout?(reason))
        {:down, reason}
      end
    end
  end

  # Whether a server does something else than to wait for the next message. This is also
  # true for a process that is not a server, as it cannot be told what that waits for.
  defp busy?(pid) do
    case Process.info(pid, [:current_function, :message_queue_len]) do
      [current_function: {:erlang, :hibernate, _}, message_queue_len: 0] -> false
      [current_function: {module, _, _}, message_queue_len: 0] -> module not in @behaviours
      nil -> false
      _ -> true
    end
  end

  # Afterwards nothing is left of what `setup/0` has started, so it can run again.
  # Servers can clean up, such as remove a lock, unless they are `busy?`.
  defp finish(%{pid: host, ref: ref, links: links} = state, busy?) do
    if ref, do: Process.demonitor(ref, [:flush])
    send(host, {__MODULE__, :stop})
    pids = [host | links] ++ Enum.filter(descendants(host), &below?(&1, host, links))

    if busy? do
      await_exit(pids, @grace)
      # Not a supervisor that waits for a busy server: it still has to end the others.
      kill_all(Enum.filter(pids, &(busy?(&1) and not supervisor?(&1))))
    end

    await_exit(pids, @patience)
    # A process that is not linked does not notice any of this.
    kill_all([host | links])
    kill_descendants(host)
    put(%{state | pid: nil, ref: nil, links: []})
  end

  # Whether the one that was started by the host, and has started `pid`, is linked.
  defp below?(pid, host, links) do
    case pid |> ancestors() |> Enum.take_while(&(&1 != host)) |> List.last(pid) do
      name when is_atom(name) -> Process.whereis(name) in links
      top -> top in links
    end
  end

  defp supervisor?(pid) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {_, {:supervisor, _, _}} <- List.keyfind(dictionary, :"$initial_call", 0),
         do: true,
         else: (_ -> false)
  end

  # Whether a server may still be working on the input.
  defp unfinished?({:crash, kind, _, _}) when kind in [:timeout, :killed], do: true
  defp unfinished?({:crash, :exit, reason, _}), do: timeout?(reason)
  defp unfinished?(_result), do: false

  # `GenServer.call/3` has a timeout of its own. If a server calls another one, it fails with
  # that, and its own caller with `{reason, {module, function, args}}` around it. In a server
  # that ends, there is a stack around it.
  defp timeout?({:timeout, {_, _, _}}), do: true
  defp timeout?({reason, {module, _, _}}) when is_atom(module), do: timeout?(reason)
  defp timeout?({reason, stack}) when is_list(stack), do: timeout?(reason)
  defp timeout?(_reason), do: false

  defp put(state) do
    Process.put(__MODULE__, state)
    state
  end

  defp restart(state) do
    MemoryGuard.pause(state.guard, fn -> start(state) end)
  end

  defp start(%{target: target} = state) do
    state =
      if function_exported?(target, :setup, 0),
        do: spawn_host(state),
        else: %{state | pid: :none}

    state.after_setup.()
    state
  end

  defp spawn_host(%{target: target} = state) do
    parent = self()
    tag = make_ref()
    {pid, ref} = spawn_monitor(fn -> host(parent, tag, target) end)

    receive do
      {^tag, :ready, links} ->
        %{state | pid: pid, ref: ref, links: links}

      {^tag, :failed, kind, reason, stack, links} ->
        finish(%{state | pid: pid, ref: ref, links: links}, false)
        :erlang.raise(kind, reason, stack)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        # What was linked got a signal to end, but is not known any more.
        finish(%{state | pid: pid, ref: nil, links: descendants(pid)}, true)
        raise "setup/0 of #{inspect(target)} failed: #{Exception.format_exit(reason)}"
    end
  end

  defp host(parent, tag, target) do
    parent_ref = Process.monitor(parent)

    try do
      target.setup()
    catch
      kind, reason ->
        send(parent, {tag, :failed, kind, reason, __STACKTRACE__, links()})
        # Also ends what it has started so far.
        exit(:shutdown)
    else
      _ ->
        send(parent, {tag, :ready, links()})
        wait(parent_ref)
    end
  end

  defp links do
    {:links, links} = Process.info(self(), :links)
    Enum.filter(links, &is_pid/1)
  end

  defp wait(parent_ref) do
    receive do
      {:DOWN, ^parent_ref, _, _, _} -> exit(:shutdown)
      {__MODULE__, :stop} -> exit(:shutdown)
      _ -> wait(parent_ref)
    end
  end

  defp exit_reason(%{pid: :none}), do: :ok

  defp exit_reason(%{ref: ref, links: links} = state) do
    # A dead link takes the host down too, but its exit signal may still be on the way.
    alive = Enum.filter(links, &Process.alive?/1)

    receive do
      {:DOWN, ^ref, :process, _, reason} -> {:down, reason}
    after
      if(alive == links, do: 0, else: 100) ->
        # It ended normally, or the host traps exits.
        if alive != links, do: put(%{state | links: alive})
        :ok
    end
  end

  defp stop(%{pid: pid} = state) when is_pid(pid) do
    finish(state, false)
    Process.delete(__MODULE__)
  end

  defp stop(_state), do: :ok

  # A process below a supervisor is not linked to the host, and survives the supervisor if
  # it traps exits. Supervisors may start others until they are gone, so look again.
  defp kill_descendants(host) do
    case descendants(host) do
      [] ->
        :ok

      pids ->
        kill_all(pids)
        kill_descendants(host)
    end
  end

  defp descendants(host), do: Enum.filter(Process.list(), &descendant?(&1, host))

  # OTP processes know who started them, and who started those.
  defp descendant?(pid, host), do: host in ancestors(pid)

  # The nearest one first, as pids or names.
  defp ancestors(pid) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {_, ancestors} when is_list(ancestors) <- List.keyfind(dictionary, :"$ancestors", 0),
         do: ancestors,
         else: (_ -> [])
  end

  defp kill_all(pids) do
    Enum.each(pids, &Process.exit(&1, :kill))
    await_exit(pids, @patience)
  end

  # Names must be free again before `setup/0` can start the same servers.
  defp await_exit(pids, patience) do
    deadline = System.monotonic_time(:millisecond) + patience

    for ref <- Enum.map(pids, &Process.monitor/1) do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end
end
