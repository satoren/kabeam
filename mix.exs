defmodule Kabeam.MixProject do
  use Mix.Project

  @version "0.5.0"
  @source_url "https://github.com/satoren/kabeam"

  def project do
    [
      app: :kabeam,
      version: @version,
      elixir: "~> 1.14",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [{:ex_doc, "~> 0.34", only: :dev, runtime: false}],
      description: "Coverage-guided fuzzer for Elixir and Erlang, in the style of cargo fuzz.",
      package: package(),
      source_url: @source_url,
      docs: docs()
    ]
  end

  def application do
    [extra_applications: [:compiler]]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"}
    ]
  end

  defp docs do
    [main: "readme", extras: ["README.md", "CHANGELOG.md", "LICENSE"], source_ref: "v#{@version}"]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
