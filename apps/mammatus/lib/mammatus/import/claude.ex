defmodule Mammatus.Import.Claude do
  @moduledoc """
  Importer for Claude Code transcripts (`~/.claude/projects/**/*.jsonl`).

  Lines are `{"type": "user" | "assistant" | "summary" | ...}` events with
  `uuid`/`parentUuid`/`timestamp` (ISO8601) and a `message` payload whose
  `content` is a string or a list of parts (`text`, `tool_use`,
  `tool_result`). There is no native sequence number, so `seq` is each
  line's byte offset. `type: "summary"` lines name the session.

  No local Claude install was available when this was written; the mapping
  follows the documented transcript shape and degrades by skipping lines it
  doesn't recognize.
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

  defp build(path, events, _from_byte) do
    initial = %{
      messages: [],
      tool_calls: [],
      errors: %{},
      title: nil,
      ended_at: nil,
      started_at: nil,
      cwd: nil
    }

    acc =
      events
      |> Enum.reduce(initial, fn {offset, event}, acc -> event(offset, event, acc, path) end)
      |> apply_errors()

    session = %{
      id: session_id(path, events),
      source: "claude",
      project: acc.cwd,
      title: acc.title,
      started_at: acc.started_at,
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

  defp session_id(path, events) do
    case Enum.find_value(events, fn {_o, e} -> e["sessionId"] end) do
      nil -> "claude:" <> Path.basename(path, ".jsonl")
      id -> "claude:" <> id
    end
  end

  defp event(_offset, %{"type" => "summary", "summary" => summary}, acc, _path) do
    if is_nil(acc.title), do: %{acc | title: title_from(summary)}, else: acc
  end

  defp event(
         offset,
         %{"type" => type, "message" => %{"role" => role} = message} = event,
         acc,
         path
       )
       when type in ["user", "assistant"] do
    content = message["content"]
    at = iso8601_to_ms(event["timestamp"])
    session_id = session_id_for(event, path)

    acc =
      put_message(acc, %{
        session_id: session_id,
        seq: offset,
        id: event["uuid"],
        parent_id: event["parentUuid"],
        type: role <> "/message",
        role: role,
        text: cap_text(text_of(content)),
        at: at
      })

    acc = %{acc | cwd: acc.cwd || event["cwd"], started_at: earliest(acc.started_at, at)}

    acc =
      if role == "user" and is_nil(acc.title) do
        case text_of(content) do
          "" -> acc
          text -> %{acc | title: title_from(text)}
        end
      else
        acc
      end

    Enum.reduce(List.wrap(content_parts(content)), acc, fn
      %{"type" => "tool_use"} = part, acc ->
        row = %{
          session_id: session_id,
          message_seq: offset,
          name: part["name"],
          file_path: anchor_path(part["input"] || %{}),
          is_error: nil,
          call_id: part["id"]
        }

        %{acc | tool_calls: [row | acc.tool_calls]}

      %{"type" => "tool_result"} = part, acc ->
        acc
        |> put_message(%{
          session_id: session_id,
          seq: offset,
          id: nil,
          parent_id: event["uuid"],
          type: "tool/result",
          role: "tool",
          text: cap_text(text_of(part["content"])),
          at: at
        })
        |> put_error(part["tool_use_id"], part["is_error"])

      _part, acc ->
        acc
    end)
  end

  defp event(_offset, _event, acc, _path), do: acc

  # The message row is written for every user/assistant line; when the content
  # is purely tool_use/tool_result parts its text is empty but the row keeps
  # the line addressable by seq.
  defp text_of(content) when is_binary(content), do: content

  defp text_of(content) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] == "text"))
    |> Enum.map_join("\n", & &1["text"])
  end

  defp text_of(_), do: ""

  defp content_parts(content) when is_list(content), do: content
  defp content_parts(_), do: []

  defp session_id_for(%{"sessionId" => id}, _path) when is_binary(id), do: "claude:" <> id
  defp session_id_for(_event, path), do: "claude:" <> Path.basename(path, ".jsonl")

  defp put_message(acc, message) do
    %{
      acc
      | messages: [message | acc.messages],
        ended_at: latest(acc.ended_at, message.at),
        started_at: earliest(acc.started_at, message.at)
    }
  end

  defp put_error(acc, nil, _), do: acc
  defp put_error(acc, call_id, true), do: %{acc | errors: Map.put(acc.errors, call_id, 1)}
  defp put_error(acc, call_id, _), do: %{acc | errors: Map.put_new(acc.errors, call_id, 0)}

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

  defp earliest(nil, at), do: at
  defp earliest(min, nil), do: min
  defp earliest(min, at), do: min(min, at)
end
