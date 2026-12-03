defmodule Mammatus.Import.Hermes do
  @moduledoc """
  Importer for the Hermes session store.

  `:dir` is the Hermes root (e.g. `D:/Harnesses/Hermes`); the store lives at
  `<dir>/state.db` — a live WAL SQLite holding every session as relational
  rows, opened with `mode: :readonly` and never written. (The
  `request_dump_*.json` files under `sessions/` are only failure snapshots of
  the API request in flight, not a session log, and are ignored.)

  One file holds *many* sessions, so this importer returns `batch.sessions`
  (a list) instead of the usual single `batch.session`. Incremental by
  message id: `messages.id` is a native monotonic sequence, so the byte
  watermark doubles as the high-water id — `bytes_processed` never equals the
  database's byte size, which keeps the file permanently "stale" and every
  scan runs one cheap `WHERE id > ?` tail query. A replaced (shrunken)
  database falls below the watermark and is reimported from scratch.

  Session metadata (title/cwd) is refreshed only for sessions with new
  messages in the batch: a title Hermes sets after a session's last message
  lands late or, for a dead session, never. Flag churn on already-imported
  rows (rewind's `active=0`, compaction) is likewise not tracked — the index
  keeps what happened, not what the context window currently shows.
  """

  @behaviour Mammatus.Import

  import Mammatus.Import

  alias Exqlite.Sqlite3

  @impl true
  def glob, do: "state.db"

  @impl true
  def parse_tail(path, from_id) do
    with {:ok, conn} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, messages} <-
               query(
                 conn,
                 """
                 SELECT id, session_id, role, content, tool_calls, timestamp
                 FROM messages
                 WHERE id > ?1 AND role IN ('user', 'assistant', 'tool')
                 ORDER BY id
                 """,
                 [from_id]
               ),
             {:ok, sessions} <- sessions_for(conn, messages) do
          {:ok, build(path, sessions, messages), high_water(messages, from_id)}
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  defp sessions_for(_conn, []), do: {:ok, []}

  defp sessions_for(conn, messages) do
    ids = messages |> Enum.map(fn [_id, session_id | _] -> session_id end) |> Enum.uniq()
    placeholders = Enum.map_join(ids, ", ", fn _ -> "?" end)

    query(
      conn,
      "SELECT id, title, cwd, started_at, ended_at FROM sessions WHERE id IN (#{placeholders})",
      ids
    )
  end

  defp build(path, session_rows, message_rows) do
    meta =
      Map.new(session_rows, fn [id, title, cwd, started_at, ended_at] ->
        {id,
         %{
           title: title,
           cwd: cwd,
           started_at: seconds_ms(started_at),
           ended_at: seconds_ms(ended_at)
         }}
      end)

    initial = %{messages: [], tool_calls: [], counts: %{}}

    acc =
      Enum.reduce(message_rows, initial, fn [id, session_id, role, content, tool_calls, at],
                                            acc ->
        row(session_id, id, role, content, tool_calls, at, acc, path)
      end)

    sessions =
      Enum.map(acc.counts, fn {session_id, count} ->
        m = Map.get(meta, session_id, %{})

        %{
          id: "hermes:" <> session_id,
          source: "hermes",
          project: m[:cwd],
          title: m[:title],
          started_at: m[:started_at],
          ended_at: m[:ended_at],
          message_count: count,
          file: path
        }
      end)

    %{
      sessions: sessions,
      messages: Enum.reverse(acc.messages),
      tool_calls: Enum.reverse(acc.tool_calls)
    }
  end

  # Assistant "[SILENT]" is Hermes' no-visible-reply marker, not content.
  defp row(_session_id, _id, "user", content, _tool_calls, _at, acc, _path)
       when content in [nil, "", "[SILENT]"],
       do: acc

  defp row(session_id, id, "user", content, _tool_calls, at, acc, _path) do
    put_message(acc, session_id, %{
      session_id: "hermes:" <> session_id,
      seq: id,
      id: nil,
      parent_id: nil,
      type: "user/message",
      role: "user",
      text: cap_text(content),
      at: seconds_ms(at)
    })
  end

  defp row(session_id, id, "assistant", content, tool_calls, at, acc, _path) do
    # An empty-text assistant row can still carry tool_calls worth indexing.
    acc =
      if content in [nil, "", "[SILENT]"] do
        acc
      else
        put_message(acc, session_id, %{
          session_id: "hermes:" <> session_id,
          seq: id,
          id: nil,
          parent_id: nil,
          type: "assistant/message",
          role: "assistant",
          text: cap_text(content),
          at: seconds_ms(at)
        })
      end

    Enum.reduce(decode_tool_calls(tool_calls), acc, fn call, acc ->
      row = %{
        session_id: "hermes:" <> session_id,
        message_seq: id,
        name: call["name"],
        file_path: call["arguments"] |> decode_args() |> anchor_path(),
        is_error: nil
      }

      %{acc | tool_calls: [row | acc.tool_calls]}
    end)
  end

  defp row(session_id, id, "tool", content, _tool_calls, at, acc, _path) do
    if content in [nil, ""] do
      acc
    else
      put_message(acc, session_id, %{
        session_id: "hermes:" <> session_id,
        seq: id,
        id: nil,
        parent_id: nil,
        type: "tool/result",
        role: "tool",
        text: cap_text(content),
        at: seconds_ms(at)
      })
    end
  end

  defp row(_session_id, _id, _role, _content, _tool_calls, _at, acc, _path), do: acc

  defp put_message(acc, session_id, message) do
    %{
      acc
      | messages: [message | acc.messages],
        counts: Map.update(acc.counts, session_id, 1, &(&1 + 1))
    }
  end

  # Hermes' rows are OpenAI-shaped with an extra `call_id` crumb; tolerate
  # both `function.{name,arguments}` and flat `name`/`arguments`.
  defp decode_tool_calls(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, calls} when is_list(calls) ->
        Enum.map(calls, fn call ->
          function = call["function"] || %{}

          %{
            "name" => function["name"] || call["name"],
            "arguments" => function["arguments"] || call["arguments"]
          }
        end)

      _ ->
        []
    end
  end

  defp decode_tool_calls(_), do: []

  defp decode_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} -> decoded
      {:error, _} -> %{}
    end
  end

  defp decode_args(_), do: %{}

  defp high_water([], from_id), do: from_id
  defp high_water(messages, _from_id), do: messages |> List.last() |> hd()

  defp seconds_ms(nil), do: nil
  defp seconds_ms(seconds) when is_number(seconds), do: round(seconds * 1000)
  defp seconds_ms(_), do: nil

  defp query(conn, sql, params) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql),
         :ok <- safe_bind(stmt, params) do
      try do
        Sqlite3.fetch_all(conn, stmt)
      after
        Sqlite3.release(conn, stmt)
      end
    end
  end

  # bind/2 raises ArgumentError on a parameter-count mismatch; a drifted
  # Hermes schema must become a logged skip, never a crash.
  defp safe_bind(stmt, params) do
    Sqlite3.bind(stmt, params)
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end
end
