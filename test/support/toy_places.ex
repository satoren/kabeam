defmodule Kabeam.ToyPlaces do
  @moduledoc false
  # Patterns in all places other than functions and `case`. Not in `Kabeam.Toy`, as the literals
  # here would be in the dictionary of all its tests.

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

  # The places that get a value from somewhere else.
  def places(a, b) do
    send(self(), {:message, a})

    [
      receive do
        {:message, ^b} -> 1
        {:message, "ab" <> rest} -> rest
      after
        0 -> 2
      end,
      try do
        if is_atom(a), do: throw(b), else: a
      rescue
        e -> e
      catch
        "xyz" -> 3
        value -> {:thrown, value}
      else
        ^b -> 4
        "abc" <> _ -> 5
        _ -> 6
      end,
      for({^b, x} <- [{a, 1}, {b, 2}], do: x),
      for({x, y} <- [{a, b}], x == y or y > 1000, do: x),
      for(<<n, 0x4142::16 <- if(is_binary(a), do: a, else: "")>>, do: n),
      a == b and b != 500
    ]
  end
end
