defmodule Kabeam.MemoryGuardTest do
  # The guard is there for the whole VM.
  use ExUnit.Case, async: false

  alias Kabeam.Setup

  defmodule InTask do
    use Kabeam.Target
    def fuzz(_data), do: Task.await(Task.async(fn -> length(Enum.to_list(1..200_000)) end))
  end

  defmodule Nested do
    use Kabeam.Target
    def fuzz(<<depth>>), do: nest(depth)

    defp nest(0), do: length(Enum.to_list(1..3_000_000))
    defp nest(depth), do: Task.await(Task.async(fn -> nest(depth - 1) end), :infinity)
  end

  # Has a helper that nothing but its parent tells where it comes from.
  defmodule Server do
    use GenServer

    @impl true
    def init(_), do: {:ok, helper()}

    @impl true
    def handle_call(:helper, _from, _helper), do: {:reply, :ok, helper()}
    def handle_call(:hang, _from, _helper), do: Process.sleep(:infinity)
    def handle_call(:wait, _from, helper), do: {:reply, await(helper), helper}

    defp helper do
      parent = self()

      spawn_link(fn ->
        list = Enum.to_list(1..3_000_000)
        send(parent, {self(), :loaded})
        Process.sleep(:infinity)
        length(list)
      end)
    end

    defp await(helper), do: receive(do: ({^helper, :loaded} -> :ok))
  end

  defmodule WithHelper do
    use Kabeam.Target
    def setup, do: GenServer.start_link(Server, nil, name: Server)
    def fuzz("H"), do: GenServer.call(Server, :hang)

    def fuzz(data) do
      if data == "new", do: GenServer.call(Server, :helper)
      GenServer.call(Server, :wait)
    end
  end

  defp run(target, inputs, opts) do
    Setup.with_setup(target, opts, fn -> :ok end, fn ->
      for data <- inputs do
        with {:crash, kind, _, _} <- Setup.run(target, data, opts), do: kind
      end
    end)
  end

  test "a caller on another node is not a problem" do
    # A pid of a@b, which is not connected.
    remote = :erlang.binary_to_term(<<131, 88, 119, 3, "a@b", 1::32, 0::32, 1::32>>)
    guard = Kabeam.MemoryGuard.start(20_000)

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [remote])
        list = Enum.to_list(1..500_000)
        Process.sleep(2_000)
        length(list)
      end)

    assert_receive {:DOWN, ^ref, _, ^pid, :killed}, 1_500
    assert Process.alive?(guard.pid)
    Kabeam.MemoryGuard.stop(guard)
  end

  # Such as two tests that replay findings at the same time.
  test "guards may overlap" do
    first = Kabeam.MemoryGuard.start(20_000)
    second = Kabeam.MemoryGuard.start(30_000)
    Kabeam.MemoryGuard.stop(first)
    pid = second.pid
    assert {^pid, _} = :erlang.system_monitor()

    ref = Process.monitor(first.pid)
    assert_receive {:DOWN, ^ref, _, _, _}
    Kabeam.MemoryGuard.stop(second)
    assert :erlang.system_monitor() == :undefined
  end

  test "0 is no limit" do
    assert [:ok] = run(InTask, ["a"], memory: 0, timeout: 5_000)
  end

  test "deeply nested tasks are limited as well" do
    assert [:killed, :killed] = run(Nested, [<<5>>, <<40>>], memory: 16, timeout: 5_000)
  end

  test "a helper of a server is left out, also if either is started later" do
    assert [:timeout, :ok] = run(WithHelper, ["H", "a"], memory: 16, timeout: 2_000)
    assert [:ok] = run(WithHelper, ["new"], memory: 16, timeout: 2_000)
  end
end
