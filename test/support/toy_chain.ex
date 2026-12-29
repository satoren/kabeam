defmodule Kabeam.ToyChain do
  @moduledoc false
  # Not in `Kabeam.Toy`, as so many clauses take a second to instrument.

  # Needs the whole input, or it would be shortened to the values that are right already.
  def start(data) when byte_size(data) >= 800, do: chain(0, data)
  def start(_), do: :no

  # Each value that is put right shows another one that is wrong.
  for n <- 0..199 do
    def chain(unquote(n), <<crc::32, rest::binary>>) do
      if crc == :erlang.crc32(<<unquote(n)>>), do: chain(unquote(n + 1), rest), else: :no
    end
  end

  def chain(_, _), do: :no
end
