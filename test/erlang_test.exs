defmodule Kabeam.ErlangTest do
  # What only Erlang has, or writes in another way. Instrumentation is global to the VM.
  use ExUnit.Case, async: false

  alias Kabeam.{Compare, Coverage}

  @moduletag :tmp_dir

  # Compiles `functions` to a module with `f/1`, and returns the results for `values`, which
  # must be the same afterwards, and all pairs that were recorded.
  defp check(dir, functions, values) do
    name = "kabeam_erlang_#{System.unique_integer([:positive])}"
    module = String.to_atom(name)
    file = Path.join(dir, name <> ".erl")
    File.write!(file, "-module(#{name}).\n-export([f/1]).\n" <> functions)
    options = [:debug_info, :return_errors, outdir: to_charlist(dir)]
    assert {:ok, ^module} = :compile.file(to_charlist(file), options)
    Code.prepend_path(dir)
    on_exit(fn -> Code.delete_path(dir) end)

    run = fn -> for value <- values, do: outcome(module, value) end
    expected = run.()
    coverage = Coverage.instrument([module])
    assert coverage.skipped == []
    assert run.() == expected
    assert {^expected, pairs} = Compare.trace(run)
    # It was not compiled without them.
    assert pairs != []
    {expected, pairs, coverage}
  end

  defp parse(code) do
    {:ok, tokens, _} = :erl_scan.string(to_charlist(code))

    tokens
    |> Enum.chunk_while(
      [],
      fn
        {:dot, _} = dot, form -> {:cont, Enum.reverse([dot | form]), []}
        token, form -> {:cont, [token | form]}
      end,
      fn [] -> {:cont, []} end
    )
    |> Enum.map(fn form -> with {:ok, form} <- :erl_parse.parse_form(form), do: form end)
  end

  defp outcome(module, value) do
    {:ok, module.f(value)}
  catch
    kind, reason ->
      own =
        for {^module, name, arity, info} <- __STACKTRACE__,
            do: {generated(name), arity, info[:line]}

      {kind, reason, own}
  after
    flush()
  end

  # The compiler numbers them.
  defp generated(name), do: name |> Atom.to_string() |> String.replace(~r/\d+/, "")

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  test "a module that does not compile leaves no gap in the branches", %{tmp_dir: dir} do
    Code.prepend_path(dir)
    on_exit(fn -> Code.delete_path(dir) end)

    [first, broken, last] =
      for name <- ~w(first broken last) do
        module = :"kabeam_#{name}_#{System.unique_integer([:positive])}"
        forms = parse("-module(#{module}). -export([f/1]). f(1) -> a; f(2) -> b.")
        bad = parse("-module(#{module}). -export([f/1]). f(1) -> a; f(2) -> nope().")
        # The code is fine, but not what the debug info says.
        info = if name == "broken", do: bad, else: forms
        data = {:debug_info_v1, :erl_abstract_code, {info, []}}
        {:ok, ^module, binary} = :compile.forms(forms, [])
        {:ok, ^module, chunks} = :beam_lib.all_chunks(binary)
        chunks = List.keystore(chunks, ~c"Dbgi", 0, {~c"Dbgi", :erlang.term_to_binary(data)})
        {:ok, binary} = :beam_lib.build_module(chunks)
        File.write!(Path.join(dir, "#{module}.beam"), binary)
        module
      end

    coverage = Coverage.instrument([first, broken, last])
    assert [{^broken, {:compile_failed, _}}] = coverage.skipped
    assert coverage.size == 4
    first.f(1)
    last.f(2)
    Coverage.collect(coverage)

    assert [true, false, false, true] =
             for({_, reached?} <- Coverage.branches(coverage), do: reached?)
  end

  test "a generated table with thousands of clauses", %{tmp_dir: dir} do
    # Every kind of constant, and what looks like one.
    values = [~s("a"), "[]", "{b, [1.5, $c]}", ~s(<<"d">>), "e", "<<N>>", "{N}", "[N | e]"]
    value = &Enum.at(values, rem(&1, length(values)))
    clauses = for n <- 1..3000, do: "f(#{n * 7} = N) -> _ = N, #{value.(n)};\n"
    constants = for n <- 1..3000, do: "g(#{n * 7}) -> #{String.replace(value.(n), "N", "9")};\n"
    source = "#{clauses}f(_) -> none.\n#{constants}g(_) -> none."

    module = :"kabeam_table_#{System.unique_integer([:positive])}"
    forms = parse("-module(#{module}). -export([f/1, g/1]). #{source}")
    {:ok, ^module, binary} = :compile.forms(forms, [:debug_info])
    File.write!(Path.join(dir, "#{module}.beam"), binary)
    Code.prepend_path(dir)
    on_exit(fn -> Code.delete_path(dir) end)

    calls = for name <- [:f, :g], n <- [7, 14, 21, 28, 35, 42, 49, 56, 21_000, 8], do: {name, n}
    before = for {name, n} <- calls, do: apply(module, name, [n])
    coverage = Coverage.instrument([module])
    assert before == for({name, n} <- calls, do: apply(module, name, [n]))
    Coverage.collect(coverage)
    assert Enum.count(Coverage.branches(coverage), &elem(&1, 1)) == length(calls)
  end

  test "receive", %{tmp_dir: dir} do
    {results, pairs, _} =
      check(
        dir,
        """
        f(X) ->
            Key = erlang:phash2(key),
            self() ! {other, X},
            self() ! {last, X},
            A = receive {_, Key} -> key; {_, <<"magic">>} -> magic after 0 -> none end,
            B = receive {last, Y} when Y =/= 1234 -> Y end,
            {A, B, receive after 0 -> done end}.
        """,
        [1, "magic", "other", 5000]
      )

    assert [ok: {:none, 1, :done}, ok: {:magic, "magic", :done}] = Enum.take(results, 2)
    assert {:equal, 5000, :erlang.phash2(:key)} in pairs
    assert {:equal, "other", "magic"} in pairs
  end

  test "try", %{tmp_dir: dir} do
    {results, pairs, _} =
      check(
        dir,
        """
        f(X) ->
            Key = erlang:phash2(key),
            try g(X) of
                Key -> key;
                <<"value">> -> value;
                {ok, Y} -> Y
            catch
                throw:<<"thrown">> -> thrown;
                error:{bad, N}:Stack when N > 1000 -> {N, length(Stack) > 0};
                Class:7777 when Class =/= exit -> Class
            after
                ok
            end.

        g({Class, Reason}) when Class =/= ok -> erlang:Class(Reason);
        g(X) -> X.
        """,
        [{:ok, 1}, 1234, "value", "vxlue", {:throw, "thrown"}, {:throw, "other"}] ++
          [{:error, {:bad, 2000}}, {:error, {:bad, 2}}, {:error, 7777}, {:exit, 7777}, {:exit, 1}]
      )

    # Neither of them is caught, and the first one comes from the `try` itself.
    assert {:error, {:try_clause, 1234}, _} = Enum.at(results, 1)
    assert {:throw, "other", [{"g", 1, _} | _]} = Enum.at(results, 5)
    assert {:equal, 1234, :erlang.phash2(:key)} in pairs
    assert {:equal, "vxlue", "value"} in pairs
    assert {:equal, "other", "thrown"} in pairs
    assert {:order, 2, 1000} in pairs
  end

  test "comprehensions", %{tmp_dir: dir} do
    {results, pairs, _} =
      check(
        dir,
        """
        f(X) ->
            Y = 4321,
            {[A || {<<"key">>, A} <- X],
             [A || {_, A} <- X, A =:= Y],
             [A || {A, _} <- X, g(A) == <<"called">>],
             [A || {A, _} <- X, hd(A) == Y],
             [A || <<A:8, 16#CAFE:16>> <= iolist_to_binary([B || {_, B} <- X, is_binary(B)])]}.

        g(X) -> put(calls, case get(calls) of undefined -> 1; N -> N + 1 end), X.
        """,
        [[{"key", 1}, {"kex", 1234}], [{[4321], "abcdef"}, {"called", <<1, 0xCAFE::16>>}]] ++
          [[], :no_list, [{"key", 1} | :improper]]
      )

    assert {:ok, {[1], [], [], [], []}} = hd(results)
    assert {:error, {:bad_generator, :no_list}, _} = Enum.at(results, 3)
    assert {:equal, "kex", "key"} in pairs
    assert {:equal, 1234, 4321} in pairs
    assert {:equal, "kex", "called"} in pairs
    # The first and the second element.
    assert {:equal, 0x6263, 0xCAFE} in pairs
    assert {:equal, 0x6566, 0xCAFE} in pairs
    # Each filter was called once per element and run: three runs with two times two elements.
    assert Process.get(:calls) == 3 * 4
  end

  test "andalso and orelse are branches", %{tmp_dir: dir} do
    {results, _, coverage} =
      check(
        dir,
        """
        f({A, B, C}) -> (A andalso B == 500) orelse
            C.
        """,
        for(a <- [true, false, :x], b <- [500, 1], c <- [true, false, :y], do: {a, b, c})
      )

    assert {:ok, :y} in results
    assert Enum.any?(results, &match?({:error, {:badarg, :x}, _}, &1))
    assert coverage.size == 5
    Coverage.clear(coverage)

    [{module, _, _, _} | _] = coverage.sites
    module.f({false, 500, true})
    assert {true, 3} = Coverage.collect(coverage)
    module.f({true, 500, true})
    assert {true, 2} = Coverage.collect(coverage)
  end

  if String.to_integer(System.otp_release()) >= 26 do
    test "map generators", %{tmp_dir: dir} do
      {_, pairs, _} =
        check(dir, ~s|f(X) -> [V \|\| <<"key">> := V <- X].|, [%{"key" => 1}, %{"kex" => 2}, 1])

      assert {:equal, "kex", "key"} in pairs
    end
  end

  if String.to_integer(System.otp_release()) >= 27 do
    test "maybe", %{tmp_dir: dir} do
      {results, pairs, _} =
        check(
          dir,
          """
          f({X, Y}) ->
              maybe
                  <<"first">> ?= X,
                  {ok, 5555, Z} ?= Y,
                  Z
              else
                  <<"other">> -> other;
                  {ok, N, _} when N > 1000 -> N
              end;
          f(X) -> maybe <<"short">> ?= X end.
          """,
          [{"first", {:ok, 5555, 1}}, {"fxrst", 1}, {"other", 1}, {"first", {:ok, 1234, 1}}] ++
            [{"first", {:ok, 1, 1}}, "short", "long"]
        )

      assert {:error, {:else_clause, "fxrst"}, _} = Enum.at(results, 1)
      assert {:equal, "fxrst", "first"} in pairs
      assert {:equal, "fxrst", "other"} in pairs
      assert {:equal, 1234, 5555} in pairs
      assert {:order, 1, 1000} in pairs
    end
  end

  if String.to_integer(System.otp_release()) >= 28 do
    test "strict and zipped generators", %{tmp_dir: dir} do
      {_, pairs, _} =
        check(
          dir,
          """
          f(X) ->
              {try [A || {<<"key">>, A} <:- X] catch error:R -> R end,
               [{A, B} || {<<"one">>, A} <- X && {<<"two">>, B} <- X]}.
          """,
          [[{"key", 1}], [{"one", 1}], [{"two", 1}], []]
        )

      assert {:equal, "one", "key"} in pairs
      assert {:equal, "two", "one"} in pairs
      assert {:equal, "key", "two"} in pairs
    end
  end
end
