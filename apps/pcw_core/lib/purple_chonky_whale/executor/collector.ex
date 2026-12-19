defmodule PurpleChonkyWhale.Executor.Collector do
  @moduledoc """
  Output accumulator shared by the local `PurpleChonkyWhale.Executor.Runner`
  and `Krill.RemoteRunner`.

  Feeds an `PurpleChonkyWhale.Executor.Archive` with raw bytes while keeping a
  bounded head+tail preview, then normalizes line endings, transcodes from the
  target host's OEM codepage (`:auto` detects the local one; an explicit
  encoding uses the remote host's reported codepage) and renders the canonical
  tool output (including `exit status N`).
  """

  alias PurpleChonkyWhale.Executor.NullArchive

  @type t :: %{
          head: binary(),
          tail: binary(),
          total: non_neg_integer(),
          archive_mod: module(),
          archive: term(),
          encoding: nil | String.t()
        }

  @spec start(map() | keyword(), :auto | nil | String.t()) :: t()
  def start(env, encoding \\ :auto) do
    mod = env[:output_archive] || NullArchive
    resolved = resolve_encoding(encoding)

    %{
      head: "",
      tail: "",
      total: 0,
      archive_mod: mod,
      archive: mod.start(env, &decode_archive(resolved, &1)),
      encoding: resolved
    }
  end

  @doc """
  Cap an already-collected output binary the way a port run's output is
  capped: head and tail kept, the middle replaced by a byte count, line
  endings normalized and the result decoded to valid UTF-8.
  """
  @spec cap_output(binary(), pos_integer(), map() | keyword(), :auto | nil | String.t()) ::
          String.t()
  def cap_output(binary, max_bytes, env \\ %{}, encoding \\ :auto) when is_binary(binary) do
    acc = absorb(start(env, encoding), binary, max_bytes)
    saved = acc.archive_mod.finish(acc.archive, "completed")
    body(acc) <> archive_note(acc, saved, byte_size(binary) > max_bytes)
  end

  @spec absorb(t(), binary(), pos_integer()) :: t()
  def absorb(acc, data, max_bytes) when is_binary(data) do
    acc.archive_mod.append(acc.archive, data)
    head_cap = div(max_bytes, 2)
    tail_cap = max_bytes - head_cap

    acc
    |> Map.update!(:total, &(&1 + byte_size(data)))
    |> fill_head(data, head_cap, tail_cap)
  end

  @spec ok(t(), integer(), pos_integer()) :: {:ok, String.t()}
  def ok(acc, status, max_bytes) do
    saved = acc.archive_mod.finish(acc.archive, "exit:#{status}")
    {:ok, render(acc, status) <> archive_note(acc, saved, acc.total > max_bytes)}
  end

  @spec timeout(t(), pos_integer(), pos_integer()) :: {:error, String.t()}
  def timeout(acc, timeout_ms, max_bytes) do
    finish_error(
      acc,
      "timed out after #{timeout_ms}ms; the command was killed",
      "timeout",
      max_bytes
    )
  end

  @spec cancelled(t(), pos_integer()) :: {:error, String.t()}
  def cancelled(acc, max_bytes) do
    finish_error(acc, "cancelled; the command was killed", "cancelled", max_bytes)
  end

  @spec fail(t(), String.t(), pos_integer()) :: {:error, String.t()}
  def fail(acc, message, max_bytes) do
    finish_error(acc, message, "error", max_bytes)
  end

  defp finish_error(acc, message, outcome, max_bytes) do
    text = acc |> body() |> String.trim_trailing("\n")
    saved = acc.archive_mod.finish(acc.archive, outcome)

    {:error,
     if(text == "", do: message, else: message <> "\n" <> text) <>
       archive_note(acc, saved, acc.total > max_bytes)}
  end

  defp archive_note(_acc, nil, _), do: ""
  defp archive_note(_acc, %{complete: true}, false), do: ""
  defp archive_note(acc, saved, _), do: acc.archive_mod.note(saved)

  defp decode_archive(encoding, bytes), do: bytes |> normalize_eol() |> decode(encoding)

  # Fill the head window, then everything past it overflows into the tail.
  defp fill_head(acc, data, head_cap, tail_cap) do
    space = head_cap - byte_size(acc.head)

    cond do
      space <= 0 ->
        push_tail(acc, data, tail_cap)

      byte_size(data) <= space ->
        %{acc | head: acc.head <> data}

      true ->
        <<fill::binary-size(^space), rest::binary>> = data
        push_tail(%{acc | head: acc.head <> fill}, rest, tail_cap)
    end
  end

  defp push_tail(acc, data, tail_cap) do
    combined = acc.tail <> data
    size = byte_size(combined)

    tail =
      if size > tail_cap, do: binary_part(combined, size - tail_cap, tail_cap), else: combined

    %{acc | tail: tail}
  end

  defp body(%{head: "", tail: ""}), do: ""

  defp body(acc) do
    # The head and the tail were kept verbatim; only the elided middle is
    # synthesized. When nothing was dropped the elision is empty and the two
    # halves join with no separator, so the output comes back byte for byte.
    omitted = acc.total - byte_size(acc.head <> acc.tail)
    elision = if omitted > 0, do: elision_marker(omitted, acc.head), else: ""

    (acc.head <> elision <> acc.tail)
    |> normalize_eol()
    |> decode(acc.encoding)
    |> String.trim_trailing("\n")
  end

  # The marker sits on its own line, so it never glues onto the text before it
  # (there is no such text when the head is empty).
  defp elision_marker(omitted, ""), do: "... (#{omitted} bytes omitted) ...\n"
  defp elision_marker(omitted, _head), do: "\n... (#{omitted} bytes omitted) ...\n"

  defp normalize_eol(text), do: String.replace(text, "\r\n", "\n")

  # Tool output is persisted as JSON, so it must be valid UTF-8 — but a
  # console program does not necessarily write UTF-8: on Windows it writes
  # in the OEM codepage (`chcp`'s answer; CP936 on a zh-CN machine, CP437
  # on a Western one). Valid UTF-8 passes through untouched; anything else
  # is transcoded from the system codepage when one is known, and only
  # bytes that no interpretation accepts become U+FFFD.
  defp decode(binary, encoding), do: decode_as(binary, encoding)

  @doc false
  # The decoding decision with the codepage given explicitly — kept public
  # so the test suite can exercise pages this machine does not use.
  def decode_as(binary, encoding) do
    if String.valid?(binary), do: binary, else: transcode(binary, encoding)
  end

  defp transcode(binary, nil), do: scrub(binary)

  defp transcode(binary, encoding) do
    # use_utf_replacement replaces a byte no mapping accepts with U+FFFD
    # and carries on, so this never fails.
    Codepagex.to_string!(binary, encoding, Codepagex.use_utf_replacement())
  end

  defp resolve_encoding(:auto), do: fallback_encoding()
  defp resolve_encoding(encoding), do: encoding

  # The fallback is the OEM codepage, asked of `chcp` once and cached. POSIX
  # locales other than UTF-8 are legacy enough that scrubbing is the honest
  # answer there.
  defp fallback_encoding do
    case :os.type() do
      {:win32, _} -> cached(:codepage, &detect_codepage/0)
      _posix -> nil
    end
  end

  defp cached(key, fun) do
    case :persistent_term.get({__MODULE__, key}, :unknown) do
      :unknown ->
        value = fun.()
        :persistent_term.put({__MODULE__, key}, value)
        value

      value ->
        value
    end
  end

  @doc false
  # `chcp` prints the active code page, localized ("Active code page: 936" /
  # "活动代码页: 936") — the digits are the reliable part. A page with no
  # compiled table (65001/UTF-8 among them) means no transcoding.
  def detect_codepage do
    case :os.type() do
      {:win32, _} -> do_detect_codepage()
      _posix -> nil
    end
  end

  defp do_detect_codepage do
    with exe when is_binary(exe) <-
           System.find_executable("chcp.com") || System.find_executable("chcp"),
         {output, 0} <- System.cmd(exe, [], stderr_to_stdout: true),
         [digits] <- Regex.run(~r/\d+/, output),
         {number, ""} <- Integer.parse(digits) do
      codepage_name(number)
    else
      _other -> nil
    end
  rescue
    _exception -> nil
  end

  defp codepage_name(number) do
    Enum.find(
      ["VENDORS/MICSFT/WINDOWS/CP#{number}", "VENDORS/MICSFT/PC/CP#{number}"],
      &(&1 in compiled_codepages())
    )
  end

  defp compiled_codepages, do: cached(:codepages, &Codepagex.encoding_list/0)

  # The last resort for bytes no interpretation accepts. Both error kinds
  # consume one offending byte and carry on — `:incomplete` is not treated
  # as "the end", because the byte stream can be spliced mid-character where
  # the head meets the tail, and stopping there would drop the tail.
  defp scrub(binary), do: binary |> scrub([]) |> IO.iodata_to_binary()

  defp scrub(<<>>, acc), do: Enum.reverse(acc)

  defp scrub(binary, acc) do
    case :unicode.characters_to_binary(binary, :utf8, :utf8) do
      converted when is_binary(converted) ->
        Enum.reverse([converted | acc])

      {:incomplete, converted, <<_bad, rest::binary>>} ->
        scrub(rest, ["\uFFFD", converted | acc])

      {:error, converted, <<_bad, rest::binary>>} ->
        scrub(rest, ["\uFFFD", converted | acc])

      {:incomplete, converted, <<>>} ->
        Enum.reverse([converted | acc])

      {:error, converted, <<>>} ->
        Enum.reverse([converted | acc])
    end
  end

  ## Rendering

  defp render(acc, status), do: settle(body(acc), status)

  defp settle("", 0), do: "(no output)"
  defp settle(text, 0), do: text
  defp settle("", status), do: "exit status #{status}"
  defp settle(text, status), do: text <> "\nexit status #{status}"
end
