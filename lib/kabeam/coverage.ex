defmodule Kabeam.Coverage do
  @moduledoc """
  Branch coverage for already compiled modules.

  Reads each module's Erlang abstract code from its debug info, inserts a
  counter bump at the start of every clause (function, case, fn, try, ...),
  recompiles it in memory and loads it. Nothing on disk is changed.

  Comparisons are changed too, so that `Kabeam.Compare` can record them.
  """

  import Bitwise

  alias Kabeam.{Compare, Patterns}

  @key {__MODULE__, :counters}

  # Slot 0 of every block of this many slots says whether the block was touched,
  # so that collecting after a run does not have to read every counter.
  @block 64

  @comparisons [:==, :"/=", :"=:=", :"=/=", :<, :>, :"=<", :>=]

  defstruct [:counters, :seen, :size, :blocks, :sites, dict: [], skipped: []]

  @doc "Instruments and loads `modules`."
  def instrument(modules) do
    {compiled, skipped, dict, sites} =
      Enum.reduce(modules, {[], [], [], []}, fn module, {done, skipped, dict, sites} ->
        case instrument_module(module, length(sites)) do
          {:ok, path, binary, tokens, new_sites} ->
            {[{module, path, binary} | done], skipped, tokens ++ dict, new_sites ++ sites}

          {:skip, reason} ->
            {done, [{module, reason} | skipped], dict, sites}
        end
      end)

    size = length(sites)

    if size == 0 do
      raise ArgumentError, "no module could be instrumented: #{inspect(skipped)}"
    end

    # The counters must exist before any instrumented code can run.
    blocks = div(size - 1, @block - 1) + 1
    counters = :counters.new(blocks * @block, [:atomics])
    :persistent_term.put(@key, counters)
    Compare.init()

    for {module, path, binary} <- compiled do
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, path, binary)
    end

    %__MODULE__{
      counters: counters,
      seen: :atomics.new(blocks * @block, signed: false),
      size: size,
      blocks: blocks,
      sites: Enum.reverse(sites),
      dict: Enum.uniq(dict),
      skipped: skipped
    }
  end

  @doc """
  Folds the last run into the global map and clears the counters.
  Returns `{new_behaviour?, newly_reached_branches}`.
  """
  def collect(%__MODULE__{counters: counters, seen: seen, blocks: blocks}) do
    collect_blocks(counters, seen, blocks - 1, false, 0)
  end

  defp collect_blocks(_counters, _seen, -1, new?, edges), do: {new?, edges}

  defp collect_blocks(counters, seen, block, new?, edges) do
    flag = block * @block + 1

    if :counters.get(counters, flag) == 0 do
      collect_blocks(counters, seen, block - 1, new?, edges)
    else
      # Clear the flag first: a stray process may still be counting.
      :counters.put(counters, flag, 0)
      {new?, edges} = collect(counters, seen, flag + @block - 1, flag, new?, edges)
      collect_blocks(counters, seen, block - 1, new?, edges)
    end
  end

  defp collect(_counters, _seen, flag, flag, new?, edges), do: {new?, edges}

  defp collect(counters, seen, i, flag, new?, edges) do
    case :counters.get(counters, i) do
      0 ->
        collect(counters, seen, i - 1, flag, new?, edges)

      hits ->
        :counters.put(counters, i, 0)
        bit = bucket(hits)
        old = :atomics.get(seen, i)

        cond do
          (old &&& bit) != 0 ->
            collect(counters, seen, i - 1, flag, new?, edges)

          old == 0 ->
            :atomics.put(seen, i, bit)
            collect(counters, seen, i - 1, flag, true, edges + 1)

          true ->
            :atomics.put(seen, i, old ||| bit)
            collect(counters, seen, i - 1, flag, true, edges)
        end
    end
  end

  @doc "Clears the counters without recording anything."
  def clear(%__MODULE__{counters: counters, blocks: blocks}) do
    Enum.each(1..(blocks * @block), &:counters.put(counters, &1, 0))
  end

  @doc "The functions, as `{module, function, arity}`, that have run since the counters were cleared."
  def active(%__MODULE__{counters: counters, sites: sites}) do
    for {{module, name, arity, _}, id} <- Enum.with_index(sites, 1),
        :counters.get(counters, slot(id)) != 0,
        uniq: true,
        do: {module, name, arity}
  end

  @doc "Every branch as `{{module, function, arity, line}, reached?}`."
  def branches(%__MODULE__{seen: seen, sites: sites}) do
    for {site, id} <- Enum.with_index(sites, 1), do: {site, :atomics.get(seen, slot(id)) != 0}
  end

  # Branch ids count from 1. Slots do too, and skip the flags.
  defp slot(id), do: id + div(id - 1, @block - 1) + 1
  defp flag(id), do: div(id - 1, @block - 1) * @block + 1

  # AFL-style hit count buckets, so loops running "much longer" count as new.
  defp bucket(1), do: 1
  defp bucket(2), do: 2
  defp bucket(3), do: 4
  defp bucket(n) when n < 8, do: 8
  defp bucket(n) when n < 16, do: 16
  defp bucket(n) when n < 32, do: 32
  defp bucket(n) when n < 128, do: 64
  defp bucket(_), do: 128

  ## Instrumentation

  defp instrument_module(module, id) do
    with {:ok, path} <- beam_path(module),
         :ok <- check_sticky(module),
         {:ok, backend, forms} <- abstract_code(module, path),
         :ok <- check_on_load(forms),
         {:ok, binary, sites} <- compile(module, backend, forms, id),
         do: {:ok, path, binary, tokens(forms), sites}
  end

  # Recording patterns adds more code than anything else. If that does not compile, the
  # module can still be fuzzed without it.
  defp compile(module, backend, forms, id) do
    with {:skip, _} <- compile(module, backend, forms, id, true),
         do: compile(module, backend, forms, id, false)
  end

  defp compile(module, backend, forms, id, patterns?) do
    context = %{module: module, bound: MapSet.new(), patterns?: patterns?}
    {forms, {_, sites, _}} = Enum.flat_map_reduce(forms, {id, [], 0}, &form(&1, &2, context))

    case :compile.noenv_forms(forms, compile_opts(backend)) do
      {:ok, ^module, binary} -> {:ok, binary, sites}
      {:ok, ^module, binary, _warnings} -> {:ok, binary, sites}
      error -> {:skip, {:compile_failed, error}}
    end
  end

  defp beam_path(module) do
    case :code.which(module) do
      [_ | _] = path -> {:ok, path}
      other -> {:skip, {:no_beam_file, other}}
    end
  end

  defp abstract_code(module, path) do
    with {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(path, [:debug_info]),
         {:ok, forms} <- backend.debug_info(:erlang_v1, module, data, []) do
      {:ok, backend, forms}
    else
      _ -> {:skip, :no_debug_info}
    end
  end

  # The code server refuses to replace modules of kernel, stdlib and compiler.
  defp check_sticky(module) do
    :code.ensure_loaded(module)
    if :code.is_sticky(module), do: {:skip, :sticky_directory}, else: :ok
  end

  # Reloading a module that loads a NIF is not safe in general.
  defp check_on_load(forms) do
    if Enum.any?(forms, &match?({:attribute, _, :on_load, _}, &1)),
      do: {:skip, :on_load},
      else: :ok
  end

  # Elixir always emits remote calls for BIFs and may define clashing names.
  defp compile_opts(:elixir_erl), do: [:binary, :return_errors, :no_auto_import]
  defp compile_opts(_), do: [:binary, :return_errors]

  # Generated by Elixir and not worth reaching.
  defp form({:function, _, :__info__, 1, _} = form, acc, _context), do: {[form], acc}

  defp form({:function, anno, name, arity, clauses}, acc, context) do
    context = Map.put(context, :function, {context.module, name, arity})
    {walked, acc} = walk(clauses, acc, context)
    args = vars("arg", arity)

    case probe(clauses, args, acc, %{context | bound: MapSet.new()}) do
      {[], acc} ->
        {[{:function, anno, name, arity, walked}], acc}

      {probe, acc} ->
        # In a function of its own, as every clause needs it. `Kabeam.Runner` counts
        # functions with such names as the one that they belong to.
        helper = :"-#{name}/#{arity}-kabeam-"
        record = {:call, Patterns.anno(), {:atom, Patterns.anno(), helper}, args}
        any = List.duplicate({:var, Patterns.anno(), :_}, arity)
        ok = {:atom, Patterns.anno(), :ok}

        # Fails as it would without this clause.
        list = List.foldr(args, {nil, anno}, &{:cons, anno, &1, &2})
        error = Patterns.call(:erlang, :error, [{:atom, anno, :function_clause}, list], anno)
        otherwise = {:clause, anno, args, [], [tracing(record), error]}

        walked =
          for {:clause, anno, patterns, guards, body} <- walked do
            patterns =
              for {var, pattern} <- Enum.zip(args, patterns), do: {:match, anno, var, pattern}

            {:clause, anno, patterns, guards, [tracing(record) | body]}
          end

        {[
           {:function, anno, name, arity, walked ++ [otherwise]},
           {:function, Patterns.anno(), helper, arity,
            [
              {:clause, Patterns.anno(), args, [], probe},
              {:clause, Patterns.anno(), any, [], [ok]}
            ]}
         ], acc}
    end
  end

  defp form(form, acc, _context), do: {[form], acc}

  # Only when tracing, as passing on the arguments costs time.
  defp tracing(call) do
    anno = Patterns.anno()

    {:case, anno, Patterns.call(Compare, :tracing?, []),
     [
       {:clause, anno, [{:atom, anno, true}], [], [call]},
       {:clause, anno, [{:atom, anno, false}], [], [{:atom, anno, :ok}]}
     ]}
  end

  defp probe(_clauses, _args, acc, %{patterns?: false}), do: {[], acc}

  defp probe(clauses, args, {id, sites, number}, context) do
    {probe, number} = Patterns.probe(clauses, args, context.bound, context.module, number)
    {probe, {id, sites, number}}
  end

  defp vars(name, count),
    do: for(n <- 1..count//1, do: {:var, Patterns.anno(), :"_kabeam@#{name}#{n}"})

  # `acc` is `{last_id, sites, comparisons}`, with the site of the last id first.
  # `context.bound` has the names of variables that have a value for sure.
  defp walk({:clause, anno, patterns, guards, body}, acc, context) do
    {id, sites, comparisons} = acc
    id = id + 1
    {module, name, arity} = context.function
    site = {module, name, arity, :erl_anno.line(anno)}
    context = bind(context, Patterns.names(patterns))
    {body, acc} = walk_body(body, {id, [site | sites], comparisons}, context)
    {{:clause, anno, patterns, guards, bump(id) ++ body}, acc}
  end

  defp walk({:block, anno, body}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {{:block, anno, body}, acc}
  end

  defp walk({:try, anno, body, clauses, handlers, after_body}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {[clauses, handlers], acc} = walk([clauses, handlers], acc, context)
    {after_body, acc} = walk_body(after_body, acc, context)
    {{:try, anno, body, clauses, handlers, after_body}, acc}
  end

  defp walk({:case, anno, subject, clauses}, acc, context) do
    {subject, acc} = walk(subject, acc, context)
    {walked, acc} = walk(clauses, acc, context)

    probed(subject, clauses, acc, context, &{:case, anno, &1, walked})
  end

  defp walk({:if, anno, clauses}, acc, context) do
    {walked, acc} = walk(clauses, acc, context)

    case probe(clauses, [], acc, context) do
      {[], acc} -> {{:if, anno, walked}, acc}
      {probe, acc} -> {{:block, anno, probe ++ [{:if, anno, walked}]}, acc}
    end
  end

  defp walk({:match, anno, pattern, value}, acc, context) do
    {value, acc} = walk(value, acc, context)
    clause = {:clause, anno, [pattern], [], []}
    probed(value, [clause], acc, context, &{:match, anno, pattern, &1})
  end

  defp walk({:maybe_match, anno, pattern, value}, acc, context) do
    {value, acc} = walk(value, acc, context)
    {{:maybe_match, anno, pattern, value}, acc}
  end

  defp walk({comprehension, anno, body, qualifiers}, acc, context)
       when comprehension in [:lc, :bc, :mc] and is_list(qualifiers) do
    {body, acc} = walk(body, acc, context)
    {qualifiers, acc} = Enum.map_reduce(qualifiers, acc, &walk_qualifier(&1, &2, context))
    {{comprehension, anno, body, qualifiers}, acc}
  end

  defp walk({:op, anno, op, left, right}, acc, context) when op in @comparisons do
    {[left, right], acc} = walk([left, right], acc, context)

    if Patterns.comparable?(left) and Patterns.comparable?(right) do
      {site, _, acc} = comparison(acc, context)
      args = [{:atom, anno, op}, site, left, right]
      {Patterns.call(Compare, :compare, args, anno), acc}
    else
      {{:op, anno, op, left, right}, acc}
    end
  end

  defp walk(
         {:call, anno, {:remote, _, {:atom, _, m}, {:atom, _, f}} = callee, args},
         acc,
         context
       ) do
    {args, acc} = walk(args, acc, context)

    case Compare.calls()[{m, f, length(args)}] do
      nil -> {{:call, anno, callee, args}, acc}
      positions -> log_call(anno, callee, args, positions, acc, context)
    end
  end

  defp walk(tuple, acc, context) when is_tuple(tuple) do
    {list, acc} = tuple |> Tuple.to_list() |> walk(acc, context)
    {List.to_tuple(list), acc}
  end

  defp walk([head | tail], acc, context) do
    {head, acc} = walk(head, acc, context)
    {tail, acc} = walk(tail, acc, context)
    {[head | tail], acc}
  end

  defp walk(other, acc, _context), do: {other, acc}

  # Each expression sees the variables that the ones before it have bound.
  defp walk_body(body, acc, context) do
    {body, {acc, _}} =
      Enum.map_reduce(body, {acc, context}, fn expression, {acc, context} ->
        {walked, acc} = walk(expression, acc, context)
        {walked, {acc, bind(context, bound_by(expression))}}
      end)

    {body, acc}
  end

  defp bind(context, names), do: %{context | bound: MapSet.union(context.bound, names)}

  # Those that clauses may bind are left out: some branches may not.
  defp bound_by({:match, _, pattern, value}),
    do: MapSet.union(Patterns.names(pattern), bound_by(value))

  defp bound_by({:block, _, body}),
    do: Enum.reduce(body, MapSet.new(), &MapSet.union(bound_by(&1), &2))

  defp bound_by(_), do: MapSet.new()

  # `build` makes an expression of the subject. If there is something to record, the
  # subject is evaluated before that, once.
  defp probed(subject, clauses, {_, _, number} = acc, context, build) do
    var = {:var, Patterns.anno(), :"_kabeam@s#{number}"}

    case probe(clauses, [var], acc, context) do
      {[], acc} ->
        {build.(subject), acc}

      {probe, acc} ->
        assign = {:match, Patterns.anno(), var, subject}
        {{:block, Patterns.anno(), [assign | probe] ++ [build.(var)]}, acc}
    end
  end

  @generators [:generate, :b_generate, :m_generate] ++
                [:generate_strict, :b_generate_strict, :m_generate_strict]

  defp walk_qualifier({:zip, anno, generators}, acc, context) do
    {generators, acc} = Enum.map_reduce(generators, acc, &walk_qualifier(&1, &2, context))
    {{:zip, anno, generators}, acc}
  end

  defp walk_qualifier({generator, anno, pattern, value}, acc, context)
       when generator in @generators do
    {value, acc} = walk(value, acc, context)
    {{generator, anno, pattern, value}, acc}
  end

  # A filter that is a valid guard fails like a guard, without raising. With our call in
  # it, it would no longer be one. With a clause in it, it is not one anyway.
  defp walk_qualifier(filter, acc, context),
    do: if(clause?(filter), do: walk(filter, acc, context), else: {filter, acc})

  defp clause?({:clause, _, _, _, _}), do: true
  defp clause?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> clause?()
  defp clause?([head | tail]), do: clause?(head) or clause?(tail)
  defp clause?(_), do: false

  # A number for the comparison, as an expression, too.
  defp comparison({id, sites, number}, context),
    do: {Patterns.site(context.module, number), number, {id, sites, number + 1}}

  # The arguments must be evaluated once, in order, and before the call is recorded:
  # begin A = ..., B = ..., Kabeam.Compare:call(Kind, Site, A, B), M:F(A, B) end
  defp log_call(anno, callee, args, {value, other, kind}, acc, context) do
    {site, number, acc} = comparison(acc, context)

    vars =
      for {_, index} <- Enum.with_index(args), do: {:var, anno, :"_kabeam@#{number}@#{index}"}

    matches = for {var, arg} <- Enum.zip(vars, args), do: {:match, anno, var, arg}
    logged = [{:atom, anno, kind}, site, Enum.at(vars, value), Enum.at(vars, other)]
    log = Patterns.call(Compare, :call, logged, anno)
    {{:block, anno, matches ++ [log, {:call, anno, callee, vars}]}, acc}
  end

  # :counters.add(:persistent_term.get(@key), slot, 1), and the same for the block's flag
  defp bump(id) do
    anno = Patterns.anno()
    ref = Patterns.call(:persistent_term, :get, [:erl_parse.abstract(@key)], anno)

    for {function, index} <- [add: slot(id), put: flag(id)] do
      args = [ref, {:integer, anno, index}, {:integer, anno, 1}]
      Patterns.call(:counters, function, args, anno)
    end
  end

  ## Dictionary: literals in the code are good guesses for magic values.

  defp tokens(forms) do
    forms
    |> Enum.filter(&match?({:function, _, _, _, _}, &1))
    |> literals([])
    |> Enum.uniq()
  end

  defp literals({:string, _, chars}, acc) when is_list(chars) do
    if chars != [] and length(chars) <= 64 and Enum.all?(chars, &(&1 in 0..255)),
      do: [:erlang.list_to_binary(chars) | acc],
      else: acc
  end

  defp literals({:integer, _, n}, acc) when n in 0..255, do: [<<n>> | acc]

  defp literals({:integer, _, n}, acc) when n in 256..0xFFFFFFFF do
    raw = if n <= 0xFFFF, do: [<<n::16>>, <<n::little-16>>], else: [<<n::32>>, <<n::little-32>>]
    [Integer.to_string(n) | raw] ++ acc
  end

  defp literals(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> literals(acc)
  defp literals([head | tail], acc), do: literals(tail, literals(head, acc))
  defp literals(_other, acc), do: acc
end
