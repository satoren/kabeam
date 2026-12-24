defmodule Mix.Tasks.Fuzz.Run do
  @shortdoc "Runs a fuzz target"
  @moduledoc """
  Fuzzes `fuzz/NAME.exs`, or replays saved inputs.

      mix fuzz.run NAME [options]
      mix fuzz.run NAME fuzz/artifacts/NAME/error-0123456789abcdef
      mix fuzz.run NAME fuzz/corpus/NAME fuzz/artifacts/NAME

  Given files or directories, each input runs once without mutation. Use this to
  check a fix, or as a regression test in CI.

  Options:

    * `--max-time SECONDS`, `--runs N` - when to stop (default: first finding)
    * `--timeout MS` - limit per input (default 1000)
    * `--memory MB` - heap limit per input (default 256)
    * `--max-len BYTES` - largest generated input (default 4096)
    * `--seed N` - random seed
    * `--dict FILE` - extra tokens, see `Kabeam.Dictionary` (default: `fuzz/NAME.dict`, if present)
    * `--keep-going` - do not stop at the first finding (an atom leak always stops)

  Exits with status 1 when something was found or an input failed.
  """

  use Mix.Task

  @switches [
    max_time: :integer,
    runs: :integer,
    max_len: :integer,
    seed: :integer,
    dict: :string,
    keep_going: :boolean
  ]

  @impl true
  def run(argv) do
    case Kabeam.CLI.parse!(argv, @switches) do
      {opts, [name]} -> fuzz(name, opts)
      {opts, [name | inputs]} -> replay(name, Kabeam.CLI.files(inputs), opts)
      _ -> Mix.raise("Usage: mix fuzz.run NAME [INPUT...] [options]")
    end
  end

  defp fuzz(name, opts) do
    {target, defaults} = Kabeam.CLI.load(name)
    {file, opts} = Keyword.pop(opts, :dict)
    result = Kabeam.Engine.run(target, opts ++ [dict: dictionary(name, file)] ++ defaults)
    if result.findings != [], do: exit({:shutdown, 1})
  end

  defp dictionary(name, nil) do
    path = Path.join("fuzz", name <> ".dict")
    if File.exists?(path), do: dictionary(name, path), else: []
  end

  defp dictionary(_name, path), do: path |> File.read!() |> Kabeam.Dictionary.parse()

  defp replay(name, inputs, opts) do
    {target, _} = Kabeam.CLI.load(name)
    if function_exported?(target, :setup, 0), do: target.setup()

    failed =
      Enum.count(inputs, fn input ->
        case Kabeam.Runner.run(target, File.read!(input), opts) do
          :ok ->
            Mix.shell().info("OK: #{input}")
            false

          crash ->
            Mix.shell().error("FAILED: #{input}\n#{Kabeam.Runner.format(crash)}")
            true
        end
      end)

    if length(inputs) != 1, do: Mix.shell().info("#{length(inputs)} inputs, #{failed} failed")
    if failed > 0, do: exit({:shutdown, 1})
  end
end
