defmodule Kabeam.CLI do
  @moduledoc false
  # What the `mix fuzz.*` tasks have in common.

  @limits [timeout: :integer, memory: :integer]

  def parse!(argv, switches \\ []) do
    parsed = OptionParser.parse!(argv, strict: switches ++ @limits)
    Mix.Task.run("app.config")
    parsed
  end

  @doc "Loads `fuzz/support/` and `fuzz/NAME.exs`. Returns the target and the options for `Kabeam.Engine`."
  def load(name) do
    check_target(name)
    load_support()
    load_target(name)
  end

  @doc "The names of all targets."
  def targets, do: for(path <- Path.wildcard("fuzz/*.exs"), do: Path.basename(path, ".exs"))

  @doc "Like `load/1`, when `fuzz/support/` is loaded already."
  def load_target(name) do
    path = Path.join("fuzz", name <> ".exs")

    target =
      path
      |> Code.compile_file()
      |> Enum.find_value(fn {module, _} ->
        if function_exported?(module, :__kabeam__, 0), do: module
      end)

    unless target, do: Mix.raise("#{path} has no module with `use Kabeam.Target`")

    {target,
     [
       modules: modules(target, path),
       name: name,
       seeds_dir: Path.join(["fuzz", "seeds", name]),
       corpus_dir: Path.join(["fuzz", "corpus", name]),
       artifact_dir: Path.join(["fuzz", "artifacts", name])
     ]}
  end

  defp check_target(name) do
    path = Path.join("fuzz", name <> ".exs")
    unless File.exists?(path), do: Mix.raise("#{path} not found. Create it: mix fuzz.add #{name}")
  end

  # Unlike `Code.require_file/1`, the order of the files does not matter.
  @doc "Compiles `fuzz/support/`."
  def load_support do
    paths = Path.wildcard("fuzz/support/**/*.{ex,exs}")

    with [_ | _] <- paths,
         {:error, _, _} <- Kernel.ParallelCompiler.compile(paths, return_diagnostics: true),
         do: Mix.raise("could not compile fuzz/support")
  end

  @doc "Expands directories to the files in them."
  def files(paths) do
    Enum.flat_map(paths, fn path ->
      cond do
        File.dir?(path) -> Kabeam.Engine.list_dir(path)
        File.regular?(path) -> [path]
        true -> Mix.raise("#{path} not found")
      end
    end)
  end

  defp modules(target, path) do
    case Keyword.fetch(target.__kabeam__(), :instrument) do
      {:ok, entries} ->
        entries |> check_exist(path) |> Enum.flat_map(&expand(&1, path)) |> Enum.uniq()

      :error ->
        app_modules()
    end
  end

  defp expand({:app, app}, path) do
    Application.load(app)

    Application.spec(app, :modules) ||
      Mix.raise("#{path}: no such application in :instrument: #{inspect(app)}")
  end

  defp expand(module, _path), do: [module]

  # Skipping a misspelled or renamed module would look like a clean run without findings.
  defp check_exist(entries, path) do
    case Enum.filter(entries, &(is_atom(&1) and :code.which(&1) == :non_existing)) do
      [] ->
        entries

      missing ->
        names = Enum.map_join(missing, ", ", &inspect/1)
        Mix.raise("#{path}: no such module in :instrument: #{names}")
    end
  end

  defp app_modules do
    app = Mix.Project.config()[:app]
    Application.load(app)
    Application.spec(app, :modules) || Mix.raise("no modules in #{inspect(app)}; set :instrument")
  end
end
