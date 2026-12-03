defmodule Mammatus.Tools.Search do
  @moduledoc "The `history_search` tool: full-text search over past sessions."

  @behaviour PurpleChonkyWhale.Tool

  alias Mammatus.{Indexer, Query, Tools}

  @impl true
  def schema do
    %{
      name: "history_search",
      description:
        "Search your past sessions — what was discussed, decided, or built before. " <>
          "Returns ranked snippets with session ids and sequence numbers. " <>
          "Follow up a promising hit with history_read on a window around its seq. " <>
          "Never pull entire sessions; search first, then read a window.",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "FTS5 query: plain words, \"phrases\", OR, NEAR. Plain words work."
          },
          "limit" => %{"type" => "integer", "description" => "Max hits. Default 20."},
          "source" => %{
            "type" => "string",
            "description" => "Restrict to one source: harness, kimi, codex, claude, dsh, hermes."
          }
        },
        "required" => ["query"]
      }
    }
  end

  @impl true
  def capabilities, do: [:memory]

  @impl true
  def execute(args, env) do
    with {:ok, store, sources} <- Tools.fetch_history(env),
         :ok <- Indexer.ensure_fresh(store, sources),
         {:ok, hits} <-
           Query.search(store, args["query"],
             limit: args["limit"] || 20,
             source: args["source"]
           ) do
      {:ok, render(hits, args["query"])}
    end
  end

  defp render([], query), do: "No past sessions match #{inspect(query)}."

  defp render(hits, query) do
    lines =
      Enum.map(hits, fn hit ->
        "- #{hit.session_id}##{hit.seq} [#{hit.source}] #{Tools.format_at(hit.at)}" <>
          "\n  #{hit.title || "(untitled)"} — #{hit.project || "unknown project"}" <>
          "\n  #{hit.role}: #{hit.snippet}"
      end)

    "#{length(hits)} hit(s) for #{inspect(query)}:\n\n" <> Enum.join(lines, "\n")
  end
end
