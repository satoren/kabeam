defmodule Kabeam.Shrink do
  @moduledoc false
  # Leaves out parts of a failing input, as long as it fails in the same way.

  alias Kabeam.{Runner, Setup}

  @doc """
  Returns the smallest input found and its crash, whose message can differ from the first one.
  After `deadline` it returns the best input so far. (Any integer < :infinity.)
  """
  def run(target, data, crash, opts, deadline) do
    signature = Runner.signature(crash, opts[:modules])

    retry = fn candidate ->
      with true <- System.monotonic_time(:millisecond) < deadline,
           {:crash, _, _, _} = crash <- Setup.run(target, candidate, opts),
           true <- crash |> Runner.signature(opts[:modules]) |> Runner.same?(signature),
           do: {candidate, crash},
           else: (_ -> nil)
    end

    chunks({data, crash}, max(div(byte_size(data), 2), 1), retry)
  end

  defp chunks(best, chunk, retry) do
    best = pass(best, 0, chunk, retry)
    if chunk == 1, do: best, else: chunks(best, div(chunk, 2), retry)
  end

  defp pass({data, _} = best, at, _chunk, _retry) when at >= byte_size(data), do: best

  defp pass({data, _} = best, at, chunk, retry) do
    len = min(chunk, byte_size(data) - at)
    {head, rest} = :erlang.split_binary(data, at)

    case retry.(head <> binary_part(rest, len, byte_size(rest) - len)) do
      nil -> pass(best, at + chunk, chunk, retry)
      smaller -> pass(smaller, at, chunk, retry)
    end
  end
end
