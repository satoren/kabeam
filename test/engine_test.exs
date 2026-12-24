defmodule Kabeam.EngineTest do
  # Instrumentation and counters are global to the VM.
  use ExUnit.Case, async: false

  alias Kabeam.{Engine, Many, Toy}

  defmodule Nested do
    use Kabeam.Target
    def fuzz(data), do: Toy.nested(data)
  end

  defmodule Magic do
    use Kabeam.Target
    def fuzz(data), do: Toy.magic(data)
  end

  defmodule Hang do
    use Kabeam.Target
    def fuzz(data), do: Toy.hang(data)
  end

  defmodule Atoms do
    use Kabeam.Target
    def fuzz(data), do: Toy.atom(data)
  end

  defmodule Safe do
    use Kabeam.Target
    def fuzz(data), do: Toy.safe(data)
  end

  defmodule Allowed do
    use Kabeam.Target, allow: [RuntimeError]
    def fuzz(_data), do: raise("expected")
  end

  defmodule Strict do
    use Kabeam.Target
    def fuzz(data), do: Toy.strict(data)
  end

  defmodule Hashed do
    use Kabeam.Target
    def fuzz(data), do: Toy.hashed(data)
  end

  defmodule Slow do
    use Kabeam.Target
    def fuzz(data), do: Toy.slow(data)
  end

  defmodule TwoSites do
    use Kabeam.Target
    def fuzz(data), do: Toy.two_sites(data)
  end

  defmodule Recursive do
    use Kabeam.Target
    def fuzz(data), do: Toy.recursive(data)
  end

  defmodule LeakAndRaise do
    use Kabeam.Target
    def fuzz(data), do: Toy.leak_and_raise(data)
  end

  defmodule TaskAllowed do
    use Kabeam.Target, allow: [ArgumentError]
    def fuzz(_data), do: Task.await(Task.async(fn -> raise ArgumentError, "expected" end))
  end

  # The caller survives the exit signal, so the error arrives through Task.await.
  defmodule TaskTrapped do
    use Kabeam.Target, allow: [ArgumentError]

    def fuzz(data) do
      Process.flag(:trap_exit, true)
      TaskAllowed.fuzz(data)
    end
  end

  defmodule TaskTwoSites do
    use Kabeam.Target
    def fuzz(data), do: Task.await(Task.async(fn -> Toy.two_sites(data) end))
  end

  defmodule TaskThrow do
    use Kabeam.Target
    def fuzz(_data), do: Task.await(Task.async(fn -> throw(:ball) end))
  end

  defmodule PlainExit do
    use Kabeam.Target, allow: [ArgumentError]
    def fuzz(_data), do: GenServer.call(:kabeam_no_such_process, :hello)
  end

  defp fuzz(target, opts \\ []) do
    Engine.run(target, Keyword.merge([modules: [Toy], seed: 1, runs: 500_000, quiet: true], opts))
  end

  test "coverage leads to a nested bug and the input is minimized" do
    assert %{findings: [%{kind: :error, input: input}]} = fuzz(Nested)
    assert <<"FUZ", n>> = input
    assert n > 200
  end

  test "literals in the code are used as a dictionary" do
    assert %{findings: [%{input: "%MAGIC-HEADER%"}]} = fuzz(Magic)
  end

  test "hangs are reported" do
    assert %{findings: [%{kind: :timeout, input: "x" <> _}]} = fuzz(Hang, timeout: 50)
  end

  test "atom leaks are reported" do
    assert %{findings: [%{kind: :atom_leak}]} = fuzz(Atoms, runs: 20_000)
  end

  test "correct code has no findings" do
    assert %{findings: [], execs: 5_000} = fuzz(Safe, runs: 5_000)
  end

  test "allowed exceptions are ignored" do
    assert %{findings: []} = fuzz(Allowed, runs: 1_000)
  end

  test "keep_going: known crashes do not block the way to a deeper bug" do
    findings = fuzz(Strict, keep_going: true, runs: 100_000).findings
    assert Enum.any?(findings, &match?(%{kind: :throw, input: <<"FUZ", _>>}, &1))
  end

  test "keep_going: a hang does not hide a fast input with the same branches" do
    result = fuzz(Slow, keep_going: true, seeds: ["xx", "x"], runs: 3, timeout: 50)
    assert [%{kind: :timeout, input: "xx"}] = result.findings
    assert "x" in result.corpus
  end

  @tag :tmp_dir
  test "crashing inputs are not written to the corpus", %{tmp_dir: dir} do
    fuzz(TwoSites, seeds: ["A"], corpus_dir: dir)
    refute Enum.any?(File.ls!(dir), &(File.read!(Path.join(dir, &1)) == "A"))
  end

  test "one library function failing at two call sites is two bugs" do
    findings = fuzz(TwoSites, keep_going: true, runs: 20_000).findings
    assert ["A", "B"] = findings |> Enum.map(& &1.input) |> Enum.sort()
  end

  test "one bug at different recursion depths is one finding" do
    seeds = [")", "()", "((()", String.duplicate("(", 50) <> ")"]
    findings = fuzz(Recursive, keep_going: true, seeds: seeds, runs: 20_000).findings
    assert [%{input: ")"}] = findings
  end

  test "a deep recursion is minimized" do
    seeds = [String.duplicate("(", 50) <> ")"]
    assert %{findings: [%{input: ")"}]} = fuzz(Recursive, seeds: seeds)
  end

  test "an atom leak stops the run even with keep_going" do
    result = fuzz(Atoms, keep_going: true, runs: 20_000)
    assert [%{kind: :atom_leak}] = result.findings
    assert result.execs < 20_000
  end

  test "an atom leak is found when every run also crashes" do
    result = fuzz(LeakAndRaise, keep_going: true, runs: 20_000)
    assert [:atom_leak, :error] = result.findings |> Enum.map(& &1.kind) |> Enum.sort()
    assert result.execs < 20_000
  end

  describe "crashes in linked processes" do
    setup do
      %{level: level} = :logger.get_primary_config()
      :logger.set_primary_config(:level, :none)
      on_exit(fn -> :logger.set_primary_config(:level, level) end)
    end

    test "respect :allow" do
      assert %{findings: [], execs: 500} = fuzz(TaskAllowed, runs: 500)
      assert %{findings: [], execs: 500} = fuzz(TaskTrapped, runs: 500)
    end

    test "are reported as the original error, by location" do
      findings = fuzz(TaskTwoSites, keep_going: true, runs: 20_000).findings

      assert [{:error, "A"}, {:error, "B"}] =
               findings |> Enum.map(&{&1.kind, &1.input}) |> Enum.sort()

      assert Enum.all?(findings, &(&1.message =~ "toy.ex"))
    end

    test "keep the thrown value" do
      assert %{findings: [%{kind: :throw, message: message}]} = fuzz(TaskThrow)
      assert message =~ ":ball"
    end

    test "other exits are still exits" do
      assert %{findings: [%{kind: :exit, message: message}]} = fuzz(PlainExit)
      assert message =~ "no process"
    end
  end

  test "the message belongs to the minimized input" do
    assert %{findings: [%{input: "A", message: message}]} = fuzz(TwoSites, seeds: ["Axyz"])
    assert message =~ ~s|binary_to_integer("")|
  end

  test "modules in a sticky directory are skipped" do
    assert %{findings: [_]} = fuzz(Nested, modules: [:string, Toy])
    assert_raise ArgumentError, ~r/sticky_directory/, fn -> fuzz(Nested, modules: [:string]) end
  end

  test "every branch has its own counter, also beyond one block" do
    coverage = Kabeam.Coverage.instrument([Many])
    assert coverage.size == 300

    for n <- 1..300 do
      assert n == Many.f(<<n::16>>)
      assert {true, 1} = Kabeam.Coverage.collect(coverage)
      assert {false, 0} = Kabeam.Coverage.collect(coverage)
      assert n == Enum.count(Kabeam.Coverage.branches(coverage), &elem(&1, 1))
    end
  end

  @tag :tmp_dir
  test "inputs that another process saves are picked up", %{tmp_dir: dir} do
    # Only this input fails, and the engine cannot guess it.
    spawn_link(fn ->
      Process.sleep(500)
      File.write!(Path.join(dir, "from-elsewhere"), "s3cr3t-t0ken")
    end)

    options = [corpus_dir: dir, runs: nil, max_time: 10]
    assert %{findings: [%{message: message}]} = fuzz(Hashed, options)
    assert message =~ "hashed"
  end

  @tag :tmp_dir
  test "corpus and findings are saved", %{tmp_dir: dir} do
    corpus = Path.join(dir, "corpus")
    result = fuzz(Nested, corpus_dir: corpus, artifact_dir: Path.join(dir, "artifacts"))

    assert [%{path: path, input: input}] = result.findings
    assert File.read!(path) == input
    assert File.ls!(corpus) != []
  end
end
