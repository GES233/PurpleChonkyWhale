defmodule Mammatus.Import.Codex do
  @moduledoc """
  Importer for Codex rollout logs (`~/.codex/sessions/**/*.jsonl`).

  Lines are `{"timestamp", "ordinal", "type", "payload"}` envelopes; the
  harness's native `ordinal` serves as `seq`. `session_meta` (first line)
  provides id/cwd/start. Indexed response items: `message` with role
  user/assistant (developer/system prompts are bulk noise, skipped),
  `function_call`, and `function_call_output` (folded to role `"tool"`).
  """

  @behaviour Mammatus.Import

  import Mammatus.Import

  @impl true
  def glob, do: "**/*.jsonl"

  @impl true
  def parse_tail(path, from_byte) do
    with {:ok, events, new_byte} <- read_lines(path, from_byte) do
      {:ok, build(path, events, from_byte), new_byte}
    end
  end

  defp build(path, events, from_byte) do
    meta =
      if from_byte == 0 do
        case events do
          [{_offset, %{"type" => "session_meta", "payload" => payload}} | _] -> payload
          _ -> %{}
        end
      else
        %{}
      end

    initial = %{messages: [], tool_calls: [], errors: %{}, title: nil, ended_at: nil}

    acc =
      events
      |> Enum.reduce(initial, fn {_offset, event}, acc -> event(event, acc, path, meta) end)
      |> apply_errors()

    session = %{
      id: session_id(path, meta),
      source: "codex",
      project: meta["cwd"],
      title: acc.title,
      started_at: iso8601_to_ms(meta["timestamp"]),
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

  defp session_id(_path, %{"id" => id}) when is_binary(id), do: "codex:" <> id
  defp session_id(_path, %{"session_id" => id}) when is_binary(id), do: "codex:" <> id

  defp session_id(path, _meta) do
    # rollout-<timestamp>-<uuid>.jsonl
    "codex:" <>
      (path |> Path.basename(".jsonl") |> String.split("-") |> Enum.take(-5) |> Enum.join("-"))
  end

  defp event(%{"type" => "response_item", "payload" => payload} = event, acc, path, _meta) do
    item(event["ordinal"] || 0, payload, iso8601_to_ms(event["timestamp"]), acc, path)
  end

  defp event(_event, acc, _path, _meta), do: acc

  defp item(seq, %{"type" => "message", "role" => role} = payload, at, acc, path)
       when role in ["user", "assistant"] do
    text = parts_to_text(payload["content"])

    acc
    |> put_message(%{
      session_id: session_id(path, %{}),
      seq: seq,
      id: payload["id"],
      parent_id: nil,
      type: role <> "/message",
      role: role,
      text: cap_text(text),
      at: at
    })
    |> maybe_title(role, text)
  end

  defp item(seq, %{"type" => "function_call"} = payload, _at, acc, path) do
    row = %{
      session_id: session_id(path, %{}),
      message_seq: seq,
      name: payload["name"],
      file_path: payload["arguments"] |> decode_args() |> anchor_path(),
      is_error: nil,
      call_id: payload["call_id"]
    }

    %{acc | tool_calls: [row | acc.tool_calls]}
  end

  defp item(seq, %{"type" => "function_call_output"} = payload, at, acc, path) do
    acc
    |> put_message(%{
      session_id: session_id(path, %{}),
      seq: seq,
      id: nil,
      parent_id: nil,
      type: "tool/result",
      role: "tool",
      text: cap_text(parts_to_text(payload["output"])),
      at: at
    })
    |> put_error(payload["call_id"], nil)
  end

  defp item(_seq, _payload, _at, acc, _path), do: acc

  defp decode_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp decode_args(args) when is_map(args), do: args
  defp decode_args(_), do: %{}

  defp put_message(acc, message) do
    %{acc | messages: [message | acc.messages], ended_at: latest(acc.ended_at, message.at)}
  end

  defp put_error(acc, nil, _), do: acc
  defp put_error(acc, call_id, _), do: %{acc | errors: Map.put_new(acc.errors, call_id, 0)}

  defp maybe_title(acc, "user", text) do
    if is_nil(acc.title) and text != "", do: %{acc | title: title_from(text)}, else: acc
  end

  defp maybe_title(acc, _role, _text), do: acc

  defp apply_errors(acc) do
    tool_calls =
      Enum.map(acc.tool_calls, fn row ->
        row = %{row | is_error: Map.get(acc.errors, row.call_id)}
        Map.delete(row, :call_id)
      end)

    %{acc | tool_calls: tool_calls}
  end

  defp latest(nil, at), do: at
  defp latest(max, nil), do: max
  defp latest(max, at), do: max(max, at)
end
