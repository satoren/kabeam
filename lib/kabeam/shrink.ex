defmodule Kabeam.Shrink do
  @moduledoc false
  # Leaves out parts of a failing input, as long as it fails in the same way.

  alias Kabeam.{Leak, Runner, Setup}

  @doc """
  Returns the smallest input found and its crash, whose message can differ from the first one.
  The third element says why it had to stop early, with the best input so far, or is nil:

    * `:time` - it is after `deadline` (any integer < :infinity)
    * `:leak` - the target leaves too many processes behind
    * `{:setup, message}` - `setup/0` failed when it was called again

  Needs the option `:processes`, see `Kabeam.Leak`.
  """
  def run(target, data, crash, opts, deadline) do
    signature = Runner.signature(crash, opts[:modules])
    # Such a process may fail long after the input has returned.
    await? = Setup.watching?() or match?({:crash, :killed, :child, _}, crash)
    opts = [await: await?] ++ opts

    retry = fn candidate ->
      with {:crash, _, _, _} = crash <- Setup.run(target, candidate, opts),
           true <- crash |> Runner.signature(opts[:modules]) |> Runner.same?(signature),
           do: {candidate, crash},
           else: (_ -> nil)
    end

    stop = fn ->
      cond do
        System.monotonic_time(:millisecond) >= deadline -> :time
        Leak.processes?(opts, deadline) -> :leak
        (ready = Setup.ready()) != :ok -> {:setup, ready}
        true -> nil
      end
    end

    {{data, crash}, reason} =
      chunks({data, crash}, max(div(byte_size(data), 2), 1), retry, stop)

    {data, crash, reason}
  end

  @doc "The reason as text, or nil."
  def explain(nil), do: nil
  def explain(:time), do: "not fully minimized: out of time"
  def explain(:leak), do: "not fully minimized: the target leaves too many processes behind"
  def explain({:setup, message}), do: "not fully minimized: #{message}"

  defp chunks(best, chunk, retry, stop) do
    case pass(best, 0, chunk, retry, stop) do
      {best, reason} when reason != nil -> {best, reason}
      {best, nil} when chunk == 1 -> {best, nil}
      {best, nil} -> chunks(best, div(chunk, 2), retry, stop)
    end
  end

  defp pass({data, _} = best, at, _chunk, _retry, _stop) when at >= byte_size(data),
    do: {best, nil}

  defp pass({data, _} = best, at, chunk, retry, stop) do
    if reason = stop.() do
      {best, reason}
    else
      len = min(chunk, byte_size(data) - at)
      {head, rest} = :erlang.split_binary(data, at)

      case retry.(head <> binary_part(rest, len, byte_size(rest) - len)) do
        nil -> pass(best, at + chunk, chunk, retry, stop)
        smaller -> pass(smaller, at, chunk, retry, stop)
      end
    end
  end
end
