defmodule Kabeam.Mutator do
  @moduledoc "Random byte-level mutations. `dict` is a tuple of binaries."

  import Bitwise

  @interesting {<<0>>, <<1>>, <<127>>, <<128>>, <<255>>, <<0, 0>>, <<255, 255>>,
                <<0::32>>, <<0x7FFFFFFF::32>>, <<0xFFFFFFFF::32>>, "-1", "0", "1e999",
                "99999999999999999999", "\n", "\r\n", "\"", "\\", "é", "😀", <<0xC3>>,
                <<0xED, 0xA0, 0x80>>}

  @doc "Applies 1 to 16 stacked mutations. `other` is a second input for splicing."
  def mutate(data, other, dict, max_len) do
    rounds = 1 <<< (:rand.uniform(5) - 1)

    mutated = Enum.reduce(1..rounds, data, fn _, acc -> step(acc, other, dict) end)
    truncate(mutated, max_len)
  end

  defp step(<<>>, other, dict) do
    case :rand.uniform(3) do
      1 -> random_bytes()
      2 -> token(dict)
      3 -> slice(other)
    end
  end

  defp step(data, other, dict) do
    size = byte_size(data)

    case :rand.uniform(9) do
      1 -> flip_bit(data, size)
      2 -> overwrite(data, <<random_byte()>>)
      3 -> insert(data, random_bytes())
      4 -> delete(data, size)
      5 -> insert(data, slice(data))
      6 -> insert(data, token(dict))
      7 -> overwrite(data, token(dict))
      8 -> insert(data, pick(@interesting))
      9 -> splice(data, other)
    end
  end

  defp flip_bit(data, size) do
    at = :rand.uniform(size) - 1
    {head, <<byte, tail::binary>>} = :erlang.split_binary(data, at)
    <<head::binary, bxor(byte, 1 <<< (:rand.uniform(8) - 1)), tail::binary>>
  end

  defp insert(data, bytes) do
    at = :rand.uniform(byte_size(data) + 1) - 1
    {head, tail} = :erlang.split_binary(data, at)
    <<head::binary, bytes::binary, tail::binary>>
  end

  defp overwrite(data, bytes) do
    at = :rand.uniform(byte_size(data)) - 1
    {head, tail} = :erlang.split_binary(data, at)
    drop = min(byte_size(bytes), byte_size(tail))
    <<head::binary, bytes::binary, binary_part(tail, drop, byte_size(tail) - drop)::binary>>
  end

  defp delete(data, size) do
    at = :rand.uniform(size) - 1
    len = :rand.uniform(min(size - at, 32))
    {head, rest} = :erlang.split_binary(data, at)
    <<head::binary, binary_part(rest, len, byte_size(rest) - len)::binary>>
  end

  defp splice(data, other) do
    head = binary_part(data, 0, :rand.uniform(byte_size(data)))
    <<head::binary, slice(other)::binary>>
  end

  defp slice(<<>>), do: <<>>

  defp slice(data) do
    at = :rand.uniform(byte_size(data)) - 1
    binary_part(data, at, :rand.uniform(byte_size(data) - at))
  end

  defp token({}), do: random_bytes()
  defp token(dict), do: pick(dict)

  defp pick(tuple), do: elem(tuple, :rand.uniform(tuple_size(tuple)) - 1)

  defp random_bytes do
    count = :rand.uniform(8)
    for _ <- 1..count, into: <<>>, do: <<random_byte()>>
  end

  defp random_byte, do: :rand.uniform(256) - 1

  # Copy so a small input does not keep a large parent binary alive.
  defp truncate(data, max_len) when byte_size(data) > max_len,
    do: data |> binary_part(0, max_len) |> :binary.copy()

  defp truncate(data, _max_len), do: data
end
