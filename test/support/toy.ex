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

  def safe(data), do: byte_size(data)
end
