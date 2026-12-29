defmodule Kabeam.CompareTest do
  # Instrumentation and the records are global to the VM.
  use ExUnit.Case, async: false

  alias Kabeam.{Compare, Coverage, Engine, Toy, ToyPlaces}

  defmodule Checksum do
    use Kabeam.Target
    def fuzz(data), do: Toy.checksum(data)
  end

  defmodule Secrets do
    use Kabeam.Target
    def fuzz(data), do: Toy.secrets(data)
  end

  defmodule Pattern do
    use Kabeam.Target
    def fuzz(data), do: Toy.pattern(data)
  end

  defmodule InFn do
    use Kabeam.Target
    def fuzz(data), do: ToyPlaces.in_fn(data)
  end

  defp fuzz(target, module \\ Toy),
    do: Engine.run(target, modules: [module], seed: 1, runs: 100_000, quiet: true)

  defp pairs(fun), do: fun |> Compare.trace() |> elem(1)

  test "a checksum is solved" do
    assert %{findings: [%{message: message, input: <<crc::32, body::binary>>}]} = fuzz(Checksum)
    assert message =~ "checksum"
    assert crc == :erlang.crc32(body)
  end

  test "keys and prefixes that are computed at runtime are solved" do
    assert %{findings: [%{message: message}]} = fuzz(Secrets)
    assert message =~ "secrets"
  end

  test "guards, pinned variables and literals at a position are solved" do
    assert %{findings: [%{message: message, input: input}]} = fuzz(Pattern)
    assert message =~ "pattern"
    assert <<crc::32, size::16, body::binary>> = input
    assert size == byte_size(body)
    assert crc == :erlang.crc32(body)
  end

  test "a pattern of an anonymous function is solved" do
    assert %{findings: [%{message: message}]} = fuzz(InFn, ToyPlaces)
    assert message =~ "in fn"
  end

  describe "instrumented code" do
    test "anonymous functions match the same, and fail the same" do
      values = [nil, 1, 501, 1234, "", "ab", "abc", "xyz", <<1, 2, "x">>, <<1>>, {1, 2}]
      {:module, _} = reload(ToyPlaces)
      run = fn -> for a <- values, b <- values, do: ToyPlaces.fns(a, b) end
      expected = run.()
      Coverage.instrument([ToyPlaces])
      assert expected == run.()
      assert {^expected, [_ | _]} = Compare.trace(run)

      # Also if no clause matches, with values from around the function.
      pairs = pairs(fn -> ToyPlaces.fns("abx", "xyz") end)
      assert {:equal, "abx", "abc"} in pairs
      assert {:equal, "abx", "xyz"} in pairs
    end

    test "matches the same, and fails the same" do
      values =
        [nil, 1, 501, "", "ab", "abc", "abx", "x", <<1, 2, "x">>, <<1, ?x, "tail">>] ++
          [[1, 1], [1, 2], [], {1, 2}, %{"key" => "value", 1 => 5}, %{k: 1}, <<1::3>>]

      {:module, _} = reload(Toy)
      run = fn -> for a <- values, b <- values, do: Toy.matches(a, b) end
      expected = run.()
      Coverage.instrument([Toy])
      assert expected == run.()
      assert {^expected, [_ | _]} = Compare.trace(run)
    end

    test "receive, try and comprehensions match the same" do
      values = [nil, 1, 501, 1234, "", "abc", "abd", "xyz", "xAByCD", {1, 2}]
      {:module, _} = reload(ToyPlaces)
      run = fn -> for a <- values, b <- values, do: ToyPlaces.places(a, b) end
      expected = run.()
      for _ <- values, _ <- values, do: receive(do: (_ -> :ok), after: (0 -> :ok))
      Coverage.instrument([ToyPlaces])
      assert expected == run.()
      for _ <- values, _ <- values, do: receive(do: (_ -> :ok), after: (0 -> :ok))
      assert {^expected, [_ | _]} = Compare.trace(run)

      pairs = pairs(fn -> ToyPlaces.places("abd", "xyz") end)
      assert {:equal, "abd", "xyz"} in pairs
      assert {:equal, "abd", "abc"} in pairs
      assert {:equal, 0x4344, 0x4142} in pairs(fn -> ToyPlaces.places("xCD", 1) end)
      assert {:equal, "abd", "xyz"} in pairs(fn -> ToyPlaces.places(nil, "abd") end)
    end

    test "returns the same, with and without recording" do
      Code.ensure_loaded!(Toy)
      pairs = [{1, 1}, {1, 1.0}, {1, 2}, {"ab", "a"}, {"a", "ab"}, {:a, nil}, {~c"a", "a"}]
      # Its functions are only changed by `instrument/1`, but earlier tests may have done that.
      {:module, _} = reload(Toy)
      expected = for {a, b} <- pairs, do: Toy.comparisons(a, b)

      Coverage.instrument([Toy])
      assert expected == for({a, b} <- pairs, do: Toy.comparisons(a, b))

      assert {^expected, [_ | _]} =
               Compare.trace(fn -> for {a, b} <- pairs, do: Toy.comparisons(a, b) end)
    end

    test "records patterns and guards" do
      Coverage.instrument([Toy])
      pairs = fn a, b -> pairs(fn -> Toy.matches(a, b) end) end

      assert {:equal, "one", "two"} in pairs.("one", "two")
      # The start of a binary, a binary behind another part, and a repeated variable.
      assert {:equal, "a", "ab"} in pairs.("a", "")
      assert {:equal, "liat", "tail"} in pairs.("", <<1, "xliat">>)
      assert {:equal, 5678, 1234} in pairs.([1234, 5678], 0)
      # Map keys and values, and a guard on a value.
      assert {:equal, "key", "other"} in pairs.(%{"other" => 1}, 0)
      assert {:equal, "eulav", "value"} in pairs.(%{"key" => "eulav", 1 => 2}, 1)
      assert {:equal, 1234, 5678} in pairs.(%{k: 1234}, 5678)
      # Clauses of functions, also if none matches.
      assert {:equal, 0x0304, 0x0102} in pairs.(<<3, 4>>, 0)
      assert {:order, 400, 500} in pairs.(400, 400)
    end

    test "evaluates arguments once and in order" do
      Coverage.instrument([Toy])
      assert_raise RuntimeError, "evaluated again", fn -> Toy.order("x") end
      assert [{:equal, "1", "2"}] = pairs(fn -> catch_error(Toy.order("x")) end)
    end

    test "records nothing unless asked to" do
      Coverage.instrument([Toy])
      Toy.checksum("12345678")
      assert [] = pairs(fn -> :ok end)
      assert [{:equal, _, 0x31323334}] = pairs(fn -> Toy.checksum("12345678") end)
    end

    test "Erlang filters still fail like guards" do
      forms =
        for form <- [
              "-module(kabeam_filters).",
              "-export([f/2]).",
              "f(L, Y) -> [X || X <- L, hd(X) == Y]."
            ] do
          {:ok, tokens, _} = form |> String.to_charlist() |> :erl_scan.string()
          {:ok, form} = :erl_parse.parse_form(tokens)
          form
        end

      {:ok, module, beam} = :compile.forms(forms, [:debug_info])
      dir = Path.join(System.tmp_dir!(), "kabeam-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "#{module}.beam"), beam)
      Code.prepend_path(dir)
      Coverage.instrument([module])
      assert [[1]] = apply(module, :f, [[[1], [], [2]], 1])
      Code.delete_path(dir)
    end
  end

  describe "recording" do
    setup do: Compare.init()

    test "a loop does not crowd out other comparisons" do
      pairs =
        pairs(fn ->
          for n <- 1..10_000, do: Compare.compare(:==, :loop, n, 0)
          Compare.compare(:==, :other, "a", "b")
        end)

      assert length(pairs) == 33
      assert {:equal, "a", "b"} in pairs
    end

    test "covers other processes, and never raises" do
      assert [{:equal, "a", "b"}] =
               pairs(fn ->
                 Task.await(Task.async(fn -> Compare.compare(:==, 1, "a", "b") end))
                 Compare.call(:element, 2, "a", [:x | :improper])
                 Compare.call(:equal, 3, [:x], ["a"])
                 Compare.call(:prefix, 4, nil, self())
               end)
    end

    test "only the compared part of a value counts" do
      assert [{:equal, "ab", "xy"}] = pairs(fn -> Compare.call(:prefix, 1, "abcd", "xy") end)
      assert [{:equal, "cd", "xy"}] = pairs(fn -> Compare.call(:suffix, 1, "abcd", "xy") end)
      assert [{:equal, "", "xy"}] = pairs(fn -> Compare.call(:infix, 1, "abcd", "xy") end)
    end

    test "stops after an exception" do
      assert catch_error(Compare.trace(fn -> raise "oops" end))
      Compare.compare(:==, 1, "a", "b")
      assert [] = pairs(fn -> :ok end)
    end
  end

  describe "candidates/4" do
    defp candidates(data, pair, max_len \\ 100),
      do: Compare.candidates(data, [pair], 1000, max_len)

    test "replace integers in each form" do
      assert <<9, 0x1234::16, 9>> in candidates(<<9, 0x0102::16, 9>>, {:equal, 0x0102, 0x1234})
      assert <<0x1234::little-32>> in candidates(<<7::little-32>>, {:equal, 0x1234, 7})
      assert <<-2::64>> in candidates(<<5::64>>, {:equal, 5, -2})
      assert "n=1234;" in candidates("n=57;", {:equal, 57, 1234})
      assert "#ff" in candidates("#1f", {:equal, 0x1F, 0xFF})
    end

    test "replace binaries, also as hex" do
      assert ["a-secret"] = candidates("a-guess", {:equal, "guess", "secret"})
      assert "787a" in candidates("6162", {:equal, "ab", "xz"})
    end

    test "an ordering is tried on both sides of the limit" do
      candidates = candidates("5", {:order, 5, 100})
      for n <- ["99", "100", "101"], do: assert(n in candidates)
    end

    test "respect the limits" do
      assert [] = candidates("ab", {:equal, "ab", "abcdef"}, 5)
      assert 3 = length(Compare.candidates("5", [{:order, 5, 1000}], 3, 100))
      assert [] = candidates("unrelated", {:equal, "x", "y"})
    end
  end

  defp reload(module) do
    :code.purge(module)
    :code.load_file(module)
  end
end
