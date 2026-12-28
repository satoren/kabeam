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

    def fuzz("hang"), do: Process.sleep(:infinity)
    def fuzz(_data), do: :ok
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
end
