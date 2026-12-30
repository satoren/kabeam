defmodule Kabeam.Mutator do
  @moduledoc "Random byte-level mutations. `dict` is a tuple of binaries."

  import Bitwise

  @interesting {<<0>>, <<1>>, <<127>>, <<128>>, <<255>>, <<0, 0>>, <<255, 255>>, <<0::32>>,
                <<0x7FFFFFFF::32>>, <<0xFFFFFFFF::32>>, "-1", "0", "1e999",
                "99999999999999999999", "\n", "\r\n", "\"", "\\", "é", "😀", <<0xC3>>,
                <<0xED, 0xA0, 0x80>>}

  # Bytes that one mutation may add by repeating a part.
  @repeated 512

  # Every function that needs random numbers takes the state of the generator last, and returns
  # the next one. `:rand.uniform/1` would keep it in the process dictionary, which takes about
  # as long as making the number, and one mutation needs dozens of them.

  @doc "Applies 1 to 16 stacked mutations. `other` is a second input for splicing."
  def mutate(data, other, dict, max_len) do
    {n, rand} = uniform(5, load())
    {mutated, rand} = steps(1 <<< (n - 1), data, other, dict, rand)
    store(rand)
    truncate(mutated, max_len)
  end

  defp uniform(n, rand), do: :rand.uniform_s(n, rand)

  # The state of `:rand` in this process, which is seeded if it was not yet.
  defp load do
    case :rand.export_seed() do
      :undefined -> :rand.seed(:exsss)
      exported -> :rand.seed_s(exported)
    end
  end

  defp store(rand), do: :rand.seed(rand)

  defp steps(0, data, _other, _dict, rand), do: {data, rand}

  defp steps(rounds, data, other, dict, rand) do
    {data, rand} = step(data, other, dict, rand)
    steps(rounds - 1, data, other, dict, rand)
  end

  defp step(<<>>, other, dict, rand) do
    case uniform(3, rand) do
      {1, rand} -> random_bytes(rand)
      {2, rand} -> token(dict, rand)
      {3, rand} -> slice(other, rand)
    end
  end

  defp step(data, other, dict, rand) do
    size = byte_size(data)
    {n, rand} = uniform(20, rand)

    # The last ones matter less often, and must not take many runs from the others.
    case n do
      n when n in [1, 2] -> flip_bit(data, size, rand)
      n when n in [3, 4] -> random_byte(rand) |> overwrite(data)
      n when n in [5, 6] -> random_bytes(rand) |> insert(data)
      n when n in [7, 8] -> delete(data, size, rand)
      n when n in [9, 10] -> slice(data, rand) |> insert(data)
      n when n in [11, 12] -> token(dict, rand) |> insert(data)
      n when n in [13, 14] -> token(dict, rand) |> overwrite(data)
      n when n in [15, 16] -> pick(@interesting, rand) |> insert(data)
      n when n in [17, 18] -> splice(data, other, rand)
      19 -> change(data, size, rand)
      20 -> slice(data, rand) |> repeat() |> insert(data)
    end
  end

  defp flip_bit(data, size, rand) do
    {at, rand} = uniform(size, rand)
    {bit, rand} = uniform(8, rand)
    {head, <<byte, tail::binary>>} = :erlang.split_binary(data, at - 1)
    {<<head::binary, bxor(byte, 1 <<< (bit - 1)), tail::binary>>, rand}
  end

  defp insert({bytes, rand}, data) do
    {at, rand} = uniform(byte_size(data) + 1, rand)
    {head, tail} = :erlang.split_binary(data, at - 1)
    {<<head::binary, bytes::binary, tail::binary>>, rand}
  end

  defp overwrite({bytes, rand}, data) do
    {at, rand} = uniform(byte_size(data), rand)
    {head, tail} = :erlang.split_binary(data, at - 1)
    drop = min(byte_size(bytes), byte_size(tail))
    tail = binary_part(tail, drop, byte_size(tail) - drop)
    {<<head::binary, bytes::binary, tail::binary>>, rand}
  end

  defp delete(data, size, rand) do
    {at, rand} = uniform(size, rand)
    left = size - at + 1
    # Mostly short, but a long input must be able to lose a large part as well.
    {n, rand} = uniform(4, rand)
    {len, rand} = uniform(if(n == 1, do: left, else: min(left, 32)), rand)
    {head, rest} = :erlang.split_binary(data, at - 1)
    {<<head::binary, binary_part(rest, len, byte_size(rest) - len)::binary>>, rand}
  end

  defp change(data, size, rand) do
    case uniform(2, rand) do
      {1, rand} -> add(data, size, rand)
      {2, rand} -> change_number(data, rand)
    end
  end

  # Changes a binary integer by up to 16, such as a length.
  defp add(data, size, rand) do
    # Which random numbers `Enum.random/1` takes depends on the version of Elixir.
    store(rand)
    bytes = Enum.random(for n <- [1, 2, 4], n <= size, do: n)
    rand = load()

    bits = bytes * 8
    {at, rand} = uniform(size - bytes + 1, rand)
    {sign, rand} = uniform(2, rand)
    {delta, rand} = uniform(16, rand)
    delta = if sign == 1, do: delta, else: -delta
    {endian, rand} = uniform(2, rand)
    {head, rest} = :erlang.split_binary(data, at - 1)
    # Not matched with `size(bits)`, as Elixir 1.20 wants a pin there and older versions
    # do not know it.
    {number, tail} = :erlang.split_binary(rest, bytes)

    if endian == 1 do
      n = :binary.decode_unsigned(number, :big) + delta
      {<<head::binary, n::size(bits), tail::binary>>, rand}
    else
      n = :binary.decode_unsigned(number, :little) + delta
      {<<head::binary, n::size(bits)-little, tail::binary>>, rand}
    end
  end

  # Changes a number that is written in digits. Longer ones are changed in parts.
  defp change_number(data, rand) do
    {from, rand} = uniform(byte_size(data), rand)
    {_, rest} = :erlang.split_binary(data, from - 1)

    case digits_at(rest, from - 1) do
      {at, len} ->
        {head, rest} = :erlang.split_binary(data, at)
        {digits, tail} = :erlang.split_binary(rest, len)
        {changed, rand} = digits |> String.to_integer() |> changed(rand)
        {<<head::binary, Integer.to_string(changed)::binary, tail::binary>>, rand}

      nil ->
        random_byte(rand) |> overwrite(data)
    end
  end

  # Where the first digits are, up to 20 of them. A regular expression takes longer to start
  # than most inputs take to search.
  defp digits_at(<<digit, rest::binary>>, at) when digit in ?0..?9, do: {at, digits(rest, 1)}
  defp digits_at(<<_, rest::binary>>, at), do: digits_at(rest, at + 1)
  defp digits_at(<<>>, _at), do: nil

  defp digits(<<digit, rest::binary>>, count) when digit in ?0..?9 and count < 20,
    do: digits(rest, count + 1)

  defp digits(_rest, count), do: count

  defp changed(n, rand) do
    {kind, rand} = uniform(6, rand)

    case kind do
      1 ->
        {n + 1, rand}

      2 ->
        {n - 1, rand}

      3 ->
        {n * 2, rand}

      4 ->
        {div(n, 2), rand}

      5 ->
        {-n, rand}

      6 ->
        {bits, rand} = uniform(64, rand)
        uniform(1 <<< bits, rand)
    end
  end

  # Reaches deep recursions, and code that is slow for long inputs.
  defp repeat({bytes, rand}) do
    {size, rand} = uniform(16, rand)
    bytes = binary_part(bytes, 0, min(byte_size(bytes), size))
    # Mostly a few times, as long inputs are slow and rarely needed.
    {a, rand} = uniform(8, rand)
    {b, rand} = uniform(8, rand)
    copies = 1 <<< min(a, b)
    {:binary.copy(bytes, min(copies, div(@repeated, byte_size(bytes)))), rand}
  end

  defp splice(data, other, rand) do
    {size, rand} = uniform(byte_size(data), rand)
    {tail, rand} = slice(other, rand)
    {<<binary_part(data, 0, size)::binary, tail::binary>>, rand}
  end

  defp slice(<<>>, rand), do: {<<>>, rand}

  defp slice(data, rand) do
    {at, rand} = uniform(byte_size(data), rand)
    {len, rand} = uniform(byte_size(data) - at + 1, rand)
    {binary_part(data, at - 1, len), rand}
  end

  defp token({}, rand), do: random_bytes(rand)
  defp token(dict, rand), do: pick(dict, rand)

  defp pick(tuple, rand) do
    {n, rand} = uniform(tuple_size(tuple), rand)
    {elem(tuple, n - 1), rand}
  end

  defp random_bytes(rand) do
    {count, rand} = uniform(8, rand)
    random_bytes(count, <<>>, rand)
  end

  defp random_bytes(0, acc, rand), do: {acc, rand}

  defp random_bytes(count, acc, rand) do
    {byte, rand} = uniform(256, rand)
    random_bytes(count - 1, <<acc::binary, byte - 1>>, rand)
  end

  defp random_byte(rand) do
    {byte, rand} = uniform(256, rand)
    {<<byte - 1>>, rand}
  end

  # Copy so a small input does not keep a large parent binary alive.
  defp truncate(data, max_len) when byte_size(data) > max_len,
    do: data |> binary_part(0, max_len) |> :binary.copy()

  defp truncate(data, _max_len), do: data
end
