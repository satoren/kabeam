defmodule Kabeam.Coverage do
  @moduledoc """
  Branch coverage for already compiled modules.

  Reads each module's Erlang abstract code from its debug info, inserts a
  counter bump at the start of every clause (function, case, fn, try, ...),
  recompiles it in memory and loads it. Nothing on disk is changed.
  """

  import Bitwise

  @key {__MODULE__, :counters}

  defstruct [:counters, :seen, :size, dict: [], skipped: []]

  @doc "Instruments and loads `modules`."
  def instrument(modules) do
    {compiled, skipped, dict, size} =
      Enum.reduce(modules, {[], [], [], 0}, fn module, {done, skipped, dict, id} ->
        case instrument_module(module, id) do
          {:ok, path, binary, tokens, next_id} ->
            {[{module, path, binary} | done], skipped, tokens ++ dict, next_id}

          {:skip, reason} ->
            {done, [{module, reason} | skipped], dict, id}
        end
      end)

    if size == 0 do
      raise ArgumentError, "no module could be instrumented: #{inspect(skipped)}"
    end

    # The counters must exist before any instrumented code can run.
    counters = :counters.new(size, [:atomics])
    :persistent_term.put(@key, counters)

    for {module, path, binary} <- compiled do
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, path, binary)
    end

    %__MODULE__{
      counters: counters,
      seen: :atomics.new(size, signed: false),
      size: size,
      dict: Enum.uniq(dict),
      skipped: skipped
    }
  end

  @doc """
  Folds the last run into the global map and clears the counters.
  Returns `{new_behaviour?, newly_reached_branches}`.
  """
  def collect(%__MODULE__{counters: counters, seen: seen, size: size}) do
    collect(counters, seen, size, false, 0)
  end

  defp collect(_counters, _seen, 0, new?, edges), do: {new?, edges}

  defp collect(counters, seen, i, new?, edges) do
    case :counters.get(counters, i) do
      0 ->
        collect(counters, seen, i - 1, new?, edges)

      hits ->
        :counters.put(counters, i, 0)
        bit = bucket(hits)
        old = :atomics.get(seen, i)

        cond do
          (old &&& bit) != 0 ->
            collect(counters, seen, i - 1, new?, edges)

          old == 0 ->
            :atomics.put(seen, i, bit)
            collect(counters, seen, i - 1, true, edges + 1)

          true ->
            :atomics.put(seen, i, old ||| bit)
            collect(counters, seen, i - 1, true, edges)
        end
    end
  end

  @doc "Clears the counters without recording anything."
  def clear(%__MODULE__{counters: counters, size: size}) do
    Enum.each(1..size, &:counters.put(counters, &1, 0))
  end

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
         {:ok, backend, forms} <- abstract_code(module, path),
         :ok <- check_on_load(forms) do
      {forms, next_id} = Enum.map_reduce(forms, id, &instrument_form/2)

      case :compile.noenv_forms(forms, compile_opts(backend)) do
        {:ok, ^module, binary} -> {:ok, path, binary, tokens(forms), next_id}
        {:ok, ^module, binary, _warnings} -> {:ok, path, binary, tokens(forms), next_id}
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

  # Reloading a module that loads a NIF is not safe in general.
  defp check_on_load(forms) do
    if Enum.any?(forms, &match?({:attribute, _, :on_load, _}, &1)),
      do: {:skip, :on_load},
      else: :ok
  end

  # Elixir always emits remote calls for BIFs and may define clashing names.
  defp compile_opts(:elixir_erl), do: [:binary, :return_errors, :no_auto_import]
  defp compile_opts(_), do: [:binary, :return_errors]

  defp instrument_form({:function, anno, name, arity, clauses}, id) do
    {clauses, id} = walk(clauses, id)
    {{:function, anno, name, arity, clauses}, id}
  end

  defp instrument_form(form, id), do: {form, id}

  defp walk({:clause, anno, patterns, guards, body}, id) do
    id = id + 1
    {body, next_id} = walk(body, id)
    {{:clause, anno, patterns, guards, [bump(id) | body]}, next_id}
  end

  defp walk(tuple, id) when is_tuple(tuple) do
    {list, id} = tuple |> Tuple.to_list() |> walk(id)
    {List.to_tuple(list), id}
  end

  defp walk([head | tail], id) do
    {head, id} = walk(head, id)
    {tail, id} = walk(tail, id)
    {[head | tail], id}
  end

  defp walk(other, id), do: {other, id}

  # :counters.add(:persistent_term.get(@key), id, 1)
  defp bump(id) do
    anno = :erl_anno.set_generated(true, :erl_anno.new(0))
    key = :erl_parse.abstract(@key)
    ref = remote_call(anno, :persistent_term, :get, [key])
    remote_call(anno, :counters, :add, [ref, {:integer, anno, id}, {:integer, anno, 1}])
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

  # The inserted bumps are not part of the user's code.
  defp literals({:call, _, {:remote, _, {:atom, _, :counters}, {:atom, _, :add}}, _}, acc),
    do: acc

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
