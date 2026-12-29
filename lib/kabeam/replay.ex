defmodule Kabeam.Replay do
  @moduledoc """
  Replays saved inputs in `mix test`, so that a bug that was fixed stays fixed.

      # test/fuzz_test.exs
      defmodule MyApp.FuzzTest do
        use ExUnit.Case
        use Kabeam.Replay
      end

  This defines one test per target in `fuzz/`. It runs each file in `fuzz/seeds/NAME`
  and `fuzz/artifacts/NAME` once, without mutation, and fails if any of them does. So
  commit the artifacts of the bugs that you find. The tests have the tag `:fuzz`:

      mix test --only fuzz

  Options:

    * `:targets` - names of the targets, such as `["parser"]` (default: all)
    * `:corpus` - whether to run `fuzz/corpus/NAME` as well (default: false)
    * `:timeout` - limit per input in milliseconds (default: 1000)
    * `:memory` - heap limit per input in MB (default: 256)

  Do not make the test case `async`: `:memory` also limits processes that other tests start
  at the same time.

  Use the limits that you fuzz with, or a hang that was found with a lower one passes.

  Files whose names start with `process_leak-` run several times, and fail if each run leaves
  a process behind for 10 seconds. An `atom_leak-` cannot be checked with one input, as it
  makes the same atoms again: this is printed, and the test passes. A `vm_crash-` ends the VM
  of the tests until the bug is fixed, so its path is printed before it runs.
  """

  alias Kabeam.{CLI, Leak, Runner, Setup}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      {targets, opts} = Kabeam.Replay.targets!(opts)

      for name <- targets do
        # Each input has a limit of its own.
        @tag :fuzz
        @tag timeout: :infinity
        test "fuzz target #{name}" do
          case Kabeam.Replay.run(unquote(name), unquote(opts)) do
            [] -> :ok
            failures -> flunk(Kabeam.Replay.format(failures))
          end
        end
      end
    end
  end

  @doc false
  def targets!(opts) do
    opts = Keyword.validate!(opts, [:targets, :corpus, :timeout, :memory])
    {targets, opts} = Keyword.pop(opts, :targets)
    all = CLI.targets()

    # Without any test, a mistake would look like success.
    if all == [], do: raise(ArgumentError, "no targets in fuzz/. Create one: mix fuzz.add NAME")

    case (targets || all) -- all do
      [] -> {targets || all, opts}
      missing -> raise ArgumentError, "no such targets in fuzz/: #{Enum.join(missing, ", ")}"
    end
  end

  @doc "Runs the saved inputs of a target. Returns `{path, message}` for each that fails."
  def run(name, opts \\ []) do
    target = load(name)
    dirs = if opts[:corpus], do: ["seeds", "artifacts", "corpus"], else: ["seeds", "artifacts"]
    files = Enum.flat_map(dirs, &Kabeam.Files.list(Path.join(["fuzz", &1, name])))

    Setup.with_setup(target, opts, fn -> :ok end, fn ->
      for file <- files,
          note(file, &IO.puts(:stderr, &1)),
          message = failure(target, file, opts),
          do: {file, message}
    end)
  end

  @doc false
  # Tells what the result of `failure/3` does not.
  def note(file, print) do
    case kind(file) do
      :atom_leak -> print.("#{file}: one input is not enough to check for an atom leak")
      :vm_crash -> print.("#{file}: running an input that has ended the VM")
      _ -> :ok
    end

    true
  end

  @doc false
  # Runs the input in `file`. Returns why it fails, or nil. Needs `Kabeam.Setup.with_setup/4`.
  def failure(target, file, opts) do
    data = File.read!(file)

    message =
      case Setup.run(target, data, [await: kind(file) != :process_leak] ++ opts) do
        :ok ->
          if kind(file) == :process_leak and Leak.repeats?(target, data, opts),
            do: "** process leak: each run leaves a process behind"

        crash ->
          Runner.format(crash)
      end

    if message do
      [message, Setup.describe(target, data, opts)] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    end
  end

  # `Kabeam.Engine` and `mix fuzz.run --isolate` name their files like this.
  defp kind(file) do
    case Path.basename(file) do
      "process_leak-" <> _ -> :process_leak
      "atom_leak-" <> _ -> :atom_leak
      "vm_crash-" <> _ -> :vm_crash
      _ -> nil
    end
  end

  @doc false
  def format(failures) do
    details = for {file, message} <- failures, do: "\n\n#{file}\n#{message}"
    "saved inputs that fail: #{length(failures)}#{details}"
  end

  # Tests may run at the same time, but the files must only be compiled once per VM.
  defp load(name) do
    :global.trans({__MODULE__, self()}, fn ->
      # Absolute, as an umbrella project tests several applications in one VM.
      dir = Path.expand("fuzz")
      once({dir, :support}, &CLI.load_support/0)
      once({dir, name}, fn -> name |> CLI.load_target() |> elem(0) end)
    end)
  end

  defp once(key, fun) do
    key = {__MODULE__, key}

    case :persistent_term.get(key, nil) do
      {:ok, value} ->
        value

      nil ->
        value = fun.()
        :persistent_term.put(key, {:ok, value})
        value
    end
  end
end
