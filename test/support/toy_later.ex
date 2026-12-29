defmodule Kabeam.ToyLater do
  @moduledoc false

  # Fails after the input has returned, in a process that the first one starts.
  def fail_later("F" <> _) do
    spawn(fn ->
      spawn(fn ->
        Process.sleep(20)
        raise "later"
      end)
    end)
  end

  def fail_later("A" <> _), do: spawn(fn -> raise ArgumentError, "allowed" end)
  def fail_later("K" <> _), do: spawn(fn -> exit(:shutdown) end)

  def fail_later("L" <> _) do
    Process.flag(:trap_exit, true)
    pid = spawn_link(fn -> raise "handled" end)
    receive do: ({:EXIT, ^pid, _} -> :ok)
  end

  def fail_later(_), do: :no
end
