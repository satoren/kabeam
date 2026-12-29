defmodule Kabeam.Toy do
  @moduledoc false

  # Each byte is its own branch, so only coverage feedback finds the bug quickly.
  def nested(<<a, rest::binary>>) do
    case a do
      ?F -> second(rest)
      _ -> :no
    end
  end

  def nested(_), do: :no

  defp second(<<?U, rest::binary>>), do: third(rest)
  defp second(_), do: :no

  defp third(<<?Z, rest::binary>>), do: fourth(rest)
  defp third(_), do: :no

  defp fourth(<<n, _::binary>>) when n > 200, do: raise("found it")
  defp fourth(_), do: :no

  # A single comparison: needs the dictionary taken from the code.
  def magic("%MAGIC-HEADER%" <> _), do: raise("magic")
  def magic(_), do: :no

  def hang("x" <> _), do: Process.sleep(:infinity)
  def hang(_), do: :no

  def atom(data), do: data |> Base.encode16() |> String.slice(0, 200) |> String.to_atom()

  # Every wrong byte raises, so the way to the bug leads through known crashes.
  def strict(<<?F, rest::binary>>), do: strict2(rest)
  def strict(_), do: :no

  defp strict2(<<?U, rest::binary>>), do: strict3(rest)
  defp strict2(_), do: raise(ArgumentError, "bad")

  defp strict3(<<?Z, rest::binary>>), do: strict4(rest)
  defp strict3(_), do: raise(ArgumentError, "bad")

  defp strict4(<<n, _::binary>>) when n > 200, do: throw(:deep)
  defp strict4(_), do: raise(ArgumentError, "bad")

  # Slow and fast inputs take exactly the same branches.
  def slow("x" <> rest), do: Process.sleep(byte_size(rest) * 10_000)
  def slow(_), do: :no

  def hangs("A" <> _), do: hang_a()
  def hangs("B" <> _), do: hang_b()
  # Tail calls, which leave no frame of this module.
  def hangs("C" <> _), do: Process.sleep(:infinity)
  def hangs("D" <> _), do: Enum.each(["x"], &Process.sleep(byte_size(&1) * 100_000))
  def hangs(_), do: :no

  defp hang_a, do: {:a, Process.sleep(:infinity)}
  defp hang_b, do: {:b, Process.sleep(:infinity)}

  # Exponential in the number of "(", and a hang can be noticed in any of the functions.
  def expression(data), do: {:expression, either(data)}
  defp either(data), do: {:either, term(data), term(data)}
  defp term(data), do: {:term, factor(data), factor(data)}
  defp factor("(" <> rest), do: {:factor, expression(rest)}
  defp factor(_), do: :no

  # Two loops, each of which calls other functions, below a common caller.
  def loops("A" <> _), do: {:a, loop_a(0)}
  def loops("B" <> _), do: {:b, loop_b(0)}
  def loops("C" <> rest), do: {:c, loops(rest)}
  def loops("D" <> _), do: {:d, loop_d(0)}
  def loops("E" <> _), do: {:e, ping(0)}
  def loops("F" <> _), do: {:f, tick(0)}
  def loops(_), do: :no

  defp loop_a(n), do: loop_a(helper(n) + other_helper(n))
  defp loop_b(n), do: loop_b(other_helper(n) + helper(n))

  # Nearly all of the time is spent in the helper.
  defp loop_d(n), do: loop_d(count_down(20_000) + n)
  defp count_down(0), do: 0
  defp count_down(n), do: count_down(n - 1)

  defp ping(n), do: pong(n + 1)
  defp pong(n), do: ping(n - 1)
  defp tick(n), do: tock(n + 1)
  defp tock(n), do: tick(n - 1)

  defp helper(n), do: length(Enum.to_list(1..200)) + rem(n, 2)
  defp other_helper(n), do: Enum.sum(Enum.map(1..200, &rem(&1 + n, 3)))

  # The same library function fails at two places.
  def two_sites("A" <> rest), do: {:a, String.to_integer(rest)}
  def two_sites("B" <> rest), do: {:b, String.to_integer(rest)}
  def two_sites(_), do: :no

  # One bug, reached at any recursion depth.
  def recursive("(" <> rest), do: [recursive(rest)]
  def recursive(")" <> _), do: raise("unbalanced")
  def recursive(_), do: []

  def leak_and_raise(data) do
    atom(data)
    raise "after leak"
  end

  # The magic value is not a literal here.
  def hashed(data) do
    if :erlang.phash2(data) == :erlang.phash2("s3cr3t" <> "-t0" <> "ken"), do: raise("hashed")
  end

  # The sum has to be right for every payload, and the rest is only read behind it.
  def checksum(<<crc::32, body::binary>>) do
    if :erlang.crc32(body) == crc and byte_size(body) > 3, do: raise("checksum")
  end

  def checksum(_), do: :no

  # Values that only exist at runtime, so they are not in the dictionary.
  def secrets(data) do
    [command | args] = String.split(data, " ")
    keys = %{runtime("login") => 1, runtime("logout") => 2}

    if Map.has_key?(keys, command) do
      arg = List.first(args) || ""

      if String.starts_with?(arg, runtime("user")) do
        if String.length(arg) > 40, do: raise("secrets")
      end
    end
  end

  defp runtime(name), do: name |> :erlang.md5() |> Base.encode16()

  # The same behind patterns and guards, which cannot call anything.
  def pattern(<<crc::32, size::16, body::binary>>) when size == byte_size(body) do
    case :erlang.crc32(body) do
      ^crc -> tag(body)
      _ -> :no
    end
  end

  def pattern(_), do: :no

  defp tag(<<_::8, 0xCAFEBABE::32, _::binary>>), do: raise("pattern")
  defp tag(_), do: :no

  # The same in an anonymous function, with a value from around it.
  def in_fn(data) do
    key = :erlang.phash2({__MODULE__, :key}, 0xFFFFFFFF)

    check = fn
      <<^key::32, _::binary>> -> raise "in fn"
      _ -> :no
    end

    check.(data)
  end

  # Shadowed variables, nested and recursive ones, and no clause that matches.
  def fns(a, b) do
    x = b

    [
      Enum.map([a, b], fn
        ^x -> 1
        <<n, x::binary-size(n), _::binary>> -> x
        x when x > 500 -> (fn y when y == x or y == b -> {x, y} end).(a)
        _ -> 0
      end),
      Enum.reduce([a, b], 0, fn
        "abc", acc -> [acc]
        ^a, acc when acc != 1234 -> {a, acc}
        _, acc -> acc
      end),
      try do
        (fn "xyz", ^b -> x end).(a, b)
      rescue
        e in FunctionClauseError -> {e.module, e.arity}
      end
    ]
  end

  # Memory runs out in a process that nothing is linked to.
  def blow_up("a" <> _) do
    spawn(fn -> grow_a([]) end)
    :ok
  end

  def blow_up("b" <> _) do
    spawn(fn -> grow_b([]) end)
    :ok
  end

  def blow_up(_), do: :no

  defp grow_a(list), do: grow_a([list | Enum.to_list(1..100)])
  defp grow_b(list), do: grow_b([list | Enum.to_list(1..100)])

  def matches(a, b) do
    c = {a, b}

    [
      case(a,
        do: (
          ^b -> 1
          {^b, _} -> 2
          "ab" <> ^b -> 3
          [x, x] -> x
          _ -> 4
        )
      ),
      case(c,
        do: (
          {x, x} -> x
          {x, y} when hd(x) == y or x > 1000 -> y
          {_, z} -> z
        )
      ),
      case(b,
        do: (
          <<n, x::binary-size(n), "tail", _::binary>> when x != a -> x
          _ -> 0
        )
      ),
      case(a,
        do: (
          %{"key" => "value", ^b => v} -> v
          %{k: k} when k == b -> k
          _ -> 0
        )
      ),
      heads(a, b),
      try(do: strict_heads(a, b), rescue: (e -> {e, List.first(__STACKTRACE__)})),
      try(do: ^b = a, rescue: (e -> e)),
      try(
        do:
          case(a,
            do: (
              ^b -> 1
              "xyz" -> 2
            )
          ),
        rescue: (e -> e)
      )
    ]
  end

  defp heads("ab" <> rest, rest), do: {:rest, rest}
  defp heads(<<0x0102::16, r::binary>>, b) when r == b or b === "x", do: r
  defp heads([a | _] = list, a) when length(list) != 300, do: list
  defp heads(a, _), do: a

  defp strict_heads("abc", b), do: b
  defp strict_heads(a, b) when a == b and a > 500, do: a

  # Every kind of rewritten expression, to compare with the original.
  def comparisons(a, b) do
    {a == b, a != b, a === b, a !== b, a < b, a > b, a <= b, a >= b,
     for(x <- [a, b], x == a, x != nil, do: x), String.contains?("#{a}", "#{b}"),
     Map.get(%{a => 1}, b, 2), %{a => 1}[b], b in [a, 3], Enum.member?([a], b),
     String.starts_with?("#{a}", ["#{b}", "x"])}
  end

  def order(data) do
    send(self(), 1)
    send(self(), 2)
    String.starts_with?(next(), next()) or data == next()
  end

  defp next do
    receive do
      n -> Integer.to_string(n)
    after
      0 -> raise "evaluated again"
    end
  end

  def safe(data), do: byte_size(data)

  def existing_atom(data) do
    atom = String.to_existing_atom(data)

    cond do
      atom == :kabeam_compared -> 1
      atom in [:kabeam_listed, :kabeam_member] -> 2
      true -> matched_atom(atom)
    end
  rescue
    ArgumentError -> :no
  end

  defp matched_atom(:kabeam_matched), do: raise("matched")
  defp matched_atom(_), do: :kabeam_returned

  # The size does not matter for the coverage, only for the crash.
  def padded("xxxxxxxx" <> _ = data, crashing) do
    if String.contains?(data, "KEY") do
      if byte_size(data) in crashing, do: raise("size")
      :key
    else
      :no
    end
  end

  def padded(_, _), do: :no
end
