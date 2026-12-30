defmodule Kabeam.Compare do
  @moduledoc """
  Gets past comparisons with values that are only known at runtime, such as checksums.

  `Kabeam.Coverage` lets comparisons in the instrumented code go through this module.
  `trace/1` records what they compare. Where one side of a comparison occurs in the
  input, `candidates/4` puts the other side in its place.
  """

  # Everything up to `trace/1` runs inside instrumented code. It may only call modules
  # that cannot be instrumented themselves (Enum can), or it would record itself forever.

  # Whether to record. This is asked all the time, and nothing else is as fast: an atom is
  # looked up faster than a tuple, and replacing a boolean does not make other processes
  # collect garbage. `Kabeam.Patterns` has this key, too.
  @key __MODULE__

  # Pairs recorded per comparison in the code, so that a loop does not crowd out the others.
  @pairs_per_site 32
  # Keys or elements that one lookup is compared with.
  @elements 64
  # How often to record the patterns and guards of a function or `case` per run.
  @groups 64
  # Longer values, in bytes, are not recorded.
  @max_size 1024

  # Whether an integer has a signed or unsigned form of `size` bits.
  defguardp fits?(n, size) when n >= -:erlang.bsl(1, size - 1) and n < :erlang.bsl(1, size)

  # Pairs to look for in the input, and places to replace the same value.
  @pairs 128
  @places 4

  @doc "Must be called before instrumented code runs. The caller then owns the records."
  def init do
    :persistent_term.put(@key, false)

    if :ets.whereis(__MODULE__) == :undefined,
      do: :ets.new(__MODULE__, [:named_table, :public, :set])

    :ok
  end

  # In the place of `left op right`.
  for op <- [:==, :"/=", :"=:=", :"=/=", :<, :>, :"=<", :>=] do
    kind = if op in [:<, :>, :"=<", :>=], do: :order, else: :equal

    @doc false
    def compare(unquote(op), site, left, right) do
      if tracing?(), do: record(unquote(kind), site, left, right)
      :erlang.unquote(op)(left, right)
    end
  end

  # The calls that compare: the positions of the two values, and how they are compared.
  @calls %{
    {String, :starts_with?, 2} => {0, 1, :prefix},
    {String, :replace_prefix, 3} => {0, 1, :prefix},
    {String, :trim_leading, 2} => {0, 1, :prefix},
    {:string, :prefix, 2} => {0, 1, :prefix},
    {:lists, :prefix, 2} => {1, 0, :prefix},
    {String, :ends_with?, 2} => {0, 1, :suffix},
    {String, :replace_suffix, 3} => {0, 1, :suffix},
    {String, :trim_trailing, 2} => {0, 1, :suffix},
    {:lists, :suffix, 2} => {1, 0, :suffix},
    {String, :contains?, 2} => {0, 1, :infix},
    {:binary, :match, 2} => {0, 1, :infix},
    {:binary, :split, 2} => {0, 1, :infix},
    {String, :equivalent?, 2} => {0, 1, :equal},
    {:string, :equal, 2} => {0, 1, :equal},
    {:crypto, :hash_equals, 2} => {0, 1, :equal},
    {Plug.Crypto, :secure_compare, 2} => {0, 1, :equal},
    {Map, :get, 2} => {1, 0, :element},
    {Map, :get, 3} => {1, 0, :element},
    {Map, :fetch, 2} => {1, 0, :element},
    {Map, :fetch!, 2} => {1, 0, :element},
    {Map, :has_key?, 2} => {1, 0, :element},
    {Access, :get, 2} => {1, 0, :element},
    {Access, :get, 3} => {1, 0, :element},
    {MapSet, :member?, 2} => {1, 0, :element},
    {Enum, :member?, 2} => {1, 0, :element},
    {:maps, :get, 2} => {0, 1, :element},
    {:maps, :get, 3} => {0, 1, :element},
    {:maps, :find, 2} => {0, 1, :element},
    {:maps, :is_key, 2} => {0, 1, :element},
    {:lists, :member, 2} => {0, 1, :element}
  }

  @doc false
  def calls, do: @calls

  # Before a call in `calls/0`.
  @doc false
  def call(kind, site, value, other) do
    if tracing?(), do: record(kind, site, value, other)
    :ok
  end

  # Whether to record a group of clauses. That takes longer than a single comparison, so
  # not every time in a loop.
  @doc false
  def probe?({_, _} = site) do
    tracing?() and
      :ets.update_counter(__MODULE__, {:group, site}, 1, {{:group, site}, 0}) <= @groups
  catch
    :error, _ -> false
  end

  # Calls `record` with the messages that wait for a `receive`.
  @doc false
  def mailbox(record) do
    {:messages, messages} = :erlang.process_info(self(), :messages)
    record_messages(record, messages, @elements)
  end

  defp record_messages(record, [message | rest], count) when count > 0 do
    record.(message)
    record_messages(record, rest, count - 1)
  end

  defp record_messages(_record, _messages, _count), do: :ok

  @doc false
  def tracing?, do: :persistent_term.get(@key)

  # A process that outlives its run may still get here when the table is gone.
  defp record(kind, site, left, right) do
    do_record(kind, site, left, right)
  catch
    :error, _ -> :ok
  end

  defp do_record(:equal, _site, same, same), do: :ok

  defp do_record(kind, site, left, right) when is_integer(left) and is_integer(right),
    do: insert(site, {if(kind == :order, do: :order, else: :equal), left, right})

  defp do_record(:element, site, value, %{__struct__: MapSet, map: map}),
    do: do_record(:element, site, value, map)

  defp do_record(:element, site, value, map) when is_map(map),
    do: record_keys(site, value, :maps.next(:maps.iterator(map)), @elements)

  defp do_record(:element, site, value, list) when is_list(list),
    do: record_each(:equal, site, value, list, @elements)

  defp do_record(:element, _site, _value, _other), do: :ok

  # Such as `String.starts_with?(value, ["a", "b"])`. A charlist is not a list of values.
  defp do_record(kind, site, left, [first | _] = list) when is_binary(left) and is_binary(first),
    do: record_each(kind, site, left, list, @elements)

  defp do_record(kind, site, left, right) do
    case {bytes(left), bytes(right)} do
      {left, right} when is_binary(left) and is_binary(right) ->
        left = part(kind, left, byte_size(right))

        if left != right and byte_size(left) <= @max_size and byte_size(right) <= @max_size,
          do: insert(site, {:equal, left, right})

      _ ->
        :ok
    end
  end

  defp record_each(kind, site, value, [other | rest], count) when count > 0 do
    do_record(kind, site, value, other)
    record_each(kind, site, value, rest, count - 1)
  end

  defp record_each(_kind, _site, _value, _rest, _count), do: :ok

  defp record_keys(site, value, {key, _, next}, count) when count > 0 do
    do_record(:equal, site, value, key)
    record_keys(site, value, :maps.next(next), count - 1)
  end

  defp record_keys(_site, _value, _next, _count), do: :ok

  # The part of `left` that is compared with `size` bytes. Nothing means anywhere.
  defp part(:prefix, left, size), do: :erlang.binary_part(left, 0, min(size, byte_size(left)))

  defp part(:suffix, left, size) do
    size = min(size, byte_size(left))
    :erlang.binary_part(left, byte_size(left) - size, size)
  end

  defp part(:infix, _left, _size), do: <<>>
  defp part(_kind, left, _size), do: left

  defp bytes(value) when is_binary(value), do: value

  defp bytes([_ | _] = value) when length(value) <= @max_size do
    :erlang.list_to_binary(value)
  catch
    # Not a charlist.
    :error, _ -> nil
  end

  defp bytes(_value), do: nil

  # `{pair, site}` for each pair, and `{site, count}`.
  defp insert(site, pair) do
    if :ets.insert_new(__MODULE__, {{site, pair}}) and
         :ets.update_counter(__MODULE__, site, 1, {site, 0}) > @pairs_per_site,
       do: :ets.delete(__MODULE__, {site, pair})

    :ok
  end

  @doc """
  Calls `fun` and returns its result and the pairs that were compared in the meantime,
  as `{:equal | :order, left, right}`. Both sides are integers, or both are binaries.
  """
  def trace(fun) do
    :ets.delete_all_objects(__MODULE__)
    :persistent_term.put(@key, true)

    result =
      try do
        fun.()
      after
        :persistent_term.put(@key, false)
      end

    pairs = for [pair] <- :ets.match(__MODULE__, {{:_, :"$1"}}), do: pair
    :ets.delete_all_objects(__MODULE__)
    # Sorted, so that runs with the same `:seed` do not depend on the order in the table.
    {result, pairs |> Enum.sort() |> Enum.dedup()}
  end

  @doc "Up to `count` random variants of `data` in which one side of a pair replaces the other."
  def candidates(_data, [], _count, _max_len), do: []

  def candidates(data, pairs, count, max_len) do
    index = index(data, [])

    pairs
    |> Enum.take_random(@pairs)
    |> Enum.flat_map(&replace(data, index, &1))
    |> Enum.reject(&(&1 == data or byte_size(&1) > max_len))
    |> Enum.uniq()
    |> Enum.take_random(count)
  end

  # Any two bytes that follow each other in the input. Most of what `replace/4` looks for is
  # not there, and this tells it a lot faster than a search through a long input.
  defp index(<<two::16, _::binary>> = data, acc) do
    <<_, rest::binary>> = data
    index(rest, [{two, []} | acc])
  end

  defp index(_data, acc), do: :maps.from_list(acc)

  # False if `bytes` are not in the input for sure.
  defp maybe_in?(<<two::16, _::binary>> = bytes, index),
    do: is_map_key(index, two) and is_map_key(index, last_two(bytes))

  defp maybe_in?(_bytes, _index), do: true

  defp last_two(bytes),
    do: bytes |> :erlang.binary_part(byte_size(bytes), -2) |> :binary.decode_unsigned()

  # Either side can come from the input.
  defp replace(data, index, {:order, left, right}) do
    replace(data, index, left, [right - 1, right, right + 1]) ++
      replace(data, index, right, [left - 1, left, left + 1])
  end

  defp replace(data, index, {:equal, left, right}),
    do: replace(data, index, left, [right]) ++ replace(data, index, right, [left])

  # Nothing to replace: it can go anywhere.
  defp replace(data, _index, "", [to]),
    do: [splice(data, :rand.uniform(byte_size(data) + 1) - 1, 0, to)]

  # Most values are not in the input, so look for `from` before encoding anything else.
  defp replace(data, index, from, all_to) do
    for encoding <- encodings(from),
        from = encode(encoding, from),
        maybe_in?(from, index),
        {at, size} <- data |> :binary.matches(from) |> Enum.take_random(@places),
        to <- all_to,
        bytes = encode(encoding, to),
        do: splice(data, at, size, bytes)
  end

  # The forms that a value may have in the input. `encode/2` returns nil if it has none.
  defp encodings(n) when is_integer(n) do
    raw = for size <- [16, 32, 64], fits?(n, size), endian <- [:big, :little], do: {endian, size}
    raw = if fits?(n, 8), do: [{:big, 8} | raw], else: raw
    if n < 0, do: [:raw | raw], else: [:raw, :upper, :lower | raw]
  end

  defp encodings(_binary), do: [:raw, :upper, :lower]

  defp encode(:raw, n) when is_integer(n), do: Integer.to_string(n)
  defp encode(:upper, n) when is_integer(n) and n >= 0, do: Integer.to_string(n, 16)

  defp encode(:lower, n) when is_integer(n) and n >= 0,
    do: String.downcase(encode(:upper, n), :ascii)

  defp encode({_, size}, n) when not fits?(n, size), do: nil
  defp encode({:big, size}, n), do: <<n::size(size)>>
  defp encode({:little, size}, n), do: <<n::size(size)-little>>
  defp encode(:raw, bytes) when is_binary(bytes), do: bytes
  defp encode(:upper, bytes) when is_binary(bytes), do: Base.encode16(bytes)
  defp encode(:lower, bytes) when is_binary(bytes), do: Base.encode16(bytes, case: :lower)
  defp encode(_, _), do: nil

  defp splice(data, at, size, bytes) do
    {head, rest} = :erlang.split_binary(data, at)
    <<head::binary, bytes::binary, binary_part(rest, size, byte_size(rest) - size)::binary>>
  end
end
