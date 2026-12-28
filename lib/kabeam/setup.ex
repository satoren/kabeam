defmodule Kabeam.Setup do
  @moduledoc false
  # Keeps what the target's `setup/0` starts alive between runs.
  #
  # `setup/0` runs in a process of its own. A server it starts with `start_link`
  # is linked to that process, so when an input crashes the server, the fuzzer
  # survives, can report the input, and calls `setup/0` again for the next one.
  #
  # The same happens after a hang. The server may still be busy with that input, and
  # would let every other one hang as well, also while the finding is minimized.

  alias Kabeam.{MemoryGuard, Runner}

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
  After a hang, that is killed and started again by the next run.
  """
  def run(target, data, opts) do
    state = started()
    result = Runner.run(target, data, [allow: state.allow] ++ opts)

    # Without a server there is nothing that may be busy, and `setup/0` can be slow.
    if is_pid(state.pid) and state.links != [] and unfinished?(result) do
      kill(state)
      put(%{state | pid: nil})
      result
    else
      check_exit(state, result)
    end
  end

  @doc "Like `Kabeam.Runner.describe/3`, with what `setup/0` starts, also after a crash or a hang."
  def describe(target, data, opts) do
    if function_exported?(target, :describe, 1) do
      with :ok <- ready(), do: Runner.describe(target, data, opts)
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

  defp check_exit(state, result) do
    case exit_reason(state) do
      nil ->
        result

      {:down, reason} ->
        unless timeout?(reason), do: await_exit(state.links)
        # One that is busy does not notice that the others are gone.
        kill(state)
        # Started again by the next run, after the caller has collected the coverage.
        put(%{state | pid: nil})
        if result == :ok, do: Runner.exited(reason, state.allow), else: result
    end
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
    MemoryGuard.pause(state.guard, fn ->
      state = start(state)
      {state, Enum.filter([state.pid | state.links], &is_pid/1)}
    end)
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

      {^tag, :failed, kind, reason, stack} ->
        Process.demonitor(ref, [:flush])
        :erlang.raise(kind, reason, stack)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        raise "setup/0 of #{inspect(target)} failed: #{Exception.format_exit(reason)}"
    end
  end

  defp host(parent, tag, target) do
    parent_ref = Process.monitor(parent)

    try do
      target.setup()
    catch
      kind, reason ->
        send(parent, {tag, :failed, kind, reason, __STACKTRACE__})
        # Also ends what it has started so far.
        exit(:shutdown)
    else
      _ ->
        {:links, links} = Process.info(self(), :links)
        send(parent, {tag, :ready, Enum.filter(links, &is_pid/1)})
        wait(parent_ref)
    end
  end

  defp wait(parent_ref) do
    receive do
      {:DOWN, ^parent_ref, _, _, _} -> exit(:shutdown)
      {__MODULE__, :stop} -> exit(:shutdown)
      _ -> wait(parent_ref)
    end
  end

  defp exit_reason(%{pid: :none}), do: nil

  defp exit_reason(%{ref: ref, links: links} = state) do
    # A dead link takes the host down too, but its exit signal may still be on the way.
    alive = Enum.filter(links, &Process.alive?/1)

    receive do
      {:DOWN, ^ref, :process, _, reason} -> {:down, reason}
    after
      if(alive == links, do: 0, else: 100) ->
        # It ended normally, or the host traps exits.
        if alive != links, do: put(%{state | links: alive})
        nil
    end
  end

  defp stop(%{pid: pid, ref: ref, links: links}) when is_pid(pid) do
    send(pid, {__MODULE__, :stop})

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> await_exit(links)
    end
  end

  defp stop(_state), do: :ok

  # A process that hangs does not react to anything else.
  defp kill(%{pid: pid, ref: ref, links: links}) do
    Process.demonitor(ref, [:flush])
    kill_all([pid | links])
    kill_descendants(pid)
  end

  # A process below a supervisor is not linked to the host, and survives the supervisor if
  # it traps exits. Supervisors may start others until they are gone, so look again.
  defp kill_descendants(host) do
    case Enum.filter(Process.list(), &descendant?(&1, host)) do
      [] ->
        :ok

      pids ->
        kill_all(pids)
        kill_descendants(host)
    end
  end

  # OTP processes know who started them, and who started those.
  defp descendant?(pid, host) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {_, [_ | _] = ancestors} <- List.keyfind(dictionary, :"$ancestors", 0),
         do: host in ancestors,
         else: (_ -> false)
  end

  defp kill_all(pids) do
    Enum.each(pids, &Process.exit(&1, :kill))
    await_exit(pids)
  end

  # Names must be free again before `setup/0` can start the same servers.
  defp await_exit(pids) do
    for ref <- Enum.map(pids, &Process.monitor/1) do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        1_000 -> Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end
end
