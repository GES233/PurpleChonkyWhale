defmodule Mammatus.Import do
  @moduledoc """
  Importer behaviour and shared JSONL plumbing.

  Every source (the harness's own `session-*.jsonl`, kimi-code's wire logs,
  codex rollouts, claude transcripts, DSH's zstd-compressed v4 logs) maps onto
  one lossy common model — sessions, messages, tool calls — rather than
  growing per-provider side tables. Provider-specific crumbs that don't fit
  the common model are dropped on purpose.

  Most importers only see the *new tail* of a file: `parse_tail/2` is called
  with the byte offset the index has already consumed and must return the
  offset up to which it consumed. The shared `read_lines/2` handles partial
  trailing lines (a line still being written is left for the next pass).
  Importers whose file bytes don't map to records (`offset_strategy/0 ==
  :whole`, e.g. zstd frames) reparse the whole file on every change instead —
  cheap at session-log sizes, and always consistent.
  """

  require Logger

  @typedoc "One parsed message row, keyed as in the `messages` table."
  @type message :: %{
          session_id: String.t(),
          seq: non_neg_integer(),
          id: String.t() | nil,
          parent_id: String.t() | nil,
          type: String.t(),
          role: String.t() | nil,
          text: String.t(),
          at: integer() | nil
        }

  @type batch :: %{
          optional(:sessions) => [map()],
          optional(:session) => map(),
          required(:messages) => [message()],
          required(:tool_calls) => [map()]
        }

  @doc "Glob pattern (relative to the source's `:dir`) selecting log files."
  @callback glob() :: String.t()

  @doc """
  Parses the unconsumed tail of `path`, starting at byte `from_byte`.

  Returns `{:ok, batch, new_byte}` where `new_byte` is the offset up to which
  the file was consumed, or `{:error, reason}`. A batch's session map carries
  best-effort metadata; `nil` fields are left to earlier batches
  (`COALESCE` on upsert).

  Importers with `offset_strategy/0 == :whole` ignore `from_byte` (the indexer
  always passes 0 and drops the file's rows first) and return the file's
  current byte size as `new_byte` — the watermark then only detects change.
  """
  @callback parse_tail(path :: String.t(), from_byte :: non_neg_integer()) ::
              {:ok, batch(), non_neg_integer()} | {:error, term()}

  @doc """
  How the importer consumes a file: `:tail` (default) resumes at the byte
  watermark; `:whole` reparses the entire file on every change — for framed or
  compressed formats whose bytes don't map to records (e.g. zstd).
  """
  @callback offset_strategy() :: :tail | :whole

  @optional_callbacks offset_strategy: 0

  @doc """
  Sets up a tail-reading importer.

  The using module must define `build(path, events, from_byte)`. This macro
  supplies the common `parse_tail/2` (read the new tail, then build a batch),
  imports the shared accumulator helpers, and aliases `Mammatus.Import.Acc`.
  Importers with another input shape (compressed or SQLite sources) declare
  the behaviour and import what they need themselves.
  """
  defmacro __using__(_opts) do
    quote do
      @behaviour Mammatus.Import

      import Mammatus.Import
      import Mammatus.Import.Acc, only: [apply_errors: 1, put_message: 2]

      alias Mammatus.Import.Acc

      @impl true
      def parse_tail(path, from_byte) do
        with {:ok, events, new_byte} <- read_lines(path, from_byte) do
          {:ok, build(path, events, from_byte), new_byte}
        end
      end
    end
  end

  @doc "Importer module for a source type."
  def module_for(:harness), do: Mammatus.Import.Harness
  def module_for(:kimi), do: Mammatus.Import.Kimi
  def module_for(:codex), do: Mammatus.Import.Codex
  def module_for(:claude), do: Mammatus.Import.Claude
  def module_for(:dsh), do: Mammatus.Import.Dsh
  def module_for(:hermes), do: Mammatus.Import.Hermes

  def module_for(other),
    do: raise(ArgumentError, "unknown history source type: #{inspect(other)}")

  @doc "Offset strategy of an importer module (`:tail` unless it says otherwise)."
  def offset_strategy(module) do
    if function_exported?(module, :offset_strategy, 0), do: module.offset_strategy(), else: :tail
  end

  @doc """
  Reads `path` from `from_byte`, returning complete newline-terminated lines
  as `{byte_offset, decoded_event}` pairs plus the consumed byte offset.

  The per-line byte offset doubles as a stable, monotonic `seq` for formats
  that lack a native sequence number (kimi, claude): it survives incremental
  tail parses, which a per-batch line counter would not.

  `:rewind` means the file shrank below the watermark (rewritten or
  truncated) — the caller must drop the file's rows and reparse from 0.
  Undecodable JSON lines are logged and skipped, never fatal: session logs
  are a dirty data source and partial failure must not block the rest.
  """
  @spec read_lines(Path.t(), non_neg_integer()) ::
          {:ok, [{non_neg_integer(), map()}], non_neg_integer()} | :rewind | {:error, term()}
  def read_lines(path, from_byte) do
    stat = File.stat!(path, time: :posix)
    size = stat.size

    cond do
      size < from_byte ->
        :rewind

      size == from_byte ->
        {:ok, [], from_byte}

      true ->
        {:ok, io} = File.open(path, [:read, :raw, :binary])
        result = read_lines_from(io, from_byte, size - from_byte, path)
        File.close(io)
        result
    end
  rescue
    e in File.Error -> {:error, Exception.message(e)}
  end

  defp read_lines_from(io, from_byte, len, path) do
    case :file.pread(io, from_byte, len) do
      {:ok, bin} ->
        {lines, consumed} = split_complete_lines(bin, from_byte)
        {:ok, decode_offset_lines(lines, path), from_byte + consumed}

      :eof ->
        {:ok, [], from_byte}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  @doc """
  Decodes a whole JSONL binary — for importers that produce the bytes
  themselves (compressed formats) instead of seeking into the raw file. An
  incomplete trailing line is dropped; undecodable lines are logged and
  skipped, never fatal.
  """
  @spec decode_lines(binary(), Path.t()) :: [map()]
  def decode_lines(bin, path) when is_binary(bin) do
    {lines, _consumed} = split_complete_lines(bin, 0)

    lines
    |> decode_offset_lines(path)
    |> Enum.map(fn {_offset, event} -> event end)
  end

  defp decode_offset_lines(lines, path) do
    Enum.flat_map(lines, fn
      {_offset, ""} ->
        []

      {offset, line} ->
        case Jason.decode(line) do
          {:ok, event} ->
            [{offset, event}]

          {:error, _} ->
            Logger.warning("mammatus: skipping undecodable line in #{path}")
            []
        end
    end)
  end

  # A log being appended to can end mid-line; the partial tail stays
  # unconsumed so the next pass sees it whole.
  defp split_complete_lines(bin, from_byte) do
    if String.ends_with?(bin, "\n") do
      {offset_lines(String.split(bin, "\n", trim: true), from_byte, []), byte_size(bin)}
    else
      parts = String.split(bin, "\n")
      {partial, complete} = List.pop_at(parts, -1)
      {offset_lines(complete, from_byte, []), byte_size(bin) - byte_size(partial)}
    end
  end

  defp offset_lines([line | rest], offset, acc) do
    offset_lines(rest, offset + byte_size(line) + 1, [{offset, line} | acc])
  end

  defp offset_lines([], _offset, acc), do: Enum.reverse(acc)

  @doc "Parses an ISO8601 timestamp to unix milliseconds; `nil` on failure."
  def iso8601_to_ms(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  def iso8601_to_ms(_), do: nil

  @doc "Truncates indexed text, noting the cut — the raw log keeps the rest."
  @text_cap 10_000
  def cap_text(text) when is_binary(text) do
    if byte_size(text) > @text_cap do
      binary_part(text, 0, @text_cap) <> "\n…[truncated, #{byte_size(text)} bytes total]"
    else
      text
    end
  end

  @doc "Joins the text parts of a content-part list; images become a placeholder."
  def parts_to_text(parts) when is_list(parts) do
    Enum.map_join(parts, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => "input_text", "text" => text} -> text
      %{"type" => "output_text", "text" => text} -> text
      %{"type" => "think", "think" => _} -> ""
      %{"type" => image} when image in ["image", "image_url"] -> "[image]"
      _ -> ""
    end)
    |> String.trim()
  end

  def parts_to_text(text) when is_binary(text), do: text
  def parts_to_text(_), do: ""

  @doc "First 80 chars of the first user message make a session title."
  def title_from(text) when is_binary(text) do
    text = String.trim(text)

    if String.length(text) > 80 do
      String.slice(text, 0, 80) <> "…"
    else
      text
    end
  end

  @doc "Best-effort path anchor out of a tool call's arguments."
  def anchor_path(input) when is_map(input) do
    input["file_path"] || input["path"] || input["filePath"]
  end

  def anchor_path(_), do: nil
end
