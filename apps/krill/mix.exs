defmodule Krill.MixProject do
  use Mix.Project

  def project do
    [
      app: :krill,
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
      extra_applications: [:logger],
      mod: {Krill.Application, []}
    ]
  end

  defp deps do
    [
      {:pcw_core, in_umbrella: true}
    ]
  end
end
