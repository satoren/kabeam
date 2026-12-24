defmodule Kabeam.DataTest do
  use ExUnit.Case, async: true

  alias Kabeam.Data

  test "integer stays in range and uses only the bytes it needs" do
    for a <- 0..255 do
      assert {n, "z"} = Data.integer(<<a, ?z>>, -3..10)
      assert n in -3..10
    end

    assert {256, "z"} = Data.integer(<<1, 0, ?z>>, 0..65_535)
    assert {7, "z"} = Data.integer("z", 7..7)
    assert for(a <- 0..255, do: elem(Data.integer(<<a>>, 0..255), 0)) == Enum.to_list(0..255)
  end

  test "running out of bytes gives the smallest value" do
    assert {5, ""} = Data.integer("", 5..1000)
    assert {false, ""} = Data.boolean("")
    assert {:a, ""} = Data.member("", [:a, :b])
    assert {"", ""} = Data.binary("", 10)
    assert {"", ""} = Data.string("", 10)
    assert {[], ""} = Data.list("", 10, &Data.boolean/1)
  end

  test "binary, string and list" do
    assert {"abc", "d"} = Data.binary(<<3, "abcd">>, 10)
    assert {"abc", ""} = Data.binary(<<9, "abc">>, 10)
    assert {"aé", ""} = Data.string(<<4, ?a, 0xFF, "é">>, 10)
    assert {[true, false], <<1>>} = Data.list(<<2, 1, 0, 1>>, 10, &Data.boolean/1)
  end

  test "string is always valid UTF-8" do
    for _ <- 1..500 do
      {string, _} = Data.string(:crypto.strong_rand_bytes(40), 40)
      assert String.valid?(string)
    end
  end
end
