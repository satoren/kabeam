defmodule Mix.Tasks.Fuzz.Tmin do
  @shortdoc "Minimizes a failing input"
  @moduledoc """
  Shrinks one input while it keeps failing in the same way.

      mix fuzz.tmin NAME INPUT_FILE [--timeout MS] [--memory MB]

  The result is saved next to the other artifacts; INPUT_FILE is not changed.
  `mix fuzz.run` already does this, but only for a limited time, which hangs and
  memory blowups often exceed. For a hang, every attempt that still hangs takes
  the whole timeout, so a small `--timeout` helps.
  """

  use Mix.Task

  @impl true
  def run(argv) do
    case Kabeam.CLI.parse!(argv) do
      {opts, [name, input]} ->
        {target, defaults} = Kabeam.CLI.load(name)
        data = File.read!(input)

        case Kabeam.Engine.minimize(target, data, opts ++ defaults) do
          :ok ->
            Mix.raise("#{input} does not fail")

          {smaller, crash, path, note} ->
            report(data, smaller, crash, path)
            if note, do: Mix.shell().info(note)
            # Last, as `setup/0` runs once more, and may be slow.
            description = Kabeam.Setup.describe_alone(target, smaller, opts)
            if description, do: Mix.shell().info(description)
        end

      _ ->
        Mix.raise("Usage: mix fuzz.tmin NAME INPUT_FILE [options]")
    end
  end

  defp report(data, smaller, crash, path) do
    Mix.shell().info(Kabeam.Runner.format(crash))
    Mix.shell().info("#{byte_size(data)} -> #{byte_size(smaller)} bytes: #{inspect(smaller)}")
    Mix.shell().info("saved: #{path}")
  end
end
