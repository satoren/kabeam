defmodule Kabeam.Leak do
  @moduledoc false
  # Finds out whether the target leaves processes behind. Too many of them kill the VM.

  alias Kabeam.Setup

  # The VM allows at least 262,144.
  @processes 10_000

  # Some processes only need a while to end, such as after a timeout of their own. So wait
  # for them this long, in milliseconds, and look this often.
  @patience 10_000
  @interval 50

  # When a saved input is replayed, it runs this many times.
  @repeat 20

  @doc "The number of processes now, for the option `:processes`."
  def count, do: :erlang.system_info(:process_count)

  @doc "How many more there are than at first."
  def left(opts), do: count() - Keyword.fetch!(opts, :processes)

  @doc """
  Whether too many processes are left. If there are, this first waits for them to end, for
  `:process_patience` milliseconds. After `deadline` it gives up and returns false.
  """
  def processes?(opts, deadline) do
    left(opts) >= @processes and
      stay?(opts, now() + (opts[:process_patience] || @patience), deadline)
  end

  @doc """
  Whether each run of `data` leaves a process behind. This has the same patience, but few
  runs are enough, as they all have the same input. Needs `Kabeam.Setup.with_setup/4`.
  """
  def repeats?(target, data, opts) do
    # Whatever this starts only once is not a leak.
    Setup.run(target, data, opts)
    before = Process.list()
    for _ <- 1..@repeat, do: Setup.run(target, data, opts)
    remain?(before, now() + (opts[:process_patience] || @patience))
  end

  defp remain?(before, deadline) do
    cond do
      length(Process.list() -- before) < @repeat ->
        false

      now() >= deadline ->
        true

      true ->
        Process.sleep(@interval)
        remain?(before, deadline)
    end
  end

  defp stay?(opts, patience, deadline) do
    Process.sleep(@interval)

    cond do
      left(opts) < @processes -> false
      now() >= deadline -> false
      now() >= patience -> true
      true -> stay?(opts, patience, deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
