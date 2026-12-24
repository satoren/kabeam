defmodule Kabeam.TasksTest do
  # Changes the working directory, the Mix shell and the instrumented modules.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  setup %{tmp_dir: dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    Code.compiler_options(ignore_module_conflict: true)

    on_exit(fn ->
      Mix.shell(shell)
      Code.compiler_options(ignore_module_conflict: false)
    end)

    File.mkdir_p!(Path.join(dir, "fuzz/corpus/toy"))
    target(dir, "nested(data)")
    :ok
  end

  defp target(dir, call) do
    File.write!(Path.join(dir, "fuzz/toy.exs"), """
    defmodule Fuzz.Toy do
      use Kabeam.Target, instrument: [Kabeam.Toy]
      def fuzz(data), do: Kabeam.Toy.#{call}
    end
    """)
  end

  defp seed(dir, name, data), do: File.write!(Path.join([dir, "fuzz/corpus/toy", name]), data)

  # Returns the exit reason (nil if the task returned) and everything it printed.
  defp mix(dir, task, args) do
    File.cd!(dir, fn ->
      parent = self()

      io =
        capture_io(fn ->
          reason =
            try do
              Mix.Task.rerun(task, args)
              nil
            catch
              :exit, reason -> reason
            end

          send(parent, {:reason, reason})
        end)

      assert_received {:reason, reason}
      {reason, IO.iodata_to_binary([io | messages()])}
    end)
  end

  defp messages do
    receive do
      {:mix_shell, _, [message]} -> [message, "\n" | messages()]
    after
      0 -> []
    end
  end

  @moduletag :tmp_dir

  test "fuzz.list", %{tmp_dir: dir} do
    seed(dir, "a", "F")
    assert {nil, "toy  corpus: 1  artifacts: 0\n"} = mix(dir, "fuzz.list", [])
  end

  test "fuzz.run finds a bug, and replays files and directories", %{tmp_dir: dir} do
    assert {{:shutdown, 1}, out} = mix(dir, "fuzz.run", ["toy", "--seed", "1"])
    assert out =~ "FOUND error"

    assert {nil, out} = mix(dir, "fuzz.run", ["toy", "fuzz/corpus/toy"])
    assert out =~ ", 0 failed"

    assert {{:shutdown, 1}, out} =
             mix(dir, "fuzz.run", ["toy", "fuzz/corpus/toy", "fuzz/artifacts/toy"])

    assert out =~ "FAILED: fuzz/artifacts/toy/error-"
    assert out =~ ", 1 failed"

    assert_raise Mix.Error, ~r/nope not found/, fn -> mix(dir, "fuzz.run", ["toy", "nope"]) end
  end

  test "fuzz.run reads fuzz/NAME.dict, or --dict", %{tmp_dir: dir} do
    # Not a literal in the instrumented code, so only a dictionary can find it.
    target(dir, "hashed(data)")
    args = ["toy", "--seed", "1", "--runs", "20000"]
    assert {nil, _} = mix(dir, "fuzz.run", args)

    File.write!(Path.join(dir, "other"), ~S(magic="s3cr3t-t0ken"))
    assert {{:shutdown, 1}, _} = mix(dir, "fuzz.run", args ++ ["--dict", "other"])

    File.rename!(Path.join(dir, "other"), Path.join(dir, "fuzz/toy.dict"))
    assert {{:shutdown, 1}, _} = mix(dir, "fuzz.run", args)
  end

  test "fuzz.cmin deletes only redundant inputs", %{tmp_dir: dir} do
    for {name, data} <- [
          a: "FU",
          b: "FU-long",
          c: "x",
          d: "y-long",
          crash: <<"FUZ", 255>>,
          crash2: <<"FUZ", 254>>
        ],
        do: seed(dir, "#{name}", data)

    assert {nil, out} = mix(dir, "fuzz.cmin", ["toy"])
    assert out =~ "6 -> 4 inputs"
    assert ["a", "c", "crash", "crash2"] = Enum.sort(File.ls!(Path.join(dir, "fuzz/corpus/toy")))
  end

  test "fuzz.cmin does not trust the coverage of a hang", %{tmp_dir: dir} do
    # Both take the same branches, and the hang is the smaller file.
    target(dir, ~S|slow(String.trim_trailing(data, "-"))|)
    seed(dir, "hang", "x1")
    seed(dir, "works", "x---")

    assert {nil, _} = mix(dir, "fuzz.cmin", ["toy", "--timeout", "30"])
    assert ["hang", "works"] = Enum.sort(File.ls!(Path.join(dir, "fuzz/corpus/toy")))
  end

  test "fuzz.tmin shrinks a hang, which fuzz.run does not", %{tmp_dir: dir} do
    target(dir, "hang(data)")
    File.write!(Path.join(dir, "input"), "xabcdefgh")

    assert {nil, out} = mix(dir, "fuzz.tmin", ["toy", "input", "--timeout", "30"])
    assert out =~ ~s(9 -> 1 bytes: "x")
    assert [artifact] = Path.wildcard(Path.join(dir, "fuzz/artifacts/toy/timeout-*"))
    assert File.read!(artifact) == "x"
    assert File.read!(Path.join(dir, "input")) == "xabcdefgh"

    File.write!(Path.join(dir, "fine"), "a")
    assert_raise Mix.Error, ~r/does not fail/, fn -> mix(dir, "fuzz.tmin", ["toy", "fine"]) end
  end

  test "fuzz.coverage lists what the corpus misses", %{tmp_dir: dir} do
    seed(dir, "a", "FU")
    assert {nil, out} = mix(dir, "fuzz.coverage", ["toy"])
    assert out =~ ~r/Kabeam\.Toy  \d+\/\d+ \(\d+%\)/

    line = line_of("defp second(_)")
    assert out =~ "missed second/1: line #{line}\n"
    assert out =~ "missed magic/1: line "
    refute out =~ "__info__"
  end

  defp line_of(text) do
    lines = Path.join(__DIR__, "support/toy.ex") |> File.read!() |> String.split("\n")
    Enum.find_index(lines, &(&1 =~ text)) + 1
  end
end
