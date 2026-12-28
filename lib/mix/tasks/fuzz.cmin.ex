defmodule Mix.Tasks.Fuzz.Cmin do
  @shortdoc "Removes redundant inputs from a corpus"
  @moduledoc """
  Deletes the files in `fuzz/corpus/NAME` that add no coverage, preferring small inputs.

      mix fuzz.cmin NAME [--timeout MS] [--memory MB]

  Files in `fuzz/seeds/NAME` are never deleted. What they cover makes files in the
  corpus redundant. Inputs that crash or hang are always kept.
  """

  use Mix.Task

  @impl true
  def run(argv) do
    case Kabeam.CLI.parse!(argv) do
      {opts, [name]} ->
        {target, defaults} = Kabeam.CLI.load(name)
        files = Kabeam.CLI.files([defaults[:corpus_dir]])
        redundant = Kabeam.Engine.redundant(target, files, opts ++ defaults)
        Enum.each(redundant, &File.rm!/1)
        Mix.shell().info("#{length(files)} -> #{length(files) - length(redundant)} inputs")

      _ ->
        Mix.raise("Usage: mix fuzz.cmin NAME [options]")
    end
  end
end
