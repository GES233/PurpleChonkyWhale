defmodule Mammatus.Import.Harness do
  @moduledoc """
  Importer for the harness's own `session-*.jsonl` logs.

  V1 files open with a physical header (`%{"type" => "session", "id", ...}`)
  followed by events carrying `seq`/`id`/`parent_id`/`at`(ms)/`data`. V0
  headerless files have only `seq`/`type`/`at` (ISO8601)/`data` and get
  synthesized ids, mirroring `PurpleChonkyWhale.Session`'s own fallback.

  Marker events (`turn/start`, `run/*`, …) are durable but not model-visible,
  so they are not indexed; `tool/result` events fold into `messages` with
  role `"tool"` (text capped, see `Mammatus.Import.cap_text/1`) and their
  `is_error` lands on the matching tool call when both are in the same batch.
  """

  @behaviour Mammatus.Import

  import Mammatus.Import

  @impl true
  def glob, do: "session-*.jsonl"

  @impl true
  def parse_tail(path, from_byte) do
    with {:ok, events, new_byte} <- read_lines(path, from_byte) do
      {:ok, build(path, events, from_byte), new_byte}
    end
  end

  defp build(path, events, from_byte) do
    {header, events} =
      if from_byte == 0 do
        case events do
          [{_offset, %{"type" => "session"} = header} | rest] -> {header, rest}
          _ -> {nil, events}
        end
      else
        {nil, events}
      end

    session_id = session_id(path, header)

    initial = %{messages: [], tool_calls: [], errors: %{}, title: nil, ended_at: nil}

    acc =
      events
      |> Enum.reduce(initial, fn {_offset, event}, acc -> event(event, acc, session_id) end)
      |> apply_errors()

    session = %{
      id: session_id,
      source: "harness",
      project: header && header["cwd"],
      title: acc.title,
      started_at: header && header["created_at"],
      ended_at: acc.ended_at,
      message_count: length(acc.messages),
      file: path
    }

    %{
      session: session,
      messages: Enum.reverse(acc.messages),
      tool_calls: Enum.reverse(acc.tool_calls)
    }
  end

  defp session_id(_path, %{"id" => id}), do: id

  defp session_id(path, nil) do
    path |> Path.basename() |> String.trim_leading("session-") |> String.trim_trailing(".jsonl")
  end

  defp event(%{"type" => type} = event, acc, session_id)
       when type in ["user/message", "assistant/message", "system/message"] do
    data = event["data"] || %{}
    role = String.trim_trailing(type, "/message")
    text = message_text(data)
    seq = event["seq"] || 0

    acc =
      acc
      |> put_message(%{
        session_id: session_id,
        seq: seq,
        id: event["id"] || "evt_legacy_#{seq}",
        parent_id: event["parent_id"],
        type: type,
        role: role,
        text: cap_text(text),
        at: event_at(event)
      })

    acc =
      if role == "user" and is_nil(acc.title) and text != "" do
        %{acc | title: title_from(text)}
      else
        acc
      end

    Enum.reduce(data["tool_calls"] || [], acc, fn call, acc ->
      row = %{
        session_id: session_id,
        message_seq: seq,
        name: call["name"],
        file_path: anchor_path(call["input"] || %{}),
        is_error: nil,
        call_id: call["id"]
      }

      %{acc | tool_calls: [row | acc.tool_calls]}
    end)
  end

  defp event(%{"type" => "tool/result"} = event, acc, session_id) do
    data = event["data"] || %{}
    {text, is_error, call_id} = result_fields(data)

    acc =
      put_message(acc, %{
        session_id: session_id,
        seq: event["seq"] || 0,
        id: event["id"] || "evt_legacy_#{event["seq"] || 0}",
        parent_id: event["parent_id"],
        type: "tool/result",
        role: "tool",
        text: cap_text(text),
        at: event_at(event)
      })

    if call_id do
      %{acc | errors: Map.put(acc.errors, call_id, is_error)}
    else
      acc
    end
  end

  # Markers, runs, and unknown types are durable but not model-visible.
  defp event(_event, acc, _session_id), do: acc

  defp put_message(acc, message) do
    %{
      acc
      | messages: [message | acc.messages],
        ended_at: latest(acc.ended_at, message.at)
    }
  end

  # `is_error` arrives on the tool *result*, keyed by call id; fold it back
  # onto the call rows and strip the internal `call_id` bookkeeping key.
  defp apply_errors(acc) do
    tool_calls =
      Enum.map(acc.tool_calls, fn row ->
        row = %{row | is_error: Map.get(acc.errors, row.call_id)}
        Map.delete(row, :call_id)
      end)

    %{acc | tool_calls: tool_calls}
  end

  defp message_text(data) do
    case data["parts"] do
      nil -> parts_to_text(data["content"])
      parts -> parts_to_text(parts)
    end
  end

  # Canonical results are `%{"message" => toolResult}`; legacy ones are flat.
  defp result_fields(%{"message" => %{} = tool_result}) do
    {parts_to_text(tool_result["content"]), bool(tool_result["isError"]),
     tool_result["toolCallId"]}
  end

  defp result_fields(data) do
    {parts_to_text(data["output"] || data["content"]), bool(data["isError"]),
     data["tool_call_id"]}
  end

  defp event_at(%{"at" => at}) when is_integer(at), do: at
  defp event_at(%{"at" => at}) when is_binary(at), do: iso8601_to_ms(at)
  defp event_at(_), do: nil

  defp bool(true), do: 1
  defp bool(_), do: 0

  defp latest(nil, at), do: at
  defp latest(max, nil), do: max
  defp latest(max, at), do: max(max, at)
end
