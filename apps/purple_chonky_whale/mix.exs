defmodule PurpleChonkyWhale.MixProject do
  use Mix.Project

  def project do
    [
      app: :purple_chonky_whale,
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

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {PurpleChonkyWhale.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:pcw_core, in_umbrella: true},

      # Framework
      {:dexterous, github: "GES233/Dexterous", sparse: "apps/dexterous", override: true},
      {:dexterous_loader, github: "GES233/Dexterous", sparse: "apps/dexterous_loader"},
      {:dexterous_hmr, github: "GES233/Dexterous", sparse: "apps/dexterous_hmr"},

      # LLM Support
      {:req_llm, "~> 1.6"},
      {:llm_db, ">= 2026.9.5"},

      # MCP (Model Context Protocol) client
      {:anubis_mcp, "~> 2.2"},
      # HTTP pool for MCP's streamable HTTP transport
      {:finch, "~> 0.24"},

      # Serialization
      {:jason, "~> 1.4"},

      # Legacy codepage transcoding (GBK, Shift-JIS, …) for shell output
      {:codepagex, "~> 0.1"}
    ]
  end
end
