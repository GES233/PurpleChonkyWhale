defmodule PurpleChonkyWhale.Core.MixProject do
  use Mix.Project

  def project do
    [
      app: :pcw_core,
      version: "0.1.0",
      elixir: "~> 1.20",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:dexterous, github: "GES233/Dexterous", sparse: "apps/dexterous", override: true},
      {:codepagex, "~> 0.1"},
      {:jason, "~> 1.4"}
    ]
  end
end
