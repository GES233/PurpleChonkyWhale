defmodule Krill.StreamArchive do
  @moduledoc false

  # Bridges `Runner`'s archive callbacks to the A-side collector: every raw
  # byte chunk and the terminal outcome are forwarded over BEAM distribution
  # (or a future SSH frame writer) instead of touching a local `Session`.
  @behaviour PurpleChonkyWhale.Executor.Archive

  @impl true
  def start(env, _decode) do
    Process.put(:krill_stream_terminal, false)
    Map.fetch!(env, :stream_to) |> Map.put(:timeout_ms, env[:stream_timeout_ms])
  end

  @impl true
  def append(%{collector: collector, req_id: req_id}, bytes) do
    send(collector, {:pcw_exec, req_id, {:data, bytes}})
    :ok
  end

  @impl true
  def finish(%{collector: collector, req_id: req_id, timeout_ms: timeout_ms}, outcome) do
    Process.put(:krill_stream_terminal, true)

    event =
      case outcome do
        "exit:" <> code -> {:exit_status, String.to_integer(code)}
        "timeout" -> {:timeout, timeout_ms}
        other -> {:error, "remote run ended: #{other}"}
      end

    send(collector, {:pcw_exec, req_id, event})
    nil
  end

  @impl true
  def note(_saved), do: ""
end
