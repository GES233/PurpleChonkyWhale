defmodule Mammatus.Tools.Sessions do
  @moduledoc "The `history_sessions` tool: list past sessions, summaries only."

  @behaviour PurpleChonkyWhale.Tool

  alias Mammatus.{Indexer, Query, Tools}

  @impl true
  def schema do
    %{
      name: "history_sessions",
      description:
        "List your past sessions, most recent first: id, source, project, title, " <>
          "time range, message count, and the raw log file. Summaries only — use " <>
          "history_search to find content, history_read to open a window.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "source" => %{
            "type" => "string",
            "description" => "Restrict to one source: harness, kimi, codex, claude."
          },
          "project" => %{"type" => "string", "description" => "Restrict to one project dir."},
          "after" => %{
            "type" => "integer",
            "description" => "Only sessions started at/after this unix-ms timestamp."
          },
          "before" => %{
            "type" => "integer",
            "description" => "Only sessions started at/before this unix-ms timestamp."
          },
          "limit" => %{"type" => "integer", "description" => "Max sessions. Default 20."}
        }
      }
    }
  end

  @impl true
  def capabilities, do: [:memory]

  @impl true
  def execute(args, env) do
    with {:ok, store, sources} <- Tools.fetch_history(env),
         :ok <- Indexer.ensure_fresh(store, sources),
         {:ok, sessions} <-
           Query.sessions(store,
             source: args["source"],
             project: args["project"],
             after: args["after"],
             before: args["before"],
             limit: args["limit"] || 20
           ) do
      {:ok, render(sessions)}
    end
  end

  defp render([]), do: "No past sessions found."

  defp render(sessions) do
    lines =
      Enum.map(sessions, fn s ->
        "- #{s.session_id} [#{s.source}] #{Tools.format_at(s.started_at)}" <>
          "\n  #{s.title || "(untitled)"} — #{s.project || "unknown project"}" <>
          ", #{s.message_count} messages\n  #{s.file}"
      end)

    "#{length(sessions)} session(s):\n\n" <> Enum.join(lines, "\n")
  end
end
