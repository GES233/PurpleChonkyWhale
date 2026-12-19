defmodule Mammatus.Import.Acc do
  @moduledoc """
  Shared accumulator for the session-log importers.

  Importers walk a batch's events in order, threading one accumulator map.
  This module owns the parts every source needs: prepending messages and
  tool calls, folding `tool/result` errors onto their calls by `call_id`,
  tracking timestamps, and producing the reversed rows of a batch.

  Hermes keeps its own accumulator because it imports many sessions per file
  and counts messages per session; every other importer builds on `new/0`.
  """

  @doc "A fresh accumulator; `extra` adds source-specific fields."
  @spec new(map()) :: map()
  def new(extra \\ %{}) do
    Map.merge(
      %{
        messages: [],
        tool_calls: [],
        errors: %{},
        title: nil,
        started_at: nil,
        ended_at: nil
      },
      extra
    )
  end

  @doc "Prepend a message row and advance the time bounds it carries."
  @spec put_message(map(), map()) :: map()
  def put_message(acc, message) do
    %{
      acc
      | messages: [message | acc.messages],
        ended_at: latest(acc.ended_at, message.at),
        started_at: earliest(acc.started_at, message.at)
    }
  end

  @doc """
  Record a tool call's error flag; `nil` call ids are ignored.

  A first non-error result for a call id is kept as `0`; a later `true`
  upgrades it to `1`. Callers whose result source can repeat a call id with
  different semantics (the harness importer) write the errors map themselves.
  """
  @spec put_error(map(), term(), term()) :: map()
  def put_error(acc, nil, _is_error), do: acc

  def put_error(acc, call_id, true),
    do: %{acc | errors: Map.put(acc.errors, call_id, 1)}

  def put_error(acc, call_id, _is_error),
    do: %{acc | errors: Map.put_new(acc.errors, call_id, 0)}

  @doc "Fold recorded `call_id` errors onto the tool-call rows and drop the bookkeeping key."
  @spec apply_errors(map()) :: map()
  def apply_errors(acc) do
    tool_calls =
      Enum.map(acc.tool_calls, fn row ->
        row = %{row | is_error: Map.get(acc.errors, row.call_id)}
        Map.delete(row, :call_id)
      end)

    %{acc | tool_calls: tool_calls}
  end

  @doc "Build the public batch map from the finished accumulator and its session metadata."
  @spec finish(map(), map()) :: map()
  def finish(acc, session) do
    %{
      session: session,
      messages: Enum.reverse(acc.messages),
      tool_calls: Enum.reverse(acc.tool_calls)
    }
  end

  @doc "Larger of two optional unix-ms timestamps."
  def latest(nil, at), do: at
  def latest(max, nil), do: max
  def latest(max, at), do: max(max, at)

  @doc "Smaller of two optional unix-ms timestamps."
  def earliest(nil, at), do: at
  def earliest(min, nil), do: min
  def earliest(min, at), do: min(min, at)
end
