defmodule Kabeam.MutatorTest do
  use ExUnit.Case, async: true

  alias Kabeam.Mutator

  defp variants(data, count) do
    :rand.seed(:exsss, 1)
    for _ <- 1..count, do: Mutator.mutate(data, data, {}, 4096)
  end

  test "respects the limit, for any input" do
    :rand.seed(:exsss, 1)

    for data <- ["", "a", "12", <<255>>, :binary.copy("9", 30)], _ <- 1..2_000 do
      result = Mutator.mutate(data, "", {"token"}, 50)
      assert is_binary(result) and byte_size(result) <= 50
    end
  end

  test "changes numbers in place" do
    decimal = variants("n=999;", 200_000)
    assert "n=1000;" in decimal
    assert "n=-999;" in decimal

    binary = variants(<<0, 255>>, 200_000)
    assert <<1, 0>> in binary
  end

  test "repeats a part, and leaves out a large one" do
    assert Enum.any?(variants("ab[", 2_000), &(&1 =~ String.duplicate("[", 64)))
    long = Enum.map_join(1..100, &"#{&1},")
    assert Enum.any?(variants(long, 2_000), &(byte_size(&1) < 100))
  end
end
