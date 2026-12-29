defmodule Kabeam.ReplayTest do
  # Changes the working directory.
  use ExUnit.Case, async: false

  alias Kabeam.Replay

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    cwd = File.cwd!()
    File.cd!(dir)
    on_exit(fn -> File.cd!(cwd) end)

    # Unique names, as the modules stay loaded.
    id = "R#{System.unique_integer([:positive])}"

    write("fuzz/support/helper.ex", """
    defmodule Fuzz.#{id}.Helper do
      def check("bad" <> _), do: raise("still broken")
      def check("slow"), do: Process.sleep(300)
      def check(_), do: :ok
    end
    """)

    for name <- ["one", "two"] do
      write("fuzz/#{name}.exs", """
      defmodule Fuzz.#{id}.#{Macro.camelize(name)} do
        use Kabeam.Target, instrument: [Kabeam.Toy]
        def fuzz(data), do: Fuzz.#{id}.Helper.check(data)
        def describe(data), do: "described: " <> data
      end
      """)
    end

    {:ok, id: id}
  end

  defp write(path, data) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, data)
  end

  defp define(id, opts \\ []) do
    [{module, _} | _] =
      Code.compile_string("""
      defmodule Kabeam.ReplayTest.#{id} do
        use ExUnit.Case, register: false
        use Kabeam.Replay, #{inspect(opts)}
      end
      """)

    module
  end

  defp names(module), do: module.__ex_unit__().tests |> Enum.map(& &1.name) |> Enum.sort()
  defp call(module, name), do: apply(module, :"test fuzz target #{name}", [%{}])

  test "defines a test per target, which fails with every failing input", %{id: id} do
    write("fuzz/seeds/one/good", "good")
    write("fuzz/artifacts/one/error-1", "bad 1")
    write("fuzz/artifacts/one/error-2", "bad 2")
    write("fuzz/seeds/two/good", "good")

    module = define(id)
    assert [:"test fuzz target one", :"test fuzz target two"] = names(module)
    assert Enum.all?(module.__ex_unit__().tests, &(&1.tags.fuzz and &1.tags.timeout == :infinity))

    error = assert_raise ExUnit.AssertionError, fn -> call(module, "one") end
    assert error.message =~ "saved inputs that fail: 2"
    assert error.message =~ "fuzz/artifacts/one/error-1\n** (RuntimeError) still broken"
    assert error.message =~ "described: bad 2"
    refute error.message =~ "good"

    call(module, "two")
  end

  test "options", %{id: id} do
    write("fuzz/corpus/one/bad", "bad")
    write("fuzz/seeds/two/slow", "slow")

    assert [:"test fuzz target one"] = names(define(id <> "A", targets: ["one"]))
    call(define(id <> "B"), "one")
    assert_raise ExUnit.AssertionError, fn -> call(define(id <> "C", corpus: true), "one") end
    call(define(id <> "D"), "two")

    assert_raise ExUnit.AssertionError, ~r/timeout/, fn ->
      call(define(id <> "E", timeout: 50), "two")
    end
  end

  test "a process leak fails, and an atom leak is not claimed to be fixed", %{id: id} do
    write("fuzz/one.exs", """
    defmodule Fuzz.#{id}.Leaks do
      use Kabeam.Target, instrument: [Kabeam.Toy]
      def fuzz("leak"), do: spawn(fn -> Process.sleep(2_000) end)
      def fuzz("short"), do: spawn(fn -> Process.sleep(50) end)
      def fuzz(_), do: :ok
    end
    """)

    write("fuzz/artifacts/one/process_leak-1", "leak")
    write("fuzz/artifacts/one/process_leak-2", "short")
    write("fuzz/artifacts/one/process_leak-3", "fixed")
    write("fuzz/artifacts/one/atom_leak-1", "atom")

    printed =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert [{"fuzz/artifacts/one/process_leak-1", message}] =
                 Replay.run("one", process_patience: 300)

        assert message =~ "process leak"
      end)

    assert printed =~ "atom_leak-1: one input is not enough"
  end

  test "mistakes are errors, not missing tests", %{id: id} do
    assert_raise ArgumentError, ~r/no such targets in fuzz\/: nope/, fn ->
      define(id, targets: ["one", "nope"])
    end

    assert_raise ArgumentError, ~r/unknown keys/, fn -> define(id, target: "one") end

    File.rm_rf!("fuzz")
    assert_raise ArgumentError, ~r/no targets/, fn -> define(id) end
  end

  test "targets may be loaded at the same time, and are compiled once" do
    write("fuzz/artifacts/one/error-1", "bad")

    warnings =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        results =
          ["one", "two", "one", "two"]
          |> Enum.map(&Task.async(fn -> Replay.run(&1) end))
          |> Task.await_many()

        assert [[{"fuzz/artifacts/one/error-1", _}], [], [_], []] = results
      end)

    refute warnings =~ "redefining"
  end
end
