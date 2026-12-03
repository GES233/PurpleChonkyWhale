defmodule Mammatus.Query do
  @moduledoc """
  Read-only retrieval API over the history index.

  Every function here is a plain function over a `Mammatus.Store` pid. The
  whole module shares one discipline: results are bounded *here*, not left to
  the caller — a search returns ranked snippets, a read returns a capped
  window, and the raw-SQL escape hatch steps at most `@max_rows` rows with
  cell text truncated. SQLite rarely loses information but overfetches
  happily; these caps are the token budget.

  The raw-SQL path is read-only twice over: `readonly_guard/1` rejects
  anything not starting with SELECT/WITH/EXPLAIN (statement *head*, never a
  full-string keyword scan — a string literal containing `REPLACE` is a legal
  part of a SELECT), and the store additionally runs it under a SQLite
  authorizer that denies all mutation at the engine level.
  """

  alias Mammatus.Store

  @default_limit 20
  @max_window 200
  @max_rows 500
  @cell_cap 2_000

  @doc """
  FTS5 full-text search over message text. Returns ranked snippets.

  Routing (a small subset of what Hermes' `hermes_state_search` does): a query
  containing CJK characters goes straight to the trigram index — unicode61
  treats a CJK run as one token, so the base index can only ever match it
  whole. A Latin query tries the base index first (BM25 word ranking is
  better there) and retries the trigram index on a zero-result miss
  (unicode61 also doesn't split Latin–CJK boundaries like "修改youer服务端").
  Short tokens (< 3 chars) produce no trigrams and silently miss, so either
  route falls through to a substring LIKE scan over canonical rows.
  """
  @spec search(GenServer.server(), String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def search(store, query, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    source = Keyword.get(opts, :source)

    if cjk?(query) do
      with {:ok, []} <- tri_search(store, query, limit, source) do
        like_search(store, query, limit, source)
      end
    else
      with {:ok, []} <- fts_search(store, query, limit, source),
           {:ok, []} <- tri_search(store, query, limit, source) do
        like_search(store, query, limit, source)
      end
    end
  end

  defp fts_search(store, query, limit, source) do
    case Store.query(store, fts_sql("messages_fts", source), fts_params(query, source, limit)) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, &hit/1)}

      {:error, _} ->
        # The model's query may not be valid FTS5 syntax; fall back to a
        # conjunction of quoted plain words.
        sql = fts_sql("messages_fts", source)
        params = fts_params(sanitize_fts(query), source, limit)

        case Store.query(store, sql, params) do
          {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &hit/1)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # The trigram route always searches quoted tokens — FTS operators are
  # meaningless against a substring index.
  defp tri_search(store, query, limit, source) do
    sql = fts_sql("messages_fts_tri", source)
    params = fts_params(sanitize_fts(query), source, limit)

    case Store.query(store, sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &hit/1)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Last resort: substring scan over canonical rows. Terms AND together, like
  # FTS5's implicit conjunction. Unindexed (no FTS involved), so it works for
  # any token length; the table is message-sized, so this stays cheap.
  defp like_search(store, query, limit, source) do
    terms = String.split(query, ~r/\s+/, trim: true)

    if terms == [] do
      {:ok, []}
    else
      clauses = Enum.map_join(terms, " AND ", fn _ -> "m.text LIKE ? ESCAPE '\\'" end)
      source_clause = if source, do: " AND s.source = ?", else: ""

      sql = """
      SELECT m.session_id, m.seq,
             substr(m.text, max(1, instr(m.text, ?) - 40), 160) AS snippet,
             m.role, m.at, s.source, s.project, s.title
      FROM messages m
      JOIN sessions s ON s.id = m.session_id
      WHERE #{clauses}#{source_clause}
      ORDER BY m.at DESC
      LIMIT ?
      """

      params =
        [hd(terms) | Enum.map(terms, &"%#{escape_like(&1)}%")] ++
          List.wrap(source) ++ [limit]

      case Store.query(store, sql, params) do
        {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &hit/1)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # FTS5 rejects aliases in MATCH/snippet: name the table itself.
  defp fts_sql(table, source) do
    source_clause = if source, do: " AND s.source = ?", else: ""

    """
    SELECT #{table}.session_id, #{table}.seq,
           snippet(#{table}, 2, '', '', ' … ', 24) AS snippet,
           m.role, m.at, s.source, s.project, s.title
    FROM #{table}
    JOIN messages m ON m.session_id = #{table}.session_id AND m.seq = #{table}.seq
    JOIN sessions s ON s.id = #{table}.session_id
    WHERE #{table} MATCH ?#{source_clause}
    ORDER BY rank
    LIMIT ?
    """
  end

  defp fts_params(query, source, limit), do: [query] ++ List.wrap(source) ++ [limit]

  defp hit([session_id, seq, snippet, role, at, source, project, title]) do
    %{
      session_id: session_id,
      seq: seq,
      snippet: snippet,
      role: role,
      at: at,
      source: source,
      project: project,
      title: title
    }
  end

  defp sanitize_fts(query) do
    query
    |> String.split(~r/\s+/, trim: true)
    |> Enum.map_join(" AND ", &~s("#{String.replace(&1, "\"", "")}"))
    |> case do
      "" -> ~s("")
      sanitized -> sanitized
    end
  end

  defp escape_like(term) do
    term
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  # Unified ideographs + extensions, CJK symbols, kana, hangul.
  @cjk_re ~r/[\x{3400}-\x{4DBF}\x{4E00}-\x{9FFF}\x{3000}-\x{303F}\x{3040}-\x{30FF}\x{AC00}-\x{D7AF}]/u
  defp cjk?(text), do: Regex.match?(@cjk_re, text)

  @doc "Lists sessions, most recent first. Summaries only — no message text."
  @spec sessions(GenServer.server(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def sessions(store, opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)

    {where, params} =
      [
        {"source = ?", Keyword.get(opts, :source)},
        {"project = ?", Keyword.get(opts, :project)},
        {"started_at >= ?", Keyword.get(opts, :after)},
        {"started_at <= ?", Keyword.get(opts, :before)}
      ]
      |> Enum.reject(fn {_clause, value} -> is_nil(value) end)
      |> Enum.unzip()

    where_sql = if where == [], do: "", else: " WHERE " <> Enum.join(where, " AND ")

    sql =
      "SELECT id, source, project, title, started_at, ended_at, message_count, file " <>
        "FROM sessions" <> where_sql <> " ORDER BY started_at DESC LIMIT ?"

    case Store.query(store, sql, params ++ [limit]) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [id, source, project, title, started_at, ended_at, count, file] ->
           %{
             session_id: id,
             source: source,
             project: project,
             title: title,
             started_at: started_at,
             ended_at: ended_at,
             message_count: count,
             file: file
           }
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Reads a verbatim window of events from one session, capped at
  #{@max_window} rows per call; page with `from_seq`/`to_seq`.
  """
  @spec read(GenServer.server(), String.t(), integer(), integer()) ::
          {:ok, map()} | {:error, term()}
  def read(store, session_id, from_seq, to_seq) do
    to_seq = min(to_seq, from_seq + @max_window - 1)

    sql = """
    SELECT seq, role, type, text, at FROM messages
    WHERE session_id = ? AND seq >= ? AND seq <= ?
    ORDER BY seq
    """

    case Store.query(store, sql, [session_id, from_seq, to_seq]) do
      {:ok, %{rows: rows}} ->
        events =
          Enum.map(rows, fn [seq, role, type, text, at] ->
            %{seq: seq, role: role, type: type, text: text, at: at}
          end)

        {:ok, %{session_id: session_id, events: events, window: {from_seq, to_seq}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Runs a read-only SQL query against the index (tables: `sessions`,
  `messages`, `tool_calls`, `messages_fts`).

  At most #{@max_rows} rows are returned (`truncated: true` marks the cut)
  and text cells are capped at #{@cell_cap} bytes.
  """
  @spec query(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def query(store, sql) do
    with :ok <- readonly_guard(sql) do
      case Store.query(store, sql, [], max_rows: @max_rows + 1, read_only: true) do
        {:ok, %{columns: columns, rows: rows}} ->
          {rows, truncated} =
            if length(rows) > @max_rows do
              {Enum.take(rows, @max_rows), true}
            else
              {rows, false}
            end

          {:ok, %{columns: columns, rows: Enum.map(rows, &cap_cells/1), truncated: truncated}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Admits only single statements starting with SELECT / WITH / EXPLAIN.

  Head-based on purpose: scanning the whole string for write keywords would
  reject legal queries whose *string literals* mention them. A semicolon is
  tolerated only as the final character.
  """
  @spec readonly_guard(String.t()) :: :ok | {:error, String.t()}
  def readonly_guard(sql) when is_binary(sql) do
    trimmed = String.trim_leading(sql)

    cond do
      not Regex.match?(~r/^(select|with|explain)\b/i, trimmed) ->
        {:error, "read-only: only SELECT / WITH / EXPLAIN statements are allowed"}

      trimmed |> String.trim_trailing() |> String.trim_trailing(";") |> String.contains?(";") ->
        {:error, "read-only: a single statement per query"}

      true ->
        :ok
    end
  end

  defp cap_cells(row) do
    Enum.map(row, fn
      cell when is_binary(cell) ->
        if byte_size(cell) > @cell_cap do
          binary_part(cell, 0, @cell_cap) <> "…"
        else
          cell
        end

      cell ->
        cell
    end)
  end
end
