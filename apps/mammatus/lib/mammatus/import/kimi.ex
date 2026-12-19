defmodule Mammatus.Import.Kimi do
  @moduledoc """
  Importer for kimi-code session wire logs.

  Sessions live at `<root>/wd_*/session_<uuid>/agents/main/wire.jsonl`, with
  metadata (title, cwd, timestamps) in the sibling `<session_dir>/state.json`
  — read only on a from-scratch parse. The wire log has no native sequence
  number, so `seq` is each line's byte offset (see `Mammatus.Import`).

  Indexed: `turn.prompt` (user), `content.part` text parts (assistant) and
  `tool.call` / `tool.result` loop events. Skipped: think parts, metadata and
  lifecycle noise (`step.*`, `usage.record`, `mcp.tools_discovered`, …).
  """

  use Mammatus.Import

  @impl true
  def glob, do: "**/agents/main/wire.jsonl"

  defp build(path, events, from_byte) do
    meta = if from_byte == 0, do: state_meta(path), else: %{}

    initial = Acc.new()

    acc =
      events
      |> Enum.reduce(initial, fn {offset, event}, acc -> event(offset, event, acc, path) end)
      |> apply_errors()

    session = %{
      id: session_id(path),
      source: "kimi",
      project: meta["cwd"],
      title: meta["title"] || acc.title,
      started_at: meta["createdAt"],
      ended_at: acc.ended_at,
      message_count: length(acc.messages),
      file: path
    }

    Acc.finish(acc, session)
  end

  defp session_id(path) do
    # .../wd_*/session_<uuid>/agents/main/wire.jsonl
    "kimi:" <> (path |> Path.dirname() |> Path.dirname() |> Path.dirname() |> Path.basename())
  end

  defp state_meta(path) do
    state_path =
      path |> Path.dirname() |> Path.dirname() |> Path.dirname() |> Path.join("state.json")

    with {:ok, bin} <- File.read(state_path),
         {:ok, meta} <- Jason.decode(bin) do
      meta
    else
      _ -> %{}
    end
  end

  defp event(
         offset,
         %{"type" => "turn.prompt", "origin" => %{"kind" => "user"}} = event,
         acc,
         path
       ) do
    text = parts_to_text(event["input"])

    acc
    |> put_message(%{
      session_id: session_id(path),
      seq: offset,
      id: nil,
      parent_id: nil,
      type: "user/message",
      role: "user",
      text: cap_text(text),
      at: event["time"]
    })
    |> maybe_title(text)
  end

  defp event(
         offset,
         %{"type" => "context.append_loop_event", "event" => inner} = outer,
         acc,
         path
       ) do
    loop_event(offset, inner, outer["time"], acc, path)
  end

  defp event(_offset, _event, acc, _path), do: acc

  defp loop_event(
         offset,
         %{"type" => "content.part", "part" => %{"type" => "text"} = part} = ev,
         at,
         acc,
         path
       ) do
    put_message(acc, %{
      session_id: session_id(path),
      seq: offset,
      id: ev["uuid"],
      parent_id: nil,
      type: "assistant/message",
      role: "assistant",
      text: cap_text(part["text"] || ""),
      at: at
    })
  end

  defp loop_event(offset, %{"type" => "tool.call"} = ev, _at, acc, path) do
    row = %{
      session_id: session_id(path),
      message_seq: offset,
      name: ev["name"],
      file_path: anchor_path(ev["args"] || %{}),
      is_error: nil,
      call_id: ev["toolCallId"]
    }

    %{acc | tool_calls: [row | acc.tool_calls]}
  end

  defp loop_event(offset, %{"type" => "tool.result"} = ev, at, acc, path) do
    result = ev["result"] || %{}

    acc
    |> put_message(%{
      session_id: session_id(path),
      seq: offset,
      id: ev["uuid"],
      parent_id: ev["parentUuid"],
      type: "tool/result",
      role: "tool",
      text: cap_text(parts_to_text(result["output"] || result["content"])),
      at: at
    })
    |> Acc.put_error(ev["toolCallId"], result["isError"])
  end

  defp loop_event(_offset, _event, _at, acc, _path), do: acc

  defp maybe_title(acc, text) do
    if is_nil(acc.title) and text != "", do: %{acc | title: title_from(text)}, else: acc
  end
end
