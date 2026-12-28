defmodule Kabeam.Setup do
  @moduledoc false
  # Keeps what the target's `setup/0` starts alive between runs.
  #
  # `setup/0` runs in a process of its own. A server it starts with `start_link`
  # is linked to that process, so when an input crashes the server, the fuzzer
  # survives, can report the input, and calls `setup/0` again for the next one.

  alias Kabeam.Runner

  defstruct [:target, :allow, :after_setup, :pid, :ref, links: []]

  @doc """
  Calls `setup/0`, if the target has it, then `fun`. Inside `fun`, use `run/3`
  instead of `Kabeam.Runner.run/3`. `after_setup` follows every call of `setup/0`.
  """
  def with_setup(target, after_setup, fun) do
    allow = Runner.allowed(target)
    put(start(%__MODULE__{target: target, allow: allow, after_setup: after_setup}))

    try do
      fun.()
    after
      stop(Process.delete(__MODULE__))
    end
  end

  @doc "Like `Kabeam.Runner.run/3`, and also detects a crash of what `setup/0` started."
  def run(target, data, opts) do
    state = Process.get(__MODULE__)
    state = if state.pid, do: state, else: put(start(state))
    result = Runner.run(target, data, [allow: state.allow] ++ opts)

    case exit_reason(state) do
      nil ->
        result

      {:down, reason} ->
        await_exit(state.links)
        # Started again by the next run, after the caller has collected the coverage.
        put(%{state | pid: nil})
        if result == :ok, do: Runner.exited(reason, state.allow), else: result
    end
  end

  defp put(state) do
    Process.put(__MODULE__, state)
    state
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
      kind, reason -> send(parent, {tag, :failed, kind, reason, __STACKTRACE__})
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
