defmodule Cirrus.LLM do
  @moduledoc """
  The `:llm` seam entry point resolving `Cirrus` aliases and endpoint
  profiles before delegating to `PurpleChonkyWhale.LLM`.

  Accepts everything `PurpleChonkyWhale.LLM` accepts, plus `:fast`,
  `{:cirrus, :fast}` or `"cirrus:fast"` in `:model`. Alias-level transport
  options (e.g. `:base_url`, `:auth_mode`) are merged underneath the entry's
  explicit options, then normalized by the kernel component. `Cirrus.resolve_config/1`
  also fills `:context_window` from LLMDB when the entry does not set it, so
  the kernel has the model's window for its preflight token budget.

      %DexterousLoader.Entry{
        id: :llm,
        component: Cirrus.LLM,
        config: [model: :fast, temperature: 0.2]
      }

  Consumers `inject: [:llm]` and receive the same `%PurpleChonkyWhale.LLM.Client{}`
  as when mounting `PurpleChonkyWhale.LLM` directly.
  """

  use Dexterous.Component, provide: [:llm]

  alias PurpleChonkyWhale.LLM, as: KernelLLM

  @impl true
  def apply(ctx, config) do
    KernelLLM.apply(ctx, Cirrus.resolve_config(config))
  end
end
