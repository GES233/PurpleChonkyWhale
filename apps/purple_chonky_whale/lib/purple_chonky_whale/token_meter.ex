defmodule PurpleChonkyWhale.TokenMeter do
  @moduledoc """
  Conservative preflight token estimates for model requests.

  Provider usage is exact but arrives after a call. This module estimates the
  next request's context — messages plus tool definitions — so `LLM.Client`
  can refuse a request before it crosses the model window. Text is priced at
  one token per three UTF-8 bytes, messages and tool definitions carry fixed
  overhead, and images/files are charged fixed approximations. The estimate is
  deliberately conservative and is not a billing-grade tokenizer.

  A client can be bounded by the model's `:context_window` (filled by
  `Cirrus.LLM` from `Cirrus.context_window/1`), an explicit
  `:max_input_tokens`, or both. `:context_reserve` (default 4096) reserves
  response headroom; a configured `:max_tokens` raises the reserve when it is
  larger.
  """

  alias PurpleChonkyWhale.LLM.Client

  @bytes_per_token 3
  @message_overhead 4
  @tool_overhead 4
  @image_tokens 1_024
  @file_tokens 1_024

  @type breakdown :: %{
          total: non_neg_integer(),
          messages: non_neg_integer(),
          tools: non_neg_integer(),
          system: non_neg_integer(),
          conversation: non_neg_integer()
        }

  @type budget_error :: %{
          type: :context_budget_exceeded,
          message: String.t(),
          estimated_input_tokens: non_neg_integer(),
          max_input_tokens: non_neg_integer(),
          context_window: pos_integer() | nil,
          reserve_tokens: non_neg_integer(),
          breakdown: breakdown()
        }

  @doc "Conservative token estimate for a UTF-8 string."
  @spec estimate_text(term()) :: non_neg_integer()
  def estimate_text(text) when is_binary(text) and text != "" do
    div(byte_size(text) + @bytes_per_token - 1, @bytes_per_token)
  end

  def estimate_text(_text), do: 0

  @doc "Estimate the context tokens for a request."
  @spec measure(ReqLLM.Context.t() | [ReqLLM.Message.t()] | String.t() | nil, list()) ::
          breakdown()
  def measure(context, tools \\ []) do
    messages = messages(context)

    {message_tokens, system_tokens} =
      Enum.reduce(messages, {0, 0}, fn message, {total, system} ->
        tokens = message_tokens(message)
        system = if message_role(message) == :system, do: system + tokens, else: system
        {total + tokens, system}
      end)

    tool_tokens = tool_tokens(tools)

    %{
      total: message_tokens + tool_tokens,
      messages: message_tokens,
      tools: tool_tokens,
      system: system_tokens,
      conversation: message_tokens - system_tokens
    }
  end

  @doc "The hard input ceiling configured on `client`, or `nil` when unguarded."
  @spec input_limit(Client.t()) :: non_neg_integer() | nil
  def input_limit(%Client{} = client) do
    window = positive_integer(client.context_window)
    explicit = non_negative_integer(client.max_input_tokens)
    window_limit = if window, do: max(window - reserve_tokens(client), 0)

    case {explicit, window_limit} do
      {nil, nil} -> nil
      {explicit, nil} -> explicit
      {nil, window} -> window
      {explicit, window} -> min(explicit, window)
    end
  end

  @doc "Refuse a request whose estimated input exceeds the client's budget."
  @spec check(Client.t(), ReqLLM.Context.t() | [ReqLLM.Message.t()] | String.t(), list()) ::
          :ok | {:error, budget_error()}
  def check(%Client{} = client, context, tools \\ []) do
    case input_limit(client) do
      nil ->
        :ok

      limit ->
        measured = measure(context, tools)

        if measured.total <= limit do
          :ok
        else
          {:error,
           %{
             type: :context_budget_exceeded,
             message:
               "context budget exceeded: estimated #{measured.total} input tokens, limit #{limit}" <>
                 budget_suffix(client),
             estimated_input_tokens: measured.total,
             max_input_tokens: limit,
             context_window: positive_integer(client.context_window),
             reserve_tokens: reserve_tokens(client),
             breakdown: measured
           }}
        end
    end
  end

  defp budget_suffix(%Client{} = client) do
    case positive_integer(client.context_window) do
      nil -> ""
      window -> " (context_window #{window}, reserve #{reserve_tokens(client)})"
    end
  end

  defp reserve_tokens(%Client{} = client) do
    reserve = non_negative_integer(client.context_reserve) || 0
    configured_output = non_negative_integer(keyword_get(client.opts, :max_tokens)) || 0
    max(reserve, configured_output)
  end

  defp keyword_get(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp keyword_get(_opts, _key), do: nil

  defp messages(%ReqLLM.Context{messages: messages}), do: messages
  defp messages(messages) when is_list(messages), do: messages
  defp messages(text) when is_binary(text), do: [ReqLLM.Context.user(text)]
  defp messages(_context), do: []

  defp message_role(%ReqLLM.Message{role: role}), do: role
  defp message_role(%{role: role}), do: role
  defp message_role(_message), do: nil

  defp message_tokens(%ReqLLM.Message{} = message) do
    @message_overhead +
      content_tokens(message.content) +
      tool_calls_tokens(message.tool_calls) +
      estimate_text(message.name) +
      estimate_text(message.tool_call_id) +
      reasoning_details_tokens(message.reasoning_details)
  end

  defp message_tokens(message) when is_map(message) do
    @message_overhead +
      content_tokens(Map.get(message, :content) || Map.get(message, "content")) +
      tool_calls_tokens(Map.get(message, :tool_calls) || Map.get(message, "tool_calls"))
  end

  defp message_tokens(_message), do: 0

  defp content_tokens(parts) when is_list(parts), do: Enum.sum(Enum.map(parts, &part_tokens/1))
  defp content_tokens(text) when is_binary(text), do: estimate_text(text)
  defp content_tokens(nil), do: 0
  defp content_tokens(other), do: encoded_tokens(other)

  defp part_tokens(%{type: :text, text: text}), do: estimate_text(text)
  defp part_tokens(%{type: :thinking, text: text}), do: estimate_text(text)

  defp part_tokens(%{type: type})
       when type in [:image, :image_url, :video_url],
       do: @image_tokens

  defp part_tokens(%{type: :file, data: data}) when is_binary(data) do
    max(@file_tokens, estimate_text(data))
  end

  defp part_tokens(%{type: :file}), do: @file_tokens
  defp part_tokens(%{type: :provider_block, data: data}), do: @message_overhead + encoded_tokens(data)
  defp part_tokens(part), do: encoded_tokens(part)

  defp tool_calls_tokens(nil), do: 0

  defp tool_calls_tokens(calls) when is_list(calls) do
    Enum.sum(Enum.map(calls, &tool_call_tokens/1))
  end

  defp tool_calls_tokens(_calls), do: 0

  defp tool_call_tokens(%{function: function} = call) do
    id = Map.get(call, :id) || Map.get(call, "id")
    @message_overhead + estimate_text(id) + tool_function_tokens(function)
  end

  defp tool_call_tokens(%{name: name, input: input}) do
    @message_overhead + estimate_text(name) + value_tokens(input)
  end

  defp tool_call_tokens(call), do: encoded_tokens(call)

  defp tool_function_tokens(function) when is_map(function) do
    name = Map.get(function, :name) || Map.get(function, "name")
    arguments = Map.get(function, :arguments) || Map.get(function, "arguments")
    estimate_text(name) + value_tokens(arguments)
  end

  defp tool_function_tokens(function), do: value_tokens(function)

  defp reasoning_details_tokens(nil), do: 0

  defp reasoning_details_tokens(details) when is_list(details) do
    Enum.sum(Enum.map(details, &reasoning_detail_tokens/1))
  end

  defp reasoning_details_tokens(details), do: value_tokens(details)

  defp reasoning_detail_tokens(%{text: text, signature: signature}) do
    estimate_text(text) + estimate_text(signature)
  end

  defp reasoning_detail_tokens(detail), do: encoded_tokens(detail)

  defp tool_tokens(tools) when is_list(tools) do
    Enum.sum(Enum.map(tools, &tool_tokens/1))
  end

  defp tool_tokens(nil), do: 0
  defp tool_tokens(tool), do: @tool_overhead + encoded_tokens(tool_view(tool))

  defp tool_view(%ReqLLM.Tool{} = tool) do
    %{name: tool.name, description: tool.description, parameters: tool.parameter_schema}
  end

  defp tool_view(tool) when is_map(tool) do
    %{
      name: Map.get(tool, :name) || Map.get(tool, "name"),
      description: Map.get(tool, :description) || Map.get(tool, "description"),
      parameters:
        Map.get(tool, :parameter_schema) ||
          Map.get(tool, "parameter_schema") ||
          Map.get(tool, :parameters) ||
          Map.get(tool, "parameters")
    }
  end

  defp tool_view(tool), do: tool

  defp value_tokens(value) when is_binary(value), do: estimate_text(value)
  defp value_tokens(value), do: encoded_tokens(value)

  defp encoded_tokens(term) do
    case Jason.encode(term) do
      {:ok, json} -> estimate_text(json)
      {:error, _reason} -> estimate_text(inspect(term))
    end
  rescue
    _error -> estimate_text(inspect(term))
  end

  defp positive_integer(value) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value), do: nil

  defp non_negative_integer(value) when is_integer(value) and value >= 0, do: value
  defp non_negative_integer(_value), do: nil
end
