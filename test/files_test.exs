defmodule Kabeam.FilesTest do
  use ExUnit.Case, async: true

  alias Kabeam.Files

  @tag :tmp_dir
  test "lists the same files as a wildcard", %{tmp_dir: tmp} do
    for dir <- ["plain", "a[b]"] do
      dir = Path.join(tmp, dir)
      File.mkdir_p!(Path.join(dir, "sub"))

      for name <- ["b", "a", "Z", "é", "x[1]", ".hidden"],
          do: File.write!(Path.join(dir, name), "")
    end

    plain = Path.join(tmp, "plain")
    assert Enum.map(Files.list(plain), &Path.basename/1) == ["Z", "a", "b", "x[1]", "é"]

    for dir <-
          [plain, plain <> "/", plain <> "/.", plain <> "/./sub", plain <> "/a"] ++
            [Path.join(tmp, "a[b]"), Path.join(tmp, "none"), Path.relative_to_cwd(plain)] ++
            ["./" <> Path.relative_to_cwd(plain)] do
      expected = dir |> Path.join("*") |> Path.wildcard() |> Enum.filter(&File.regular?/1)
      assert Files.list(dir) == expected
    end
  end

  @tag :tmp_dir
  test "leaves out known files", %{tmp_dir: tmp} do
    for name <- ["a", "b"], do: File.write!(Path.join(tmp, name), "")
    assert Files.list(tmp, MapSet.new([Path.join(tmp, "a")])) == [Path.join(tmp, "b")]
  end
end
