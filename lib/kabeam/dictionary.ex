defmodule Kabeam.Dictionary do
  @moduledoc ~S"""
  Reads dictionary files in the AFL / libFuzzer format.

      # comment
      "SELECT"
      magic="\x89PNG\r\n"

  Escapes: `\\`, `\"`, `\n`, `\r`, `\t` and `\xNN`.
  """

  @doc "Returns the tokens. Raises `ArgumentError` with the line number on bad syntax."
  def parse(text) do
    text
    |> String.split(["\r\n", "\n"])
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, number} ->
      case line |> trim() |> parse_line() do
        {:ok, token} ->
          [token]

        :skip ->
          []

        :error ->
          raise ArgumentError, "invalid dictionary entry on line #{number}: #{inspect(line)}"
      end
    end)
  end

  # Byte-wise, because entries may contain bytes that are not valid UTF-8.
  defp trim(line), do: Regex.replace(~r/\A[ \t]+|[ \t]+\z/, line, "")

  defp parse_line(""), do: :skip
  defp parse_line("#" <> _), do: :skip

  defp parse_line(line) do
    case Regex.run(~r/\A(?:[^"=\s]+[ \t]*=[ \t]*)?"(.+)"\z/s, line) do
      [_, body] -> unescape(body, <<>>)
      nil -> :error
    end
  end

  defp unescape(<<>>, acc), do: {:ok, acc}
  defp unescape("\\\\" <> rest, acc), do: unescape(rest, acc <> "\\")
  defp unescape("\\\"" <> rest, acc), do: unescape(rest, acc <> "\"")
  defp unescape("\\n" <> rest, acc), do: unescape(rest, acc <> "\n")
  defp unescape("\\r" <> rest, acc), do: unescape(rest, acc <> "\r")
  defp unescape("\\t" <> rest, acc), do: unescape(rest, acc <> "\t")

  defp unescape(<<"\\x", hex::binary-size(2), rest::binary>>, acc) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, byte} -> unescape(rest, acc <> byte)
      :error -> :error
    end
  end

  defp unescape(<<char, _::binary>>, _acc) when char in [?\\, ?"], do: :error
  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, <<acc::binary, char>>)
end
