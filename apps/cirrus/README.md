# cirrus

The shared LLM entry point for the agent applications in this umbrella: it
sits in front of the kernel's `:llm` seam (`PurpleChonkyWhale.LLM`) and
resolves named model aliases / endpoint profiles, so presets can say
`model: :fast` instead of repeating provider strings and transport options.
Persona presets (tool sets, sandbox modes, prompts) stay in the agent apps —
this app owns only *which model* and *how to reach it*.

Dependency direction:

```
purple_chonky_whale  ←  cirrus  ←  { noctilucent, nacreous }
```

## Aliases and endpoint profiles

Built-in aliases (`fast: "deepseek:deepseek-flash"`,
`strong: "anthropic:claude-sonnet-4-5"`) live in `Cirrus`; `config :cirrus,
:aliases` shallow-merges over them (override or add entries). An alias value
is either a plain ReqLLM model spec or a keyword list whose `:model` is the
spec and whose remaining keys are default `:llm` transport options:

```elixir
config :cirrus,
  aliases: [
    fast: "deepseek:deepseek-flash",
    sonnet_relay: [
      model: "anthropic:claude-sonnet-4-5",
      base_url: "https://relay.example.com/api/anthropic",
      auth_mode: :bearer
    ]
  ]
```

A reference may be a bare atom (`:fast`), `{:cirrus, :fast}` or
`"cirrus:fast"`. Plain ReqLLM specs (`"provider:model"`, `"model@provider"`,
`{provider, id}`, inline model maps, option tuples, or `%LLMDB.Model{}`) pass
through untouched. Unknown aliases raise `ArgumentError` listing the known
names.

Custom endpoints can therefore use an inline ReqLLM model directly, including
inside an alias. Give the inline model `limits.context` (or set
`:context_window` explicitly) if the kernel's token-budget guard should be
active:

```elixir
config :cirrus,
  aliases: [
    custom: %{
      id: "acme-chat",
      provider: :acme,
      base_url: "http://localhost:4000/v1",
      limits: %{context: 32_000}
    }
  ]
```

## Wiring

As a composition entry (what both agent presets do):

```elixir
%DexterousLoader.Entry{
  id: :llm,
  component: Cirrus.LLM,
  config: [model: :fast, temperature: 0.2]
}
```

`Cirrus.LLM` resolves the alias — merging alias-level transport defaults
*underneath* the entry's explicit options — and delegates to
`PurpleChonkyWhale.LLM`. Consumers `inject: [:llm]` and receive the same
`%PurpleChonkyWhale.LLM.Client{}` as when mounting the kernel component
directly. If the entry does not set `:context_window`,
`Cirrus.resolve_config/1` fills it from `Cirrus.context_window/1` for the
kernel's preflight token budget.

Outside a composition, `Cirrus.resolve_config/1` adapts a `:llm` config
keyword list the same way, including the context-window lookup.

## Catalog lookups

`Cirrus` centralizes `LLMDB` queries so presets don't duplicate them. All
four accept any supported reference:

| function | result |
| --- | --- |
| `model/1` | `{:ok, %LLMDB.Model{}}` / `{:error, _}` |
| `capabilities/1` | the capabilities map, or `nil` when unknown |
| `vision?/1` | boolean; **fails open** on unknown models (the provider is the final arbiter) |
| `context_window/1` | tokens, or `nil` when unknown |

Agent presets use `vision?/1` to set the tools env's `vision?` flag.

## Tests

```sh
mix test apps/cirrus/test
```

Pure config resolution + catalog lookups; no network, no live provider.
