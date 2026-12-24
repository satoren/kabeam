defmodule Kabeam.MixProject do
  use Mix.Project

  @source_url "https://github.com/satoren/kabeam"

  def project do
    [
      app: :kabeam,
      version: "0.1.0",
      elixir: "~> 1.14",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [],
      description: "Coverage-guided fuzzer for Elixir and Erlang, in the style of cargo fuzz.",
      package: package(),
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:compiler]]
  end

  defp package do
    [licenses: ["Apache-2.0"], links: %{"GitHub" => @source_url}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
