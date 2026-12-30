defmodule Kabeam.Setup do
  @moduledoc false
  # Keeps what the target's `setup/0` starts alive between runs.
  #
  # `setup/0` runs in a process of its own. A server it starts with `start_link`
  # is linked to that process, so when an input crashes the server, the fuzzer
  # survives, can report the input, and calls `setup/0` again for the next one.
  #
  # The same happens if a server is still busy after a hang. It would let every other
  # input hang as well, also while the finding is minimized. This includes the servers of
  # the applications that `setup/0` has started.
  #
  # Processes that an input leaves behind may fail when other inputs run already. So this
  # also remembers which input they come from.

  alias Kabeam.{Journal, MemoryGuard, Runner, Watch}

  # How long processes have to end by themselves, in milliseconds. As long as a supervisor
  # gives its children.
  @patience 5_000
  # The same if one of them is busy, which may never end.
  @grace 200

  # Where a server waits for messages.
  @behaviours [:gen_server, :gen_statem, :gen_event]

  # How often to look whether processes have ended, in milliseconds.
  @interval 5
  # Remember up to twice this many bytes of inputs that may have left something behind.
  @left_size 16_000_000
  # Each one may take as much memory as an input may. So look at the memory of all of them after
  # this many runs that leave something, and wait if it is more than this many times the limit.
  @left_runs 8
  @left_memory 4
  # What an entry takes in addition to the input, roughly.
  @entry_size 100
  # Processes of the start are gone by then, in milliseconds. Until then, look more closely.
  @settle 100

  # `apps` are the applications that `setup/0` has started, the last one first.
  # `existing` are the processes after that. `left` has the inputs of processes that may have
  # started others, `older` those before them, and `left_size` is that of `left`.
  # `limit` is the option `:memory` in bytes, and `memory` what was in use after `setup/0`.
  # `late` are crashes that came too late for the result of their input.
  defstruct [
    :target,
    :allow,
    :after_setup,
    :guard,
    :watch,
    :journal,
    :limit,
    :pid,
    :ref,
    links: [],
    apps: [],
    existing: [],
    count: 0,
    settled: 0,
    memory: 0,
    left: %{},
    older: %{},
    left_size: 0,
    late: []
  ]

  @doc """
  Calls `setup/0`, if the target has it, then `fun`. Inside `fun`, use `run/3`
  instead of `Kabeam.Runner.run/3`. `after_setup` follows every call of `setup/0`.

  The option `:memory` also limits every process that starts in the meantime, as the
  target may start some. Only `setup/0` and what it starts, also later, are left out.

  With the option `:journal`, a path, the current input is always in this file. It is
  removed at the end, unless the VM dies.
  """
  def with_setup(target, opts, after_setup, fun) do
    options = target.__kabeam__()
    allow = Runner.allowed_by(options)
    state = start(%__MODULE__{target: target, allow: allow, after_setup: after_setup})
    words = Runner.heap_limit(opts).size
    guard = MemoryGuard.start(words)
    watch = if Keyword.get(options, :unlinked, false), do: Watch.start()
    journal = Journal.open(opts[:journal])
    limit = if words > 0, do: words * :erlang.system_info(:wordsize)
    put(baseline(%{state | guard: guard, watch: watch, journal: journal, limit: limit}))

    try do
      fun.()
    after
      Journal.close(journal)
      MemoryGuard.stop(guard)
      Watch.stop(watch)
      strays()
      stop(Process.delete(__MODULE__))
    end
  end

  @doc """
  Like `Kabeam.Runner.run/3`, and also detects a crash of what `setup/0` started.
  If that is still busy after a hang, it is ended and started again by the next run.

  A failure of a process that `data` has started counts, too, if it is known by then. With
  the option `:await`, this waits for all of them to end, for up to `:timeout` milliseconds.
  Otherwise see `late/0`.
  """
  def run(target, data, opts) do
    state = started()
    Journal.write(state.journal, data)
    before = if opts[:await], do: Process.list()
    opts = [allow: state.allow, watch: state.watch] ++ opts
    {result, pid} = Runner.run_in_process(target, data, opts)
    state = remember(state, pid, data)

    result =
      case settle(state, unfinished?(result)) do
        {:down, reason} when result == :ok -> Runner.exited(reason, state.allow)
        _ -> result
      end

    strays =
      cond do
        before && result == :ok -> await(before, deadline(opts), pid)
        too_much_left?(state) -> await(state.existing, deadline(opts), nil)
        true -> strays()
      end

    if strays == [], do: result, else: assign(strays, pid, result)
  end

  @doc "Whether crashes of processes that are not linked are findings."
  def watching?, do: Process.get(__MODULE__).watch != nil

  @doc "Returns `[{data, crash}]` for failures that `run/3` noticed after it had run `data`."
  def late do
    case Process.get(__MODULE__) do
      %{late: []} ->
        []

      %{late: late} = state ->
        put(%{state | late: []})
        Enum.reverse(late)
    end
  end

  @doc "Waits for the processes that inputs have left behind, like the option `:await`. Then see `late/0`."
  def await_left(opts) do
    state = Process.get(__MODULE__)

    if state.watch != nil or state.left != %{} or state.older != %{},
      do: state.existing |> await(deadline(opts), nil) |> assign(nil, :ok)

    :ok
  end

  @doc """
  What the target's `describe/1` says about `data`, or why it failed, as text. nil if it has
  none. It can use what `setup/0` starts, also after a crash or a hang.
  """
  def describe(target, data, opts) do
    if function_exported?(target, :describe, 1) do
      with :ok <- ready() do
        Journal.write(Process.get(__MODULE__).journal, data)
        {status, text} = Runner.describe(target, data, opts)
        # It may do the same to a server as the input that it describes.
        settle(Process.get(__MODULE__), status == :failed)
        # Those of earlier inputs count, but not what this has done.
        assign(strays(), nil, :ok)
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
    if state.pid, do: state, else: put(baseline(restart(state)))
  end

  ## Processes that inputs leave behind

  defp baseline(state) do
    existing = Process.list()
    memory = :erlang.memory(:processes)
    settled = now() + @settle
    %{state | existing: existing, count: length(existing), settled: settled, memory: memory}
  end

  defp too_much_left?(%{limit: limit, left: left} = state) do
    limit != nil and left != %{} and rem(map_size(left), @left_runs) == 0 and
      :erlang.memory(:processes) - state.memory > limit * @left_memory
  end

  # Asking for the number of processes is fast, unlike to look where they come from.
  defp remember(state, pid, data) do
    {more?, state} = more_processes(state)
    %{left: left, older: older} = state

    cond do
      more? ->
        size = state.left_size + byte_size(data) + @entry_size

        if size > @left_size,
          do: put(%{state | left: %{pid => data}, older: left, left_size: 0}),
          else: put(%{state | left: Map.put(left, pid, data), left_size: size})

      left == %{} and older == %{} ->
        state

      true ->
        # Nothing is left, but the last failure may still be on its way.
        put(%{state | left: %{}, older: left, left_size: 0})
    end
  end

  # Whether there are others than the `existing` ones. One of those may have ended, such as the
  # last of what `setup/0` did. By the number alone, one that an input has left would then not
  # be noticed, or be forgotten. As this can happen at any time, look only once.
  defp more_processes(%{count: count} = state) do
    running = :erlang.system_info(:process_count)
    left? = state.left != %{} or state.older != %{}

    cond do
      running > count ->
        {true, state}

      running < count or left? or now() < state.settled ->
        present = Process.list()
        more = present -- state.existing
        {more != [], put(%{state | count: length(present) - length(more)})}

      true ->
        {false, state}
    end
  end

  defp deadline(opts), do: now() + Keyword.get(opts, :timeout, 1_000)
  defp now, do: System.monotonic_time(:millisecond)

  # Waits until all processes but those in `before` have ended, or one that the input in `pid`
  # has started has failed. Returns all failures in the meantime.
  defp await(before, deadline, pid) do
    new = Process.list() -- before
    if new == [], do: Watch.sync(Process.get(__MODULE__).watch)
    strays = strays()

    if new == [] or now() >= deadline or Enum.any?(strays, fn {pids, _, _} -> pid in pids end) do
      strays
    else
      Process.sleep(@interval)
      strays ++ await(before, deadline, pid)
    end
  end

  # From `Kabeam.MemoryGuard` and `Kabeam.Watch`, which knows the input.
  defp strays do
    receive do
      {Kabeam.Stray, pids, crash} -> [{pids, crash, nil} | strays()]
      {Kabeam.Stray, pids, crash, data} -> [{pids, crash, data} | strays()]
    after
      0 -> []
    end
  end

  # Returns the result of the input that ran in `pid`, and keeps those of others for `late/0`.
  defp assign(strays, pid, result) do
    state = Process.get(__MODULE__)

    {result, late} =
      Enum.reduce(strays, {result, state.late}, fn {pids, crash, data}, {result, late} ->
        crash = with {:exit, reason} <- crash, do: Runner.exited(reason, state.allow)

        cond do
          crash == :ok -> {result, late}
          pid in pids -> {worst(result, crash), late}
          data = data || origin(state, pids) -> {result, [{data, crash} | late]}
          # It is not known where it comes from, so this one is the best guess.
          pid != nil -> {worst(result, crash), late}
          true -> {result, late}
        end
      end)

    if late != state.late, do: put(%{state | late: late})
    result
  end

  defp origin(state, pids),
    do: Enum.find_value(pids, &(Map.get(state.left, &1) || Map.get(state.older, &1)))

  # What else fails because a process was killed is our fault.
  defp worst({:crash, :killed, :child, _} = result, _crash), do: result
  defp worst(_result, {:crash, :killed, _, _} = crash), do: crash
  defp worst(:ok, crash), do: crash
  defp worst(result, _crash), do: result

  ## Servers

  # Must follow everything that may use a server, so that the next one finds it in order:
  # one that has crashed or `busy?` is gone when this returns. It is started again only
  # when it is needed, after the caller has collected the coverage.
  # Returns `:ok`, or `{:down, reason}` if something that `setup/0` started has crashed.
  defp settle(state, busy?) do
    # `setup/0` can be slow, so leave servers alone that have nothing to do with the hang.
    # What is not linked would not be started again.
    # An application that is not busy goes on, as it can take long to start.
    busy_app? = busy? and Enum.any?(app_processes(state.apps), &busy?/1)

    if busy_app? or
         (busy? and is_pid(state.pid) and state.links != [] and
            Enum.any?(state.links ++ descendants(state.pid), &busy?/1)) do
      finish(state, true, busy_app?)
      :ok
    else
      with {:down, reason} <- exit_reason(state) do
        busy? = timeout?(reason)
        finish(state, busy?, busy? and Enum.any?(app_processes(state.apps), &busy?/1))
        {:down, reason}
      end
    end
  end

  # Whether a server does something else than to wait for the next message. This is also
  # true for a process that is not a server, as it cannot be told what that waits for.
  defp busy?(pid) do
    case Process.info(pid, [:current_function, :message_queue_len]) do
      [current_function: {:erlang, :hibernate, _}, message_queue_len: 0] -> false
      [current_function: {:application_master, _, _}, message_queue_len: _] -> false
      [current_function: {module, _, _}, message_queue_len: 0] -> module not in @behaviours
      nil -> false
      _ -> true
    end
  end

  # Afterwards nothing is left of what `setup/0` has started, so it can run again.
  # Servers can clean up, such as remove a lock, unless they are `busy?`.
  # Applications are only stopped with `apps?`.
  defp finish(%{pid: host, ref: ref, links: links} = state, busy?, apps?) do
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
    if apps?, do: Enum.each(state.apps, &stop_app/1)
    apps = if apps?, do: [], else: state.apps
    put(%{state | pid: nil, ref: nil, links: [], apps: apps})
  end

  defp stop_app(app) do
    {_, ref} = spawn_monitor(fn -> Application.stop(app) end)

    # Its supervisor may wait forever for a busy server. It is killed after the supervisor
    # was told to end, so that it is not started again.
    unless stopped?(ref, @grace) do
      kill_all(Enum.filter(app_processes([app]), &(busy?(&1) and not supervisor?(&1))))

      unless stopped?(ref, @patience) do
        kill_all(app_processes([app]))
        stopped?(ref, @patience)
        Process.demonitor(ref, [:flush])
      end
    end
  end

  defp stopped?(ref, patience) do
    receive do
      {:DOWN, ^ref, _, _, _} -> true
    after
      patience -> false
    end
  end

  # Every process of an application has its master as the group leader, however it was started.
  defp app_processes([]), do: []

  defp app_processes(apps) do
    masters = for app <- apps, pid = master(app), do: pid

    for pid <- Process.list(),
        {:group_leader, leader} <- [Process.info(pid, :group_leader)],
        leader in masters,
        do: pid
  end

  defp master(app) do
    with pid when not is_pid(pid) <- :application_controller.get_master(app), do: nil
  end

  defp started_apps, do: for({app, _, _} <- Application.started_applications(), do: app)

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
    before = started_apps()
    {pid, ref} = spawn_monitor(fn -> host(parent, tag, target) end)

    receive do
      {^tag, :ready, links} ->
        %{
          state
          | pid: pid,
            ref: ref,
            links: links,
            apps: (started_apps() -- before) ++ state.apps
        }

      {^tag, :failed, kind, reason, stack, links} ->
        apps = (started_apps() -- before) ++ state.apps
        finish(%{state | pid: pid, ref: ref, links: links, apps: apps}, false, true)
        :erlang.raise(kind, reason, stack)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        # What was linked got a signal to end, but is not known any more.
        apps = (started_apps() -- before) ++ state.apps
        finish(%{state | pid: pid, ref: nil, links: descendants(pid), apps: apps}, true, true)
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
    finish(state, false, true)
    Process.delete(__MODULE__)
  end

  # After a crash, before `setup/0` was needed again.
  defp stop(%{apps: apps}), do: Enum.each(apps, &stop_app/1)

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
