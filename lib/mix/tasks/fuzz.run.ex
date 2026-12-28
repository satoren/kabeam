defmodule Mix.Tasks.Fuzz.Run do
  @shortdoc "Runs a fuzz target"
  @moduledoc """
  Fuzzes `fuzz/NAME.exs`, or replays saved inputs.

      mix fuzz.run NAME [options]
      mix fuzz.run --all --max-time 60
      mix fuzz.run NAME fuzz/artifacts/NAME/error-0123456789abcdef
      mix fuzz.run NAME fuzz/seeds/NAME fuzz/corpus/NAME fuzz/artifacts/NAME

  Fuzzing starts from `fuzz/seeds/NAME`, which is only read, and `fuzz/corpus/NAME`,
  where new inputs are saved. Files in `fuzz/support/` are compiled first.

  With `--all`, every target is fuzzed, one after the other, each in a VM of its own.
  `--max-time` or `--runs` is required, and applies to each target. A finding ends the
  run of its target only, or not even that with `--keep-going`.

  Given files or directories, each input runs once without mutation. Use this to
  check a fix, or as a regression test in CI.

  Options:

    * `--max-time SECONDS`, `--runs N` - when to stop (default: first finding)
    * `--timeout MS` - limit per input (default 1000)
    * `--memory MB` - memory limit per input (default 256), and per process that it
      starts. Large binaries of the input's own process count from OTP 27 on.
      0 is no limit
    * `--max-len BYTES` - largest generated input (default 4096)
    * `--seed N` - random seed
    * `--all` - fuzz all targets
    * `--jobs N` - fuzz in N processes that share the corpus (default 1)
    * `--dict FILE` - extra tokens, see `Kabeam.Dictionary` (default: `fuzz/NAME.dict`, if present)
    * `--keep-going` - do not stop at the first finding (a leak of atoms or processes always stops)

  With `--jobs`, `--runs` is the total of all processes. Only the first process that
  finds a bug minimizes and reports it.

  Exits with status 1 when something was found or an input failed.
  """

  use Mix.Task

  @switches [
    max_time: :integer,
    runs: :integer,
    max_len: :integer,
    seed: :integer,
    dict: :string,
    jobs: :integer,
    keep_going: :boolean,
    all: :boolean
  ]

  @impl true
  def run(argv) do
    {opts, args} = Kabeam.CLI.parse!(argv, @switches)
    {all?, opts} = Keyword.pop(opts, :all, false)

    case args do
      [] when all? -> fuzz_all(opts)
      [name] when not all? -> fuzz_one(name, opts)
      [name | inputs] when not all? -> replay(name, Kabeam.CLI.files(inputs), opts)
      _ -> Mix.raise("Usage: mix fuzz.run NAME [INPUT...] [options], or mix fuzz.run --all")
    end
  end

  defp fuzz_one(name, opts) do
    case pop_jobs(opts) do
      {1, opts} ->
        fuzz(name, opts)

      {jobs, opts} ->
        # Report mistakes in the target or the dictionary once, not once per process.
        Kabeam.CLI.load(name)
        dictionary(name, opts[:dict])
        if fuzz_parallel(name, opts, jobs, & &1), do: exit({:shutdown, 1})
    end
  end

  defp fuzz_all(opts) do
    unless opts[:max_time] || opts[:runs], do: Mix.raise("--all needs --max-time or --runs")
    {jobs, opts} = pop_jobs(opts)
    names = Kabeam.CLI.targets()
    if names == [], do: Mix.raise("No targets. Create one: mix fuzz.add NAME")

    # Not in this VM, where each target would leave instrumented modules and atoms behind.
    failed =
      Enum.filter(names, fn name ->
        fuzz_parallel(name, opts, jobs, &if(jobs == 1, do: name, else: "#{name} #{&1}"))
      end)

    Mix.shell().info("#{length(names)} targets, #{length(failed)} failed")

    if failed != [] do
      Mix.shell().error("Failed: #{Enum.join(failed, ", ")}")
      exit({:shutdown, 1})
    end
  end

  defp pop_jobs(opts) do
    {jobs, opts} = Keyword.pop(opts, :jobs, 1)
    if jobs < 1, do: Mix.raise("--jobs must be at least 1")
    {jobs, opts}
  end

  # Returns whether it failed.
  defp fuzz_parallel(name, opts, jobs, label) do
    seed = opts[:seed] || :rand.uniform(1_000_000_000)
    runs = opts[:runs]

    workers =
      for index <- 0..(jobs - 1) do
        opts = Keyword.put(opts, :seed, seed + index)
        opts = if runs, do: Keyword.put(opts, :runs, div(runs + index, jobs)), else: opts
        {label.(index + 1), ["fuzz.run", name | OptionParser.to_argv(opts)]}
      end

    Kabeam.Jobs.run(workers, opts[:keep_going] || false)
  end

  defp fuzz(name, opts) do
    Kabeam.Jobs.watch_parent()
    {target, defaults} = Kabeam.CLI.load(name)
    {file, opts} = Keyword.pop(opts, :dict)
    extra = [dict: dictionary(name, file), known_dir: Kabeam.Jobs.known_dir()]
    result = Kabeam.Engine.run(target, opts ++ extra ++ defaults)
    if result.findings != [], do: exit({:shutdown, 1})
  end

  defp dictionary(name, nil) do
    path = Path.join("fuzz", name <> ".dict")
    if File.exists?(path), do: dictionary(name, path), else: []
  end

  defp dictionary(_name, path), do: path |> File.read!() |> Kabeam.Dictionary.parse()

  defp replay(name, inputs, opts) do
    {target, _} = Kabeam.CLI.load(name)

    failed =
      Kabeam.Setup.with_setup(target, opts, fn -> :ok end, fn ->
        Enum.count(inputs, &fails?(target, &1, opts))
      end)

    if length(inputs) != 1, do: Mix.shell().info("#{length(inputs)} inputs, #{failed} failed")
    if failed > 0, do: exit({:shutdown, 1})
  end

  defp fails?(target, input, opts) do
    data = File.read!(input)

    case Kabeam.Setup.run(target, data, opts) do
      :ok ->
        Mix.shell().info("OK: #{input}")
        false

      crash ->
        Mix.shell().error("FAILED: #{input}\n#{Kabeam.Runner.format(crash)}")
        description = Kabeam.Setup.describe(target, data, opts)
        if description, do: Mix.shell().error(description)
        true
    end
  end
end
