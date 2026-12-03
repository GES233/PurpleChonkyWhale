defmodule Mammatus.Tools.Read do
  @moduledoc "The `history_read` tool: a verbatim window of one past session."

  @behaviour PurpleChonkyWhale.Tool

  alias Mammatus.{Indexer, Query, Tools}

  @impl true
  def schema do
    %{
      name: "history_read",
      description:
        "Read a verbatim window of events from one past session. Windows are capped " <>
          "at 200 events; page with from_seq/to_seq. Long tool outputs are truncated " <>
          "in the index — for the full raw record, read the session file itself " <>
          "(its path comes from history_sessions).",
      parameters: %{
        "type" => "object",
        "properties" => %{
          "session_id" => %{
            "type" => "string",
            "description" => "Session id from history_search or history_sessions."
          },
          "from_seq" => %{
            "type" => "integer",
            "description" => "First seq to read (default 0)."
          },
          "to_seq" => %{
            "type" => "integer",
            "description" => "Last seq to read (default from_seq + 49)."
          }
        },
        "required" => ["session_id"]
      }
    }
  end

  @impl true
  def capabilities, do: [:memory]

  @impl true
  def execute(args, env) do
    from_seq = args["from_seq"] || 0
    to_seq = args["to_seq"] || from_seq + 49

    with {:ok, store, sources} <- Tools.fetch_history(env),
         :ok <- Indexer.ensure_fresh(store, sources),
         {:ok, %{events: events, window: window}} <-
           Query.read(store, args["session_id"], from_seq, to_seq) do
      {:ok, render(args["session_id"], events, window)}
    end
  end

  defp render(session_id, [], _window) do
    "No events found in session #{session_id} for that window."
  end

  defp render(session_id, events, {from_seq, to_seq}) do
    body =
      Enum.map_join(events, "\n", fn e ->
        "[#{e.seq}] #{e.role || e.type} (#{Tools.format_at(e.at)})\n#{e.text}"
      end)

    "Session #{session_id}, seq #{from_seq}–#{to_seq} " <>
      "(#{length(events)} events):\n\n" <> body
  end
end
