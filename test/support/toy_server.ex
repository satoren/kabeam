defmodule Kabeam.ToyServer do
  @moduledoc false
  use GenServer

  def start_link, do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Returns before the server fails.
  def handle("S" <> _) do
    GenServer.cast(__MODULE__, :stop)
    ref = Process.monitor(__MODULE__)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
  end

  def handle(data), do: GenServer.call(__MODULE__, data)

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def handle_call("C" <> _, _from, _state), do: raise("first bug")
  def handle_call("D" <> _, _from, _state), do: raise(ArgumentError, "second bug")
  def handle_call(_, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_cast(:stop, _state), do: raise("stopped later")
end

defmodule Kabeam.BusyServer do
  @moduledoc false
  use GenServer

  # Neither the end of the supervisor nor a request to stop reaches it while it is busy.
  def start_supervised do
    child = %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
    Supervisor.start_link([child], strategy: :one_for_one)
  end

  def start_link, do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def handle(data, timeout \\ 5_000), do: GenServer.call(__MODULE__, data, timeout)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, nil}
  end

  @impl true
  def handle_call(data, _from, state) do
    if String.contains?(data, "H"), do: Process.sleep(:infinity)
    {:reply, :ok, state}
  end
end
