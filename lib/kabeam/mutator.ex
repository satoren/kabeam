defmodule Kabeam.Mutator do
  @moduledoc "Random byte-level mutations. `dict` is a tuple of binaries."

  import Bitwise

  @interesting {<<0>>, <<1>>, <<127>>, <<128>>, <<255>>, <<0, 0>>, <<255, 255>>, <<0::32>>,
                <<0x7FFFFFFF::32>>, <<0xFFFFFFFF::32>>, "-1", "0", "1e999",
                "99999999999999999999", "\n", "\r\n", "\"", "\\", "é", "😀", <<0xC3>>,
                <<0xED, 0xA0, 0x80>>}

  # Bytes that one mutation may add by repeating a part.
  @repeated 512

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

    # The last ones matter less often, and must not take many runs from the others.
    case :rand.uniform(20) do
      n when n in [1, 2] -> flip_bit(data, size)
      n when n in [3, 4] -> overwrite(data, <<random_byte()>>)
      n when n in [5, 6] -> insert(data, random_bytes())
      n when n in [7, 8] -> delete(data, size)
      n when n in [9, 10] -> insert(data, slice(data))
      n when n in [11, 12] -> insert(data, token(dict))
      n when n in [13, 14] -> overwrite(data, token(dict))
      n when n in [15, 16] -> insert(data, pick(@interesting))
      n when n in [17, 18] -> splice(data, other)
      19 -> if :rand.uniform(2) == 1, do: add(data, size), else: change_number(data)
      20 -> insert(data, repeat(slice(data)))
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
    # Mostly short, but a long input must be able to lose a large part as well.
    max = if :rand.uniform(4) == 1, do: size - at, else: min(size - at, 32)
    len = :rand.uniform(max)
    {head, rest} = :erlang.split_binary(data, at)
    <<head::binary, binary_part(rest, len, byte_size(rest) - len)::binary>>
  end

  # Changes a binary integer by up to 16, such as a length.
  defp add(data, size) do
    bytes = Enum.random(for n <- [1, 2, 4], n <= size, do: n)
    bits = bytes * 8
    at = :rand.uniform(size - bytes + 1) - 1
    delta = if :rand.uniform(2) == 1, do: :rand.uniform(16), else: -:rand.uniform(16)
    {head, rest} = :erlang.split_binary(data, at)
    # Not matched with `size(bits)`, as Elixir 1.20 wants a pin there and older versions
    # do not know it.
    {number, tail} = :erlang.split_binary(rest, bytes)

    if :rand.uniform(2) == 1 do
      n = :binary.decode_unsigned(number, :big) + delta
      <<head::binary, n::size(bits), tail::binary>>
    else
      n = :binary.decode_unsigned(number, :little) + delta
      <<head::binary, n::size(bits)-little, tail::binary>>
    end
  end

  # Changes a number that is written in digits. Longer ones are changed in parts.
  defp change_number(data) do
    case Regex.run(~r/[0-9]{1,20}/, data,
           return: :index,
           offset: :rand.uniform(byte_size(data)) - 1
         ) do
      [{at, len}] ->
        {head, rest} = :erlang.split_binary(data, at)
        {digits, tail} = :erlang.split_binary(rest, len)
        n = String.to_integer(digits)

        changed =
          case :rand.uniform(6) do
            1 -> n + 1
            2 -> n - 1
            3 -> n * 2
            4 -> div(n, 2)
            5 -> -n
            6 -> :rand.uniform(1 <<< :rand.uniform(64))
          end

        <<head::binary, Integer.to_string(changed)::binary, tail::binary>>

      nil ->
        overwrite(data, <<random_byte()>>)
    end
  end

  # Reaches deep recursions, and code that is slow for long inputs.
  defp repeat(bytes) do
    bytes = binary_part(bytes, 0, min(byte_size(bytes), :rand.uniform(16)))
    # Mostly a few times, as long inputs are slow and rarely needed.
    copies = 1 <<< min(:rand.uniform(8), :rand.uniform(8))
    :binary.copy(bytes, min(copies, div(@repeated, byte_size(bytes))))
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
