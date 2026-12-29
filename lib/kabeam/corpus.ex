defmodule Kabeam.Corpus do
  @moduledoc false
  # The inputs to mutate. It maps 0, 1, 2... to
  # `{data, sum of the weights up to and including this one}`.

  # Faster inputs are not preferred any further, in microseconds. Below this the
  # measurement is mostly noise, which would make every run with the same `:seed` differ.
  @fast 500
  # Nor are inputs that are smaller than about this, in bytes.
  @small 256

  def fast, do: @fast

  def new, do: %{}

  def size(corpus), do: map_size(corpus)

  def inputs(corpus), do: for({_, {data, _}} <- corpus, do: data)

  @doc "Adds an input that takes `time` microseconds."
  def add(corpus, data, time) do
    size = map_size(corpus)
    Map.put(corpus, size, {data, sum(corpus, size - 1) + weight(data, time)})
  end

  @doc "A random input, more often a fast and small one."
  def pick(corpus) do
    # Half of the time prefer the newest quarter: that is the current frontier.
    size = map_size(corpus)
    first = if :rand.uniform(2) == 1, do: size - max(div(size, 4), 1), else: 0
    skipped = sum(corpus, first - 1)
    search(corpus, skipped + :rand.uniform() * (sum(corpus, size - 1) - skipped), first, size - 1)
  end

  # The first input whose sum exceeds `at`.
  defp search(corpus, _at, index, index), do: corpus |> Map.fetch!(index) |> elem(0)

  defp search(corpus, at, low, high) do
    middle = div(low + high, 2)

    if sum(corpus, middle) > at,
      do: search(corpus, at, low, middle),
      else: search(corpus, at, middle + 1, high)
  end

  defp sum(_corpus, -1), do: 0.0
  defp sum(corpus, index), do: corpus |> Map.fetch!(index) |> elem(1)

  # Mutations of a slow input are slow as well, so each input gets about the same time
  # instead of the same number of runs. In a large input, a mutation rarely hits a byte
  # that matters.
  defp weight(data, time), do: 1.0 / (max(time, @fast) * (@small + byte_size(data)))

  @doc "Any input, each one as often."
  def any(corpus),
    do: corpus |> Map.fetch!(:rand.uniform(map_size(corpus)) - 1) |> elem(0)
end
