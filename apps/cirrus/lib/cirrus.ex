defmodule Cirrus do
  @moduledoc """
  Model aliases, endpoint profiles and capability lookups shared by the agent
  applications.

  `Cirrus` sits in front of `PurpleChonkyWhale.LLM` (the kernel's `:llm`
  seam): it resolves named model aliases into ReqLLM model specs — optionally
  carrying transport defaults such as `:base_url` or `:auth_mode` — and
  centralizes `LLMDB` catalog queries so agent presets do not duplicate them.
  Persona presets (tool sets, sandbox modes, prompts) stay in the agent apps
  (`Noctilucent.Presets`, `Nacreous.Presets`).

  ## Aliases and endpoint profiles

  Built-in aliases live in `@builtin_aliases`; `config :cirrus, :aliases`
  shallow-merges over them (overriding or adding entries). An alias value is
  either a plain ReqLLM model spec or a keyword list whose `:model` is the
  spec and whose remaining keys are default `:llm` transport options:

      config :cirrus,
        aliases: [
          fast: "deepseek:deepseek-flash",
          strong: "anthropic:claude-sonnet-4-5",
          sonnet_relay: [
            model: "anthropic:claude-sonnet-4-5",
            base_url: "https://relay.example.com/api/anthropic",
            auth_mode: :bearer
          ]
        ]

  A reference may be a bare atom (`:fast`), `{:cirrus, :fast}` or
  `"cirrus:fast"`. Plain ReqLLM specs (`"provider:model"`, `"model@provider"`,
  `{provider, id}`, inline model maps, option tuples, or `%LLMDB.Model{}`)
  pass through untouched.

  ## Catalog lookups

  `model/1`, `capabilities/1`, `vision?/1` and `context_window/1` accept any
  supported reference. Unknown models fail open in `vision?/1` (the provider
  is the final arbiter) and return `nil` from `capabilities/1` and
  `context_window/1`.

  `resolve_config/1` fills `:context_window` from `context_window/1` when the
  config does not already set it, so both the `Cirrus.LLM` entry and direct
  callers of `resolve_config/1` get the same kernel budget input.
  """

  @builtin_aliases [
    fast: "deepseek:deepseek-flash",
    strong: "anthropic:claude-sonnet-4-5"
  ]

  @type alias_name :: atom()
  @type model_ref ::
          alias_name()
          | {:cirrus, alias_name()}
          | {atom() | String.t(), String.t()}
          | ReqLLM.static_model_input()

  @doc "The known alias names: the built-ins plus any defined in `config :cirrus, :aliases`."
  @spec aliases() :: [alias_name()]
  def aliases do
    Enum.uniq(Keyword.keys(builtins()) ++ Keyword.keys(configured()))
  end

  @doc """
  Resolve a model reference into `{model_spec, default_llm_opts}`.

  Plain ReqLLM specs return `{spec, []}`. Unknown aliases raise
  `ArgumentError` listing the known alias names.
  """
  @spec resolve(model_ref()) :: {term(), keyword()}
  def resolve({:cirrus, name}) when is_atom(name) or is_binary(name), do: resolve_alias(name)
  def resolve("cirrus:" <> name) when name != "", do: resolve_alias(name)
  def resolve(name) when is_atom(name), do: resolve_alias(Atom.to_string(name))
  def resolve(spec), do: {spec, []}

  @doc """
  Resolve the `:model` entry of an `:llm` component config, merging any
  alias-level transport defaults underneath the config's explicit options.
  When `:context_window` is absent, fill it from the resolved model's LLMDB
  entry; an explicit value is never overwritten.
  """
  @spec resolve_config(keyword()) :: keyword()
  def resolve_config(config) when is_list(config) do
    {model, alias_opts} = config |> Keyword.fetch!(:model) |> resolve()

    resolved = [model: model] ++ Keyword.merge(alias_opts, Keyword.delete(config, :model))

    case context_window(model) do
      nil -> resolved
      window -> Keyword.put_new(resolved, :context_window, window)
    end
  end

  @doc "Look up the `%LLMDB.Model{}` for a model reference."
  @spec model(model_ref()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
  def model(%LLMDB.Model{} = model), do: {:ok, model}

  def model(ref) do
    {spec, _opts} = resolve(ref)
    lookup(spec)
  end

  @doc "The `LLMDB` capabilities map for a model reference, or `nil` when unknown."
  @spec capabilities(model_ref()) :: map() | nil
  def capabilities(ref) do
    case model(ref) do
      {:ok, %LLMDB.Model{capabilities: caps}} -> caps
      _ -> nil
    end
  end

  @doc """
  Whether the model accepts image input, per the `LLMDB` catalog. Unknown
  models (or catalog entries without modality data) fail open: the provider
  is the final arbiter.
  """
  @spec vision?(model_ref() | map()) :: boolean()
  def vision?(%{modalities: %{input: input}}) when is_list(input), do: :image in input
  def vision?(%LLMDB.Model{}), do: true

  def vision?(ref) do
    case model(ref) do
      {:ok, model} -> vision?(model)
      _ -> true
    end
  end

  @doc "The model's context window in tokens per `LLMDB`, or `nil` when unknown."
  @spec context_window(model_ref()) :: pos_integer() | nil
  def context_window(ref) do
    case model(ref) do
      {:ok, %LLMDB.Model{limits: %{context: n}}} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp lookup(%LLMDB.Model{} = model), do: {:ok, model}

  defp lookup({provider, id})
       when (is_atom(provider) or is_binary(provider)) and is_binary(id),
       do: LLMDB.model({provider, id})

  defp lookup(spec) when is_binary(spec), do: LLMDB.model(spec)
  defp lookup(spec) when is_map(spec), do: ReqLLM.model(spec)
  defp lookup({provider, _id, _opts} = spec) when is_atom(provider), do: ReqLLM.model(spec)

  defp lookup({provider, opts} = spec) when is_atom(provider) and is_list(opts),
    do: ReqLLM.model(spec)

  defp lookup(other), do: {:error, {:unsupported_model_spec, other}}

  defp resolve_alias(name) do
    key = to_string(name)

    case Map.fetch(alias_map(), key) do
      {:ok, %LLMDB.Model{} = spec} ->
        {spec, []}

      {:ok, spec} when is_binary(spec) ->
        {spec, []}

      {:ok, {provider, id} = spec}
      when (is_atom(provider) or is_binary(provider)) and is_binary(id) ->
        {spec, []}

      {:ok, {provider, id, opts} = spec}
      when is_atom(provider) and is_binary(id) and is_list(opts) ->
        {spec, []}

      {:ok, {provider, opts} = spec} when is_atom(provider) and is_list(opts) ->
        {spec, []}

      {:ok, spec} when is_map(spec) ->
        {spec, []}

      {:ok, opts} when is_list(opts) ->
        case Keyword.fetch(opts, :model) do
          {:ok, model} ->
            {model, Keyword.delete(opts, :model)}

          :error ->
            raise ArgumentError,
                  "invalid Cirrus alias #{inspect(name)}: endpoint profiles require :model"
        end

      {:ok, other} ->
        raise ArgumentError, "invalid Cirrus alias #{inspect(name)}: #{inspect(other)}"

      :error ->
        raise ArgumentError,
              "unknown model alias: #{inspect(name)} (choose from: #{Enum.join(aliases(), ", ")})"
    end
  end

  # Keyed by string so `"cirrus:<name>"` lookups never create atoms from
  # unbounded input.
  defp alias_map do
    Map.new(builtins() ++ configured(), fn {name, value} -> {Atom.to_string(name), value} end)
  end

  defp builtins, do: @builtin_aliases

  defp configured, do: Application.get_env(:cirrus, :aliases) || []
end
