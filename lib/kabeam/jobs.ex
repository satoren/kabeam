defmodule Kabeam.Jobs do
  @moduledoc false
  # Runs several `mix fuzz.run` in their own OS processes. They share inputs and the
  # signatures of findings only through files, so neither the counters, the atom table
  # nor a crash of the whole VM in one worker affects the others.

  # Set in workers, to the directory for `Kabeam.Known`.
  @env "KABEAM_WORKER"

  @doc """
  Runs one worker per element of `list_of_args` and prefixes their output.

  Unless `keep_going?`, the first worker that fails stops the others.
  Returns whether any of them failed.
  """
  def run(list_of_args, keep_going?) do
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
        for {args, number} <- Enum.with_index(list_of_args, 1), into: %{} do
          {open(mix, args, dir), number}
        end

      loop(ports, keep_going?, false)
    after
      Process.flag(:trap_exit, trap_exit?)
      File.rm_rf!(dir)
    end
  end

  @doc "In a worker: the directory for the signatures of findings. Otherwise nil."
  def known_dir, do: System.get_env(@env)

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

  defp open(mix, args, dir) do
    # Idle schedulers of one worker should not busy-wait on the cores of another.
    flags = String.trim("#{System.get_env("ERL_FLAGS")} +sbwt none")
    env = [{@env, dir}, {"MIX_ENV", to_string(Mix.env())}, {"ERL_FLAGS", flags}]
    env = for {key, value} <- env, do: {to_charlist(key), to_charlist(value)}

    Port.open(
      {:spawn_executable, mix},
      [:binary, :exit_status, :stderr_to_stdout, line: 65_536, args: args, env: env]
    )
  end

  defp loop(ports, _keep_going?, failed?) when ports == %{}, do: failed?

  defp loop(ports, keep_going?, failed?) do
    receive do
      {port, {:data, {eol, line}}} when is_map_key(ports, port) ->
        IO.binwrite(["[#{ports[port]}] ", line, if(eol == :eol, do: "\n", else: "")])
        loop(ports, keep_going?, failed?)

      {port, {:exit_status, status}} when is_map_key(ports, port) ->
        {number, ports} = Map.pop!(ports, port)
        # 1 is a finding, which the worker has already reported.
        if status > 1, do: IO.puts("[#{number}] ** worker died with status #{status}")
        if status > 0 and not keep_going?, do: Enum.each(Map.keys(ports), &stop/1)
        loop(ports, keep_going?, failed? or status > 0)

      # Without an exit status before it: the worker was gone when it was told to stop.
      {:EXIT, port, _reason} when is_map_key(ports, port) ->
        loop(Map.delete(ports, port), keep_going?, failed?)
    end
  end

  defp stop(port) do
    Port.command(port, "stop\n")
  rescue
    # It has just exited by itself.
    ArgumentError -> true
  end
end
