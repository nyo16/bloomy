defmodule Bloomy.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/nyo16/bloomy"

  def project do
    [
      app: :bloomy,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      docs: docs(),
      name: "Bloomy",
      source_url: @source_url,
      test_coverage: [summary: [threshold: 88]],
      dialyzer: [
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:mix, :ex_unit]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:nx, "~> 1.1"},
      {:exla, "~> 1.1", optional: true},
      {:benchee, "~> 1.5", only: :dev, runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    """
    High-performance Bloom Filter library for Elixir with Nx tensor operations.
    Supports Standard, Counting, Scalable, and Learned filters with EXLA/GPU acceleration.
    """
  end

  defp package do
    [
      name: "bloomy",
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md),
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/master/CHANGELOG.md"
      },
      maintainers: ["nyo16"]
    ]
  end

  defp docs do
    [
      main: "Bloomy",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end
end
