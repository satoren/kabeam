defmodule Mix.Tasks.Fuzz.Run do
  @shortdoc "Runs a fuzz target"
  @moduledoc """
  Fuzzes `fuzz/NAME.exs`, or replays saved inputs.

      mix fuzz.run NAME [options]
      mix fuzz.run NAME fuzz/artifacts/NAME/error-0123456789abcdef
      mix fuzz.run NAME fuzz/seeds/NAME fuzz/corpus/NAME fuzz/artifacts/NAME

  Fuzzing starts from `fuzz/seeds/NAME`, which is only read, and `fuzz/corpus/NAME`,
  where new inputs are saved. Files in `fuzz/support/` are compiled first.

  Given files or directories, each input runs once without mutation. Use this to
  check a fix, or as a regression test in CI.

  Options:

    * `--max-time SECONDS`, `--runs N` - when to stop (default: first finding)
    * `--timeout MS` - limit per input (default 1000)
    * `--memory MB` - heap limit per input (default 256)
    * `--max-len BYTES` - largest generated input (default 4096)
    * `--seed N` - random seed
    * `--jobs N` - fuzz in N processes that share the corpus (default 1)
    * `--dict FILE` - extra tokens, see `Kabeam.Dictionary` (default: `fuzz/NAME.dict`, if present)
    * `--keep-going` - do not stop at the first finding (an atom leak always stops)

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
    keep_going: :boolean
  ]

  @impl true
  def run(argv) do
    case Kabeam.CLI.parse!(argv, @switches) do
      {opts, [name]} ->
        case Keyword.pop(opts, :jobs, 1) do
          {1, opts} -> fuzz(name, opts)
          {jobs, opts} when jobs > 1 -> fuzz_parallel(name, opts, jobs)
          _ -> Mix.raise("--jobs must be at least 1")
        end

      {opts, [name | inputs]} ->
        replay(name, Kabeam.CLI.files(inputs), opts)

      _ ->
        Mix.raise("Usage: mix fuzz.run NAME [INPUT...] [options]")
    end
  end

  defp fuzz_parallel(name, opts, jobs) do
    # Report mistakes in the target or the dictionary once, not once per process.
    Kabeam.CLI.load(name)
    dictionary(name, opts[:dict])

    seed = opts[:seed] || :rand.uniform(1_000_000_000)
    runs = opts[:runs]

    workers =
      for index <- 0..(jobs - 1) do
        opts = Keyword.put(opts, :seed, seed + index)
        opts = if runs, do: Keyword.put(opts, :runs, div(runs + index, jobs)), else: opts
        ["fuzz.run", name | OptionParser.to_argv(opts)]
      end

    if Kabeam.Jobs.run(workers, opts[:keep_going] || false), do: exit({:shutdown, 1})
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
      Kabeam.Setup.with_setup(target, fn -> :ok end, fn ->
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
        description = Kabeam.Runner.describe(target, data, opts)
        if description, do: Mix.shell().error(description)
        true
    end
  end
end
