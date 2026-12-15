defmodule Cirrus.MixProject do
  use Mix.Project

  def project do
    [
      app: :cirrus,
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
      {:purple_chonky_whale, in_umbrella: true},
      {:llm_db, ">= 2026.11.6"},
      {:req_llm, "~> 1.6"}
    ]
  end
end
