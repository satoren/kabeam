defmodule Kabeam.Files do
  @moduledoc false
  # Saved inputs. Several OS processes may use the same directory.

  @doc "The files in `dir`, which does not need to exist."
  def list(dir), do: dir |> Path.join("*") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  @doc "Like `save/3`, but returns only the path."
  def write(dir, prefix, data), do: dir |> save(prefix, data) |> elem(0)

  @doc """
  Writes `data` to a file in `dir` that is named after its content.
  Returns the path and whether the file is new.
  """
  def save(dir, prefix, data)

  def save(nil, _prefix, _data), do: {nil, false}

  def save(dir, prefix, data) do
    hash = data |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 16)
    path = Path.join(dir, prefix <> hash)
    File.mkdir_p!(dir)

    new? = not File.exists?(path)

    if new? do
      # Rename, so that other processes never read half a file. `list/1` skips dotfiles.
      temporary = Path.join(dir, ".#{prefix}#{hash}-#{System.pid()}")
      File.write!(temporary, data)
      File.rename!(temporary, path)
    end

    {path, new?}
  end
end
