defmodule PurpleChonkyWhale.Executor.OutputArchive do
  @moduledoc """
  Session-owned command output files, independent of the runner scratch dir.

  A small monitored writer receives the same bytes as the bounded head/tail
  preview. Raw bytes are spooled before preview truncation, then decoded as a
  whole into UTF-8 on completion (including timeout and runner death). This
  preserves multibyte characters split across port messages. The writer is
  not linked to the runner: cancellation keeps already-received output.

  `output/start` records paths before execution and `output/end` records the
  outcome. A VM crash can leave the raw file and start event without an end;
  that is partial output, never a claimed complete result. Files live as long
  as the session storage; no TTL or automatic deletion is imposed.

  Spooling is bounded at 64 MiB per call by default (`:max_saved_output_bytes`
  in the trusted tool env). Exceeding the limit or an I/O error is explicit
  in the result and event. Commands still execute if archiving is unavailable.
  Final decoding allocates at most the configured archive bound, not an
  unbounded command output. Direct runners without a session retain the old
  preview-only behavior.
  """

  use GenServer
  @behaviour PurpleChonkyWhale.Executor.Archive
  alias PurpleChonkyWhale.Session
  @default_limit 64 * 1024 * 1024

  @impl PurpleChonkyWhale.Executor.Archive
  def start(env, decode) do
    if is_pid(env[:session]) do
      limit = env[:max_saved_output_bytes] || @default_limit

      if is_integer(limit) and limit > 0 do
        case GenServer.start(__MODULE__, {self(), env, decode, limit}) do
          {:ok, pid} -> pid
          {:error, reason} -> {:unavailable, inspect(reason)}
        end
      else
        {:unavailable, "invalid max_saved_output_bytes"}
      end
    end
  end

  @impl PurpleChonkyWhale.Executor.Archive
  def append(pid, bytes) when is_pid(pid), do: safe_call(pid, {:append, bytes})
  def append(_, _), do: :ok

  @impl PurpleChonkyWhale.Executor.Archive
  def finish(pid, outcome) when is_pid(pid), do: safe_call(pid, {:finish, outcome})
  def finish(nil, _), do: nil
  def finish({:unavailable, reason}, _), do: %{error: reason}

  @impl PurpleChonkyWhale.Executor.Archive
  def note(nil), do: ""
  def note(%{error: reason}), do: "\n[Output archive unavailable: #{inspect(reason)}]"

  def note(%{path: path, total: total, saved: saved, complete: complete}) do
    label = if complete, do: "Full output", else: "Partial output (archive limit or I/O failure)"

    "\n[#{label}: #{path}; captured #{saved}/#{total} raw bytes. " <>
      "Use read with offset/limit or grep on this file; do not rerun the command just to recover omitted output.]"
  end

  defp safe_call(pid, request) do
    GenServer.call(pid, request, :infinity)
  catch
    :exit, reason -> %{error: inspect(reason)}
  end

  @impl true
  def init({owner, env, decode, limit}) do
    dir = Session.output_dir(env[:session])
    stem = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    path = Path.join(dir, stem <> ".txt")
    raw = Path.join(dir, stem <> ".raw")

    with :ok <- File.mkdir_p(dir),
         {:ok, io} <- File.open(raw, [:write, :binary, :raw, :exclusive]) do
      data = %{
        "path" => path,
        "rawPath" => raw,
        "runId" => env[:run_id],
        "toolCallId" => env[:tool_call_id],
        "maxBytes" => limit
      }

      case Session.append(env[:session], :"output/start", data) do
        {:ok, _} ->
          {:ok,
           %{
             owner: Process.monitor(owner),
             session: env[:session],
             io: io,
             path: path,
             raw: raw,
             decode: decode,
             limit: limit,
             saved: 0,
             total: 0,
             error: nil,
             data: data
           }}

        error ->
          File.close(io)
          {:stop, error}
      end
    else
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call({:append, bytes}, _from, state) do
    count = min(byte_size(bytes), state.limit - state.saved)
    state = %{state | total: state.total + byte_size(bytes)}

    state =
      if count > 0 and is_nil(state.error) do
        case :file.write(state.io, binary_part(bytes, 0, count)) do
          :ok -> %{state | saved: state.saved + count}
          {:error, reason} -> %{state | error: inspect(reason)}
        end
      else
        state
      end

    {:reply, :ok, state}
  end

  def handle_call({:finish, outcome}, _from, state) do
    result = finalize(state, outcome)
    {:stop, :normal, result, %{state | io: nil}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{owner: ref} = state) do
    finalize(state, "interrupted")
    {:stop, :normal, %{state | io: nil}}
  end

  @impl true
  def terminate(_, %{io: io}) when not is_nil(io), do: File.close(io)
  def terminate(_, _), do: :ok

  defp finalize(state, outcome) do
    sync = :file.sync(state.io)
    File.close(state.io)

    result =
      with :ok <- sync,
           {:ok, raw} <- File.read(state.raw),
           :ok <- File.write(state.path, state.decode.(raw), [:exclusive, :sync]) do
        File.rm(state.raw)

        %{
          path: state.path,
          total: state.total,
          saved: state.saved,
          complete:
            state.saved == state.total and is_nil(state.error) and outcome != "interrupted"
        }
      else
        error -> %{error: inspect(error), raw_path: state.raw}
      end

    data =
      Map.merge(state.data, %{
        "outcome" => outcome,
        "bytes" => state.total,
        "savedBytes" => state.saved,
        "complete" => Map.get(result, :complete, false),
        "error" => state.error || Map.get(result, :error)
      })

    try do
      Session.append(state.session, :"output/end", data)
    catch
      :exit, _ -> :ok
    end

    result
  end
end
