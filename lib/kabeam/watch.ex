defmodule Kabeam.Watch do
  @moduledoc false
  # Notices crashes of processes that the target starts without a link, for the option
  # `:unlinked` of a target. Nothing else tells about them, and which input they come from.
  #
  # The process of every input is traced by this one, and so is all that it starts. This keeps
  # the input until all of them have ended: whether a crash is still on its way cannot be told
  # from outside.

  @tag :__kabeam_result__

  @doc "Starts it. The caller gets `{Kabeam.Stray, [pid], {:exit, reason}, data}` with the input and its process."
  def start do
    owner = self()
    :erlang.spawn_opt(fn -> loop(owner, %{}, %{}) end, [:link, priority: :high])
  end

  @doc "Called by the process of the input `data`."
  def trace(nil, _data), do: :ok

  def trace(watch, data) do
    send(watch, {:input, self(), data})
    :erlang.trace(self(), true, [:procs, :set_on_spawn, {:tracer, watch}])
    :ok
  end

  @doc "Returns when everything that has happened so far was handled."
  def sync(nil), do: :ok

  def sync(watch) do
    ref = :erlang.trace_delivered(:all)
    receive do: ({:trace_delivered, :all, ^ref} -> :ok)
    send(watch, {:sync, self(), ref})
    receive do: (^ref -> :ok)
  end

  def stop(nil), do: :ok

  def stop(watch) do
    Process.unlink(watch)
    Process.exit(watch, :kill)
  end

  # `procs` has the process of the input and all links of each one that it has started.
  # `inputs` has the input and the number of processes left, by the process of the input.
  defp loop(owner, procs, inputs) do
    receive do
      {:input, pid, data} ->
        loop(owner, procs, Map.put(inputs, pid, {data, 1}))

      # Both tell the same. The second one can come after the parent has ended, but not the first.
      {:trace, parent, :spawn, pid, _function} when not is_map_key(procs, pid) ->
        root = root(procs, parent)
        loop(owner, Map.put(procs, pid, {root, []}), count(inputs, root, 1))

      {:trace, pid, :spawned, parent, _function} when not is_map_key(procs, pid) ->
        root = root(procs, parent)
        loop(owner, Map.put(procs, pid, {root, []}), count(inputs, root, 1))

      {:trace, pid, event, other} when event in [:link, :getting_linked] ->
        loop(owner, links(procs, pid, &[other | List.delete(&1, other)]), inputs)

      {:trace, pid, event, other} when event in [:unlink, :getting_unlinked] ->
        loop(owner, links(procs, pid, &List.delete(&1, other)), inputs)

      {:trace, pid, :exit, reason} ->
        root = root(procs, pid)
        {entry, procs} = Map.pop(procs, pid)

        with {^root, links} <- entry,
             true <- crash?(reason) and not Enum.any?(links, &is_pid/1) do
          data = with %{^root => {data, _}} <- inputs, do: data, else: (_ -> nil)
          send(owner, {Kabeam.Stray, [root], {:exit, reason}, data})
        end

        loop(owner, procs, count(inputs, root, -1))

      {:sync, from, ref} ->
        send(from, ref)
        loop(owner, procs, inputs)

      _ ->
        loop(owner, procs, inputs)
    end
  end

  # The process of an input has no entry.
  defp root(procs, pid), do: with(%{^pid => {root, _}} <- procs, do: root, else: (_ -> pid))

  defp count(inputs, root, change) do
    case inputs do
      %{^root => {_, left}} when left + change == 0 -> Map.delete(inputs, root)
      %{^root => {data, left}} -> %{inputs | root => {data, left + change}}
      _ -> inputs
    end
  end

  defp links(procs, pid, fun) do
    case procs do
      %{^pid => {root, links}} -> %{procs | pid => {root, fun.(links)}}
      _ -> procs
    end
  end

  # Someone else has ended it, or it wanted to end.
  defp crash?(reason) when reason in [:normal, :shutdown, :killed], do: false
  defp crash?({:shutdown, _}), do: false
  # What was linked to the input ends with it.
  defp crash?({@tag, _}), do: false
  defp crash?(_reason), do: true
end
