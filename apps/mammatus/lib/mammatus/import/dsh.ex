defmodule Mammatus.Import.Dsh do
  @moduledoc """
  Importer for DeepSeek Harness session logs.

  Sessions live at `<root>/<--cwd-slug-->/<session-id>/session.v4.jsonl.zstd`
  — JSONL compressed as a sequence of zstd frames, appended as the session
  grows. Compressed bytes don't map to records, so this importer is
  `offset_strategy: :whole`: any change to the file re-decompresses and
  reparses it from scratch (the indexer drops the file's rows first).

  Decompression uses OTP's built-in `:zstd` (OTP 28+, no NIF to build). A
  file caught mid-write yields its complete frames and drops the torn tail;
  garbage raises, which the caller logs and skips. Events carry a native
  `seq`, so no byte-offset stand-in is needed.

  Indexed: `user/message`, `assistant/message` text parts, `tool/call` and
  `tool/result`; `session` header (id, cwd, createdAt) and `session/title`
  for metadata. Skipped: reasoning parts, system messages, `agent/inbox/*`
  (its spliced user text reappears as a real `user/message`), and step/turn/
  job lifecycle noise. Both main sessions and spawned subagent sessions (same
  layout, `origin: "subagent"` in the header) are indexed flat.
  """

  @behaviour Mammatus.Import

  import Mammatus.Import

  @impl true
  def glob, do: "**/session.v4.jsonl.zstd"

  @impl true
  def offset_strategy, do: :whole

  @impl true
  def parse_tail(path, _from_byte) do
    with {:ok, bin} <- File.read(path),
         {:ok, text} <- decompress(bin) do
      {:ok, build(path, decode_lines(text, path)), byte_size(bin)}
    end
  end

  # `:zstd.decompress/1` returns iodata and tolerates a truncated tail (the
  # incomplete frame is just absent); undecodable input raises.
  defp decompress(bin) do
    {:ok, :zstd.decompress(bin) |> IO.iodata_to_binary()}
  rescue
    e in ErlangError -> {:error, Exception.message(e)}
  end

  defp build(path, events) do
    {header, events} = split_header(events)
    session_id = "dsh:" <> (header["id"] || Path.basename(Path.dirname(path)))

    initial = %{messages: [], tool_calls: [], errors: %{}, title: nil, ended_at: nil}

    acc =
      events
      |> Enum.reduce(initial, fn event, acc -> event(event, acc, session_id) end)
      |> apply_errors()

    session = %{
      id: session_id,
      source: "dsh",
      project: header["cwd"],
      title: acc.title,
      started_at: header["createdAt"],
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

  defp split_header([%{"type" => "session"} = header | rest]), do: {header, rest}
  defp split_header(events), do: {%{}, events}

  defp event(%{"type" => "user/message", "data" => data} = event, acc, session_id) do
    text = parts_to_text(data["content"])

    if text == "" do
      acc
    else
      acc
      |> put_message(%{
        session_id: session_id,
        seq: event["seq"],
        id: data["id"],
        parent_id: nil,
        type: "user/message",
        role: "user",
        text: cap_text(text),
        at: event["time"]
      })
      |> maybe_title(text)
    end
  end

  defp event(%{"type" => "assistant/message", "data" => data} = event, acc, session_id) do
    message = data["message"] || %{}
    # Reasoning and tool-call parts render as ""; tool calls are indexed
    # from the sibling `tool/call` events instead.
    text = parts_to_text(message["content"])

    if text == "" do
      acc
    else
      put_message(acc, %{
        session_id: session_id,
        seq: event["seq"],
        id: message["id"],
        parent_id: nil,
        type: "assistant/message",
        role: "assistant",
        text: cap_text(text),
        at: event["time"]
      })
    end
  end

  defp event(%{"type" => "tool/call", "data" => data} = event, acc, session_id) do
    row = %{
      session_id: session_id,
      message_seq: event["seq"],
      name: data["name"],
      file_path: data["arguments"] |> decode_args() |> anchor_path(),
      is_error: nil,
      call_id: data["callId"]
    }

    %{acc | tool_calls: [row | acc.tool_calls]}
  end

  defp event(%{"type" => "tool/result", "data" => data} = event, acc, session_id) do
    message = data["message"] || %{}

    acc
    |> put_message(%{
      session_id: session_id,
      seq: event["seq"],
      id: message["id"],
      parent_id: nil,
      type: "tool/result",
      role: "tool",
      text: cap_text(parts_to_text(message["content"])),
      at: event["time"]
    })
    |> put_error(message["toolCallId"], message["isError"])
  end

  defp event(%{"type" => "session/title", "data" => data}, acc, _session_id) do
    if is_binary(data["title"]) and data["title"] != "",
      do: %{acc | title: data["title"]},
      else: acc
  end

  defp event(_event, acc, _session_id), do: acc

  defp decode_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} -> decoded
      {:error, _} -> %{}
    end
  end

  defp decode_args(_), do: %{}

  defp put_message(acc, message) do
    %{acc | messages: [message | acc.messages], ended_at: latest(acc.ended_at, message.at)}
  end

  defp put_error(acc, nil, _), do: acc
  defp put_error(acc, call_id, true), do: %{acc | errors: Map.put(acc.errors, call_id, 1)}
  defp put_error(acc, call_id, _), do: %{acc | errors: Map.put_new(acc.errors, call_id, 0)}

  # The explicit `session/title` event wins over the first-user-message
  # fallback; keep whichever the log provides last.
  defp maybe_title(acc, text) do
    if is_nil(acc.title), do: %{acc | title: title_from(text)}, else: acc
  end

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
