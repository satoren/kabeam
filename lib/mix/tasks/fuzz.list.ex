defmodule Mix.Tasks.Fuzz.List do
  @shortdoc "Lists the fuzz targets"
  @moduledoc "Lists the targets in `fuzz/`, with the number of saved inputs. Usage: `mix fuzz.list`"

  use Mix.Task

  @impl true
  def run([]) do
    case Path.wildcard("fuzz/*.exs") do
      [] -> Mix.shell().info("No targets. Create one: mix fuzz.add NAME")
      paths -> Enum.each(paths, &print(Path.basename(&1, ".exs")))
    end
  end

  def run(_), do: Mix.raise("Usage: mix fuzz.list")

  defp print(name) do
    [corpus, artifacts] =
      for dir <- ["corpus", "artifacts"],
          do: length(Kabeam.Engine.list_dir(Path.join(["fuzz", dir, name])))

    Mix.shell().info("#{name}  corpus: #{corpus}  artifacts: #{artifacts}")
  end
end
