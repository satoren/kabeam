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
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, {@tag, result}} -> result
          {:DOWN, ^ref, :process, ^pid, _} -> {:crash, :timeout, timeout, []}
        end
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

  def signature({:crash, kind, _reason, stack}, modules), do: {kind, location(stack, modules)}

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

  def format({:crash, :timeout, ms, _}), do: "** timeout: no result within #{ms} ms"

  def format({:crash, :killed, _, _}),
    do: "** killed: heap limit exceeded (or killed by the target)"

  def format({:crash, kind, reason, stack}), do: Exception.format(kind, reason, stack)
end
