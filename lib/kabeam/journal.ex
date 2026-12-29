defmodule Kabeam.Journal do
  @moduledoc false
  # Keeps the current input in a file, for the case that it takes down the whole VM, such as
  # by a crash in a NIF. Another OS process then reads it. What is written survives the VM,
  # although not the machine, so nothing has to wait for the disk.

  @doc "Opens the file for `write/2`, which must be called by the same process."
  def open(nil), do: nil

  def open(path) do
    {:ok, file} = :file.open(path, [:raw, :binary, :write])
    {file, path}
  end

  @doc "Call this before `data` is run."
  def write(nil, _data), do: :ok

  # With the size, as a longer input before it is not removed.
  def write({file, _path}, data),
    do: :ok = :file.pwrite(file, 0, [<<byte_size(data)::32>>, data])

  @doc "Removes the file, which means that nothing has died."
  def close(nil), do: :ok

  def close({file, path}) do
    :file.close(file)
    File.rm(path)
    :ok
  end

  @doc "The input that was running when the VM died, or nil."
  def read(path) do
    case File.read(path) do
      {:ok, <<size::32, data::binary-size(size), _::binary>>} -> data
      _ -> nil
    end
  end
end
