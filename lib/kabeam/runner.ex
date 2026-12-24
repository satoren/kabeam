defmodule Kabeam.Runner do
  @moduledoc "Runs one input in its own process, with a time and a heap limit."

  @tag :__kabeam_result__

  @doc """
  Returns `:ok` or `{:crash, kind, reason, stacktrace}`.
  `kind` is `:error`, `:exit`, `:throw`, `:timeout` or `:killed`.
  """
  def run(target, data, opts) do
    allow = Keyword.get(target.__kabeam__(), :allow, [])
    timeout = Keyword.get(opts, :timeout, 1_000)
    words = (Keyword.get(opts, :memory, 256) * 1024 * 1024) |> div(:erlang.system_info(:wordsize))

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> exit({@tag, execute(target, data, allow)}) end,
        [:monitor, max_heap_size: %{size: words, kill: true, error_logger: false}]
      )

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> result(reason, allow)
    after
      timeout ->
        # Where it hangs. nil if it has just ended.
        info = Process.info(pid, :current_stacktrace)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, {@tag, result}} -> result
          {:DOWN, ^ref, :process, ^pid, _} -> {:crash, :timeout, timeout, stack(info)}
        end
    end
  end

  @doc "The result for something linked to the target that ended with `reason`."
  def exited(target, reason),
    do: result(reason, Keyword.get(target.__kabeam__(), :allow, []))

  defp stack({:current_stacktrace, stack}), do: stack
  defp stack(nil), do: []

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

  # The stack of a hang is a snapshot of a running loop, so lines and library frames vary.
  def signature({:crash, :timeout, _, stack}, modules) do
    own = Enum.find(stack, fn {module, _, _, _} -> module in modules end) || outermost(stack)
    {:timeout, own && own |> frame() |> Tuple.delete_at(3)}
  end

  def signature({:crash, kind, _reason, stack}, modules), do: {kind, location(stack, modules)}

  # The target's code leaves no frame when it ends in a tail call, so use what it called.
  defp outermost(stack) do
    case Enum.split_while(stack, fn {module, _, _, _} -> module != __MODULE__ end) do
      {[_ | _] = frames, [_ | _]} -> List.last(frames)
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

  @doc "Always valid UTF-8, although messages often quote the input."
  def format(crash), do: crash |> message() |> printable(<<>>)

  defp message({:crash, :timeout, ms, stack}) do
    frames = Enum.take_while(stack, fn {module, _, _, _} -> module != __MODULE__ end)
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
