defmodule PurpleChonkyWhaleUmbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      default_release: :noctilucent,
      releases: [
        noctilucent: [
          applications: [noctilucent: :permanent]
        ],
        krill: [
          applications: [krill: :permanent]
        ]
      ],
      deps: []
    ]
  end
end
