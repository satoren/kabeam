defmodule Kabeam.Runner do
  @moduledoc "Runs one input in its own process, with a time and a heap limit."

  @tag :__kabeam_result__

  # A hang is looked at this many times, this many milliseconds apart. Few samples
  # may all be in the same function that a loop calls.
  @samples 60
  @sample_interval 1

  # On a busy machine the target may only be starting when the time is up, so the
  # first samples do not count.
  @warm_up 10

  # The VM records 8 frames by default and at most 64.
  @frames 64
  @shown_frames 8

  @doc """
  Returns `:ok` or `{:crash, kind, reason, stacktrace}`.
  `kind` is `:error`, `:exit`, `:throw`, `:timeout` or `:killed`.
  """
  def run(target, data, opts) do
    allow = Keyword.get(target.__kabeam__(), :allow, [])
    timeout = Keyword.get(opts, :timeout, 1_000)
    {pid, ref} = start(fn -> execute(target, data, allow) end, opts)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> result(reason, allow)
    after
      timeout ->
        # Where it hangs. Empty if it has just ended.
        stacks = sample(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, {@tag, result}} when stacks == [] ->
            result

          {:DOWN, ^ref, :process, ^pid, _} ->
            {:crash, :timeout, {timeout, stacks}, List.last(stacks, [])}
        end
    end
  end

  @doc "What the target's `describe/1` says about `data`, as text, or nil if it has none."
  def describe(target, data, opts) do
    if function_exported?(target, :describe, 1) do
      {pid, ref} = start(fn -> describe(target, data) end, opts)

      receive do
        {:DOWN, ^ref, :process, ^pid, {@tag, text}} -> text
        {:DOWN, ^ref, :process, ^pid, reason} -> "(describe/1 failed: #{inspect(reason)})"
      after
        Keyword.get(opts, :timeout, 1_000) ->
          Process.exit(pid, :kill)
          receive do: ({:DOWN, ^ref, :process, ^pid, _} -> "(describe/1 timed out)")
      end
    end
  end

  # It must not end the fuzzer, whatever the input is.
  defp describe(target, data) do
    case target.describe(data) do
      text when is_binary(text) -> printable(text, <<>>)
      term -> inspect(term, pretty: true, limit: :infinity, printable_limit: :infinity)
    end
  catch
    kind, reason ->
      printable(
        "(describe/1 failed: #{Exception.format_banner(kind, reason, __STACKTRACE__)})",
        <<>>
      )
  end

  defp start(fun, opts) do
    words = (Keyword.get(opts, :memory, 256) * 1024 * 1024) |> div(:erlang.system_info(:wordsize))

    :erlang.spawn_opt(
      fn -> exit({@tag, fun.()}) end,
      [:monitor, max_heap_size: %{size: words, kill: true, error_logger: false}]
    )
  end

  @doc "The result for something linked to the target that ended with `reason`."
  def exited(target, reason),
    do: result(reason, Keyword.get(target.__kabeam__(), :allow, []))

  defp sample(pid) do
    depth = :erlang.system_flag(:backtrace_depth, @frames)

    try do
      sample(pid, @samples)
    after
      :erlang.system_flag(:backtrace_depth, depth)
    end
  end

  defp sample(_pid, 0), do: []

  defp sample(pid, count) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        if count > 1, do: Process.sleep(@sample_interval)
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
  def signature({:crash, :timeout, {_, stacks}, stack}, modules) do
    own =
      for stack <- settled(stacks) do
        for {module, _, _, _} = frame <- Enum.reverse(stack),
            module in modules,
            do: function(frame)
      end

    # Without any of these functions, it was in code that is not instrumented.
    {:timeout, own |> Enum.reject(&(&1 == [])) |> hanging() || [outermost(stack)]}
  end

  def signature({:crash, kind, _reason, stack}, modules), do: {kind, location(stack, modules)}

  defp settled(stacks) do
    case Enum.drop(stacks, @warm_up) do
      [] -> stacks
      rest -> rest
    end
  end

  @doc "Whether two signatures stand for the same bug."
  def same?({:timeout, a}, {:timeout, b}), do: Enum.any?(a, &(&1 in b))
  def same?(a, b), do: a == b

  # The functions to blame, given several stacks of the same hang, outermost function first.
  #
  # The loop is in the last function that all of them share: what it calls comes and
  # goes. In a recursion that is an arbitrary level of it, so take all of its functions.
  # Another stack may miss some of them, hence `same?/2`.
  defp hanging(stacks) do
    shared = Enum.reduce(stacks, List.first(stacks, []), &common_prefix/2)
    longest = Enum.max_by(stacks, &length/1, fn -> [] end)

    case {recursion(longest, length(shared) - 1), shared} do
      {[_ | _] = functions, _} -> functions
      {[], [_ | _]} -> [List.last(shared)]
      # Functions that tail call each other replace each other's frames.
      {[], []} -> stacks |> Enum.flat_map(&Enum.take(&1, 1)) |> Enum.uniq() |> presence()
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

  defp function(frame), do: frame |> frame() |> Tuple.delete_at(3)

  @doc "Always valid UTF-8, although messages often quote the input."
  def format(crash), do: crash |> message() |> printable(<<>>)

  defp message({:crash, :timeout, {ms, _}, stack}) do
    frames =
      stack
      |> Enum.take_while(fn {module, _, _, _} -> module != __MODULE__ end)
      |> Enum.take(@shown_frames)

    text = "** timeout: no result within #{ms} ms"
    if frames == [], do: text, else: text <> "\n" <> Exception.format_stacktrace(frames)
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
