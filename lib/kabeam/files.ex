defmodule Kabeam.Files do
  @moduledoc false
  # Saved inputs. Several OS processes may use the same directory.

  @special ["*", "?", "[", "]", "{", "}", "\\", "//", "./"]

  @doc "The files in `dir`, which does not need to exist."
  def list(dir), do: list(dir, MapSet.new())

  @doc "The same without those in the set `known`, which takes far less time for each of them."
  def list(dir, known) do
    # `Path.wildcard/1` takes several times as long. But only that one knows what special
    # characters in `dir` mean, and how it writes a path like `./dir/`.
    if dir == "" or String.ends_with?(dir, ["/", "."]) or String.contains?(dir, @special) do
      dir |> Path.join("*") |> Path.wildcard() |> Enum.filter(&new_file?(&1, known))
    else
      names = with {:ok, names} <- File.ls(dir), do: names, else: (_ -> [])

      # The same as `Path.join/2` here, which would take most of the time.
      paths =
        for <<first, _::binary>> = name <- names,
            first != ?.,
            path = dir <> "/" <> name,
            new_file?(path, known),
            do: path

      Enum.sort(paths)
    end
  end

  # Known ones are most of them, and need not be looked at.
  defp new_file?(path, known), do: path not in known and File.regular?(path)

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
