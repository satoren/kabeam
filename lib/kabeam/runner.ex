defmodule Kabeam.Runner do
  @moduledoc "Runs one input in its own process, with a time and a heap limit."

  alias Kabeam.{Coverage, Watch}

  @tag :__kabeam_result__

  # A hang is looked at this many times, this many milliseconds apart.
  @samples 50
  @sample_interval 1

  # On a busy machine the target may only be starting when the time is up, or get no
  # CPU while it is looked at. How often to wait for it, and the samples to discard.
  @patience 200
  @warm_up 10

  # The VM records 8 frames by default and at most 64.
  @frames 64
  # Most runs then end before the first garbage collection, in words. More is not any faster.
  @min_heap 10_000
  @shown_frames 8

  @doc """
  Returns `:ok` or `{:crash, kind, reason, stacktrace}`.
  `kind` is `:error`, `:exit`, `:throw`, `:timeout` or `:killed`.

  With the option `:coverage`, a `Kabeam.Coverage`, hangs are told apart more reliably.
  Its counters are then cleared by a hang.

  With the option `:allow`, the result of `allowed/1`, the options of the target are
  not evaluated again. They are arbitrary code, so that may be slow.
  """
  def run(target, data, opts), do: target |> run_in_process(data, opts) |> elem(0)

  @doc "Like `run/3`, but returns `{result, pid}` with the process that the input ran in."
  def run_in_process(target, data, opts) do
    allow = Keyword.get_lazy(opts, :allow, fn -> allowed(target) end)
    timeout = Keyword.get(opts, :timeout, 1_000)
    watch = opts[:watch]

    {pid, ref} =
      start(
        fn ->
          Watch.trace(watch, data)
          execute(target, data, allow)
        end,
        opts
      )

    {await_result(pid, ref, timeout, allow, opts), pid}
  end

  defp await_result(pid, ref, timeout, allow, opts) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> result(reason, allow)
    after
      timeout ->
        # Where it hangs. Empty if it has just ended.
        {stacks, active} = observe(pid, opts[:coverage])
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, {@tag, result}} when stacks == [] ->
            result

          {:DOWN, ^ref, :process, ^pid, _} ->
            {:crash, :timeout, {timeout, stacks, active}, List.last(stacks, [])}
        end
    end
  end

  @doc "The exception modules that the target expects."
  def allowed(target), do: allowed_by(target.__kabeam__())

  @doc "The same, given the options of the target."
  def allowed_by(options), do: Keyword.get(options, :allow, [])

  @doc false
  # What the target's `describe/1` says about `data`: `{:ok, text}`, or `{:failed, text}` with
  # the reason. Use `Kabeam.Setup.describe/3`, which starts what it may need.
  def describe(target, data, opts) do
    {pid, ref} = start(fn -> describe(target, data) end, opts)

    receive do
      {:DOWN, ^ref, :process, ^pid, {@tag, result}} ->
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:failed, "(describe/1 failed: #{inspect(reason)})"}
    after
      Keyword.get(opts, :timeout, 1_000) ->
        Process.exit(pid, :kill)
        receive do: ({:DOWN, ^ref, :process, ^pid, _} -> {:failed, "(describe/1 timed out)"})
    end
  end

  # It must not end the fuzzer, whatever the input is.
  defp describe(target, data) do
    case target.describe(data) do
      text when is_binary(text) ->
        {:ok, printable(text, <<>>)}

      term ->
        {:ok, inspect(term, pretty: true, limit: :infinity, printable_limit: :infinity)}
    end
  catch
    kind, reason ->
      text = "(describe/1 failed: #{Exception.format_banner(kind, reason, __STACKTRACE__)})"
      {:failed, printable(text, <<>>)}
  end

  defp start(fun, opts) do
    :erlang.spawn_opt(fn -> exit({@tag, fun.()}) end, [
      :monitor,
      min_heap_size: @min_heap,
      max_heap_size: heap_limit(opts)
    ])
  end

  @doc "The option `:memory`, in MB, as a `max_heap_size` for a process."
  def heap_limit(opts) do
    words = (Keyword.get(opts, :memory, 256) * 1024 * 1024) |> div(:erlang.system_info(:wordsize))
    # OTP versions before 27 ignore `include_shared_binaries`.
    %{size: words, kill: true, error_logger: false, include_shared_binaries: true}
  end

  @doc "The result for something linked to the target that ended with `reason`."
  def exited(reason, allow), do: result(reason, allow)

  # Returns stacks of the running target, and the instrumented functions that were
  # called in the meantime.
  defp observe(pid, coverage) do
    depth = :erlang.system_flag(:backtrace_depth, @frames)

    try do
      await_activity(pid, coverage, @patience)
      # What ran before this belongs to the way into the loop.
      early = sample(pid, @warm_up)
      if coverage && early != [], do: Coverage.clear_all(coverage)
      stacks = sample(pid, @samples)
      await_activity(pid, coverage, @patience)

      {if(stacks == [], do: early, else: stacks), active(coverage)}
    after
      :erlang.system_flag(:backtrace_depth, depth)
    end
  end

  defp active(nil), do: []
  defp active(coverage), do: Coverage.active(coverage)

  defp await_activity(pid, coverage, count) do
    # A target that waits for something will not call anything.
    if coverage && count > 0 && Process.info(pid, :status) not in [nil, {:status, :waiting}] &&
         active(coverage) == [] do
      Process.sleep(@sample_interval)
      await_activity(pid, coverage, count - 1)
    end
  end

  defp sample(_pid, 0), do: []

  defp sample(pid, count) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        Process.sleep(@sample_interval)
        [stack | sample(pid, count - 1)]

      nil ->
        []
    end
  end

  defp result({@tag, result}, _allow), do: result
  defp result(:killed, _allow), do: {:crash, :killed, :memory_limit_or_kill, []}
  defp result(reason, allow), do: classify(:exit, reason, [], allow)

  defp execute(target, data, allow) do
    target.fuzz(data)
    :ok
  catch
    kind, reason -> classify(kind, reason, __STACKTRACE__, allow)
  end

  defp classify(:error, reason, stack, allow) do
    exception = Exception.normalize(:error, reason, stack)
    if exception.__struct__ in allow, do: :ok, else: {:crash, :error, exception, stack}
  end

  # A crash in a linked process or an awaited task arrives as an exit.
  # Report the original error, so `:allow` and the signature work as usual.
  defp classify(:exit, reason, stack, allow) do
    case origin(reason) do
      {:nocatch, value, origin_stack} -> {:crash, :throw, value, origin_stack}
      {:error, error, origin_stack} -> classify(:error, error, origin_stack, allow)
      nil -> {:crash, :exit, reason, stack}
    end
  end

  defp classify(:throw, value, stack, _allow), do: {:crash, :throw, value, stack}

  # `{reason, {module, function, args}}` is how Task.await and GenServer.call wrap an exit.
  defp origin({reason, {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: origin(reason)

  defp origin({{:nocatch, value}, [{_, _, _, _} | _] = stack}), do: {:nocatch, value, stack}
  defp origin({error, [{_, _, _, _} | _] = stack}), do: {:error, error, stack}
  defp origin(_reason), do: nil

  @doc """
  Two crashes with the same signature are treated as the same bug.

  The location is the stack down to the first frame in `modules` (the
  instrumented ones), so a library function failing at two call sites is two bugs.
  """
  def signature({:crash, :error, exception, stack}, modules),
    do: {:error, exception.__struct__, location(stack, modules)}

  # The stack of a hang is a snapshot of running code, so lines and library frames vary.
  def signature({:crash, :timeout, {_, stacks, active}, stack}, modules) do
    own =
      for stack <- stacks do
        for {module, _, _, _} = frame <- Enum.reverse(stack),
            module in modules,
            do: function(frame)
      end

    # Without any of these functions, it was in code that is not instrumented.
    {:timeout, own |> Enum.reject(&(&1 == [])) |> hanging(active) || [outermost(stack)]}
  end

  # Memory can run out in any function of a loop, and at any line. The stack is only known for
  # a process that the target has started.
  def signature({:crash, :killed, _reason, stack}, modules) do
    own = for {module, _, _, _} = frame <- stack, module in modules, do: function(frame)
    {:killed, Enum.uniq(own)}
  end

  def signature({:crash, kind, _reason, stack}, modules), do: {kind, location(stack, modules)}

  @doc "Whether two signatures stand for the same bug."
  def same?(a, a), do: true

  def same?({kind, a}, {kind, b}) when kind in [:timeout, :killed],
    do: Enum.any?(a, &(&1 in b))

  def same?(_, _), do: false

  # The functions to blame, given several stacks of the same hang, outermost function
  # first, and the functions that were called while it was going on.
  #
  # A loop or recursion calls itself again, and what called the loop does not. So it is the
  # outermost of the shared functions that was called. If none was, the innermost one waits
  # or is in a library. In a recursion the level is arbitrary, so take all of its functions.
  # Another stack may miss some of them, hence `same?/2`.
  defp hanging(stacks, active) do
    shared = Enum.reduce(stacks, List.first(stacks) || [], &common_prefix/2)
    longest = Enum.max_by(stacks, &length/1, fn -> [] end)
    called = Enum.find_index(shared, &(&1 in active))
    index = called || length(shared) - 1

    # Functions that tail call each other replace each other's frames, below the shared ones.
    varying =
      stacks |> Enum.flat_map(&(&1 |> Enum.drop(length(shared)) |> Enum.take(1))) |> Enum.uniq()

    case recursion(longest, index) do
      [_ | _] = functions -> functions
      [] when called != nil -> [Enum.at(shared, called)]
      [] when shared == [] -> presence(varying)
      [] -> presence(Enum.filter(varying, &(&1 in active))) || [List.last(shared)]
    end
  end

  defp presence([]), do: nil
  defp presence(list), do: list

  defp common_prefix([frame | a], [frame | b]), do: [frame | common_prefix(a, b)]
  defp common_prefix(_, _), do: []

  # The functions that are called both at or before `index` and at or after it. If nothing
  # is shared, a deep stack was cut off at different places: then all that repeat.
  defp recursion(stack, index) do
    stack
    |> Enum.with_index()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_, [first | rest]} ->
      rest != [] and (index < 0 or index in first..List.last(rest))
    end)
    |> Enum.map(&elem(&1, 0))
  end

  # The target's code leaves no frame when it ends in a tail call, so use what it called.
  defp outermost(stack) do
    case Enum.split_while(stack, fn {module, _, _, _} -> module != __MODULE__ end) do
      {[_ | _] = frames, [_ | _]} -> frames |> List.last() |> function()
      _ -> nil
    end
  end

  defp location(stack, modules) do
    {library, rest} = Enum.split_while(stack, fn {module, _, _, _} -> module not in modules end)

    frames =
      case rest do
        [own | _] -> library ++ [own]
        [] -> library |> Enum.take_while(fn {module, _, _, _} -> module != __MODULE__ end)
      end

    # Drop repeated frames, so the depth of a recursion does not matter.
    frames = frames |> Enum.map(&frame/1) |> Enum.dedup()
    if rest == [], do: Enum.take(frames, 3), else: frames
  end

  defp frame({module, function, args, info}) do
    arity = if is_list(args), do: length(args), else: args
    {module, function, arity, info[:line]}
  end

  # Counts anonymous functions and comprehensions, such as `-parse/1-fun-0-`, as the
  # function that they are written in, as `Kabeam.Coverage` does.
  defp function(frame) do
    {module, name, arity, _} = frame(frame)

    case Regex.run(~r"\A-(?:fun\.)?(.+?)/(\d+)-", Atom.to_string(name)) do
      [_, name, arity] -> {module, String.to_atom(name), String.to_integer(arity)}
      nil -> {module, name, arity}
    end
  end

  @doc "Always valid UTF-8, although messages often quote the input."
  def format(crash), do: crash |> message() |> printable(<<>>)

  defp message({:crash, :timeout, {ms, _, _}, stack}) do
    frames =
      stack
      |> Enum.take_while(fn {module, _, _, _} -> module != __MODULE__ end)
      |> Enum.take(@shown_frames)

    text = "** timeout: no result within #{ms} ms"
    if frames == [], do: text, else: text <> "\n" <> Exception.format_stacktrace(frames)
  end

  defp message({:crash, :killed, :child, stack}) do
    "** killed: heap limit exceeded in a process that the target started\n" <>
      Exception.format_stacktrace(stack)
  end

  defp message({:crash, :killed, _, _}),
    do: "** killed: heap limit exceeded (or killed by the target)"

  defp message({:crash, kind, reason, stack}), do: Exception.format(kind, reason, stack)

  defp printable(<<char::utf8, rest::binary>>, acc),
    do: printable(rest, <<acc::binary, char::utf8>>)

  defp printable(<<byte, rest::binary>>, acc),
    do: printable(rest, <<acc::binary, "\\x", Base.encode16(<<byte>>)::binary>>)

  defp printable(<<>>, acc), do: acc
end
