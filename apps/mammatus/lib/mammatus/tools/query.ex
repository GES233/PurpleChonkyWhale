defmodule Mammatus.Tools.Query do
  @moduledoc "The `history_query` tool: read-only SQL against the history index."

  @behaviour PurpleChonkyWhale.Tool

  alias Mammatus.{Indexer, Query, Tools}

  @impl true
  def schema do
    %{
      name: "history_query",
      description:
        "Run a read-only SQL query (SELECT/WITH/EXPLAIN, single statement) against " <>
          "the history index. Tables: sessions(id, source, project, title, started_at, " <>
          "ended_at, message_count, file), messages(session_id, seq, id, parent_id, " <>
          "type, role, text, at), tool_calls(session_id, message_seq, name, file_path, " <>
          "is_error), messages_fts(session_id, seq, text; full-text). Capped at 500 " <>
          "rows; text cells truncate at 2000 bytes. Prefer history_search and " <>
          "history_read for ordinary lookup; use this for aggregation across sessions.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "sql" => %{"type" => "string", "description" => "One read-only SQL statement."}
        },
        "required" => ["sql"]
      }
    }
  end

  @impl true
  def capabilities, do: [:memory]

  @impl true
  def execute(args, env) do
    with {:ok, store, sources} <- Tools.fetch_history(env),
         :ok <- Indexer.ensure_fresh(store, sources),
         {:ok, result} <- Query.query(store, args["sql"]) do
      {:ok, render(result)}
    end
  end

  defp render(%{columns: columns, rows: rows, truncated: truncated}) do
    header = Enum.join(columns, " | ")

    body =
      Enum.map_join(rows, "\n", fn row ->
        Enum.map_join(row, " | ", &to_cell/1)
      end)

    suffix = if truncated, do: "\n…[truncated at 500 rows]", else: ""

    "#{length(rows)} row(s)\n#{header}\n#{body}#{suffix}"
  end

  defp to_cell(nil), do: "NULL"
  defp to_cell(cell) when is_binary(cell), do: cell
  defp to_cell(cell), do: inspect(cell)
end
