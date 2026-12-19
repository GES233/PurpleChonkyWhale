defmodule Mammatus.Import.Codex do
  @moduledoc """
  Importer for Codex rollout logs (`~/.codex/sessions/**/*.jsonl`).

  Lines are `{"timestamp", "ordinal", "type", "payload"}` envelopes; the
  harness's native `ordinal` serves as `seq`. `session_meta` (first line)
  provides id/cwd/start. Indexed response items: `message` with role
  user/assistant (developer/system prompts are bulk noise, skipped),
  `function_call`, and `function_call_output` (folded to role `"tool"`).
  """

  use Mammatus.Import

  @impl true
  def glob, do: "**/*.jsonl"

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

    initial = Acc.new()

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

    Acc.finish(acc, session)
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
    |> Acc.put_error(payload["call_id"], nil)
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

  defp maybe_title(acc, "user", text) do
    if is_nil(acc.title) and text != "", do: %{acc | title: title_from(text)}, else: acc
  end

  defp maybe_title(acc, _role, _text), do: acc
end
