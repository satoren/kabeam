defmodule Kabeam.Many do
  @moduledoc false

  # More branches than fit in one block of counters.
  for n <- 1..300, do: def(f(<<unquote(n)::16>>), do: unquote(n))
end
