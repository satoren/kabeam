defmodule Mix.Tasks.Fuzz.Add do
  @shortdoc "Creates a fuzz target"
  @moduledoc "Creates `fuzz/NAME.exs`. Usage: `mix fuzz.add NAME`"

  use Mix.Task

  @impl true
  def run([name]) do
    unless name =~ ~r/\A[a-z][a-z0-9_]*\z/, do: Mix.raise("NAME must be snake_case")

    path = Path.join("fuzz", name <> ".exs")
    if File.exists?(path), do: Mix.raise("#{path} already exists")

    Mix.Generator.create_file(path, """
    defmodule Fuzz.#{Macro.camelize(name)} do
      # instrument: [MyApp.Parser]  only guide by these modules (default: whole app)
      #   {:app, :jason} is every module of an application, such as a dependency
      # allow: [ArgumentError]      exceptions that are expected
      use Kabeam.Target

      @impl true
      def fuzz(data) do
        # Call your code with `data` (a binary). Any raise, exit, throw,
        # hang or memory blowup is reported.
        _ = data
      end
    end
    """)

    Mix.shell().info("Edit #{path}, then run: mix fuzz.run #{name}")
  end

  def run(_), do: Mix.raise("Usage: mix fuzz.add NAME")
end
