defmodule Kabeam.Target do
  @moduledoc """
  Defines a fuzz target.

      defmodule Fuzz.Parser do
        use Kabeam.Target, instrument: [MyApp.Parser], allow: [ArgumentError]

        @impl true
        def fuzz(data), do: MyApp.Parser.parse(data)
      end

  An optional `setup/0` runs once before fuzzing, for example to start a server
  with `start_link`. If an input crashes that server, it is reported and `setup/0`
  runs again, so it must be able to run more than once. After an input that hangs, the
  server is killed and started again in the same way, as it may still be busy. This does
  not include what is not linked to `setup/0`, such as an application that it starts.

  An optional `describe/1` shows what an input means to the target. It is called
  when an input is reported, and matters most when `fuzz/1` turns the bytes into
  something else. A string is printed as it is, anything else with `inspect/2`:

      def fuzz(data), do: data |> edits() |> Enum.reduce(MyApp.Buffer.new(), &MyApp.Buffer.apply/2)

      @impl true
      def describe(data), do: edits(data)

  Options, which are evaluated when fuzzing starts, not for every input:

    * `:instrument` - modules whose branches guide the fuzzer.
      `{:app, name}` stands for every module of an application, such as a dependency:
      `[{:app, :my_app}, {:app, :jason}]`.
      Defaults to every module of the current Mix application. It is an error if one
      does not exist. One that cannot be instrumented is reported as skipped.
    * `:allow` - exception modules that are expected and not reported.
  """

  @callback fuzz(data :: binary) :: any
  @callback setup() :: any
  @callback describe(data :: binary) :: String.t() | term
  @optional_callbacks setup: 0, describe: 1

  defmacro __using__(opts) do
    quote do
      @behaviour Kabeam.Target
      def __kabeam__, do: unquote(opts)
    end
  end
end
