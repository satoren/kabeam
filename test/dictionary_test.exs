defmodule Kabeam.DictionaryTest do
  use ExUnit.Case, async: true

  import Kabeam.Dictionary

  test "reads plain and named entries, and skips comments" do
    text = ~S"""
    # comment "x"

    "SELECT"
      name = "a=\"b\" #\\"
    png="\x89PNG\r\n\t"
    "\\x41"
    """

    assert parse(text) == ["SELECT", "a=\"b\" #\\", <<0x89, "PNG\r\n\t">>, "\\x41"]
  end

  test "accepts CRLF and bytes that are not UTF-8" do
    assert parse(<<"\"a\"\r\n\"", 0xFF, "\"\r\n">>) == ["a", <<0xFF>>]
  end

  test "reports the line of a bad entry" do
    for bad <- [~S(abc), ~S(""), ~S("a), ~S("a\q"), ~S("\xZZ"), ~S("a"b")] do
      assert_raise ArgumentError, ~r/line 2/, fn -> parse("\"ok\"\n" <> bad) end
    end
  end
end
