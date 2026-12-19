defmodule Noctilucent.CLI.Renderer do
  @moduledoc false
  alias PurpleChonkyWhale.Security.Grant

  def render_event({:llm_chunk, chunk}) do
    case chunk.type do
      :content -> IO.write(chunk.text)
      :thinking -> IO.write(IO.ANSI.faint() <> chunk.text <> IO.ANSI.reset())
      _ -> :ok
    end
  end

  def render_event({:tool_result, %{name: name, result: result, duration_ms: ms}}) do
    status =
      case result do
        {:ok, {:parts, parts}} -> "ok, parts: #{inspect(Enum.map(parts, & &1["type"]))}"
        {:ok, _} -> "ok"
        {:error, error} -> "error: #{inspect(error)}"
      end

    IO.puts("\n[tool #{name}] #{status} (#{ms}ms)")
  end

  def render_event({:memory_remember, %{layer: layer}}) do
    IO.puts("\n[memory → #{layer}]")
  end

  def render_event({:memory_update, %{layer: layer, updated: count}}) do
    IO.puts("\n[memory → #{layer}: #{count} updated]")
  end

  def render_event({:memory_delete, %{layer: layer, deleted: count}}) do
    IO.puts("\n[memory → #{layer}: #{count} deleted]")
  end

  def render_event({:todos, %{todos: todos}}) do
    IO.puts("\n[todos]")

    Enum.each(todos, fn %{content: content, status: status} ->
      marker =
        case status do
          "completed" -> IO.ANSI.green() <> "[x]" <> IO.ANSI.reset()
          "in_progress" -> IO.ANSI.yellow() <> "[>]" <> IO.ANSI.reset()
          _ -> IO.ANSI.faint() <> "[ ]" <> IO.ANSI.reset()
        end

      IO.puts("  #{marker} #{content}")
    end)
  end

  def print_run_outcome(run_id, outcome) do
    case outcome do
      {:ok, _text} ->
        IO.puts("\n== turn complete (#{run_id}) ==")

      {:error, {:cancelled, reason}} ->
        IO.puts("\n== turn cancelled: #{inspect(reason)} ==")

      {:error, %{type: type, message: message}}
      when type in [:context_budget_exceeded, :token_budget_exceeded] and is_binary(message) ->
        IO.puts("\n== turn failed: #{message} ==")

      {:error, error} ->
        IO.puts("\n== turn failed: #{inspect(error)} ==")
    end
  end

  @doc false
  def parse_approval_choice(line, request) when is_binary(line) and is_map(request) do
    leaseable = Map.get(request, :leaseable_capabilities, [])
    default_ttl = Map.get(request, :default_lease_ms, 15 * 60_000)

    case line |> String.trim() |> String.downcase() do
      choice when choice in ["y", "yes", "once"] ->
        :once

      choice when choice in ["l", "lease"] and leaseable != [] ->
        {:lease, default_ttl}

      _other ->
        :deny
    end
  end

  @doc false
  def format_approval_prompt(request) when is_map(request) do
    caps = request |> Map.get(:capabilities, []) |> Enum.map_join(", ", &to_string/1)
    warnings = Map.get(request, :warnings, [])
    leaseable = Map.get(request, :leaseable_capabilities, [])
    ttl_min = max(1, div(Map.get(request, :default_lease_ms, 15 * 60_000), 60_000))

    warning_lines =
      case warnings do
        [] -> []
        list -> Enum.map(list, &"  ! warning: #{&1}")
      end

    network_lines =
      if Map.get(request, :network_requested?, false) do
        ["  ! sandbox: one-shot network access will be enabled for this call"]
      else
        []
      end

    options =
      case leaseable do
        [] ->
          "  [y] allow once  /  [n] deny (default: deny)"

        caps_list ->
          cap_label = Enum.map_join(caps_list, "+", &to_string/1)

          "  [y] allow once  /  [l] lease #{cap_label} for #{ttl_min}m  /  [n] deny (default: deny)"
      end

    ([
       "[approval required] #{Map.get(request, :summary, request[:tool])}",
       "  tool: #{request[:tool]}  capabilities: [#{caps}]"
     ] ++ warning_lines ++ network_lines ++ [options])
    |> Enum.join("\n")
  end

  @doc false
  def format_leases([]), do: "[active leases: none]"

  def format_leases(leases) when is_list(leases) do
    now_ms = System.monotonic_time(:millisecond)

    lines =
      Enum.map(leases, fn %Grant{} = grant ->
        caps = grant.capabilities |> Enum.sort() |> Enum.map_join(", ", &to_string/1)

        ttl =
          case Grant.remaining_ms(grant, now_ms) do
            nil -> "no expiry"
            ms -> "#{div(ms + 999, 1000)}s left"
          end

        "  - [#{caps}] (#{ttl}) #{grant.reason}"
      end)

    Enum.join(["[active leases (#{length(leases)})]" | lines], "\n")
  end

  @doc false
  def format_usage(usage, client \\ nil)

  def format_usage(%{calls: 0}, client) do
    "[usage: no completed LLM calls recorded#{context_window_suffix(client)}]"
  end

  def format_usage(usage, client) do
    "[usage: #{usage.calls} calls, input #{usage.input_tokens}, output #{usage.output_tokens}, " <>
      "cache read #{usage.cache_read_tokens}, total #{usage.total_tokens}, " <>
      "cost #{cost_label(usage)}#{context_window_suffix(client)}]"
  end

  defp cost_label(%{calls: calls, priced_calls: 0, unpriced_calls: unpriced})
       when calls == unpriced and calls > 0,
       do: "unavailable"

  defp cost_label(%{total_cost: cost, unpriced_calls: 0}),
    do: "$" <> format_cost(cost)

  defp cost_label(%{total_cost: cost, unpriced_calls: unpriced}),
    do: "$" <> format_cost(cost) <> " + #{unpriced} unpriced"

  defp context_window_suffix(%{context_window: window}) when is_integer(window),
    do: ", context window #{window}"

  defp context_window_suffix(_client), do: ""

  defp format_cost(cost) when is_number(cost),
    do: :erlang.float_to_binary(cost * 1.0, decimals: 6)

  defp format_cost(_cost), do: "0.000000"
end
