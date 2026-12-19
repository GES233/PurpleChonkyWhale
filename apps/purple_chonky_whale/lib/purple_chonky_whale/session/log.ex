defmodule PurpleChonkyWhale.Session.Log do
  @moduledoc """
  Session JSONL format, replay, recovery and append operations. Preserves
  legacy v0 disk shape and v1 event identities. The Session process owns
  serialization and must persist before broadcasting or advancing state.
  This module neither owns a process nor emits session events.
  """

  require Logger

  @format_version 1

  # Opening a log never trusts it blindly. Three outcomes, in order of
  # severity:
  #
  #   * a clean log replays exactly as before;
  #   * a *torn trailing line* (a crash in the middle of an append leaves a
  #     half-written last line) is dropped and the file truncated back to the
  #     last complete line — the damage is bounded to the write that was in
  #     flight, and everything before it survives;
  #   * corruption anywhere else cannot be bounded that way: the file is
  #     moved aside to `<path>.corrupt-<ms>` and a fresh log starts, with a
  #     loud error naming both paths. Nothing is deleted, and the session
  #     stays usable instead of bricking the whole composition — a session
  #     that restarts onto a broken log used to take its supervisor (and with
  #     it the composition) down.
  def read_back(path, id, opts) do
    case File.read(path) do
      {:error, :enoent} -> {:ok, new_header(id, opts), [], :v1, false}
      {:error, reason} -> {:error, {:session_unreadable, path, reason}}
      {:ok, ""} -> {:ok, new_header(id, opts), [], :v1, false}
      {:ok, binary} -> parse_log(path, binary, id, opts)
    end
  end

  defp parse_log(path, binary, id, opts) do
    {lines, torn?} =
      case String.split(binary, "\n") do
        segments ->
          case List.last(segments) do
            # the file ends with a newline: every line is complete
            "" -> {Enum.drop(segments, -1), false}
            # no trailing newline: the last line is (probably) incomplete
            _ -> {segments, true}
          end
      end

    case decode_lines(lines, torn?) do
      {:ok, decoded} ->
        classify(decoded, id, opts)

      {:torn, kept, kept_count} ->
        rewrite_prefix(path, Enum.take(lines, kept_count))

        Logger.warning(
          "session log #{path}: dropped a torn trailing line " <>
            "(kept #{kept_count} complete #{if kept_count == 1, do: "line", else: "lines"})"
        )

        classify(kept, id, opts)

      {:corrupt, line_no, message} ->
        quarantine(path, line_no, message, id, opts)
    end
  end

  defp decode_lines(lines, torn?), do: do_decode(lines, torn?, 0, [])

  defp do_decode([], _torn?, _n, acc), do: {:ok, Enum.reverse(acc)}

  defp do_decode([line | rest], torn?, n, acc) do
    case Jason.decode(line) do
      {:ok, value} ->
        do_decode(rest, torn?, n + 1, [value | acc])

      {:error, %Jason.DecodeError{} = error} ->
        # Only the very last line of a file without a trailing newline can be
        # the write that was in flight; anything else is real corruption.
        if torn? and rest == [] do
          {:torn, Enum.reverse(acc), n}
        else
          {:corrupt, n + 1, Exception.message(error)}
        end
    end
  end

  defp classify([], id, opts), do: {:ok, new_header(id, opts), [], :v1, false}

  defp classify([first | rest] = decoded, id, _opts) do
    cond do
      is_map(first) and first["type"] == "session" and first["version"] == @format_version ->
        {:ok, first, Enum.map(rest, &decode_current/1), :v1, true}

      is_map(first) and first["type"] == "session" ->
        {:error, {:unsupported_session_format, first["version"]}}

      true ->
        {header, events} = decode_legacy(decoded, id)
        {:ok, header, events, :v0, true}
    end
  end

  # Keep the bytes of the complete lines verbatim (the decoded maps are for
  # memory; the file is rewritten from the raw lines that parsed).
  defp rewrite_prefix(path, []), do: File.write!(path, "")

  defp rewrite_prefix(path, lines) do
    File.write!(path, Enum.join(lines, "\n") <> "\n")
  end

  defp quarantine(path, line_no, message, id, opts) do
    target = "#{path}.corrupt-#{System.system_time(:millisecond)}"

    case File.rename(path, target) do
      :ok ->
        Logger.error(
          "session log #{path} is corrupt (line #{line_no}: #{message}); " <>
            "moved it to #{target} and started a fresh log"
        )

        {:ok, new_header(id, opts), [], :v1, false}

      {:error, reason} ->
        Logger.error(
          "session log #{path} is corrupt (line #{line_no}: #{message}) and " <>
            "could not be moved aside (#{:file.format_error(reason)}); refusing to append to it"
        )

        {:error, {:corrupt_session_log, path, line_no}}
    end
  end

  defp new_header(id, opts) do
    %{
      "type" => "session",
      "version" => @format_version,
      "id" => to_string(id),
      "created_at" => System.system_time(:millisecond),
      "cwd" => Keyword.get(opts, :cwd, File.cwd!())
    }
  end

  defp decode_legacy(decoded, id) do
    events = Enum.map(decoded, &decode_legacy_event/1)

    header = %{
      "type" => "session",
      "version" => 0,
      "id" => to_string(id),
      "created_at" => (List.first(events) || %{at: System.system_time(:millisecond)}).at,
      "cwd" => File.cwd!()
    }

    {header, events}
  end

  defp decode_current(decoded) do
    %{
      seq: decoded["seq"],
      id: decoded["id"],
      parent_id: decoded["parent_id"],
      type: decode_type(decoded["type"]),
      at: decoded["at"],
      data: decoded["data"] || %{}
    }
  end

  defp decode_legacy_event(decoded) do
    seq = decoded["seq"]

    %{
      seq: seq,
      id: legacy_event_id(seq),
      parent_id: if(seq > 0, do: legacy_event_id(seq - 1), else: nil),
      type: decode_type(decoded["type"]),
      at: decode_legacy_time(decoded["at"]),
      data: decoded["data"] || %{}
    }
  end

  defp decode_legacy_time(at) when is_integer(at), do: at

  defp decode_legacy_time(at) when is_binary(at) do
    at |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)
  end

  def append!(path, event, opts) do
    format = Keyword.fetch!(opts, :format)
    event_line = encode_event(format, event)

    contents =
      case {format, Keyword.fetch!(opts, :persisted?)} do
        {:v1, false} -> Jason.encode!(Keyword.fetch!(opts, :header)) <> "\n" <> event_line
        _ -> event_line
      end

    # `:sync` costs an fsync per event; off by default because a torn last
    # line is repaired on open anyway. Turn it on for a log whose recent tail
    # must survive a machine crash, not just a process crash.
    File.write!(path, contents, write_opts(Keyword.get(opts, :sync, false)))
  end

  defp write_opts(true), do: [:append, :sync]
  defp write_opts(_sync), do: [:append]

  defp encode_event(:v1, event) do
    Jason.encode!(%{
      "seq" => event.seq,
      "id" => event.id,
      "parent_id" => event.parent_id,
      "type" => Atom.to_string(event.type),
      "at" => event.at,
      "data" => event.data
    }) <> "\n"
  end

  defp encode_event(:v0, event) do
    Jason.encode!(%{
      "seq" => event.seq,
      "type" => Atom.to_string(event.type),
      "at" => event.at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "data" => event.data
    }) <> "\n"
  end

  def event_id(:v0, seq), do: legacy_event_id(seq)

  def event_id(:v1, _seq),
    do: "evt_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp legacy_event_id(seq), do: "evt_legacy_#{seq}"

  defp decode_type(type) when is_binary(type) do
    String.to_existing_atom(type)
  rescue
    ArgumentError -> type
  end
end
