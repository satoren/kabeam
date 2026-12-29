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

  defp instrument(dir, modules) do
    path = Path.join(dir, "fuzz/toy.exs")
    File.write!(path, path |> File.read!() |> String.replace("[Kabeam.Toy]", modules))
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
    assert {nil, "toy  seeds: 0  corpus: 1  artifacts: 0\n"} = mix(dir, "fuzz.list", [])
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

  test "a module in :instrument that does not exist is an error", %{tmp_dir: dir} do
    instrument(dir, "[Kabeam.Toy, Kabeam.Nope, :nope]")
    File.write!(Path.join(dir, "input"), "a")

    for {task, args} <- [
          {"fuzz.run", ["--runs", "10"]},
          {"fuzz.run", ["--runs", "10", "--jobs", "2"]},
          {"fuzz.run", ["input"]},
          {"fuzz.tmin", ["input"]},
          {"fuzz.cmin", []},
          {"fuzz.coverage", []}
        ] do
      assert_raise Mix.Error, ~r"fuzz/toy.exs: .*: Kabeam.Nope, :nope$", fn ->
        mix(dir, task, ["toy" | args])
      end
    end
  end

  test "{:app, name} in :instrument stands for its modules", %{tmp_dir: dir} do
    instrument(dir, "[Kabeam.Toy, {:app, :eex}, EEx]")
    {_, out} = mix(dir, "fuzz.run", ["toy", "--runs", "1"])
    [_, both] = Regex.run(~r/branches=(\d+)/, out)

    target(dir, "nested(data)")
    {_, out} = mix(dir, "fuzz.run", ["toy", "--runs", "1"])
    [_, own] = Regex.run(~r/branches=(\d+)/, out)
    assert String.to_integer(both) > String.to_integer(own) + 100

    instrument(dir, "[{:app, :nope}]")

    assert_raise Mix.Error, ~r"fuzz/toy.exs: no such application in :instrument: :nope$", fn ->
      mix(dir, "fuzz.run", ["toy", "--runs", "1"])
    end
  end

  test "a module that cannot be instrumented is reported at the start and the end", %{
    tmp_dir: dir
  } do
    instrument(dir, "[Kabeam.Toy, :lists]")
    assert {nil, out} = mix(dir, "fuzz.run", ["toy", "--runs", "1"])
    skipped = "skipped :lists: :sticky_directory\n"
    assert [_, _, last] = String.split(out, skipped)
    assert last =~ ~r/^#1 cov: .*\n$/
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

  test "fuzz.cmin compares with the seeds and does not delete them", %{tmp_dir: dir} do
    seeds = Path.join(dir, "fuzz/seeds/toy")
    File.mkdir_p!(seeds)
    for name <- ["one", "same"], do: File.write!(Path.join(seeds, name), "FU-long")
    # Not smaller than nothing: a crash says nothing about what works.
    File.write!(Path.join(seeds, "crash"), <<"FUZ", 255>>)
    seed(dir, "covered", "FU")
    seed(dir, "third", "FUZ")

    assert {nil, out} = mix(dir, "fuzz.cmin", ["toy"])
    assert out =~ "2 -> 1 inputs"
    assert ["third"] = File.ls!(Path.join(dir, "fuzz/corpus/toy"))
    assert ["crash", "one", "same"] = Enum.sort(File.ls!(seeds))
  end

  test "fuzz.cmin does not trust the coverage of a hang", %{tmp_dir: dir} do
    # Both take the same branches, and the hang is the smaller file.
    target(dir, ~S|slow(String.trim_trailing(data, "-"))|)
    seed(dir, "hang", "x1")
    seed(dir, "works", "x---")

    assert {nil, _} = mix(dir, "fuzz.cmin", ["toy", "--timeout", "30"])
    assert ["hang", "works"] = Enum.sort(File.ls!(Path.join(dir, "fuzz/corpus/toy")))
  end

  test "fuzz/support is compiled in any order, and describe/1 is printed", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "fuzz/support/deep"))

    File.write!(Path.join(dir, "fuzz/support/a.ex"), """
    defmodule Fuzz.SupportA do
      require Fuzz.SupportB
      def text(data), do: Fuzz.SupportB.wrap(data)
    end
    """)

    File.write!(Path.join(dir, "fuzz/support/deep/b.exs"), """
    defmodule Fuzz.SupportB do
      defmacro wrap(data), do: quote(do: "decoded: " <> unquote(data))
    end
    """)

    File.write!(Path.join(dir, "fuzz/toy.exs"), """
    defmodule Fuzz.Toy do
      use Kabeam.Target, instrument: [Kabeam.Toy]
      def fuzz(data), do: Kabeam.Toy.two_sites(data)
      def describe(data), do: Fuzz.SupportA.text(data)
    end
    """)

    File.write!(Path.join(dir, "input"), "A123x")
    assert {{:shutdown, 1}, out} = mix(dir, "fuzz.run", ["toy", "input"])
    assert out =~ "decoded: A123x"

    assert {nil, out} = mix(dir, "fuzz.tmin", ["toy", "input"])
    assert out =~ "decoded: A\n"

    File.write!(Path.join(dir, "fuzz/support/a.ex"), "defmodule Fuzz.SupportA do")

    capture_io(:stderr, fn ->
      assert_raise Mix.Error, ~r"fuzz/support", fn -> mix(dir, "fuzz.run", ["toy", "input"]) end
    end)
  end

  test "fuzz.tmin shrinks a hang", %{tmp_dir: dir} do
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

  test "fuzz.tmin prints the result if setup/0 then fails", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "fuzz/toy.exs"), """
    defmodule Fuzz.Toy do
      use Kabeam.Target, instrument: [Kabeam.Toy]

      def setup do
        if File.exists?("lock"), do: raise("lock exists")
        File.write!("lock", "")
      end

      def fuzz(data), do: Kabeam.Toy.hang(data)
      def describe(data), do: data
    end
    """)

    File.write!(Path.join(dir, "input"), "xabc")
    assert {nil, out} = mix(dir, "fuzz.tmin", ["toy", "input", "--timeout", "30"])
    assert out =~ ~s(4 -> 1 bytes: "x")
    assert out =~ "saved: "
    assert out =~ "lock exists"
  end

  test "fuzz.tmin says why it could not finish", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "fuzz/toy.exs"), """
    defmodule Fuzz.Toy do
      use Kabeam.Target, instrument: [Kabeam.Toy]

      def setup do
        if File.exists?("lock"), do: raise("lock exists")
        File.write!("lock", "")
        Agent.start_link(fn -> nil end, name: __MODULE__)
      end

      def fuzz(data), do: Agent.get(__MODULE__, fn _ -> Kabeam.Toy.hang(data) end)
    end
    """)

    File.write!(Path.join(dir, "input"), "xabc")
    assert {nil, out} = mix(dir, "fuzz.tmin", ["toy", "input", "--timeout", "30"])
    assert out =~ "saved: "
    assert out =~ ~r/not fully minimized: .*lock exists/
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

  test "fuzz.coverage works with seeds only", %{tmp_dir: dir} do
    assert_raise Mix.Error, ~r/no inputs/, fn -> mix(dir, "fuzz.coverage", ["toy"]) end

    File.mkdir_p!(Path.join(dir, "fuzz/seeds/toy"))
    File.write!(Path.join(dir, "fuzz/seeds/toy/a"), "FU")
    File.rm_rf!(Path.join(dir, "fuzz/corpus"))
    assert {nil, out} = mix(dir, "fuzz.coverage", ["toy"])
    assert out =~ "missed second/1"
  end

  defp line_of(text) do
    lines = Path.join(__DIR__, "support/toy.ex") |> File.read!() |> String.split("\n")
    Enum.find_index(lines, &(&1 =~ text)) + 1
  end
end
