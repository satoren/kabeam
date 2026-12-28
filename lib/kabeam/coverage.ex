defmodule Kabeam.Coverage do
  @moduledoc """
  Branch coverage for already compiled modules.

  Reads each module's Erlang abstract code from its debug info, inserts a
  counter bump at the start of every clause (function, case, fn, try, ...),
  recompiles it in memory and loads it. Nothing on disk is changed.

  Comparisons are changed too, so that `Kabeam.Compare` can record them.
  """

  import Bitwise

  alias Kabeam.Compare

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
         :ok <- check_on_load(forms) do
      dict = tokens(forms)

      {forms, {_, sites, _}} =
        Enum.map_reduce(forms, {id, [], 0}, &instrument_form(&1, &2, module))

      case :compile.noenv_forms(forms, compile_opts(backend)) do
        {:ok, ^module, binary} -> {:ok, path, binary, dict, sites}
        {:ok, ^module, binary, _warnings} -> {:ok, path, binary, dict, sites}
        error -> {:skip, {:compile_failed, error}}
      end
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
  defp instrument_form({:function, _, :__info__, 1, _} = form, acc, _module), do: {form, acc}

  defp instrument_form({:function, anno, name, arity, clauses}, acc, module) do
    {clauses, acc} = walk(clauses, acc, {module, name, arity})
    {{:function, anno, name, arity, clauses}, acc}
  end

  defp instrument_form(form, acc, _module), do: {form, acc}

  # `acc` is `{last_id, sites, comparisons}`, with the site of the last id first.
  # Patterns and guards stay as they are: no function can be called there.
  defp walk({:clause, anno, patterns, guards, body}, acc, {module, name, arity} = mfa) do
    {id, sites, comparisons} = acc
    id = id + 1
    site = {module, name, arity, :erl_anno.line(anno)}
    {body, acc} = walk(body, {id, [site | sites], comparisons}, mfa)
    {{:clause, anno, patterns, guards, bump(id) ++ body}, acc}
  end

  defp walk({comprehension, anno, body, qualifiers}, acc, mfa)
       when comprehension in [:lc, :bc, :mc] and is_list(qualifiers) do
    {body, acc} = walk(body, acc, mfa)
    {qualifiers, acc} = Enum.map_reduce(qualifiers, acc, &walk_qualifier(&1, &2, mfa))
    {{comprehension, anno, body, qualifiers}, acc}
  end

  defp walk({:op, anno, op, left, right}, acc, mfa) when op in @comparisons do
    {[left, right], acc} = walk([left, right], acc, mfa)

    if comparable?(left) and comparable?(right) do
      {site, _, acc} = comparison(acc, mfa)
      args = [{:atom, anno, op}, site, left, right]
      {remote_call(anno, Compare, :compare, args), acc}
    else
      {{:op, anno, op, left, right}, acc}
    end
  end

  defp walk({:call, anno, {:remote, _, {:atom, _, m}, {:atom, _, f}} = callee, args}, acc, mfa) do
    {args, acc} = walk(args, acc, mfa)

    case Compare.calls()[{m, f, length(args)}] do
      nil -> {{:call, anno, callee, args}, acc}
      positions -> log_call(anno, callee, args, positions, acc, mfa)
    end
  end

  defp walk(tuple, acc, mfa) when is_tuple(tuple) do
    {list, acc} = tuple |> Tuple.to_list() |> walk(acc, mfa)
    {List.to_tuple(list), acc}
  end

  defp walk([head | tail], acc, mfa) do
    {head, acc} = walk(head, acc, mfa)
    {tail, acc} = walk(tail, acc, mfa)
    {[head | tail], acc}
  end

  defp walk(other, acc, _mfa), do: {other, acc}

  @generators [:generate, :b_generate, :m_generate, :zip] ++
                [:generate_strict, :b_generate_strict, :m_generate_strict]

  defp walk_qualifier(generator, acc, mfa) when elem(generator, 0) in @generators,
    do: walk(generator, acc, mfa)

  # A filter that is a valid guard fails like a guard, without raising. With our call in
  # it, it would no longer be one. With a clause in it, it is not one anyway.
  defp walk_qualifier(filter, acc, mfa),
    do: if(clause?(filter), do: walk(filter, acc, mfa), else: {filter, acc})

  defp clause?({:clause, _, _, _, _}), do: true
  defp clause?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> clause?()
  defp clause?([head | tail]), do: clause?(head) or clause?(tail)
  defp clause?(_), do: false

  # Nothing in the input can become equal to an atom or an empty list.
  defp comparable?({type, _, _}) when type in [:atom, :float, :tuple, :map], do: false
  defp comparable?({nil, _}), do: false
  defp comparable?(_), do: true

  # A number for the comparison, as an expression, too.
  defp comparison({id, sites, number}, {module, _, _}) do
    anno = :erl_anno.set_generated(true, :erl_anno.new(0))
    site = {:tuple, anno, [{:atom, anno, module}, {:integer, anno, number}]}
    {site, number, {id, sites, number + 1}}
  end

  # The arguments must be evaluated once, in order, and before the call is recorded:
  # begin A = ..., B = ..., Kabeam.Compare:call(Kind, Site, A, B), M:F(A, B) end
  defp log_call(anno, callee, args, {value, other, kind}, acc, mfa) do
    {site, number, acc} = comparison(acc, mfa)

    vars =
      for {_, index} <- Enum.with_index(args), do: {:var, anno, :"_kabeam@#{number}@#{index}"}

    matches = for {var, arg} <- Enum.zip(vars, args), do: {:match, anno, var, arg}
    logged = [{:atom, anno, kind}, site, Enum.at(vars, value), Enum.at(vars, other)]
    log = remote_call(anno, Compare, :call, logged)
    {{:block, anno, matches ++ [log, {:call, anno, callee, vars}]}, acc}
  end

  # :counters.add(:persistent_term.get(@key), slot, 1), and the same for the block's flag
  defp bump(id) do
    anno = :erl_anno.set_generated(true, :erl_anno.new(0))
    ref = remote_call(anno, :persistent_term, :get, [:erl_parse.abstract(@key)])

    for {function, index} <- [add: slot(id), put: flag(id)] do
      args = [ref, {:integer, anno, index}, {:integer, anno, 1}]
      remote_call(anno, :counters, function, args)
    end
  end

  defp remote_call(anno, module, function, args) do
    {:call, anno, {:remote, anno, {:atom, anno, module}, {:atom, anno, function}}, args}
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
