defmodule Kabeam.Engine do
  @moduledoc "The fuzzing loop: pick, mutate, run, keep what reaches new behaviour."

  alias Kabeam.{Coverage, Mutator, Runner}

  # How often to print the status and to look for inputs of other processes.
  @tick 2_000

  # Loading modules lazily also creates atoms, so a few growing runs are normal.
  @atom_leak_runs 200

  defstruct [
    :target,
    :coverage,
    :dict,
    :opts,
    :started,
    :ticked,
    files: MapSet.new(),
    corpus: %{},
    execs: 0,
    edges: 0,
    atom_runs: 0,
    findings: %{}
  ]

  @doc """
  Fuzzes `target` until a limit or the first finding is reached.

  Options: `:modules` (required), `:seeds`, `:corpus_dir`, `:artifact_dir`,
  `:dict` (extra tokens), `:runs`, `:max_time` (seconds), `:max_len`, `:timeout` (ms), `:memory` (MB),
  `:keep_going`, `:seed`, `:quiet`.

  Several OS processes may use the same `:corpus_dir`: each one picks up the
  inputs that the others save.

  Returns `%{execs, edges, total_edges, corpus, findings}`.
  """
  def run(target, opts) do
    seed = opts[:seed] || :rand.uniform(1_000_000_000)
    :rand.seed(:exsss, seed)

    coverage = Coverage.instrument(Keyword.fetch!(opts, :modules))
    if function_exported?(target, :setup, 0), do: target.setup()

    dict = Enum.uniq((opts[:dict] || []) ++ coverage.dict)
    now = System.monotonic_time(:millisecond)

    state = %__MODULE__{
      target: target,
      coverage: coverage,
      dict: List.to_tuple(dict),
      opts: opts,
      started: now,
      ticked: now
    }

    log(state, "seed=#{seed} branches=#{coverage.size} dict=#{length(dict)}")

    for {module, reason} <- coverage.skipped,
        do: log(state, "skipped #{inspect(module)}: #{inspect(reason, limit: 5)}")

    {state, saved} = new_files(state)
    state = execute_all(state, Enum.uniq(["" | opts[:seeds] || []] ++ saved))

    # Always keep something to mutate, even if no seed hit instrumented code.
    state = if state.corpus == %{}, do: %{state | corpus: %{0 => ""}}, else: state
    state = loop(state)
    log(state, status(state))

    %{
      execs: state.execs,
      edges: state.edges,
      total_edges: coverage.size,
      corpus: Map.values(state.corpus),
      findings: Map.values(state.findings)
    }
  end

  @doc "Returns the `files` that add no coverage to the others. Smaller files are preferred."
  def redundant(target, files, opts) do
    coverage = start(target, opts)

    files
    |> Enum.sort_by(&{File.stat!(&1).size, &1})
    |> Enum.reject(fn file ->
      result = Runner.run(target, File.read!(file), opts)
      {new?, _} = Coverage.collect(coverage)
      new? or result != :ok
    end)
  end

  @doc "Runs `files` and returns `[{{module, function, arity, line}, reached?}]`, one per branch."
  def coverage(target, files, opts) do
    coverage = start(target, opts)

    for file <- files do
      Runner.run(target, File.read!(file), opts)
      Coverage.collect(coverage)
    end

    Coverage.branches(coverage)
  end

  @doc "Shrinks a failing input. Returns `:ok` if it does not fail, or `{data, crash, path}`."
  def minimize(target, data, opts) do
    if function_exported?(target, :setup, 0), do: target.setup()

    case Runner.run(target, data, opts) do
      :ok ->
        :ok

      crash ->
        {data, crash} = shrink(target, data, crash, opts)
        {data, crash, write(opts[:artifact_dir], "#{elem(crash, 1)}-", data)}
    end
  end

  defp start(target, opts) do
    coverage = Coverage.instrument(Keyword.fetch!(opts, :modules))
    if function_exported?(target, :setup, 0), do: target.setup()
    Coverage.clear(coverage)
    coverage
  end

  defp execute_all(state, inputs),
    do: Enum.reduce_while(inputs, state, fn data, state -> continue(execute(state, data)) end)

  defp continue(state), do: if(stop?(state), do: {:halt, state}, else: {:cont, state})

  defp loop(state) do
    if stop?(state) do
      state
    else
      max_len = state.opts[:max_len] || 4096
      data = Mutator.mutate(pick(state.corpus), any(state.corpus), state.dict, max_len)
      state |> execute(data) |> tick() |> loop()
    end
  end

  defp stop?(state) do
    opts = state.opts

    # An atom leak always stops the run: going on would exhaust the atom table and kill the VM.
    (state.findings != %{} and !opts[:keep_going]) or
      Map.has_key?(state.findings, :atom_leak) or
      (opts[:runs] != nil and state.execs >= opts[:runs]) or
      (opts[:max_time] != nil and elapsed(state) >= opts[:max_time] * 1000)
  end

  # Half of the time prefer the newest quarter: that is the current frontier.
  defp pick(corpus) do
    size = map_size(corpus)

    if :rand.uniform(2) == 1,
      do: Map.fetch!(corpus, size - :rand.uniform(max(div(size, 4), 1))),
      else: any(corpus)
  end

  defp any(corpus), do: Map.fetch!(corpus, :rand.uniform(map_size(corpus)) - 1)

  defp execute(state, data) do
    atoms = :erlang.system_info(:atom_count)
    result = Runner.run(state.target, data, state.opts)
    grew? = :erlang.system_info(:atom_count) > atoms
    {new?, edges} = collect(state.coverage, result)

    state = %{
      state
      | execs: state.execs + 1,
        edges: state.edges + edges,
        atom_runs: state.atom_runs + if(grew?, do: 1, else: 0)
    }

    state =
      case result do
        :ok ->
          if new?, do: keep(state, data), else: state

        crash ->
          state = found(state, data, crash)
          # Its coverage now counts as seen, so it must stay available for mutation.
          # Not written to disk: a crashing seed would end the next session at once.
          if new?, do: remember(state, data), else: state
      end

    if grew? and state.atom_runs >= @atom_leak_runs, do: atom_leak(state, data), else: state
  end

  # Mutating hangs and memory blowups is too slow, so they are not kept.
  # Their coverage must then not count as seen, or faster inputs would be dropped.
  defp collect(coverage, {:crash, kind, _, _}) when kind in [:timeout, :killed] do
    Coverage.clear(coverage)
    {false, 0}
  end

  defp collect(coverage, _result), do: Coverage.collect(coverage)

  defp keep(state, data) do
    path = write(state.opts[:corpus_dir], "", data)
    remember(%{state | files: MapSet.put(state.files, path)}, data)
  end

  defp remember(state, data),
    do: %{state | corpus: Map.put(state.corpus, map_size(state.corpus), data)}

  ## Findings

  defp found(state, data, crash) do
    signature = Runner.signature(crash, state.opts[:modules])

    if Map.has_key?(state.findings, signature) do
      state
    else
      {data, crash} = minimize_finding(state, data, crash)
      add_finding(state, signature, elem(crash, 1), data, Runner.format(crash))
    end
  end

  defp atom_leak(state, data) do
    if Map.has_key?(state.findings, :atom_leak) do
      state
    else
      message =
        "** atom leak: #{state.atom_runs} runs created new atoms. " <>
          "Look for String.to_atom/1 or binary_to_term/1 on untrusted input."

      add_finding(state, :atom_leak, :atom_leak, data, message)
    end
  end

  defp add_finding(state, signature, kind, data, message) do
    path = write(state.opts[:artifact_dir], "#{kind}-", data)
    finding = %{kind: kind, input: data, path: path, message: message}

    log(state, "\nFOUND #{kind} after #{state.execs} runs\n#{message}")
    log(state, "input (#{byte_size(data)} bytes): #{inspect(data, limit: 200)}")
    if path, do: log(state, "saved: #{path}\n")

    %{state | findings: Map.put(state.findings, signature, finding)}
  end

  # Retrying hangs and memory blowups would take too long.
  defp minimize_finding(_state, data, {:crash, kind, _, _} = crash)
       when kind in [:timeout, :killed],
       do: {data, crash}

  defp minimize_finding(state, data, crash) do
    smaller = shrink(state.target, data, crash, state.opts)
    Coverage.clear(state.coverage)
    smaller
  end

  # Returns the crash of the smaller input: its message can differ from the first one.
  defp shrink(target, data, crash, opts) do
    signature = Runner.signature(crash, opts[:modules])

    retry = fn candidate ->
      with {:crash, _, _, _} = crash <- Runner.run(target, candidate, opts),
           true <- Runner.signature(crash, opts[:modules]) == signature,
           do: {candidate, crash},
           else: (_ -> nil)
    end

    shrink_chunks({data, crash}, max(div(byte_size(data), 2), 1), retry)
  end

  defp shrink_chunks(best, chunk, retry) do
    best = shrink_pass(best, 0, chunk, retry)
    if chunk == 1, do: best, else: shrink_chunks(best, div(chunk, 2), retry)
  end

  defp shrink_pass({data, _} = best, at, _chunk, _retry) when at >= byte_size(data), do: best

  defp shrink_pass({data, _} = best, at, chunk, retry) do
    len = min(chunk, byte_size(data) - at)
    {head, rest} = :erlang.split_binary(data, at)

    case retry.(head <> binary_part(rest, len, byte_size(rest) - len)) do
      nil -> shrink_pass(best, at + chunk, chunk, retry)
      smaller -> shrink_pass(smaller, at, chunk, retry)
    end
  end

  ## Files and output

  # The contents of corpus files not seen before.
  defp new_files(state) do
    dir = state.opts[:corpus_dir]
    paths = if dir, do: Enum.reject(list_dir(dir), &(&1 in state.files)), else: []
    # Another process may have deleted a file in the meantime.
    inputs = for path <- paths, {:ok, data} <- [File.read(path)], do: data
    {%{state | files: Enum.into(paths, state.files)}, inputs}
  end

  @doc false
  def list_dir(dir), do: dir |> Path.join("*") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  defp write(nil, _prefix, _data), do: nil

  defp write(dir, prefix, data) do
    hash = data |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 16)
    path = Path.join(dir, prefix <> hash)
    File.mkdir_p!(dir)

    unless File.exists?(path) do
      # Rename, so that other processes never read half a file. `list_dir/1` skips dotfiles.
      temporary = Path.join(dir, ".#{prefix}#{hash}-#{System.pid()}")
      File.write!(temporary, data)
      File.rename!(temporary, path)
    end

    path
  end

  defp tick(state) do
    now = System.monotonic_time(:millisecond)

    if now - state.ticked >= @tick do
      log(state, status(state))
      {state, inputs} = new_files(%{state | ticked: now})
      execute_all(state, inputs)
    else
      state
    end
  end

  defp status(state) do
    rate = div(state.execs * 1000, max(elapsed(state), 1))

    "##{state.execs} cov: #{state.edges}/#{state.coverage.size} " <>
      "corpus: #{map_size(state.corpus)} exec/s: #{rate} findings: #{map_size(state.findings)}"
  end

  defp elapsed(state), do: System.monotonic_time(:millisecond) - state.started

  defp log(state, message), do: unless(state.opts[:quiet], do: IO.puts(message))
end
