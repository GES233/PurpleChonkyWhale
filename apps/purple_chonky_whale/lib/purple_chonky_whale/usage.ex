defmodule PurpleChonkyWhale.Usage do
  @moduledoc """
  Token and cost accounting over the durable session log.

  After each completed model step `AgentLoop` appends a non-model-visible
  `:"llm/usage"` event carrying the provider-reported usage. This module
  normalizes those records, sums them into a session or run ledger, and keeps
  unpriced calls visible: a missing provider cost is not silently treated as
  free.

  Token counters come from `ReqLLM.Usage.normalize/1`. Cost is the
  `total_cost` (or `cost`) the provider or ReqLLM reported, treated as USD;
  when it is absent the call is counted in `unpriced_calls`.
  """

  alias PurpleChonkyWhale.Session

  @event :"llm/usage"

  @token_fields [
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :cache_read_tokens,
    :cache_write_tokens,
    :reasoning_tokens,
    :tool_use_input_tokens
  ]

  @summary_fields [
    :calls,
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :cache_read_tokens,
    :cache_write_tokens,
    :reasoning_tokens,
    :tool_use_input_tokens,
    :total_cost,
    :priced_calls,
    :unpriced_calls
  ]

  @type usage_record :: %{optional(String.t()) => term()}

  @type summary :: %{
          calls: non_neg_integer(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          total_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          reasoning_tokens: non_neg_integer(),
          tool_use_input_tokens: non_neg_integer(),
          total_cost: number(),
          priced_calls: non_neg_integer(),
          unpriced_calls: non_neg_integer()
        }

  @doc "The session-event type used for provider usage records."
  @spec event_type() :: :"llm/usage"
  def event_type, do: @event

  @doc "An empty ledger."
  @spec zero() :: summary()
  def zero do
    %{
      calls: 0,
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0,
      total_cost: 0.0,
      priced_calls: 0,
      unpriced_calls: 0
    }
  end

  @doc """
  Normalize one provider usage map into the ledger's token fields plus, when
  reported, `:total_cost`.
  """
  @spec normalize(map() | term()) :: map()
  def normalize(usage) when is_map(usage) do
    normalized = ReqLLM.Usage.normalize(usage)
    record = Map.take(normalized, @token_fields)

    case usage_cost(usage) do
      nil -> record
      cost -> Map.put(record, :total_cost, cost)
    end
  end

  def normalize(_usage), do: normalize(%{})

  @doc "Convert a usage record into the string-keyed shape stored in the log."
  @spec record(map() | term()) :: usage_record()
  def record(usage) do
    usage
    |> normalize()
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  @doc "Add two ledger summaries."
  @spec add(summary(), summary()) :: summary()
  def add(left, right) do
    Map.new(@summary_fields, fn field ->
      {field, Map.get(left, field, 0) + Map.get(right, field, 0)}
    end)
  end

  @doc "Sum a list of provider usage maps."
  @spec summarize([map()]) :: summary()
  def summarize(usages) when is_list(usages) do
    Enum.reduce(usages, zero(), &add_usage(&2, &1))
  end

  @doc "Sum the usage events in a session event list."
  @spec from_events([Session.event()]) :: summary()
  def from_events(events) when is_list(events) do
    Enum.reduce(events, zero(), fn
      %{type: @event, data: %{"usage" => usage}}, acc when is_map(usage) ->
        add_usage(acc, usage)

      _event, acc ->
        acc
    end)
  end

  @doc "The ledger for one open session."
  @spec for_session(pid()) :: summary()
  def for_session(session) do
    session |> Session.events() |> from_events()
  end

  @doc "The ledger for one run within a session."
  @spec for_run(pid(), String.t() | nil) :: summary()
  def for_run(_session, nil), do: zero()

  def for_run(session, run_id) do
    run_id = to_string(run_id)

    session
    |> Session.events()
    |> Enum.reduce(zero(), fn
      %{type: @event, data: %{"runId" => ^run_id, "usage" => usage}}, acc when is_map(usage) ->
        add_usage(acc, usage)

      _event, acc ->
        acc
    end)
  end

  @doc "The ledger for the current turn: usage events since the last `turn/start`."
  @spec for_current_turn(pid()) :: summary()
  def for_current_turn(session) do
    session
    |> Session.events()
    |> Enum.reduce(zero(), fn
      %{type: :"turn/start"}, _acc ->
        zero()

      %{type: @event, data: %{"usage" => usage}}, acc when is_map(usage) ->
        add_usage(acc, usage)

      _event, acc ->
        acc
    end)
  end

  @doc """
  Append one provider usage record to `session`. A `nil` usage is a no-op.
  """
  @spec append(pid(), String.t() | nil, non_neg_integer(), map() | nil) ::
          :ok | {:ok, Session.event()} | {:error, term()}
  def append(_session, _run_id, _step, nil), do: :ok

  def append(session, run_id, step, usage) when is_map(usage) do
    data = %{"step" => step, "usage" => record(usage)}
    data = if run_id, do: Map.put(data, "runId", to_string(run_id)), else: data
    Session.append(session, @event, data)
  end

  defp add_usage(summary, usage) do
    normalized = normalize(usage)

    summary =
      Enum.reduce(@token_fields, summary, fn field, acc ->
        Map.update!(acc, field, &(&1 + Map.get(normalized, field, 0)))
      end)

    summary = Map.update!(summary, :calls, &(&1 + 1))

    case Map.fetch(normalized, :total_cost) do
      {:ok, cost} ->
        summary
        |> Map.update!(:total_cost, &(&1 + cost))
        |> Map.update!(:priced_calls, &(&1 + 1))

      :error ->
        Map.update!(summary, :unpriced_calls, &(&1 + 1))
    end
  end

  defp usage_cost(usage) do
    [:total_cost, "total_cost", :cost, "cost"]
    |> Enum.find_value(fn key ->
      case Map.fetch(usage, key) do
        {:ok, value} when is_number(value) -> value
        _other -> nil
      end
    end)
  end
end
