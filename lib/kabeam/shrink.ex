defmodule Kabeam.Shrink do
  @moduledoc false
  # Leaves out parts of a failing input, as long as it fails in the same way.

  alias Kabeam.{Leak, Runner, Setup}

  @doc """
  Returns the smallest input found and its crash, whose message can differ from the first one.
  After `deadline`, or when the target leaves too many processes behind, it returns the best
  input so far. (Any integer < :infinity.) Needs the option `:processes`, see `Kabeam.Leak`.
  """
  def run(target, data, crash, opts, deadline) do
    signature = Runner.signature(crash, opts[:modules])

    retry = fn candidate ->
      with {:crash, _, _, _} = crash <- Setup.run(target, candidate, opts),
           true <- crash |> Runner.signature(opts[:modules]) |> Runner.same?(signature),
           do: {candidate, crash},
           else: (_ -> nil)
    end

    stop? = fn ->
      System.monotonic_time(:millisecond) >= deadline or Leak.processes?(opts, deadline)
    end

    chunks({data, crash}, max(div(byte_size(data), 2), 1), retry, stop?)
  end

  defp chunks(best, chunk, retry, stop?) do
    case pass(best, 0, chunk, retry, stop?) do
      {:stop, best} -> best
      {:done, best} when chunk == 1 -> best
      {:done, best} -> chunks(best, div(chunk, 2), retry, stop?)
    end
  end

  defp pass({data, _} = best, at, _chunk, _retry, _stop?) when at >= byte_size(data),
    do: {:done, best}

  defp pass({data, _} = best, at, chunk, retry, stop?) do
    if stop?.() do
      {:stop, best}
    else
      len = min(chunk, byte_size(data) - at)
      {head, rest} = :erlang.split_binary(data, at)

      case retry.(head <> binary_part(rest, len, byte_size(rest) - len)) do
        nil -> pass(best, at + chunk, chunk, retry, stop?)
        smaller -> pass(smaller, at, chunk, retry, stop?)
      end
    end
  end
end
