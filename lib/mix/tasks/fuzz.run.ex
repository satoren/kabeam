defmodule Mix.Tasks.Fuzz.Run do
  @shortdoc "Runs a fuzz target"
  @moduledoc """
  Fuzzes `fuzz/NAME.exs`, or replays one saved input.

      mix fuzz.run NAME [options]
      mix fuzz.run NAME fuzz/artifacts/NAME/error-0123456789abcdef

  Options:

    * `--max-time SECONDS`, `--runs N` - when to stop (default: first finding)
    * `--timeout MS` - limit per input (default 1000)
    * `--memory MB` - heap limit per input (default 256)
    * `--max-len BYTES` - largest generated input (default 4096)
    * `--seed N` - random seed
    * `--keep-going` - do not stop at the first finding (an atom leak always stops)

  Exits with status 1 when something was found.
  """

  use Mix.Task

  @switches [
    max_time: :integer,
    runs: :integer,
    timeout: :integer,
    memory: :integer,
    max_len: :integer,
    seed: :integer,
    keep_going: :boolean
  ]

  @impl true
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("app.config")

    case args do
      [name] -> fuzz(name, opts)
      [name, input] -> replay(name, input, opts)
      _ -> Mix.raise("Usage: mix fuzz.run NAME [INPUT_FILE] [options]")
    end
  end

  defp fuzz(name, opts) do
    target = load(name)

    result =
      Kabeam.Engine.run(
        target,
        opts ++
          [
            modules: Keyword.get_lazy(target.__kabeam__(), :instrument, &app_modules/0),
            corpus_dir: Path.join(["fuzz", "corpus", name]),
            artifact_dir: Path.join(["fuzz", "artifacts", name])
          ]
      )

    if result.findings != [], do: exit({:shutdown, 1})
  end

  defp replay(name, input, opts) do
    target = load(name)
    data = File.read!(input)
    if function_exported?(target, :setup, 0), do: target.setup()

    case Kabeam.Runner.run(target, data, opts) do
      :ok ->
        Mix.shell().info("OK: #{input} no longer fails")

      crash ->
        Mix.shell().error(Kabeam.Runner.format(crash))
        exit({:shutdown, 1})
    end
  end

  defp load(name) do
    path = Path.join("fuzz", name <> ".exs")
    unless File.exists?(path), do: Mix.raise("#{path} not found. Create it: mix fuzz.add #{name}")

    path
    |> Code.require_file()
    |> Enum.find_value(fn {module, _} ->
      if function_exported?(module, :__kabeam__, 0), do: module
    end) || Mix.raise("#{path} has no module with `use Kabeam.Target`")
  end

  defp app_modules do
    app = Mix.Project.config()[:app]
    Application.load(app)
    Application.spec(app, :modules) || Mix.raise("no modules in #{inspect(app)}; set :instrument")
  end
end
