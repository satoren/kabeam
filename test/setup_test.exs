defmodule Kabeam.SetupTest do
  # The servers have names, and the memory guard is there for the whole VM.
  use ExUnit.Case, async: false

  alias Kabeam.Setup

  defmodule Server do
    use GenServer

    def start_link, do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

    @impl true
    def init(_), do: {:ok, nil}

    @impl true
    def handle_call("crash", _from, _state), do: raise("bug")
    def handle_call("hang", _from, _state), do: Process.sleep(:infinity)
    def handle_call(data, _from, state), do: {:reply, data, state}
  end

  # Takes a while to end.
  defmodule SlowServer do
    use GenServer

    def start_link, do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

    @impl true
    def init(_) do
      Process.flag(:trap_exit, true)
      {:ok, nil}
    end

    @impl true
    def handle_call("hang", _from, _state), do: Process.sleep(:infinity)

    @impl true
    def terminate(_reason, _state) do
      Process.sleep(300)
      send(Kabeam.SetupTest, :terminated)
    end
  end

  defmodule Described do
    use Kabeam.Target
    def setup, do: Server.start_link()
    def fuzz(data), do: GenServer.call(Server, data)
    def describe(data), do: "server says " <> GenServer.call(Server, data)
  end

  defmodule HalfSetup do
    use Kabeam.Target

    def setup do
      {:ok, _} = SlowServer.start_link()
      if :persistent_term.get(__MODULE__), do: raise("no connection")
    end

    def fuzz("hang"), do: GenServer.call(SlowServer, "hang")
    def fuzz(_data), do: :ok
  end

  # One server is not linked, so it does not notice when the others end.
  defmodule Unlinked do
    use Kabeam.Target

    def setup do
      {:ok, _} = Agent.start(fn -> nil end, name: __MODULE__)
      Server.start_link()
    end

    def fuzz(data), do: GenServer.call(Server, data)
  end

  # Leaves something behind if it is killed.
  defmodule Lock do
    use GenServer

    @impl true
    def init(_) do
      Process.flag(:trap_exit, true)
      if :persistent_term.get(__MODULE__, false), do: raise("lock exists")
      :persistent_term.put(__MODULE__, true)
      {:ok, nil}
    end

    @impl true
    def terminate(_reason, _state), do: :persistent_term.put(__MODULE__, false)
  end

  defmodule WithLock do
    use Kabeam.Target

    def setup do
      send(Kabeam.SetupTest, :setup)
      children = [%{id: Lock, start: {GenServer, :start_link, [Lock, nil]}}, server()]
      {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
    end

    defp server, do: %{id: Server, start: {Server, :start_link, []}}

    def fuzz("loop"), do: Process.sleep(:infinity)
    def fuzz(data), do: GenServer.call(Server, data)
  end

  # Nothing tells where the helper comes from, as its parent has ended.
  defmodule Orphan do
    use Kabeam.Target

    def setup do
      test = self()

      spawn(fn ->
        pid = spawn(&helper/0)
        Process.register(pid, __MODULE__)
        send(test, :started)
      end)

      receive do: (:started -> :ok)
      Server.start_link()
    end

    defp helper do
      receive do
        {:grow, from} ->
          list = Enum.to_list(1..3_000_000)
          Process.sleep(100)
          send(from, length(list))
          helper()

        :stop ->
          :ok
      end
    end

    def fuzz("hang"), do: GenServer.call(Server, "hang")

    def fuzz(_data) do
      send(__MODULE__, {:grow, self()})
      receive do: (n when is_integer(n) -> :ok)
    end
  end

  # An application with a server, which is not linked to `setup/0`.
  defmodule App do
    use Application

    @impl true
    def start(_, _) do
      child = %{id: SlowServer, start: {SlowServer, :start_link, []}, shutdown: :infinity}
      Supervisor.start_link([child], strategy: :one_for_one)
    end
  end

  defmodule WithApp do
    use Kabeam.Target

    def setup do
      send(Kabeam.SetupTest, :setup)
      {:ok, _} = Application.ensure_all_started(:kabeam_test_app)
      Server.start_link()
    end

    def fuzz("app"), do: GenServer.call(SlowServer, "hang", :infinity)
    def fuzz("loop"), do: Process.sleep(:infinity)
    def fuzz(data), do: GenServer.call(Server, data)
  end

  defmodule Children do
    use Kabeam.Target, unlinked: true, allow: [ArgumentError]
    def fuzz(data), do: Kabeam.ToyLater.fail_later(data)
  end

  defmodule Unwatched do
    use Kabeam.Target
    def fuzz(data), do: Kabeam.ToyLater.fail_later(data)
  end

  setup do
    %{level: level} = :logger.get_primary_config()
    :logger.set_primary_config(:level, :none)
    on_exit(fn -> :logger.set_primary_config(:level, level) end)
    Process.register(self(), __MODULE__)
    :ok
  end

  defp with_setup(target, fun), do: Setup.with_setup(target, [], fn -> :ok end, fun)

  test "what describe/1 does to a server does not count for the next input" do
    with_setup(Described, fn ->
      for bad <- ["crash", "hang"] do
        assert {:crash, _, _, _} = Setup.run(Described, bad, timeout: 100)
        assert Setup.describe(Described, bad, timeout: 100) =~ "describe/1"
        assert :ok = Setup.run(Described, "good", timeout: 100)
        assert "server says good" = Setup.describe(Described, "good", timeout: 100)
      end
    end)
  end

  test "each try of a setup/0 that fails halfway starts afresh" do
    :persistent_term.put(HalfSetup, false)

    with_setup(HalfSetup, fn ->
      :persistent_term.put(HalfSetup, true)
      assert {:crash, :timeout, _, _} = Setup.run(HalfSetup, "hang", timeout: 50)

      for _ <- 1..3 do
        assert Setup.ready() =~ "no connection"
        # In an orderly way.
        assert_received :terminated
        assert Process.whereis(SlowServer) == nil
      end

      :persistent_term.put(HalfSetup, false)
      assert :ok = Setup.run(HalfSetup, "good", timeout: 50)
    end)

    assert Process.whereis(SlowServer) == nil
  end

  test "a server that is not linked does not delay the others" do
    {time, :ok} =
      :timer.tc(fn ->
        with_setup(Unlinked, fn ->
          assert {:crash, :error, _, _} = Setup.run(Unlinked, "crash", [])
          assert :ok = Setup.run(Unlinked, "good", [])
        end)

        :ok
      end)

    assert time < 2_000_000
    assert Process.whereis(Unlinked) == nil
  end

  test "servers that are not busy are left alone, or end in an orderly way" do
    with_setup(WithLock, fn ->
      assert_received :setup
      assert {:crash, :timeout, _, _} = Setup.run(WithLock, "loop", timeout: 50)
      assert :ok = Setup.run(WithLock, "good", timeout: 50)
      refute_received :setup

      assert {:crash, :timeout, _, _} = Setup.run(WithLock, "hang", timeout: 50)
      assert :ok = Setup.run(WithLock, "good", timeout: 50)
      assert_received :setup
    end)

    refute :persistent_term.get(Lock)
  end

  test "an application that setup/0 has started is started again if it is busy" do
    spec = [vsn: ~c"1", modules: [], registered: [], applications: [], mod: {App, []}]
    :ok = :application.load({:application, :kabeam_test_app, spec})
    on_exit(fn -> :application.unload(:kabeam_test_app) end)

    with_setup(WithApp, fn ->
      assert_received :setup
      app = Process.whereis(SlowServer)

      # Not if something else fails.
      assert {:crash, :timeout, _, _} = Setup.run(WithApp, "loop", timeout: 50)
      assert {:crash, :error, _, _} = Setup.run(WithApp, "crash", timeout: 50)
      assert :ok = Setup.run(WithApp, "good", timeout: 50)
      assert Process.whereis(SlowServer) == app

      assert {:crash, :timeout, _, _} = Setup.run(WithApp, "app", timeout: 50)
      assert :ok = Setup.run(WithApp, "good", timeout: 50)
      assert Process.whereis(SlowServer) not in [nil, app]
      assert :sys.get_state(SlowServer) == nil
    end)

    refute List.keymember?(Application.started_applications(), :kabeam_test_app, 0)
  end

  describe "a process that is not linked" do
    test "is noticed when it fails, and not when it ends otherwise" do
      with_setup(Children, fn ->
        for data <- ["A", "K", "L", "x"],
            do: assert(:ok = Setup.run(Children, data, await: true))

        assert {:crash, :error, %RuntimeError{message: "later"}, [_ | _]} =
                 Setup.run(Children, "F", await: true)

        assert [] = Setup.late()
      end)
    end

    test "counts for the input that has started it" do
      with_setup(Children, fn ->
        assert :ok = Setup.run(Children, "F1", [])
        assert :ok = Setup.run(Children, "x", await: true)
        assert :ok = Setup.await_left([])
        assert :ok = Setup.run(Children, "y", [])
        assert [{"F1", {:crash, :error, %RuntimeError{}, _}}] = Setup.late()
        assert [] = Setup.late()
      end)
    end

    test "is ignored without the option :unlinked" do
      with_setup(Unwatched, fn ->
        assert :ok = Setup.run(Unwatched, "F", await: true)
        assert [] = Setup.late()
      end)
    end
  end

  test "the journal has the current input, and is removed at the end" do
    path = Path.join(System.tmp_dir!(), "kabeam-#{System.unique_integer([:positive])}")
    parent = self()

    Setup.with_setup(Unlinked, [journal: path], fn -> :ok end, fn ->
      for data <- ["a longer one", "good", ""] do
        assert :ok = Setup.run(Unlinked, data, [])
        send(parent, Kabeam.Journal.read(path))
      end
    end)

    assert_received "a longer one"
    assert_received "good"
    assert_received ""
    assert Kabeam.Journal.read(path) == nil
  end

  test "the memory limit leaves out all that setup/0 starts, also the second time" do
    opts = [memory: 16, timeout: 2_000]

    results =
      Setup.with_setup(Orphan, opts, fn -> :ok end, fn ->
        first = Setup.run(Orphan, "a", opts)
        send(Orphan, :stop)
        {:crash, :timeout, _, _} = Setup.run(Orphan, "hang", [timeout: 50] ++ opts)
        [first, Setup.run(Orphan, "a", opts)]
      end)

    send(Orphan, :stop)
    assert [:ok, :ok] = results
  end
end
