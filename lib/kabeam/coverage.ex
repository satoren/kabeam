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

  # An atom, as looking up a tuple takes twice as long.
  @key __MODULE__

  # All in one array, as looking up another one takes time. The first slot has the number of
  # branches that a run has reached so far. The even slots count the hits of each branch, and
  # the odd ones after the first list the ids of the reached branches. So collecting after a
  # run does not have to look at the others.
  @reached 1

  # A process that is killed, or that outlives its run, may count a branch and not list it.
  # It would never be listed again, so look at all counters once in this many runs.
  @sweep 1024

  @comparisons [:==, :"/=", :"=:=", :"=/=", :<, :>, :"=<", :>=]

  defstruct [:counters, :runs, :seen, :size, :sites, dict: [], skipped: []]

  @compile {:inline, slot: 1, bucket: 1, listed: 2}

  @doc "Instruments and loads `modules`."
  def instrument(modules) do
    results = modules |> parallel(&prepare/1) |> compile_all()

    {compiled, skipped, dict, sites} =
      Enum.reduce(Enum.zip(modules, results), {[], [], [], []}, fn
        {module, {:ok, code, binary}}, {done, skipped, dict, sites} ->
          {[{module, code.path, binary} | done], skipped, code.tokens ++ dict,
           code.sites ++ sites}

        {module, {:skip, reason}}, {done, skipped, dict, sites} ->
          {done, [{module, reason} | skipped], dict, sites}
      end)

    size = length(sites)

    if size == 0 do
      raise ArgumentError, "no module could be instrumented: #{inspect(skipped)}"
    end

    # The counters must exist before any instrumented code can run.
    counters = :atomics.new(2 * size + 1, signed: false)
    :persistent_term.put(@key, counters)
    Compare.init()

    for {module, path, binary} <- compiled do
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, path, binary)
    end

    %__MODULE__{
      counters: counters,
      runs: :counters.new(1, []),
      seen: :atomics.new(size, signed: false),
      size: size,
      sites: Enum.reverse(sites),
      dict: Enum.uniq(dict),
      skipped: skipped
    }
  end

  @doc """
  Folds the last run into the global map and clears the counters.
  Returns `{new_behaviour?, newly_reached_branches}`.
  """
  def collect(coverage) do
    {features, edges} = collect_new(coverage)
    {features != [], edges}
  end

  @doc "Like `collect/1`, but returns what is new, for `reached?/2`, instead of whether anything is."
  def collect_new(%__MODULE__{counters: counters, runs: runs, seen: seen, size: size}) do
    reached = :atomics.exchange(counters, @reached, 0)
    :counters.add(runs, 1, 1)

    if rem(:counters.get(runs, 1), @sweep) == 0,
      do: collect_all(counters, seen, size, [], 0),
      else: collect_reached(counters, seen, min(reached, size), [], 0)
  end

  @doc "Every branch that the last run reached, for `reached?/2`, whatever the number of hits."
  def features(%__MODULE__{counters: counters, size: size}) do
    reached = min(:atomics.get(counters, @reached), size)
    for i <- 1..reached//1, id = :atomics.get(counters, 2 * i + 1), id != 0, do: {id, 0}
  end

  @doc "Whether the last run did all of that, too."
  def reached?(%__MODULE__{counters: counters}, features) do
    Enum.all?(features, fn {id, bit} ->
      hits = :atomics.get(counters, slot(id))
      hits > 0 and (bit == 0 or bucket(hits) == bit)
    end)
  end

  defp collect_all(_counters, _seen, 0, new, edges), do: {new, edges}

  defp collect_all(counters, seen, id, new, edges) do
    {new, edges} = collect(counters, seen, id, new, edges)
    collect_all(counters, seen, id - 1, new, edges)
  end

  defp collect_reached(_counters, _seen, 0, new, edges), do: {new, edges}

  defp collect_reached(counters, seen, index, new, edges) do
    {new, edges} = collect(counters, seen, listed(counters, index), new, edges)
    collect_reached(counters, seen, index - 1, new, edges)
  end

  # 0 if a process has only just counted it.
  defp listed(counters, index), do: :atomics.exchange(counters, 2 * index + 1, 0)

  defp collect(_counters, _seen, 0, new, edges), do: {new, edges}

  defp collect(counters, seen, id, new, edges) do
    case :atomics.exchange(counters, slot(id), 0) do
      0 ->
        {new, edges}

      hits ->
        bit = bucket(hits)
        old = :atomics.get(seen, id)

        cond do
          (old &&& bit) != 0 ->
            {new, edges}

          old == 0 ->
            :atomics.put(seen, id, bit)
            {[{id, bit} | new], edges + 1}

          true ->
            :atomics.put(seen, id, old ||| bit)
            {[{id, bit} | new], edges}
        end
    end
  end

  # Called by the instrumented code for every branch. These may only call modules that cannot
  # be instrumented themselves.
  #
  # The stack of a process can only be seen where the scheduler interrupts it, which is every
  # 4000 reductions. In a loop whose length divides that, it would always be the same place,
  # and `Kabeam.Runner` could not see the other functions. So loops are not quite regular.
  @doc false
  def hit(slot, id) do
    counters = :persistent_term.get(@key)

    case :atomics.add_get(counters, slot, 1) do
      1 -> reached(counters, id)
      hits when (hits &&& 1023) == 0 -> :erlang.bump_reductions(1 + (hits >>> 10 &&& 7))
      _ -> :ok
    end
  end

  # The same in front of a constant.
  @doc false
  def hit(slot, id, value) do
    hit(slot, id)
    value
  end

  # The first hit in a run.
  defp reached(counters, id) do
    :atomics.put(counters, 2 * :atomics.add_get(counters, @reached, 1) + 1, id)
  catch
    # More than there are, as another process is collecting them right now.
    :error, _ -> :ok
  end

  @doc "Clears the counters without recording anything."
  def clear(%__MODULE__{counters: counters, size: size}) do
    clear(counters, min(:atomics.exchange(counters, @reached, 0), size))
  end

  defp clear(_counters, 0), do: :ok

  defp clear(counters, index) do
    id = listed(counters, index)
    if id != 0, do: :atomics.put(counters, slot(id), 0)
    clear(counters, index - 1)
  end

  @doc """
  The same for every branch, which takes longer.

  A process that is killed or interrupted between counting a branch and listing it leaves
  one behind that `clear/1` does not know of.
  """
  def clear_all(%__MODULE__{counters: counters, size: size} = coverage) do
    clear(coverage)
    for id <- 1..size//1, do: :atomics.put(counters, slot(id), 0)
    :ok
  end

  @doc "The functions, as `{module, function, arity}`, that have run since the counters were cleared."
  def active(%__MODULE__{counters: counters, sites: sites}) do
    for {{module, name, arity, _}, id} <- Enum.with_index(sites, 1),
        :atomics.get(counters, slot(id)) != 0,
        uniq: true,
        do: {module, name, arity}
  end

  @doc "Every branch as `{{module, function, arity, line}, reached?}`."
  def branches(%__MODULE__{seen: seen, sites: sites}) do
    for {site, id} <- Enum.with_index(sites, 1), do: {site, :atomics.get(seen, id) != 0}
  end

  # Branch ids count from 1.
  defp slot(id), do: 2 * id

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

  # Compiling takes nearly all of the time.
  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  # `sites` are the branches, the last one first.
  defp prepare(module) do
    with {:ok, path} <- beam_path(module),
         :ok <- check_sticky(module),
         {:ok, backend, forms} <- abstract_code(module, path),
         :ok <- check_on_load(forms) do
      {_, sites} = transform(module, forms, 0, false)
      code = %{module: module, path: path, backend: backend, forms: forms}
      {:ok, Map.merge(code, %{tokens: tokens(forms), sites: sites})}
    end
  end

  # The ids of a module start after those of the modules before it. So if one does not compile,
  # which is rare, the others need new ids.
  defp compile_all(prepared) do
    {numbered, _} =
      Enum.map_reduce(prepared, 0, fn
        {:ok, code}, id -> {{:ok, code, id}, id + length(code.sites)}
        skip, id -> {skip, id}
      end)

    results =
      parallel(numbered, fn
        {:ok, code, id} -> compile(code, id)
        skip -> skip
      end)

    pairs = Enum.zip(prepared, results)

    if Enum.any?(pairs, &match?({{:ok, _}, {:skip, _}}, &1)) do
      compile_all(
        for {code, result} <- pairs, do: if(match?({:skip, _}, result), do: result, else: code)
      )
    else
      for {code, result} <- pairs do
        with {:ok, binary} <- result, {:ok, code} <- code, do: {:ok, code, binary}
      end
    end
  end

  # Recording patterns adds more code than anything else. If that does not compile, the
  # module can still be fuzzed without it. The branches are the same.
  defp compile(code, id) do
    with {:skip, _} <- compile(code, id, true), do: compile(code, id, false)
  end

  defp compile(%{module: module} = code, id, patterns?) do
    {forms, _} = transform(module, code.forms, id, patterns?)

    case :compile.noenv_forms(forms, compile_opts(code.backend)) do
      {:ok, ^module, binary} -> {:ok, binary}
      {:ok, ^module, binary, _warnings} -> {:ok, binary}
      error -> {:skip, {:compile_failed, error}}
    end
  end

  # Returns the new forms and the branches, whose ids follow `id`.
  defp transform(module, forms, id, patterns?) do
    context = %{
      module: module,
      bound: MapSet.new(),
      patterns?: patterns?,
      # What tells whether something is a guard.
      records: Enum.filter(forms, &match?({:attribute, _, :record, _}, &1)),
      functions:
        for({:function, _, name, arity, _} <- forms, into: MapSet.new(), do: {name, arity})
    }

    {forms, {_, sites, _}} = Enum.flat_map_reduce(forms, {id, [], 0}, &form(&1, &2, context))
    {forms, sites}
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

        {[
           {:function, anno, name, arity, recording(walked, args, record, anno)},
           {:function, Patterns.anno(), helper, arity,
            [
              {:clause, Patterns.anno(), args, [], probe},
              {:clause, Patterns.anno(), any, [], [ok]}
            ]}
         ], acc}
    end
  end

  defp form(form, acc, _context), do: {[form], acc}

  # Like a function, but the code that records is in another fun, as it needs the variables
  # around this one.
  defp walk_fun(clauses, acc, context, anno, build) do
    {walked, acc} = walk(clauses, acc, context)

    # Variables with the same name outside of the fun are others.
    case recorder(clauses, acc, %{context | bound: MapSet.new()}) do
      {nil, acc} ->
        {build.(walked), acc}

      {{setup, args, record}, acc} ->
        {block([setup, build.(recording(walked, args, record, anno))]), acc}
    end
  end

  # For clauses that get their values in a place where nothing else can be done with them.
  # Returns an expression that must come before, variables for the values, and a call that
  # records them. Or nil, if there is nothing to record.
  defp recorder([], acc, _context), do: {nil, acc}

  defp recorder([{:clause, _, patterns, _, _} | _] = clauses, {id, sites, number}, context) do
    args = vars("arg#{number}_", length(patterns))

    case probe(clauses, args, {id, sites, number + 1}, context) do
      {[], acc} ->
        {nil, acc}

      {probe, acc} ->
        anno = Patterns.anno()
        var = {:var, anno, :"_kabeam@f#{number}"}
        fun = {:fun, anno, {:clauses, [{:clause, anno, args, [], probe}]}}
        {{{:match, anno, var, fun}, args, {:call, anno, var, args}}, acc}
    end
  end

  # Clauses that call `record` with their arguments first, also if none matches.
  defp recording(clauses, args, record, anno) do
    # Fails as it would without this clause.
    list = List.foldr(args, {nil, anno}, &{:cons, anno, &1, &2})
    error = Patterns.call(:erlang, :error, [{:atom, anno, :function_clause}, list], anno)
    record_first(clauses, args, record) ++ [{:clause, anno, args, [], [tracing(record), error]}]
  end

  # The same for clauses with one value, which fail with `{reason, value}`.
  defp recording(clauses, [arg] = args, record, anno, reason) do
    error = {:tuple, anno, [{:atom, anno, reason}, arg]}
    error = Patterns.call(:erlang, :error, [error], anno)
    record_first(clauses, args, record) ++ [{:clause, anno, args, [], [tracing(record), error]}]
  end

  defp record_first(clauses, args, record) do
    for {:clause, anno, patterns, guards, body} <- clauses do
      patterns =
        for {var, pattern} <- Enum.zip(args, patterns), do: {:match, anno, var, pattern}

      {:clause, anno, patterns, guards, [tracing(record) | body]}
    end
  end

  # `walked` are the clauses of `else` or `of`.
  defp walk_else(clauses, walked, acc, context, anno, reason) do
    case recorder(clauses, acc, context) do
      {nil, acc} ->
        {[], walked, acc}

      {{setup, args, record}, acc} ->
        {[setup], recording(walked, args, record, anno, reason), acc}
    end
  end

  # The patterns are `{class, reason, stacktrace}`, where the last one must be a variable.
  defp walk_handlers(handlers, walked, acc, context, anno) do
    clauses =
      for {:clause, anno, [{:tuple, _, [class, reason, _]}], guards, body} <- handlers,
          do: {:clause, anno, [class, reason], guards, body}

    case recorder(clauses, acc, context) do
      {nil, acc} ->
        {[], walked, acc}

      {{setup, [class, reason] = args, record}, {_, _, number} = acc} ->
        walked =
          for {:clause, anno, [{:tuple, tuple, [c, r, stack]}], guards, body} <- walked do
            pattern = [{:match, anno, class, c}, {:match, anno, reason, r}, stack]
            {:clause, anno, [{:tuple, tuple, pattern}], guards, [tracing(record) | body]}
          end

        # Goes on as it would without this clause.
        stack = {:var, anno, :"_kabeam@stack#{number}"}
        raise = Patterns.call(:erlang, :raise, [class, reason, stack], anno)
        pattern = {:tuple, anno, args ++ [stack]}
        {[setup], walked ++ [{:clause, anno, [pattern], [], [tracing(record), raise]}], acc}
    end
  end

  defp walk_receive(clauses, acc, context, build) do
    {walked, acc} = walk(clauses, acc, context)

    case recorder(clauses, acc, context) do
      {nil, acc} ->
        {build.(walked, []), acc}

      {{setup, args, record}, acc} ->
        # Messages that do not match stay in the mailbox. They are there before, or when the
        # time is up.
        {:call, _, recorder, _} = record
        mailbox = tracing(Patterns.call(Compare, :mailbox, [recorder]))
        {block([setup, mailbox, build.(record_first(walked, args, record), [mailbox])]), acc}
    end
  end

  defp block(expressions), do: {:block, Patterns.anno(), expressions}

  # Only when tracing, as passing on the arguments costs time.
  defp tracing(call), do: Patterns.when_tracing([call])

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
    {{:clause, anno, patterns, guards, counted(id, body)}, acc}
  end

  defp walk({:block, anno, body}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {{:block, anno, body}, acc}
  end

  defp walk({:try, anno, body, clauses, handlers, after_body}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {[walked, walked_handlers], acc} = walk([clauses, handlers], acc, context)
    {after_body, acc} = walk_body(after_body, acc, context)
    {setup, walked, acc} = walk_else(clauses, walked, acc, context, anno, :try_clause)
    {setup2, handlers, acc} = walk_handlers(handlers, walked_handlers, acc, context, anno)
    walked = {:try, anno, body, walked, handlers, after_body}
    {if(setup ++ setup2 == [], do: walked, else: block(setup ++ setup2 ++ [walked])), acc}
  end

  defp walk({:receive, anno, clauses}, acc, context),
    do: walk_receive(clauses, acc, context, fn clauses, _ -> {:receive, anno, clauses} end)

  defp walk({:receive, anno, clauses, timeout, after_body}, acc, context) do
    {timeout, acc} = walk(timeout, acc, context)
    {after_body, acc} = walk_body(after_body, acc, context)

    walk_receive(clauses, acc, context, fn clauses, mailbox ->
      {:receive, anno, clauses, timeout, mailbox ++ after_body}
    end)
  end

  defp walk({:maybe, anno, body}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {{:maybe, anno, body}, acc}
  end

  # If no clause matches, it fails with the line of the whole `maybe`.
  defp walk({:maybe, anno, body, {:else, else_anno, clauses}}, acc, context) do
    {body, acc} = walk_body(body, acc, context)
    {walked, acc} = walk(clauses, acc, context)
    {setup, walked, acc} = walk_else(clauses, walked, acc, context, anno, :else_clause)
    walked = {:maybe, anno, body, {:else, else_anno, walked}}
    {if(setup == [], do: walked, else: block(setup ++ [walked])), acc}
  end

  # Both what follows, and that it is left out. In Elixir, these are a `case` already.
  defp walk({:op, anno, op, left, right}, acc, context) when op in [:andalso, :orelse] do
    {left, acc} = walk(left, acc, context)
    {right, {id, sites, number}} = walk(right, acc, context)
    {module, name, arity} = context.function
    site = {module, name, arity, :erl_anno.line(anno)}
    generated = Patterns.anno()
    last = {:atom, generated, op == :orelse}
    var = {:var, generated, :"_kabeam@b#{number}"}

    # Anything else than a boolean still fails in the operator.
    left =
      {:case, generated, left,
       [
         {:clause, generated, [last], [], counted(id + 1, [last])},
         {:clause, generated, [var], [], [var]}
       ]}

    right = block(counted(id + 2, [right]))
    {{:op, anno, op, left, right}, {id + 2, [site, site | sites], number + 1}}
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

  defp walk({:fun, anno, {:clauses, clauses}}, acc, context),
    do: walk_fun(clauses, acc, context, anno, &{:fun, anno, {:clauses, &1}})

  defp walk({:named_fun, anno, name, clauses}, acc, context),
    do: walk_fun(clauses, acc, context, anno, &{:named_fun, anno, name, &1})

  defp walk({:match, anno, pattern, value}, acc, context) do
    {value, acc} = walk(value, acc, context)
    clause = {:clause, anno, [pattern], [], []}
    probed(value, [clause], acc, context, &{:match, anno, pattern, &1})
  end

  defp walk({:maybe_match, anno, pattern, value}, acc, context) do
    {value, acc} = walk(value, acc, context)
    clause = {:clause, anno, [pattern], [], []}
    # It must stay an expression of its own in the `maybe`.
    {value, acc} = probed(value, [clause], acc, context, & &1)
    {{:maybe_match, anno, pattern, value}, acc}
  end

  defp walk({comprehension, anno, body, qualifiers}, acc, context)
       when comprehension in [:lc, :bc, :mc] and is_list(qualifiers) do
    {body, acc} = walk(body, acc, context)
    {qualifiers, acc} = Enum.flat_map_reduce(qualifiers, acc, &walk_qualifier(&1, &2, context))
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

  # Returns a list, as something may have to come before.
  defp walk_qualifier({:zip, anno, generators}, acc, context) do
    {generators, acc} = Enum.flat_map_reduce(generators, acc, &walk_qualifier(&1, &2, context))
    {[{:zip, anno, generators}], acc}
  end

  # Elements that do not match are skipped, so they are recorded before.
  defp walk_qualifier({generator, anno, pattern, value}, acc, context)
       when generator in @generators do
    # A value that is not a list fails with its own line.
    line = elem(value, 1)
    {value, {id, sites, number}} = walk(value, acc, context)
    var = {:var, line, :"_kabeam@g#{number}"}

    case generator_probe(generator, pattern, var, number + 1, context) do
      {[], number} ->
        {[{generator, anno, pattern, value}], {id, sites, number}}

      {probe, number} ->
        value = {:block, line, [{:match, Patterns.anno(), var, value} | probe] ++ [var]}
        {[{generator, anno, pattern, value}], {id, sites, number}}
    end
  end

  # A filter that is a valid guard fails like a guard, without raising. With our call in
  # it, it would no longer be one. So that comes before it, as a filter that is always true.
  defp walk_qualifier(filter, acc, context) do
    overridden? = &MapSet.member?(context.functions, &1)

    if :erl_lint.is_guard_test(filter, context.records, overridden?) do
      case probe([{:clause, Patterns.anno(), [], [[filter]], []}], [], acc, context) do
        {[], acc} -> {[filter], acc}
        {probe, acc} -> {[block(probe ++ [{:atom, Patterns.anno(), true}]), filter], acc}
      end
    else
      {filter, acc} = walk(filter, acc, context)
      {[filter], acc}
    end
  end

  defp generator_probe(_generator, _pattern, _var, number, %{patterns?: false}), do: {[], number}

  defp generator_probe(generator, pattern, var, number, context),
    do: Patterns.generator(generator, pattern, var, context.module, number)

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

  # The code of a clause after its branch is counted. One call is all there is, since some
  # passes of the compiler take more than twice as long for twice the code.
  defp counted(id, body) do
    args = [integer(slot(id)), integer(id)]

    # A last call needs no stack frame. Without this, functions with thousands of clauses,
    # which are usually generated tables, take far longer to compile.
    case body do
      [value] -> if constant?(value), do: [hit(args ++ [value])], else: [hit(args), value]
      _ -> [hit(args) | body]
    end
  end

  defp hit(args), do: Patterns.call(__MODULE__, :hit, args)

  defp constant?({type, _, _}) when type in [:atom, :integer, :char, :float, :string], do: true
  defp constant?({nil, _}), do: true
  defp constant?({:cons, _, head, tail}), do: constant?(head) and constant?(tail)
  defp constant?({:tuple, _, elements}), do: Enum.all?(elements, &constant?/1)

  # A literal like <<"text">>.
  defp constant?({:bin, _, [{:bin_element, _, {:string, _, _}, :default, _}]}), do: true
  defp constant?(_), do: false

  defp integer(n), do: {:integer, Patterns.anno(), n}

  ## Dictionary: literals in the code are good guesses for magic values.

  defp tokens(forms) do
    functions =
      Enum.filter(forms, &(match?({:function, _, _, _, _}, &1) and elem(&1, 2) != :__info__))

    Enum.uniq(literals(functions, []) ++ atoms(functions, []))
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

  # They are in nearly every module and say nothing about the input.
  @common_atoms [nil, true, false, :ok, :error, :exit, :throw, :undefined]

  # The input can become an atom, such as with `String.to_existing_atom/1`. Only those that
  # something is matched or compared with, as code is full of others.
  defp atoms({:clause, _, patterns, guards, body}, acc),
    do: atoms(body, compared([patterns, guards], acc))

  defp atoms({:match, _, pattern, value}, acc), do: atoms(value, compared(pattern, acc))

  defp atoms({:op, _, op, left, right}, acc) when op in @comparisons,
    do: atoms([left, right], operand(right, operand(left, acc)))

  defp atoms({:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args}, acc) do
    acc =
      if is_map_key(Compare.calls(), {m, f, length(args)}),
        do: Enum.reduce(args, acc, &operand/2),
        else: acc

    atoms(args, acc)
  end

  defp atoms(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> atoms(acc)
  defp atoms([head | tail], acc), do: atoms(tail, atoms(head, acc))
  defp atoms(_other, acc), do: acc

  # An atom, or a list of them.
  defp operand({:atom, _, _} = atom, acc), do: compared(atom, acc)
  defp operand({:cons, _, head, tail}, acc), do: operand(tail, operand(head, acc))
  defp operand(_other, acc), do: acc

  # All atoms in a pattern or guard, except for names of functions and fields.
  defp compared({:atom, _, atom}, acc) do
    name = Atom.to_string(atom)

    if atom in @common_atoms or name == "" or byte_size(name) > 64 or
         String.starts_with?(name, ["_", "Elixir."]),
       do: acc,
       else: [name | acc]
  end

  defp compared({:call, _, _function, args}, acc), do: compared(args, acc)
  defp compared({:record_field, _, _name, value}, acc), do: compared(value, acc)
  defp compared(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> compared(acc)
  defp compared([head | tail], acc), do: compared(tail, compared(head, acc))
  defp compared(_other, acc), do: acc
end
