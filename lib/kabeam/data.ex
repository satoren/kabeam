defmodule Kabeam.Data do
  @moduledoc """
  Turns fuzzer bytes into structured values, for code that does not take a binary.

  Every function takes the remaining bytes and returns `{value, rest}`. Running
  out of bytes is not an error: the smallest value is returned.

      def fuzz(data) do
        {limit, data} = Kabeam.Data.integer(data, 1..100)
        {order, data} = Kabeam.Data.member(data, [:asc, :desc])
        {names, _} = Kabeam.Data.list(data, 10, &Kabeam.Data.string(&1, 20))
        MyApp.Search.run(names, limit: limit, order: order)
      end
  """

  @doc "An integer in `first..last`, which must be ascending."
  def integer(data, first..last//1) when first <= last do
    size = last - first + 1
    count = min(bytes_for(size - 1, 0), byte_size(data))
    {bytes, rest} = :erlang.split_binary(data, count)
    {first + rem(:binary.decode_unsigned(bytes), size), rest}
  end

  def boolean(data) do
    {n, rest} = integer(data, 0..1)
    {n == 1, rest}
  end

  @doc "One element of a non-empty list."
  def member(data, [_ | _] = list) do
    {index, rest} = integer(data, 0..(length(list) - 1))
    {Enum.at(list, index), rest}
  end

  @doc "Up to `max` bytes."
  def binary(data, max) do
    {size, data} = integer(data, 0..max)
    :erlang.split_binary(data, min(size, byte_size(data)))
  end

  @doc "Valid UTF-8 of up to `max` bytes. Invalid bytes are dropped."
  def string(data, max) do
    {bytes, rest} = binary(data, max)
    {valid(bytes, <<>>), rest}
  end

  @doc "Up to `max` elements, each read by `fun`, which returns `{value, rest}`."
  def list(data, max, fun) do
    {count, data} = integer(data, 0..max)
    list(data, count, fun, [])
  end

  defp list(data, count, _fun, acc) when count == 0 or data == <<>>,
    do: {Enum.reverse(acc), data}

  defp list(data, count, fun, acc) do
    {value, rest} = fun.(data)
    list(rest, count - 1, fun, [value | acc])
  end

  defp bytes_for(0, count), do: count
  defp bytes_for(n, count), do: bytes_for(div(n, 256), count + 1)

  defp valid(<<char::utf8, rest::binary>>, acc), do: valid(rest, <<acc::binary, char::utf8>>)
  defp valid(<<_, rest::binary>>, acc), do: valid(rest, acc)
  defp valid(<<>>, acc), do: acc
end
