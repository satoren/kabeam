defmodule Kabeam.Engine do
  @moduledoc "The fuzzing loop: pick, mutate, run, keep what reaches new behaviour."

  alias Kabeam.{Compare, Corpus, Coverage, Files, Known, Leak, Mutator, Runner, Setup, Shrink}

  # How often to print the status and to look for inputs of other processes.
  @tick 2_000

  # Lazily loaded modules and small fixed sets of atoms are harmless, so a leak
  # takes many atoms from many runs. The atom table holds about a million.
  @atom_leak_atoms 10_000
  @atom_leak_runs 20

  # Limit for minimizing one finding, in milliseconds. `minimize/3` has none.
  # Every attempt that still hangs takes the whole timeout, so do not insist.
  @shrink_time 60_000
  @slow_shrink_time 20_000
  # With `:keep_going`, it also takes at most 1 out of this many parts of `:max_time`.
  @shrink_share 10

  # In microseconds. A run counts as at least this.
  @fast Corpus.fast()

  # Runs that try the compared values of one input, and how often, in 1 out of this many,
  # to do that with another input.
  @compare_runs 32
  @compare_again 128
  # At most 1 out of this many parts of the time goes into that.
  @compare_share 8

  # Longer inputs, in bytes, are shortened with up to this many runs, which take at most
  # 1 out of this many parts of the time.
  @trim_size 16
  @trim_runs 64
  @trim_share 4
  # One input may exceed that by this many microseconds, or a slow one would take much more.
  @trim_time 100_000

  # Measuring the time of an input again takes at most 1 out of this many parts of the time.
  @measure_share 16

  defstruct [
    :target,
    :coverage,
    :dict,
    :opts,
    :started,
    :ticked,
    :known,
    files: MapSet.new(),
    corpus: Corpus.new(),
    fresh: [],
    spent: 0,
    solving: 0,
    trimming: 0,
    measuring: 0,
    execs: 0,
    edges: 0,
    atoms: 0,
    atom_runs: 0,
    findings: %{},
    unconfirmed: []
  ]

  # `corpus` is a `Kabeam.Corpus`.
  # `fresh` has the inputs found by this process whose comparisons were not looked at yet.
  # `spent` is the time of all runs in microseconds, and `solving` the part of it that went
  # into trying compared values, `trimming` that into shortening inputs, and `measuring` that
  # into running them once more.
  # `unconfirmed` has the signatures of timeouts that did not happen again with the same input.

  @doc """
  Fuzzes `target` until a limit or the first finding is reached.

  Options: `:modules` (required), `:seeds`, `:seeds_dir` (only read), `:corpus_dir`, `:artifact_dir`,
  `:dict` (extra tokens), `:runs`, `:max_time` (seconds), `:max_len`, `:timeout` (ms), `:memory` (MB),
  `:keep_going`, `:seed`, `:quiet`, `:name` (of the target, for messages),
  `:known_dir` (an existing directory, empty at first), `:journal` (a file with the current
  input, which is left behind if the VM dies).

  Several OS processes may use the same `:corpus_dir`: each one picks up the
  inputs that the others save. With the same `:known_dir`, only one of them reports
  each bug. Use a new one for every session, or bugs that come back are not reported.

  Returns `%{execs, edges, total_edges, corpus, findings}`.
  """
  def run(target, opts) do
    seed = opts[:seed] || :rand.uniform(1_000_000_000)
    :rand.seed(:exsss, seed)

    instrumented(target, opts, fn coverage ->
      fuzz(target, [coverage: coverage] ++ opts, seed, coverage)
    end)
  end

  defp fuzz(target, opts, seed, coverage) do
    dict = Enum.uniq((opts[:dict] || []) ++ coverage.dict)
    now = System.monotonic_time(:millisecond)

    state = %__MODULE__{
      target: target,
      coverage: coverage,
      dict: List.to_tuple(dict),
      opts: [processes: Leak.count()] ++ opts,
      started: now,
      ticked: now,
      known: Known.new(opts[:known_dir])
    }

    log(state, "seed=#{seed} branches=#{coverage.size} dict=#{length(dict)}")

    log_skipped(state)

    {state, saved} = new_files(state)
    state = execute_all(state, Enum.uniq(["" | opts[:seeds] || []] ++ seeds(opts) ++ saved))

    # Always keep something to mutate, even if no seed hit instrumented code.
    state = if Corpus.size(state.corpus) == 0, do: remember(state, "", 0), else: state
    state = loop(state)
    state = if state.findings == %{} or opts[:keep_going], do: last_failures(state), else: state
    # Again, as the first time has long scrolled away.
    log_skipped(state)
    log(state, status(state))

    %{
      execs: state.execs,
      edges: state.edges,
      total_edges: coverage.size,
      corpus: Corpus.inputs(state.corpus),
      findings: Map.values(state.findings)
    }
  end

  @doc """
  Returns the `files` that add no coverage to the others and to `:seeds_dir`.
  Smaller files are preferred.
  """
  def redundant(target, files, opts) do
    instrumented(target, opts, fn coverage ->
      for data <- seeds(opts), do: covers_more?(coverage, Setup.run(target, data, opts))

      files
      |> Enum.sort_by(&{File.stat!(&1).size, &1})
      |> Enum.reject(fn file ->
        result = Setup.run(target, File.read!(file), opts)
        covers_more?(coverage, result) or result != :ok
      end)
    end)
  end

  defp covers_more?(coverage, :ok), do: coverage |> Coverage.collect() |> elem(0)

  # A crash must not make a working input look redundant.
  defp covers_more?(coverage, _crash) do
    Coverage.clear(coverage)
    false
  end

  @doc "Runs `files` and returns `[{{module, function, arity, line}, reached?}]`, one per branch."
  def coverage(target, files, opts) do
    instrumented(target, opts, fn coverage ->
      for file <- files do
        Setup.run(target, File.read!(file), opts)
        Coverage.collect(coverage)
      end

      Coverage.branches(coverage)
    end)
  end

  @doc """
  Shrinks a failing input. Returns `:ok` if it does not fail, or `{data, crash, path, note}`.
  The note says why it is not fully minimized, or is nil.
  """
  def minimize(target, data, opts) do
    instrumented(target, opts, fn coverage ->
      opts = [coverage: coverage, processes: Leak.count()] ++ opts

      case Setup.run(target, data, [await: true] ++ opts) do
        :ok ->
          :ok

        crash ->
          {data, crash, stopped} = Shrink.run(target, data, crash, opts, :infinity)
          path = Files.write(opts[:artifact_dir], "#{elem(crash, 1)}-", data)
          {data, crash, path, Shrink.explain(stopped)}
      end
    end)
  end

  # What `setup/0` reaches is not the merit of any input, so it is cleared.
  defp instrumented(target, opts, fun) do
    coverage = Coverage.instrument(Keyword.fetch!(opts, :modules))
    Setup.with_setup(target, opts, fn -> Coverage.clear(coverage) end, fn -> fun.(coverage) end)
  end

  # These inputs are on disk already, so they are not saved again.
  defp execute_all(state, inputs),
    do:
      Enum.reduce_while(inputs, state, fn data, state -> continue(execute(state, data, false)) end)

  defp continue(state), do: if(stop?(state), do: {:halt, state}, else: {:cont, state})

  defp loop(state) do
    cond do
      stop?(state) ->
        state

      state.fresh != [] and solve?(state) ->
        [data | fresh] = state.fresh
        %{state | fresh: fresh} |> timed_solve(data) |> loop()

      :rand.uniform(@compare_again) == 1 and solve?(state) ->
        # A mutation behind a checksum makes it wrong, so mutated inputs need this as well.
        data = if :rand.uniform(2) == 1, do: Corpus.pick(state.corpus), else: mutated(state)
        state |> timed_solve(data) |> loop()

      true ->
        state |> execute(mutated(state), true) |> tick() |> loop()
    end
  end

  # What the last inputs have started may still run.
  defp last_failures(state) do
    Setup.await_left(state.opts)
    late_failures(state)
  end

  # Of processes that earlier inputs have started.
  defp late_failures(state) do
    case Setup.late() do
      [] -> state
      late -> Enum.reduce(late, state, fn {data, crash}, state -> found(state, data, crash) end)
    end
  end

  defp mutated(state),
    do:
      Mutator.mutate(
        Corpus.pick(state.corpus),
        Corpus.any(state.corpus),
        state.dict,
        max_len(state)
      )

  # Every input that this finds is fresh again, so without a limit nothing else may ever run.
  defp solve?(state), do: state.solving * @compare_share <= state.spent

  defp timed_solve(state, data) do
    before = state.spent
    state = solve(state, data)
    %{state | solving: state.solving + state.spent - before}
  end

  # Replaces values in `data` by those that the target compares them with.
  defp solve(state, data) do
    {time, {result, pairs}} =
      :timer.tc(fn ->
        Compare.trace(fn -> Setup.run(state.target, data, state.opts) end)
      end)

    Coverage.clear(state.coverage)
    state = %{state | execs: state.execs + 1, spent: state.spent + max(time, @fast)}

    # Recording takes time, so a timeout may be our fault.
    state =
      case result do
        {:crash, kind, _, _} when kind not in [:timeout, :killed] -> found(state, data, result)
        _ -> state
      end

    candidates = Compare.candidates(data, pairs, @compare_runs, max_len(state))

    state =
      Enum.reduce_while(candidates, state, fn candidate, state ->
        if stop?(state),
          do: {:halt, state},
          else: {:cont, state |> execute(candidate, true) |> tick()}
      end)

    # Behind a length that is right now, there may be a checksum that is still wrong.
    if candidates != [] and not stop?(state) and :rand.uniform(2) == 1,
      do: solve(state, Enum.random(candidates)),
      else: state
  end

  defp max_len(state), do: state.opts[:max_len] || 4096

  defp stop?(state) do
    opts = state.opts

    # A leak always stops the run: going on would exhaust a table and kill the VM.
    (state.findings != %{} and !opts[:keep_going]) or
      Known.member?(state.known, :atom_leak) or Known.member?(state.known, :process_leak) or
      (opts[:runs] != nil and state.execs >= opts[:runs]) or
      (opts[:max_time] != nil and elapsed(state) >= opts[:max_time] * 1000)
  end

  defp execute(state, data, save?) do
    atoms = :erlang.system_info(:atom_count)
    {time, result} = :timer.tc(fn -> Setup.run(state.target, data, state.opts) end)
    new_atoms = :erlang.system_info(:atom_count) - atoms
    {new, edges} = collect(state.coverage, result)
    new? = new != []

    state = %{
      state
      | execs: state.execs + 1,
        spent: state.spent + max(time, @fast),
        edges: state.edges + edges,
        atoms: state.atoms + new_atoms,
        atom_runs: state.atom_runs + if(new_atoms > 0, do: 1, else: 0)
    }

    {state, data} =
      if new? and save? and result == :ok, do: trim(state, data, new), else: {state, data}

    state = if new? and save?, do: %{state | fresh: [data | state.fresh]}, else: state

    state =
      case result do
        :ok ->
          if new?, do: keep(state, data, time, save?), else: state

        crash ->
          state = found(state, data, crash)
          # Its coverage now counts as seen, so it must stay available for mutation.
          # Not written to disk: a crashing seed would end the next session at once.
          if new?, do: remember(state, data, time), else: state
      end

    state = late_failures(state)

    if new_atoms > 0 and state.atoms >= @atom_leak_atoms and state.atom_runs >= @atom_leak_runs,
      do: atom_leak(state, data),
      else: check_processes(state, data)
  end

  # Here, as everything that runs an input in large numbers comes along.
  defp check_processes(state, data) do
    if Leak.processes?(state.opts, session_end(state)),
      do: process_leak(state, data),
      else: state
  end

  defp session_end(%{opts: opts, started: started}),
    do: if(opts[:max_time], do: started + opts[:max_time] * 1000, else: :infinity)

  # Mutating hangs and memory blowups is too slow, so they are not kept.
  # Their coverage must then not count as seen, or faster inputs would be dropped.
  defp collect(coverage, {:crash, kind, _, _}) when kind in [:timeout, :killed] do
    Coverage.clear(coverage)
    {[], 0}
  end

  defp collect(coverage, _result), do: Coverage.collect_new(coverage)

  # Mutations of a long input are slow and rarely hit a byte that matters. So this leaves out
  # parts of `data`, as long as it still does what is `new` about it and reaches all the
  # branches that it did. Without the second, an input would lose what others can build on.
  defp trim(state, data, new) do
    if byte_size(data) > @trim_size and state.trimming * @trim_share <= state.spent and
         not stop?(state) do
      before = state.spent
      {state, _result, features} = try_trimmed(state, data, &Coverage.features/1)

      {state, data} =
        trim(state, data, new ++ features, 0, div(byte_size(data), 2), {
          @trim_runs,
          state.spent + @trim_time
        })

      {%{state | trimming: state.trimming + state.spent - before}, data}
    else
      {state, data}
    end
  end

  # Leaves out `size` bytes at `at`, and then the same further on or half of it. `limit` has
  # the number of runs, and what `spent` may be.
  defp trim(state, data, _features, _at, size, {runs, spent})
       when size == 0 or runs == 0 or state.spent >= spent,
       do: {state, data}

  defp trim(state, data, features, at, size, limit) when at >= byte_size(data),
    do: trim(state, data, features, 0, div(size, 2), limit)

  defp trim(state, data, features, at, size, {runs, spent}) do
    limit = {runs - 1, spent}
    {head, rest} = :erlang.split_binary(data, at)
    skipped = min(size, byte_size(rest))
    shorter = head <> binary_part(rest, skipped, byte_size(rest) - skipped)
    {state, result, same?} = try_trimmed(state, shorter, &Coverage.reached?(&1, features))

    cond do
      stop?(state) -> {state, data}
      # The next one may take as long.
      match?({:crash, kind, _, _} when kind in [:timeout, :killed], result) -> {state, data}
      result == :ok and same? -> trim(state, shorter, features, at, size, limit)
      true -> trim(state, data, features, at + size, size, limit)
    end
  end

  # What `look` returns about the coverage, which then does not count as seen.
  defp try_trimmed(state, data, look) do
    {time, result} = :timer.tc(fn -> Setup.run(state.target, data, state.opts) end)
    seen = look.(state.coverage)
    Coverage.clear(state.coverage)
    state = %{state | execs: state.execs + 1, spent: state.spent + max(time, @fast)}
    {if(result == :ok, do: state, else: found(state, data, result)), result, seen}
  end

  defp keep(state, data, time, save?) do
    state =
      if save? do
        path = Files.write(state.opts[:corpus_dir], "", data)
        %{state | files: MapSet.put(state.files, path)}
      else
        state
      end

    {state, time} = measure(state, data, time)
    remember(state, data, time)
  end

  # The first run may have loaded modules or waited for the CPU. That must not
  # count against the input for the rest of the session. It mostly happens at the beginning,
  # so a slow target does not need this for every input.
  defp measure(state, _data, time)
       when time <= @fast or state.measuring * @measure_share > state.spent,
       do: {state, time}

  defp measure(state, data, time) do
    {again, result} = :timer.tc(fn -> Setup.run(state.target, data, state.opts) end)
    Coverage.clear(state.coverage)
    state = %{state | spent: state.spent + again, measuring: state.measuring + again}
    state = if result == :ok, do: state, else: found(state, data, result)
    {state, min(time, again)}
  end

  defp remember(state, data, time),
    do: %{state | corpus: Corpus.add(state.corpus, data, time)}

  ## Findings

  # The machine may only have been busy, or the output of the target blocked. So a timeout must
  # happen twice, either with the same input or in the same place.
  defp found(state, data, {:crash, :timeout, _, _} = crash) do
    signature = Runner.signature(crash, state.opts[:modules])

    twice? =
      Known.member?(state.known, signature) or
        Enum.any?(state.unconfirmed, &Runner.same?(&1, signature))

    # Without `setup/0`, it cannot run again.
    if twice? or Setup.ready() != :ok do
      found(state, data, crash, signature)
    else
      again = Setup.run(state.target, data, state.opts)
      Coverage.clear(state.coverage)

      case again do
        :ok ->
          log(state, "ignored a timeout that did not happen again: #{inspect(data, limit: 200)}")
          %{state | unconfirmed: [signature | state.unconfirmed]}

        {:crash, :timeout, _, _} ->
          found(state, data, crash, signature)

        other ->
          found(state, data, other)
      end
    end
  end

  defp found(state, data, crash),
    do: found(state, data, crash, Runner.signature(crash, state.opts[:modules]))

  defp found(state, data, crash, signature) do
    {new?, known} = Known.add(state.known, signature)
    state = %{state | known: known}

    if new? do
      {data, crash, stopped} = minimize_finding(state, data, crash)
      state = add_finding(state, signature, elem(crash, 1), data, Runner.format(crash))

      case stopped do
        :time -> log(state, hint(state, signature))
        {:setup, _} -> log(state, Shrink.explain(stopped) <> "\n")
        # A leak is reported as a finding of its own.
        _ -> :ok
      end

      state
    else
      state
    end
  end

  defp atom_leak(state, data) do
    leak(state, data, :atom_leak, fn ->
      "** atom leak: #{state.atom_runs} runs created #{state.atoms} new atoms. " <>
        "Look for String.to_atom/1 or binary_to_term/1 on untrusted input."
    end)
  end

  defp process_leak(state, data) do
    leak(state, data, :process_leak, fn ->
      "** process leak: #{Leak.left(state.opts)} processes are left after #{state.execs} runs" <>
        "#{where_processes_are()}. Look for processes that are started without a link and do not end, or take long to."
    end)
  end

  defp where_processes_are do
    counts =
      Enum.frequencies(
        for pid <- Process.list(),
            {_, function} <- [Process.info(pid, :current_function)],
            do: function
      )

    case Enum.max_by(counts, &elem(&1, 1)) do
      {{module, name, arity}, _} ->
        ", most of them in #{Exception.format_mfa(module, name, arity)}"

      _ ->
        ""
    end
  end

  defp leak(state, data, kind, message) do
    {new?, known} = Known.add(state.known, kind)
    state = %{state | known: known}
    if new?, do: add_finding(state, kind, kind, data, message.()), else: state
  end

  defp add_finding(state, signature, kind, data, message) do
    path = Files.write(state.opts[:artifact_dir], "#{kind}-", data)
    description = Setup.describe(state.target, data, state.opts)
    Coverage.clear(state.coverage)

    finding = %{kind: kind, input: data, path: path, message: message, description: description}

    log(state, "\nFOUND #{kind} after #{state.execs} runs\n#{message}")
    log(state, "input (#{byte_size(data)} bytes): #{inspect(data, limit: 200)}")
    if description, do: log(state, description)
    if path, do: log(state, "saved: #{path}\n")

    %{state | findings: Map.put(state.findings, signature, finding)}
  end

  # The command that goes on where `minimize_finding/3` ran out of time.
  defp hint(state, signature) do
    limits =
      for {key, value} <- Keyword.take(state.opts, [:timeout, :memory]), do: " --#{key} #{value}"

    case {state.opts[:name], state.findings[signature].path} do
      {name, path} when name == nil or path == nil -> "not fully minimized: out of time"
      {name, path} -> "not fully minimized, to continue: mix fuzz.tmin #{name} #{path}#{limits}\n"
    end
  end

  # Returns why it stopped early, too, like `Kabeam.Shrink`.
  defp minimize_finding(state, data, crash) do
    # Save it first: the user, `--jobs` or a dying VM can end the process at any time.
    kind = elem(crash, 1)
    {original, created?} = Files.save(state.opts[:artifact_dir], "#{kind}-", data)
    if original, do: log(state, "\n#{kind} saved: #{original}, minimizing...")

    time = if kind in [:timeout, :killed], do: @slow_shrink_time, else: @shrink_time
    deadline = System.monotonic_time(:millisecond) + min(time, shrink_limit(state.opts))
    # Any integer < :infinity.
    deadline = min(deadline, session_end(state))

    {smaller, crash, stopped} = Shrink.run(state.target, data, crash, state.opts, deadline)
    Coverage.clear(state.coverage)

    if smaller != data do
      Files.write(state.opts[:artifact_dir], "#{elem(crash, 1)}-", smaller)
      if created?, do: File.rm(original)
    end

    {smaller, crash, stopped}
  end

  # Other bugs may be left to find. Any integer < :infinity.
  defp shrink_limit(opts) do
    if opts[:keep_going] && opts[:max_time],
      do: div(opts[:max_time] * 1_000, @shrink_share),
      else: :infinity
  end

  ## Files and output

  defp seeds(opts) do
    if dir = opts[:seeds_dir], do: dir |> Files.list() |> Enum.map(&File.read!/1), else: []
  end

  # The contents of corpus files not seen before.
  defp new_files(state) do
    dir = state.opts[:corpus_dir]
    paths = if dir, do: Enum.reject(Files.list(dir), &(&1 in state.files)), else: []
    # Another process may have deleted a file in the meantime.
    inputs = for path <- paths, {:ok, data} <- [File.read(path)], do: data
    {%{state | files: Enum.into(paths, state.files)}, inputs}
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

  defp log_skipped(state) do
    for {module, reason} <- state.coverage.skipped,
        do: log(state, "skipped #{inspect(module)}: #{inspect(reason, limit: 5)}")
  end

  defp status(state) do
    rate = div(state.execs * 1000, max(elapsed(state), 1))

    "##{state.execs} cov: #{state.edges}/#{state.coverage.size} " <>
      "corpus: #{Corpus.size(state.corpus)} exec/s: #{rate} findings: #{map_size(state.findings)}"
  end

  defp elapsed(state), do: System.monotonic_time(:millisecond) - state.started

  defp log(state, message), do: unless(state.opts[:quiet], do: IO.puts(message))
end
