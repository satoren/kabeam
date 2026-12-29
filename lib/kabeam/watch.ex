defmodule Kabeam.Watch do
  @moduledoc false
  # Notices crashes of processes that the target starts without a link, for the option
  # `:unlinked` of a target. Nothing else tells about them, and which input they come from.
  #
  # The process of every input is traced by this one, and so is all that it starts.

  @tag :__kabeam_result__

  @doc "Starts it. The caller gets `{Kabeam.Stray, [pid], {:exit, reason}}` with the input's process."
  def start do
    owner = self()
    :erlang.spawn_opt(fn -> loop(owner, %{}) end, [:link, priority: :high])
  end

  @doc "Called by the process of an input."
  def trace(nil), do: :ok

  def trace(watch) do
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
  defp loop(owner, procs) do
    receive do
      {:trace, pid, :spawned, parent, _function} ->
        root = with %{^parent => {root, _}} <- procs, do: root, else: (_ -> parent)
        loop(owner, Map.put(procs, pid, {root, []}))

      {:trace, pid, event, other} when event in [:link, :getting_linked] ->
        loop(owner, links(procs, pid, &[other | List.delete(&1, other)]))

      {:trace, pid, event, other} when event in [:unlink, :getting_unlinked] ->
        loop(owner, links(procs, pid, &List.delete(&1, other)))

      {:trace, pid, :exit, reason} ->
        {entry, procs} = Map.pop(procs, pid)

        with {root, links} <- entry,
             true <- crash?(reason) and not Enum.any?(links, &is_pid/1),
             do: send(owner, {Kabeam.Stray, [root], {:exit, reason}})

        loop(owner, procs)

      {:sync, from, ref} ->
        send(from, ref)
        loop(owner, procs)

      _ ->
        loop(owner, procs)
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
