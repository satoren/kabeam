defmodule Kabeam.Patterns do
  @moduledoc false
  # Code that records what patterns and guards compare, for `Kabeam.Compare`.
  #
  # Nothing can be called inside a pattern or a guard. So this makes a second, looser
  # pattern that has a variable wherever the original one compares, and records what the
  # variable has got. The original stays as it is and decides what runs:
  #
  #     <<^crc::32, "PNG", rest::binary>> when size == byte_size(rest) -> ...
  #
  #     case Subject of
  #       <<V1:32, V2:3/binary, V3/binary>> ->
  #         record(V1, Crc), record(V2, "PNG"), record(Size, byte_size(V3));
  #       _ -> ok
  #     end

  alias Kabeam.Compare

  @comparisons [:==, :"/=", :"=:=", :"=/=", :<, :>, :"=<", :>=]
  @orders [:<, :>, :"=<", :>=]

  # Some functions are generated and have thousands of clauses. Compiling them is slow.
  @max_clauses 256

  @doc """
  The expressions to run before `clauses` are tried, and the next number.
  Without anything to record there are none.

  `args` are the variables with the values to match, one per pattern. `bound` are the
  names of variables that have a value already. Leaving some out is safe, but they are
  not recorded. `number` makes sites and names unique in the module.
  """
  def probe(clauses, _args, _bound, _module, number) when length(clauses) > @max_clauses,
    do: {[], number}

  def probe(clauses, args, bound, module, number) do
    {probes, number} =
      Enum.flat_map_reduce(clauses, number, fn {:clause, _, patterns, guards, _}, number ->
        clause(patterns, guards, args, bound, module, number)
      end)

    if probes == [],
      do: {[], number},
      else: {[when_probing(site(module, number), probes)], number + 1}
  end

  @doc """
  The same for the elements of `subject`, a variable, in a comprehension:

      [case V of Loose -> record(...); _ -> ok end || V <- Subject]
      [record(...) || Loose <= Subject]
  """
  def generator(type, {:bin, _, _} = pattern, subject, module, number)
      when type in [:b_generate, :b_generate_strict] do
    # How long each element is depends on the pattern, and the looser one has the same length.
    state = %{names: %{}, bound: MapSet.new(), logs: [], module: module, number: number}
    {loose, state} = loosen(pattern, state)

    if state.logs == [] do
      {[], state.number}
    else
      logs = when_probing(site(module, state.number), Enum.reverse(state.logs))
      {[each({:b_generate, anno(), loose, subject}, logs)], state.number + 1}
    end
  catch
    :unsupported -> {[], number}
  end

  def generator(type, {:map_field_exact, _, key, value}, subject, module, number)
      when type in [:m_generate, :m_generate_strict],
      do: elements([key, value], call(:maps, :to_list, [subject]), module, number)

  def generator(type, pattern, subject, module, number)
      when type in [:generate, :generate_strict],
      do: elements([pattern], subject, module, number)

  def generator(_type, _pattern, _subject, _module, number), do: {[], number}

  defp elements(patterns, subject, module, number) do
    vars =
      for {_, index} <- Enum.with_index(patterns),
          do: {:var, anno(), :"_kabeam@e#{number}_#{index}"}

    element = with [_, _] <- vars, do: tuple(vars), else: ([var] -> var)
    clause = {:clause, anno(), patterns, [], []}

    case probe([clause], vars, MapSet.new(), module, number + 1) do
      {[], number} -> {[], number}
      {[probe], number} -> {[each({:generate, anno(), element, subject}, probe)], number}
    end
  end

  # It may not even be a list. The original then fails as it should.
  defp each(generator, probe),
    do: when_tracing([ignore_errors({:lc, anno(), probe, [generator]})])

  @doc "The names of the variables in `form`."
  def names(form), do: form |> names([]) |> MapSet.new()

  defp names({:var, _, :_}, acc), do: acc
  defp names({:var, _, name}, acc) when is_atom(name), do: [name | acc]
  defp names(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> names(acc)
  defp names([head | tail], acc), do: names(tail, names(head, acc))
  defp names(_other, acc), do: acc

  @doc "Nothing in the input can become equal to an atom, for example."
  def comparable?({type, _, _}) when type in [:atom, :float, :tuple, :map], do: false
  def comparable?({nil, _}), do: false
  def comparable?(_), do: true

  @doc "Code without a line."
  def anno, do: :erl_anno.set_generated(true, :erl_anno.new(0))

  def call(module, function, args, anno \\ anno()) do
    {:call, anno, {:remote, anno, {:atom, anno, module}, {:atom, anno, function}}, args}
  end

  @doc "What identifies a comparison in the records."
  def site(module, number),
    do: {:tuple, anno(), [{:atom, anno(), module}, {:integer, anno(), number}]}

  ## One clause

  defp clause(patterns, guards, args, bound, module, number) do
    state = %{names: %{}, bound: bound, logs: [], module: module, number: number}

    # These do not need the rest of the pattern to match.
    {_, state} = Enum.zip(patterns, args) |> map(state, &outer/2)
    outer = state.logs

    {loose, state} = map(patterns, %{state | logs: []}, &loosen/2)
    state = guard(guards, state)
    inner = Enum.reverse(state.logs)

    probe =
      cond do
        inner == [] -> []
        args == [] -> inner
        true -> [match(args, loose, inner)]
      end

    {Enum.map(outer ++ probe, &ignore_errors/1), state.number}
  catch
    # Something unusual. It is only not recorded.
    :unsupported -> {[], number}
  end

  defp match([arg], [pattern], logs), do: match(arg, pattern, logs)

  defp match(args, patterns, logs) when is_list(args),
    do: match(tuple(args), tuple(patterns), logs)

  defp match(subject, pattern, logs) do
    ok = {:atom, anno(), :ok}
    clauses = [{:clause, anno(), [pattern], [], logs}, {:clause, anno(), [any()], [], [ok]}]
    {:case, anno(), subject, clauses}
  end

  # `hd([])` only makes a guard fail.
  defp ignore_errors(expression) do
    ok = {:atom, anno(), :ok}
    handler = {:clause, anno(), [tuple([any(), any(), any()])], [], [ok]}
    {:try, anno(), [expression], [], [handler], []}
  end

  defp when_probing(site, expressions),
    do: when_tracing([when_true(call(Compare, :probe?, [site]), expressions)])

  @doc "Evaluates `expressions` only while `Kabeam.Compare` records. This is in a lot of places."
  def when_tracing(expressions),
    do: when_true(call(:persistent_term, :get, [{:atom, anno(), Compare}]), expressions)

  defp when_true(condition, expressions) do
    ok = {:atom, anno(), :ok}

    clauses = [
      {:clause, anno(), [{:atom, anno(), true}], [], expressions ++ [ok]},
      {:clause, anno(), [{:atom, anno(), false}], [], [ok]}
    ]

    {:case, anno(), condition, clauses}
  end

  defp any, do: {:var, anno(), :_}
  defp tuple(forms), do: {:tuple, anno(), forms}

  # How a binary starts, also if it is too short, and the keys that a map should have.
  defp outer({{:match, _, left, right}, arg}, state) do
    {_, state} = outer({left, arg}, state)
    outer({right, arg}, state)
  end

  defp outer({{:bin, _, elements}, arg} = pair, state) do
    case merge(elements) do
      [{:literal, bytes} | _] when length(bytes) >= 2 ->
        {pair, log(state, :prefix, arg, binary(bytes))}

      _ ->
        {pair, state}
    end
  end

  defp outer({{:map, _, fields}, arg} = pair, state) do
    keys =
      for {:map_field_exact, _, {:bin, _, _} = key, _} <- fields, names(key, []) == [], do: key

    {pair, Enum.reduce(keys, state, &log(&2, :element, &1, arg))}
  end

  defp outer(pair, state), do: {pair, state}

  ## Patterns

  defp loosen({:var, _, :_} = any, state), do: {any, state}

  defp loosen({:var, anno, name}, state) do
    {var, state} = fresh(state)

    case state do
      # The same variable twice in a pattern.
      %{names: %{^name => first}} ->
        {var, log(state, :equal, var, first)}

      _ ->
        if MapSet.member?(state.bound, name),
          do: {var, log(state, :equal, var, {:var, anno, name})},
          else: {var, put_in(state.names[name], var)}
    end
  end

  # Smaller ones are found by chance.
  defp loosen({:integer, _, n} = literal, state) when n > 255, do: replace(literal, state)
  defp loosen({:string, _, [_, _ | _]} = literal, state), do: replace(literal, state)

  defp loosen({:bin, anno, elements}, state) do
    {elements, state} = elements |> merge() |> map(state, &element/2)
    {{:bin, anno, elements}, state}
  end

  defp loosen({:tuple, anno, patterns}, state) do
    {patterns, state} = map(patterns, state, &loosen/2)
    {{:tuple, anno, patterns}, state}
  end

  defp loosen({type, anno, left, right}, state) when type in [:cons, :match] do
    {[left, right], state} = map([left, right], state, &loosen/2)
    {{type, anno, left, right}, state}
  end

  defp loosen({:map, anno, fields}, state) do
    {fields, state} =
      map(fields, state, fn {:map_field_exact, anno, key, value}, state ->
        key = rename(key, state)
        {value, state} = loosen(value, state)
        {{:map_field_exact, anno, key, value}, state}
      end)

    {{:map, anno, fields}, state}
  end

  defp loosen({:record, anno, name, fields}, state) when is_atom(name) do
    {fields, state} =
      map(fields, state, fn {:record_field, anno, field, value}, state ->
        {value, state} = loosen(value, state)
        {{:record_field, anno, field, value}, state}
      end)

    {{:record, anno, name, fields}, state}
  end

  defp loosen({:op, anno, :++, left, right}, state) do
    {right, state} = loosen(right, state)
    {{:op, anno, :++, left, right}, state}
  end

  defp loosen(other, state),
    do: if(names(other, []) == [], do: {other, state}, else: throw(:unsupported))

  defp element({:literal, [byte]}, state),
    do: {{:bin_element, anno(), {:integer, anno(), byte}, :default, :default}, state}

  defp element({:literal, bytes}, state) do
    {var, state} = fresh(state)
    size = {:integer, anno(), length(bytes)}
    {{:bin_element, anno(), var, size, [:binary]}, log(state, :equal, var, binary(bytes))}
  end

  defp element({:bin_element, anno, value, size, types}, state) do
    size = rename(size, state)

    {value, state} =
      case value do
        {type, _, _} when type in [:var, :integer] -> loosen(value, state)
        _ -> if names(value, []) == [], do: {value, state}, else: throw(:unsupported)
      end

    {{:bin_element, anno, value, size, types}, state}
  end

  # Makes one `{:literal, bytes}` of each run of plain bytes.
  defp merge(elements) do
    elements
    |> Enum.map(fn element -> bytes(element) || element end)
    |> Enum.reduce([], fn
      bytes, [{:literal, before} | rest] when is_list(bytes) ->
        [{:literal, before ++ bytes} | rest]

      bytes, elements when is_list(bytes) ->
        [{:literal, bytes} | elements]

      element, elements ->
        [element | elements]
    end)
    |> Enum.reverse()
  end

  defp bytes({:bin_element, _, {:string, _, [_ | _] = chars}, :default, :default}),
    do: if(Enum.all?(chars, &(&1 in 0..255)), do: chars)

  defp bytes({:bin_element, _, {type, _, byte}, :default, types})
       when type in [:integer, :char] and byte in 0..255 and types in [:default, [:integer]],
       do: [byte]

  defp bytes(_element), do: nil

  defp binary(bytes),
    do: {:bin, anno(), [{:bin_element, anno(), {:string, anno(), bytes}, :default, :default}]}

  defp replace(literal, state) do
    {var, state} = fresh(state)
    {var, log(state, :equal, var, literal)}
  end

  ## Guards

  defp guard({:op, _, op, left, right}, state) when op in @comparisons do
    if comparable?(left) and comparable?(right) and not small?(left) and not small?(right),
      do: log(state, kind(op), rename(left, state), rename(right, state)),
      else: state
  end

  defp guard(tuple, state) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> guard(state)
  defp guard([head | tail], state), do: guard(tail, guard(head, state))
  defp guard(_other, state), do: state

  defp kind(op), do: if(op in @orders, do: :order, else: :equal)

  defp small?({type, _, n}) when type in [:integer, :char], do: n in 0..255
  defp small?(_), do: false

  ## Helpers

  # New names, as the clause's own may have other values where the probe runs.
  defp fresh(state) do
    var = {:var, anno(), :"_kabeam@p#{state.number}"}
    {var, %{state | number: state.number + 1}}
  end

  defp rename({:var, _, name} = var, state) when is_atom(name),
    do: Map.get(state.names, name, var)

  defp rename(tuple, state) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> rename(state) |> List.to_tuple()

  defp rename([head | tail], state), do: [rename(head, state) | rename(tail, state)]
  defp rename(other, _state), do: other

  defp log(state, kind, value, other) do
    args = [{:atom, anno(), kind}, site(state.module, state.number), value, other]
    log = call(Compare, :call, args)
    %{state | logs: [log | state.logs], number: state.number + 1}
  end

  defp map(list, state, fun), do: Enum.map_reduce(list, state, fun)
end
