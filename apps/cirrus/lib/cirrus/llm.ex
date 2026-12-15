defmodule Cirrus.LLM do
  @moduledoc """
  The `:llm` seam entry point resolving `Cirrus` aliases and endpoint
  profiles before delegating to `PurpleChonkyWhale.LLM`.

  Accepts everything `PurpleChonkyWhale.LLM` accepts, plus `:fast`,
  `{:cirrus, :fast}` or `"cirrus:fast"` in `:model`. Alias-level transport
  options (e.g. `:base_url`, `:auth_mode`) are merged underneath the entry's
  explicit options, then normalized by the kernel component. When the entry
  does not set `:context_window`, the resolved model's LLMDB context window
  is filled in for the kernel's preflight token budget.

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
    resolved = Cirrus.resolve_config(config)
    model = Keyword.fetch!(resolved, :model)
    resolved = Keyword.put_new(resolved, :context_window, Cirrus.context_window(model))
    KernelLLM.apply(ctx, resolved)
  end
end
