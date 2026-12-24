defmodule Kabeam.Target do
  @moduledoc """
  Defines a fuzz target.

      defmodule Fuzz.Parser do
        use Kabeam.Target, instrument: [MyApp.Parser], allow: [ArgumentError]

        @impl true
        def fuzz(data), do: MyApp.Parser.parse(data)
      end

  Options:

    * `:instrument` - modules whose branches guide the fuzzer.
      Defaults to every module of the current Mix application.
    * `:allow` - exception modules that are expected and not reported.
  """

  @callback fuzz(data :: binary) :: any
  @callback setup() :: any
  @optional_callbacks setup: 0

  defmacro __using__(opts) do
    quote do
      @behaviour Kabeam.Target
      def __kabeam__, do: unquote(opts)
    end
  end
end
