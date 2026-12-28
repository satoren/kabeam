defmodule Kabeam.Known do
  @moduledoc false
  # The signatures of the findings so far. With a directory, OS processes that use the
  # same one share them, so that only the first to see a bug minimizes and reports it.
  #
  # The files are called 1, 2, 3... and are never changed. To add the next one, a process
  # must have read all others, so two of them cannot add the same bug at the same time.
  # There is no lock that a dying process could leave behind.

  alias Kabeam.Runner

  defstruct [:dir, signatures: [], read: 0]

  def new(dir), do: %__MODULE__{dir: dir}

  def member?(known, signature), do: Enum.any?(known.signatures, &Runner.same?(&1, signature))

  @doc "Adds `signature`. Returns whether it is new, here and in the other processes."
  def add(known, signature) do
    # Known ones can come up in nearly every run, so do not touch the disk for them.
    known = if member?(known, signature), do: known, else: read(known)

    cond do
      member?(known, signature) -> {false, known}
      known.dir == nil -> {true, remember(known, signature)}
      true -> publish(known, signature)
    end
  end

  defp publish(known, signature) do
    temporary = Path.join(known.dir, "new-#{System.pid()}")
    File.write!(temporary, :erlang.term_to_binary(signature))
    # Unlike a rename, this fails if the file exists, and its content is there at once.
    result = File.ln(temporary, path(known))
    File.rm(temporary)

    case result do
      :ok -> {true, %{remember(known, signature) | read: known.read + 1}}
      {:error, :eexist} -> add(known, signature)
      # No hard links here. Reporting a bug twice is better than not at all.
      {:error, _} -> {true, remember(known, signature)}
    end
  end

  defp read(%{dir: nil} = known), do: known

  defp read(known) do
    case File.read(path(known)) do
      {:ok, binary} ->
        known = remember(known, :erlang.binary_to_term(binary))
        read(%{known | read: known.read + 1})

      {:error, _} ->
        known
    end
  end

  defp path(known), do: Path.join(known.dir, "#{known.read + 1}")

  defp remember(known, signature), do: %{known | signatures: [signature | known.signatures]}
end
