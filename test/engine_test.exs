defmodule Kabeam.EngineTest do
  # Instrumentation and counters are global to the VM.
  use ExUnit.Case, async: false

  alias Kabeam.{Engine, Many, Toy, ToyChain}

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

  defmodule Computed do
    use Kabeam.Target, instrument: modules(), allow: [RuntimeError]
    def fuzz(_data), do: raise("expected")

    def modules do
      send(Kabeam.EngineTest, :evaluated)
      [Toy]
    end
  end

  defmodule Padded do
    use Kabeam.Target
    def fuzz(data), do: Toy.padded(data, [])
  end

  defmodule Size do
    use Kabeam.Target
    def fuzz(data), do: Toy.padded(data, 100..230)
  end

  defmodule Chain do
    use Kabeam.Target

    def fuzz(data) do
      if Kabeam.Compare.tracing?(), do: :counters.add(:persistent_term.get(__MODULE__), 1, 1)
      ToyChain.start(data)
    end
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

  defmodule FewAtoms do
    use Kabeam.Target
    def fuzz(<<a, b, _::binary>>), do: String.to_atom("few_#{a}_#{rem(b, 8)}")
    def fuzz(_), do: :ok
  end

  defmodule Hangs do
    use Kabeam.Target
    def fuzz(data), do: Toy.hangs(data)
  end

  defmodule Expression do
    use Kabeam.Target
    def fuzz(data), do: Toy.expression(data)
  end

  defmodule Loops do
    use Kabeam.Target
    def fuzz(data), do: Toy.loops(data)
  end

  defmodule Described do
    use Kabeam.Target
    def fuzz(data), do: Toy.two_sites(data)
    def describe("A" <> _), do: [{:insert, 1}, :undo]
    def describe("B" <> _), do: "text " <> <<255>>
  end

  defmodule BadDescribe do
    use Kabeam.Target
    def fuzz(data), do: Toy.two_sites(data)
    def describe("A" <> _), do: raise("oops")
    def describe("B" <> _), do: Process.sleep(:infinity)
  end

  defmodule Uneven do
    use Kabeam.Target

    def fuzz(<<"slow", _::binary>> = data) do
      :counters.add(:persistent_term.get(__MODULE__), 1, 1)
      Process.sleep(5)
      Toy.nested(data)
    end

    def fuzz(data), do: Toy.magic(data)
  end

  # Slow, and fails only when it runs again.
  defmodule Flaky do
    use Kabeam.Target
    def fuzz(""), do: :ok

    def fuzz(data) do
      Process.sleep(5)
      Toy.nested(data)
      counter = :persistent_term.get(__MODULE__)
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 2, do: raise("second run")
    end
  end

  defmodule LargeBinary do
    use Kabeam.Target
    def fuzz("x" <> _), do: "x" |> :binary.copy(100_000_000) |> byte_size()
    def fuzz(data), do: Toy.safe(data)
  end

  defmodule Quote do
    use Kabeam.Target
    def fuzz(<<255, _::binary>> = data), do: raise("bad input: " <> data)
    def fuzz(_), do: :ok
  end

  defmodule SeesArtifacts do
    use Kabeam.Target

    def fuzz("crash" <> _) do
      {pid, dir} = :persistent_term.get(__MODULE__)
      send(pid, {:artifacts, File.ls!(dir)})
      raise "crash"
    end

    def fuzz(_), do: :ok
  end

  # Every shorter input hangs.
  defmodule SlowShrink do
    use Kabeam.Target
    def fuzz(data) when byte_size(data) == 300, do: raise("long")
    def fuzz(""), do: :ok
    def fuzz(_), do: Process.sleep(:infinity)
  end

  # Hangs the first times, whatever the input is.
  defmodule Busy do
    use Kabeam.Target

    def fuzz("x" <> _) do
      if :counters.get(:persistent_term.get(__MODULE__), 1) > 0 do
        :counters.sub(:persistent_term.get(__MODULE__), 1, 1)
        Process.sleep(:infinity)
      end
    end

    def fuzz(_), do: :ok

    def hangs(count) do
      counter = :counters.new(1, [])
      :counters.put(counter, 1, count)
      :persistent_term.put(__MODULE__, counter)
    end
  end

  defmodule BlowUp do
    use Kabeam.Target
    def fuzz(data), do: Toy.blow_up(data)
  end

  defmodule Later do
    use Kabeam.Target, unlinked: true, allow: [ArgumentError]
    def fuzz(data), do: Kabeam.ToyLater.fail_later(data)
  end

  defmodule LaterAfterSetup do
    use Kabeam.Target, unlinked: true, allow: [ArgumentError]
    def setup, do: for(_ <- 1..40, do: spawn(fn -> Process.sleep(:rand.uniform(4)) end))
    def fuzz(data), do: Kabeam.ToyLater.fail_later(data)
  end

  defmodule WithServer do
    use Kabeam.Target
    def setup, do: Kabeam.ToyServer.start_link()
    def fuzz(data), do: Kabeam.ToyServer.handle(data)
  end

  defmodule SetupCoverage do
    use Kabeam.Target
    def setup, do: Toy.nested("FU")
    def fuzz(""), do: :ok
    def fuzz(data), do: Toy.nested(data)
  end

  defmodule WithBusyServer do
    use Kabeam.Target
    def setup, do: Kabeam.BusyServer.start_link()
    def fuzz(data), do: Kabeam.BusyServer.handle(data)
  end

  defmodule WithSupervisor do
    use Kabeam.Target
    def setup, do: Kabeam.BusyServer.start_supervised()
    def fuzz(data), do: Kabeam.BusyServer.handle(data)
  end

  defmodule WithCallTimeout do
    use Kabeam.Target
    def setup, do: Kabeam.BusyServer.start_link()
    def fuzz(data), do: Kabeam.BusyServer.handle(data, 50)
  end

  defmodule BigTask do
    use Kabeam.Target
    def fuzz("B" <> _), do: Task.await(Task.async(fn -> length(Enum.to_list(1..5_000_000)) end))
    def fuzz(data), do: Toy.safe(data)
  end

  defmodule BigSetup do
    use Kabeam.Target
    def setup, do: Agent.start_link(fn -> Enum.to_list(1..5_000_000) end, name: __MODULE__)
    def fuzz("stop"), do: Process.sleep(:infinity)
    def fuzz(_data), do: Agent.get(__MODULE__, &hd/1)
  end

  defmodule Processes do
    use Kabeam.Target

    def fuzz(data) do
      Toy.safe(data)
      parent = Process.whereis(Kabeam.EngineTest)

      spawn(fn ->
        ref = Process.monitor(parent)
        receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
      end)
    end
  end

  defmodule ShortProcesses do
    use Kabeam.Target

    def fuzz(data) do
      Toy.safe(data)
      for _ <- 1..20, do: spawn(fn -> Process.sleep(2_500) end)
    end
  end

  # The first server only passes on what the second one hangs with.
  defmodule WithNestedCall do
    use Kabeam.Target

    def setup do
      {:ok, _} = Kabeam.BusyServer.start_link()
      {:ok, _} = Agent.start_link(fn -> nil end, name: __MODULE__)
    end

    def fuzz("CAST" <> data) do
      Agent.cast(__MODULE__, fn _ -> Kabeam.BusyServer.handle(data, 50) end)
      Process.sleep(100)
    end

    def fuzz(data), do: Agent.get(__MODULE__, fn _ -> Kabeam.BusyServer.handle(data, 50) end)
  end

  defmodule DescribeWithServer do
    use Kabeam.Target
    def setup, do: Agent.start_link(fn -> "from the server" end, name: __MODULE__)
    def fuzz(_data), do: Process.sleep(:infinity)
    def describe(_data), do: Agent.get(__MODULE__, & &1)
  end

  # The worker is started again while an input runs.
  defmodule BigWorker do
    use Kabeam.Target

    def setup do
      start = {Agent, :start_link, [fn -> Enum.to_list(1..5_000_000) end, [name: __MODULE__]]}
      Supervisor.start_link([%{id: :worker, start: start}], strategy: :one_for_one)
    end

    def fuzz("K") do
      Process.exit(Process.whereis(__MODULE__), :kill)
      Process.sleep(1_000)
    end

    def fuzz("B"),
      do: Task.await(Task.async(fn -> length(Enum.to_list(1..5_000_000)) end))

    def fuzz(_data), do: Agent.get(__MODULE__, &hd/1)
  end

  # Its server cannot be started twice.
  defmodule SetupOnce do
    use Kabeam.Target

    def setup do
      if :persistent_term.get(__MODULE__), do: raise("lock exists")
      :persistent_term.put(__MODULE__, true)
      Agent.start_link(fn -> nil end, name: __MODULE__)
    end

    def fuzz("HH"), do: Agent.get(__MODULE__, fn _ -> Process.sleep(:infinity) end)
    def fuzz(data), do: Toy.safe(data)
  end

  defmodule SetupWithoutServer do
    use Kabeam.Target
    def setup, do: send(Kabeam.EngineTest, :setup)
    def fuzz("H"), do: Process.sleep(:infinity)
    def fuzz(_data), do: :ok
  end

  defmodule LeakAndCrash do
    use Kabeam.Target

    def fuzz(data) do
      for _ <- 1..200, do: Processes.fuzz(data)
      # Every byte is needed, so minimizing takes many runs.
      if byte_size(data) >= 150, do: raise("crash")
    end
  end

  defmodule ExistingAtom do
    use Kabeam.Target
    def fuzz(data), do: Toy.existing_atom(data)
  end

  defmodule BadSetup do
    use Kabeam.Target
    def setup, do: raise("no database")
    def fuzz(_), do: :ok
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

  test "atoms that the code matches or compares with are in the dictionary" do
    dict = Kabeam.Coverage.instrument([Toy]).dict
    for name <- ~w(compared listed member matched), do: assert("kabeam_#{name}" in dict)
    refute "kabeam_returned" in dict
    refute "Elixir.ArgumentError" in dict
    refute "ok" in dict

    assert %{findings: [%{input: "kabeam_matched"}]} = fuzz(ExistingAtom)
  end

  test "hangs are reported" do
    assert %{findings: [%{kind: :timeout, input: "x" <> _}]} = fuzz(Hang, timeout: 50)
  end

  test "atom leaks are reported" do
    assert %{findings: [%{kind: :atom_leak}]} = fuzz(Atoms, runs: 200_000)
  end

  describe "a process leak" do
    setup do
      # What is left ends with this process.
      {pid, ref} = spawn_monitor(fn -> Process.sleep(:infinity) end)
      Process.register(pid, __MODULE__)

      on_exit(fn ->
        Process.exit(pid, :kill)
        wait_for_processes(1_000)
      end)

      %{ref: ref}
    end

    test "stops the run even with keep_going" do
      opts = [runs: 50_000, keep_going: true, process_patience: 200]
      assert %{findings: [finding], execs: execs} = fuzz(Processes, opts)
      assert %{kind: :process_leak, message: message} = finding
      assert message =~ "processes are left"
      assert execs < 20_000
    end

    test "is noticed while a crash is minimized" do
      input = String.duplicate("x", 150)
      opts = [seeds: [input], keep_going: true, process_patience: 200, runs: 10_000]
      before = :erlang.system_info(:process_count)
      kinds = fuzz(LeakAndCrash, opts).findings |> Enum.map(& &1.kind) |> Enum.sort()
      assert [:error, :process_leak] = kinds
      assert :erlang.system_info(:process_count) - before < 15_000
    end

    test "is noticed by minimize/3" do
      input = String.duplicate("x", 150)
      opts = [modules: [Toy], process_patience: 200]
      before = :erlang.system_info(:process_count)
      assert {_, {:crash, :error, _, _}, nil, note} = Engine.minimize(LeakAndCrash, input, opts)
      assert note =~ "too many processes"
      assert :erlang.system_info(:process_count) - before < 15_000
    end
  end

  defp wait_for_processes(max) do
    if :erlang.system_info(:process_count) > max do
      Process.sleep(20)
      wait_for_processes(max)
    end
  end

  test "processes that end by themselves are not a leak" do
    assert %{findings: []} = fuzz(ShortProcesses, runs: 2_000)
  end

  test "the memory limit counts for processes that the target starts" do
    default = :erlang.system_info(:max_heap_size)
    assert %{findings: [%{kind: :killed}]} = fuzz(BigTask, seeds: ["B"], memory: 32)
    assert :erlang.system_info(:max_heap_size) == default
  end

  test "a heap blowup of a process that is not linked is found, minimized and told apart" do
    opts = [seeds: ["a-long", "b-long"], memory: 16, runs: 2_000, keep_going: true]
    assert %{findings: [_, _] = findings} = fuzz(BlowUp, opts)
    assert Enum.all?(findings, &(&1.kind == :killed))
    assert ["a", "b"] = findings |> Enum.map(& &1.input) |> Enum.sort()
    messages = Enum.map_join(findings, & &1.message)
    assert messages =~ "in a process that the target started"
    assert messages =~ "grow_a/1"
    assert messages =~ "grow_b/1"
  end

  test "a failure that comes after the last run is found" do
    assert %{findings: [%{kind: :killed}]} = fuzz(BlowUp, seeds: ["a"], memory: 16, runs: 2)
  end

  test "a crash of a process that is not linked is found and minimized" do
    %{level: level} = :logger.get_primary_config()
    :logger.set_primary_config(:level, :none)
    on_exit(fn -> :logger.set_primary_config(:level, level) end)

    opts = [modules: [Kabeam.ToyLater], seeds: ["F-long"], runs: 5_000, keep_going: true]
    assert %{findings: [finding]} = fuzz(Later, opts)
    assert %{kind: :error, input: "F", message: message} = finding
    assert message =~ "later"
    assert message =~ "fail_later/1"
  end

  test "a late crash belongs to its input, also if others end at the start" do
    %{level: level} = :logger.get_primary_config()
    :logger.set_primary_config(:level, :none)
    on_exit(fn -> :logger.set_primary_config(:level, level) end)

    opts = [modules: [Kabeam.ToyLater], seeds: ["F-long"], runs: 2, keep_going: true]
    for _ <- 1..50, do: assert(%{findings: [%{input: "F"}]} = fuzz(LaterAfterSetup, opts))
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
    result = fuzz(Atoms, keep_going: true, runs: 200_000)
    assert [%{kind: :atom_leak}] = result.findings
    assert result.execs < 200_000
  end

  test "an atom leak is found when every run also crashes" do
    result = fuzz(LeakAndRaise, keep_going: true, runs: 200_000)
    assert [:atom_leak, :error] = result.findings |> Enum.map(& &1.kind) |> Enum.sort()
    assert result.execs < 200_000
  end

  @tag :tmp_dir
  test "an atom leak that another process has reported still stops the run", %{tmp_dir: dir} do
    assert {true, _} = Kabeam.Known.add(Kabeam.Known.new(dir), :atom_leak)
    result = fuzz(Atoms, keep_going: true, runs: 200_000, known_dir: dir)
    assert result.findings == []
    assert result.execs < 200_000
  end

  test "a fixed set of atoms is not a leak" do
    assert %{findings: [], execs: 30_000} = fuzz(FewAtoms, runs: 30_000)
  end

  test "hangs in different functions are different bugs" do
    opts = [keep_going: true, timeout: 30, seeds: ["A", "B", "Bx", "C", "Cx", "D"], runs: 7]
    findings = fuzz(Hangs, opts).findings
    assert ["A", "B", "C", "D"] = findings |> Enum.map(& &1.input) |> Enum.sort()
  end

  test "a timeout must happen twice" do
    opts = [seeds: ["x"], timeout: 50, runs: 100, quiet: false]
    Busy.hangs(1)

    output =
      ExUnit.CaptureIO.capture_io(fn -> assert %{findings: [], execs: 100} = fuzz(Busy, opts) end)

    assert output =~ ~s(ignored a timeout that did not happen again: "x")
    Busy.hangs(2)

    ExUnit.CaptureIO.capture_io(fn ->
      assert %{findings: [%{kind: :timeout}]} = fuzz(Busy, opts)
    end)
  end

  test "a hang in a recursion is one bug, wherever it is noticed" do
    seeds = for n <- 14..24, do: String.duplicate("(", n)
    opts = [keep_going: true, timeout: 20, seeds: seeds, runs: 12, max_time: 20]
    assert [%{kind: :timeout}] = fuzz(Expression, opts).findings
  end

  test "two loops are two bugs, whatever they were calling" do
    seeds = for _ <- 1..3, loop <- ["A", "B", "CA", "CB", "CCA", "CCB"], do: loop
    seeds = seeds |> Enum.with_index() |> Enum.map(fn {loop, n} -> loop <> "#{n}" end)
    opts = [keep_going: true, timeout: 20, seeds: seeds, runs: 19, max_time: 20]
    assert ["A", "B"] = fuzz(Loops, opts).findings |> Enum.map(& &1.input) |> Enum.sort()
  end

  test "a hang is identified by its loop, not by what the loop calls" do
    coverage = Kabeam.Coverage.instrument([Toy])

    # With no time at all, the target has often not started yet.
    for timeout <- [0, 20], {input, loop} <- [{"CCB", :loop_b}, {"D", :loop_d}], _ <- 1..4 do
      crash = Kabeam.Runner.run(Loops, input, timeout: timeout, coverage: coverage)
      assert {:timeout, [{Toy, ^loop, 1}]} = Kabeam.Runner.signature(crash, [Toy])
      Kabeam.Coverage.clear(coverage)
    end
  end

  test "a branch that was counted but not listed does not hide the loop of a hang" do
    coverage = Kabeam.Coverage.instrument([Toy])
    Toy.loops("x")
    Kabeam.Coverage.clear(coverage)

    # As if a process had been killed in between, in each of the functions.
    for {_, id} <- Enum.with_index(Kabeam.Coverage.branches(coverage), 1),
        do: :atomics.put(coverage.counters, 2 * id, 1)

    crash = Kabeam.Runner.run(Loops, "CCB", timeout: 20, coverage: coverage)
    assert {:timeout, [{Toy, :loop_b, 1}]} = Kabeam.Runner.signature(crash, [Toy])
  end

  test "functions that tail call each other are told apart from others below the same caller" do
    coverage = Kabeam.Coverage.instrument([Toy])

    [e, e2, f] =
      for input <- ["E", "Ex", "F"] do
        crash = Kabeam.Runner.run(Loops, input, timeout: 20, coverage: coverage)
        Kabeam.Coverage.clear(coverage)
        Kabeam.Runner.signature(crash, [Toy])
      end

    assert Kabeam.Runner.same?(e, e2)
    refute Kabeam.Runner.same?(e, f)
  end

  @tag :tmp_dir
  test "a hang is minimized, or the command to do so is printed", %{tmp_dir: dir} do
    opts = [
      quiet: false,
      name: "hang",
      artifact_dir: dir,
      seeds: ["x" <> String.duplicate("y", 40)]
    ]

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        assert %{findings: [%{input: "x"}]} = fuzz(Hang, [timeout: 30] ++ opts)
      end)

    refute out =~ "fuzz.tmin"

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        assert %{findings: [%{path: path}]} = fuzz(Hang, [timeout: 600, max_time: 1] ++ opts)
        send(self(), {:path, path})
      end)

    assert_received {:path, path}
    assert out =~ "mix fuzz.tmin hang #{path} --timeout 600\n"
  end

  test "describe/1 explains a finding" do
    out =
      ExUnit.CaptureIO.capture_io(fn ->
        fuzz(Described, quiet: false, keep_going: true, seeds: ["A", "B"], runs: 3)
      end)

    assert out =~ "[{:insert, 1}, :undo]"
    assert out =~ ~S(text \xFF)
  end

  test "describe/1 may fail or hang" do
    options = [keep_going: true, seeds: ["A", "B"], runs: 3, timeout: 50]
    findings = fuzz(BadDescribe, options).findings |> Enum.sort_by(& &1.input)
    assert [%{description: failed}, %{description: "(describe/1 timed out)"}] = findings
    assert failed =~ "oops"
  end

  test "slow inputs are mutated less often" do
    counter = :counters.new(1, [])
    :persistent_term.put(Uneven, counter)
    assert %{corpus: [_, _ | _]} = fuzz(Uneven, seeds: ["slow", "fast"], runs: 1_000)
    # It would be about a quarter without weights.
    assert :counters.get(counter, 1) < 150
  end

  test "a crash while a slow input is measured again is reported" do
    :persistent_term.put(Flaky, :counters.new(1, []))
    assert %{findings: [%{input: "FU", message: message}]} = fuzz(Flaky, seeds: ["FU"], runs: 2)
    assert message =~ "second run"
  end

  @tag :tmp_dir
  test "seeds are used, but not copied to the corpus", %{tmp_dir: dir} do
    [seeds, corpus] = for name <- ["seeds", "corpus"], do: Path.join(dir, name)
    File.mkdir_p!(seeds)
    File.write!(Path.join(seeds, "mine"), "FU")
    result = fuzz(Nested, seeds_dir: seeds, corpus_dir: corpus, runs: 2)
    assert "FU" in result.corpus
    assert File.ls!(seeds) == ["mine"]
    refute File.exists?(corpus)
  end

  test "a message that is not valid UTF-8 can be printed" do
    out =
      ExUnit.CaptureIO.capture_io(fn ->
        assert %{findings: [%{message: message}]} = fuzz(Quote, quiet: false, seeds: [<<255>>])
        assert String.valid?(message)
      end)

    assert out =~ ~S(bad input: \xFF)
  end

  @tag :tmp_dir
  test "a crash is saved before it is minimized", %{tmp_dir: dir} do
    # The target looks at the disk itself while the engine shrinks its input.
    :persistent_term.put(SeesArtifacts, {self(), dir})
    input = "crash" <> String.duplicate("x", 20)
    assert %{findings: [%{path: path}]} = fuzz(SeesArtifacts, seeds: [input], artifact_dir: dir)

    assert_received {:artifacts, []}
    assert_received {:artifacts, ["error-" <> _]}
    # Only the smaller input stays.
    assert File.ls!(dir) == [Path.basename(path)]
    assert File.read!(path) == "crash"
  end

  test "minimizing respects max_time" do
    input = String.duplicate("a", 300)
    options = [seeds: [input], max_time: 1, runs: nil, timeout: 100]
    {time, result} = :timer.tc(fn -> fuzz(SlowShrink, options) end)
    assert [%{kind: :error, input: ^input}] = result.findings
    assert time < 4_000_000
  end

  test "keep_going: minimizing leaves most of max_time for other bugs" do
    input = String.duplicate("a", 300)
    options = [seeds: [input], keep_going: true, max_time: 10, runs: 2, timeout: 100]
    {time, result} = :timer.tc(fn -> fuzz(SlowShrink, options) end)
    assert [%{kind: :error, input: ^input}] = result.findings
    assert time < 4_000_000
  end

  describe "setup" do
    setup do
      %{level: level} = :logger.get_primary_config()
      :logger.set_primary_config(:level, :none)
      on_exit(fn -> :logger.set_primary_config(:level, level) end)
    end

    test "a server that crashes is reported, and started again" do
      findings = fuzz(WithServer, keep_going: true, seeds: ["C", "D", "S"], runs: 5_000).findings
      assert ["C", "D", "S"] = findings |> Enum.map(& &1.input) |> Enum.sort()
      assert Enum.all?(findings, &(&1.kind == :error))
      assert Process.whereis(Kabeam.ToyServer) == nil
    end

    test "a server that crashes after the target has returned is reported" do
      assert %{findings: [%{kind: :error, input: "S", message: message}]} =
               fuzz(WithServer, seeds: ["S"])

      assert message =~ "stopped later"
    end

    test "a server that hangs does not let other inputs hang" do
      for target <- [WithBusyServer, WithSupervisor, WithCallTimeout] do
        results =
          Kabeam.Setup.with_setup(target, [], fn -> :ok end, fn ->
            for data <- ["a", "H", "a", "H", "a"],
                do: Kabeam.Setup.run(target, data, timeout: 200)
          end)

        assert [:ok, {:crash, _, _, _}, :ok, {:crash, _, _, _}, :ok] = results
        assert Process.whereis(Kabeam.BusyServer) == nil
      end
    end

    test "the memory limit does not count for what setup starts" do
      results =
        Kabeam.Setup.with_setup(BigSetup, [memory: 32], fn -> :ok end, fn ->
          for data <- ["a", "stop", "a"],
              do: Kabeam.Setup.run(BigSetup, data, timeout: 200, memory: 32)
        end)

      assert [:ok, {:crash, :timeout, _, _}, :ok] = results
    end

    test "a server that hangs behind another one is started again" do
      for hang <- ["H", "CASTH"] do
        results =
          Kabeam.Setup.with_setup(WithNestedCall, [], fn -> :ok end, fn ->
            for data <- ["a", hang, "a"],
                do: Kabeam.Setup.run(WithNestedCall, data, timeout: 1_000)
          end)

        assert [:ok, {:crash, _, _, _}, :ok] = results
      end
    end

    test "describe/1 can use the server after a hang" do
      assert %{findings: [%{kind: :timeout, description: "from the server"}]} =
               fuzz(DescribeWithServer, timeout: 50)
    end

    test "the memory limit counts for what an input starts, not for a server that restarts" do
      opts = [memory: 32, timeout: 5_000]

      results =
        Kabeam.Setup.with_setup(BigWorker, opts, fn -> :ok end, fn ->
          for data <- ["a", "K", "a", "B", "a"], do: Kabeam.Setup.run(BigWorker, data, opts)
        end)

      assert [:ok, :ok, :ok, {:crash, :killed, _, _}, :ok] = results
    end

    test "a hang is reported if setup then fails" do
      :persistent_term.put(SetupOnce, false)
      opts = [seeds: ["HH"], timeout: 50, runs: 100]

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert %{findings: [%{kind: :timeout, input: "HH"}]} =
                   fuzz(SetupOnce, [quiet: false] ++ opts)
        end)

      assert output =~ "FOUND timeout"
      assert output =~ "lock exists"

      # The next run needs it.
      :persistent_term.put(SetupOnce, false)

      assert_raise RuntimeError, "lock exists", fn ->
        fuzz(SetupOnce, [keep_going: true] ++ opts)
      end
    end

    test "setup does not run again after a hang if it started nothing" do
      Process.register(self(), __MODULE__)

      Kabeam.Setup.with_setup(SetupWithoutServer, [], fn -> :ok end, fn ->
        for data <- ["H", "H", "a"], do: Kabeam.Setup.run(SetupWithoutServer, data, timeout: 20)
      end)

      assert_received :setup
      refute_received :setup
    end

    test "a hang of a server is minimized to what causes it" do
      assert %{findings: [%{kind: :timeout, input: "H"}]} =
               fuzz(WithBusyServer, seeds: ["some H input"], timeout: 50)
    end

    test "branches reached by setup are not credited to an input" do
      result = fuzz(SetupCoverage, seeds: ["FU"], runs: 2)
      assert "FU" in result.corpus
      refute "" in result.corpus
    end

    test "an error in setup is raised" do
      assert_raise RuntimeError, "no database", fn -> fuzz(BadSetup) end
    end
  end

  test "a branch that was counted but not listed is not lost" do
    coverage = Kabeam.Coverage.instrument([Toy])
    Toy.magic("no")
    assert {true, edges} = Kabeam.Coverage.collect(coverage)
    assert edges > 0
    Toy.magic("no")
    assert {false, 0} = Kabeam.Coverage.collect(coverage)

    # As if the process had been killed right after the counting.
    Toy.strict("no")
    :atomics.put(coverage.counters, 1, 0)
    assert {false, 0} = Kabeam.Coverage.collect(coverage)
    Toy.strict("no")
    assert {false, 0} = Kabeam.Coverage.collect(coverage)
    assert Enum.any?(1..1024, fn _ -> Kabeam.Coverage.collect(coverage) != {false, 0} end)
    Toy.strict("no")
    Kabeam.Coverage.clear(coverage)
    assert Kabeam.Coverage.active(coverage) == []
  end

  test "what a new input does not need is left out before it is kept" do
    padding = String.duplicate("x", 400)

    for seed <- 1..5 do
      %{corpus: corpus, execs: 2000} = fuzz(Padded, runs: 2000, seed: seed, seeds: [padding])
      assert padding in corpus
      assert Enum.any?(corpus, &(&1 =~ "KEY"))
      for data <- corpus, data =~ "KEY", do: assert(byte_size(data) < 40)
    end
  end

  test "a crash that shows up while an input is shortened is reported" do
    padding = String.duplicate("x", 400)

    # The median is about 75 runs, and 170 without that.
    execs = for seed <- 1..25, do: fuzz(Size, runs: 400, seed: seed, seeds: [padding]).execs
    assert execs |> Enum.sort() |> Enum.at(12) < 120
  end

  test "compared values do not take the time of all other inputs" do
    :persistent_term.put(Chain, :counters.new(1, []))
    seed = for n <- 1..200, into: "", do: <<:erlang.phash2(n, 4_294_967_296)::32>>
    # Enough to go on for the whole run.
    assert %{execs: 2000, corpus: corpus} =
             fuzz(Chain, modules: [ToyChain], runs: 2000, seeds: [seed])

    # Without a limit, all 200 values are put right, which takes about 400 traced runs.
    assert length(corpus) < 100
    traced = :counters.get(:persistent_term.get(Chain), 1)
    assert traced in 2..100
  end

  test "the options of a target are evaluated once, not for every input" do
    Process.register(self(), __MODULE__)
    assert %{findings: [], execs: 500} = fuzz(Computed, runs: 500)
    assert_received :evaluated
    refute_received :evaluated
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

  if String.to_integer(System.otp_release()) >= 27 do
    test "large binaries count for the memory limit" do
      assert %{findings: [%{kind: :killed}]} = fuzz(LargeBinary, seeds: ["x"], memory: 32)
      assert %{findings: []} = fuzz(LargeBinary, seeds: ["x"], memory: 256, runs: 5)
    end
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
