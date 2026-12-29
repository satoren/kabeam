defmodule Kabeam.Jobs do
  @moduledoc false
  # Runs several `mix fuzz.run` in their own OS processes. They share inputs and the
  # signatures of findings only through files, so neither the counters, the atom table
  # nor a crash of the whole VM in one worker affects the others.

  # Set in workers, to the directory for `Kabeam.Known`.
  @env "KABEAM_WORKER"
  # The same, to the file for `Kabeam.Journal`.
  @journal_env "KABEAM_JOURNAL"

  @doc """
  Runs one worker per `{label, args}` and prefixes its output with the label.

  Unless `keep_going?`, the first worker that fails stops the others.
  Returns whether any of them failed.

  With `on_death`, workers keep a `Kabeam.Journal`. If the VM of one dies while it runs an
  input, this is called with the input, and returns what to print about it.
  """
  def run(workers, keep_going?, on_death \\ nil) do
    mix = System.find_executable("mix") || Mix.raise("--jobs needs `mix` in the PATH")

    # Only for this run: a bug that comes back after a fix must be reported again.
    dir = Path.join([Mix.Project.build_path(), "kabeam", "known-#{System.pid()}"])
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    # Telling a worker to stop that is just exiting closes its port with :epipe, which
    # would kill this process. `loop/3` handles it instead.
    trap_exit? = Process.flag(:trap_exit, true)

    try do
      ports =
        for {{label, args}, index} <- Enum.with_index(workers), into: %{} do
          journal = if on_death, do: Path.join(dir, "input-#{index}")
          {open(mix, args, dir, journal), %{label: label, journal: journal, stopped?: false}}
        end

      loop(ports, %{keep_going?: keep_going?, on_death: on_death}, false)
    after
      Process.flag(:trap_exit, trap_exit?)
      File.rm_rf!(dir)
    end
  end

  def worker?, do: known_dir() != nil

  @doc "In a worker: the directory for the signatures of findings. Otherwise nil."
  def known_dir, do: System.get_env(@env)

  @doc "In a worker that shall keep one: the path for `Kabeam.Journal`. Otherwise nil."
  def journal, do: System.get_env(@journal_env)

  @doc "In a worker: exits as soon as the parent says so or is gone."
  def watch_parent do
    if System.get_env(@env) do
      spawn(fn ->
        IO.read(:stdio, :line)
        System.halt(0)
      end)
    end

    :ok
  end

  defp open(mix, args, dir, journal) do
    # Idle schedulers of one worker should not busy-wait on the cores of another.
    flags = String.trim("#{System.get_env("ERL_FLAGS")} +sbwt none")
    env = [{@env, dir}, {"MIX_ENV", to_string(Mix.env())}, {"ERL_FLAGS", flags}]
    env = for {key, value} <- env, do: {to_charlist(key), to_charlist(value)}
    env = [{to_charlist(@journal_env), if(journal, do: to_charlist(journal), else: false)} | env]

    Port.open(
      {:spawn_executable, mix},
      [:binary, :exit_status, :stderr_to_stdout, line: 65_536, args: args, env: env]
    )
  end

  defp loop(ports, _opts, failed?) when ports == %{}, do: failed?

  defp loop(ports, opts, failed?) do
    receive do
      {port, {:data, {eol, line}}} when is_map_key(ports, port) ->
        IO.binwrite(["[#{ports[port].label}] ", line, if(eol == :eol, do: "\n", else: "")])
        loop(ports, opts, failed?)

      {port, {:exit_status, status}} when is_map_key(ports, port) ->
        {worker, ports} = Map.pop!(ports, port)
        # Not one that was told to stop, which also leaves its journal behind. Any status is
        # possible, as the target may call `System.halt/1`.
        input = if worker.journal && not worker.stopped?, do: Kabeam.Journal.read(worker.journal)
        failed_now? = status > 0 or input != nil

        # 1 is a finding, which the worker has already reported.
        if status > 1 or input != nil,
          do: IO.puts("[#{worker.label}] ** worker died with status #{status}")

        if input, do: IO.puts("[#{worker.label}] #{opts.on_death.(input)}")

        ports = if failed_now? and not opts.keep_going?, do: stop_all(ports), else: ports
        loop(ports, opts, failed? or failed_now?)

      # Without an exit status before it: the worker was gone when it was told to stop.
      {:EXIT, port, _reason} when is_map_key(ports, port) ->
        loop(Map.delete(ports, port), opts, failed?)
    end
  end

  defp stop_all(ports) do
    for {port, worker} <- ports, into: %{} do
      stop(port)
      {port, %{worker | stopped?: true}}
    end
  end

  defp stop(port) do
    Port.command(port, "stop\n")
  rescue
    # It has just exited by itself.
    ArgumentError -> true
  end
end
