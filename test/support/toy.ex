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
end
