defmodule Noctilucent.CLI.Terminal do
  @moduledoc """
  Terminal presentation and input adapter. EOF and /quit detach at any phase;
  they never answer an approval or cancel a run implicitly. Ordinary input
  during a run is submitted to the backend queue. /resume changes only this
  client's subscription. Structured backend events carry no ANSI or prompts.
  """
  alias Noctilucent.{Conversation, Gateway, Host}
  alias Noctilucent.CLI.{Attachments, Options, Renderer}

  def run(config) do
    opts = config |> Map.delete(:help) |> Enum.reject(fn {_, v} -> is_nil(v) end)

    case Gateway.open(opts) do
      {:ok, server} ->
        connect(server, open_opts: opts)

      {:error, reason} ->
        IO.puts(:stderr, "cannot start: #{Host.describe_open_error(reason)}")
        System.halt(3)
    end
  end

  def connect(server, opts \\ []) do
    {:ok, snapshot} = Conversation.attach(server)
    monitor = Process.monitor(server)
    reader = if Keyword.get(opts, :read_stdin?, true), do: reader(self()), else: nil

    IO.puts(
      "session: #{snapshot.session_id}\ncwd: #{snapshot.cwd}\n/quit detaches; /cancel stops a run; /help lists commands"
    )

    Enum.each(snapshot.events, &replay/1)

    state = %{
      server: server,
      monitor: monitor,
      snapshot: snapshot,
      open_opts: Keyword.get(opts, :open_opts, []),
      cursor: last_seq(snapshot.events)
    }

    try do
      prompt(state)
      loop(state)
    after
      if reader do
        Process.unlink(reader)
        Process.exit(reader, :kill)
      end

      Process.demonitor(monitor, [:flush])
      safe_detach(server)
    end
  end

  defp loop(state) do
    receive do
      :stdin_eof ->
        IO.puts("\n[detached; backend work is retained while the service runs]")
        disconnect(state)

      {:stdin_line, line} ->
        case input(state, String.trim(line)) do
          :detach ->
            IO.puts("[detached; backend work is retained while the service runs]")
            disconnect(state)

          state ->
            prompt(state)
            loop(state)
        end

      {:conversation, server, event} when server == state.server ->
        state = event(state, event)
        loop(state)

      {:conversation, _, _} ->
        loop(state)

      {:DOWN, ref, :process, _, reason} when ref == state.monitor ->
        IO.puts("[backend stopped: #{inspect(reason)}]")
    end
  end

  defp input(_state, line) when line in ["/quit", "/exit"], do: :detach

  defp input(state, "/cancel") do
    report(Conversation.cancel(state.server))
    refresh(state)
  end

  defp input(state, "/revoke") do
    report(Conversation.revoke(state.server))
    state
  end

  defp input(state, line) do
    case state.snapshot.approvals do
      [%{id: id, request: request} | _] ->
        report(
          Conversation.answer(state.server, id, Renderer.parse_approval_choice(line, request))
        )

        refresh(state)

      [] ->
        command(state, line)
    end
  end

  defp command(state, ""), do: state

  defp command(state, "/help") do
    IO.puts(Options.commands_help())
    state
  end

  defp command(state, "/sessions") do
    IO.puts(Enum.join(Conversation.sessions(state.server), "\n"))
    state
  end

  defp command(state, "/usage") do
    IO.puts(Renderer.format_usage(Conversation.usage(state.server), state.snapshot))
    state
  end

  defp command(state, "/grants") do
    IO.puts(Renderer.format_leases(Conversation.leases(state.server)))
    state
  end

  defp command(state, "/log") do
    IO.puts("[#{length(Conversation.history(state.server))} durable events]")
    state
  end

  defp command(state, "/steer " <> text) do
    report(Conversation.steer(state.server, text))
    state
  end

  defp command(state, "/compact"), do: compact(state, nil)

  defp command(state, "/compact " <> prompt) do
    case String.trim(prompt) do
      "" -> compact(state, nil)
      text -> compact(state, text)
    end
  end

  defp command(state, "/reset"), do: switch(state, Host.fresh_id(state.snapshot.persona))
  defp command(state, "/resume " <> id), do: switch(state, String.trim(id))

  defp command(state, "/" <> command) do
    IO.puts("[unknown command /#{command}]")
    state
  end

  defp command(state, message) do
    {text, parts, notices} =
      Attachments.build_prompt(message, state.snapshot.cwd, state.snapshot.vision?)

    Enum.each(notices, &IO.puts("[#{&1}]"))
    report(Conversation.submit(state.server, text, parts))
    refresh(state)
  end

  defp compact(state, prompt) do
    case Conversation.compact(state.server, prompt) do
      :ok ->
        IO.puts("[compacting context...]")
        refresh(state)

      error ->
        report(error)
        state
    end
  end

  defp switch(%{open_opts: []} = state, _id) do
    IO.puts("[session switching requires launch options]")
    state
  end

  defp switch(state, id) do
    case Gateway.open(Keyword.put(state.open_opts, :session, id)) do
      {:ok, server} when server == state.server ->
        state

      {:ok, server} ->
        {:ok, snapshot} = Conversation.attach(server)
        safe_detach(state.server)
        Process.demonitor(state.monitor, [:flush])
        Enum.each(snapshot.events, &replay/1)

        %{
          state
          | server: server,
            monitor: Process.monitor(server),
            snapshot: snapshot,
            cursor: last_seq(snapshot.events)
        }

      error ->
        report(error)
        state
    end
  end

  defp event(state, {:session_event, event}) do
    if event.seq > state.cursor && event.type == :"inbox/message", do: replay(event)
    %{state | cursor: max(state.cursor, event.seq)}
  end

  defp event(state, {:finished, id, outcome}) do
    Renderer.print_run_outcome(id, outcome)
    state = refresh(state)
    prompt(state)
    state
  end

  defp event(state, {:compacted, result}) do
    case result do
      {:ok, :compacted} -> IO.puts("[context compacted]")
      {:ok, :noop} -> IO.puts("[nothing to compact]")
      {:error, %{message: message}} -> IO.puts("[compaction failed: #{message}]")
      {:error, reason} -> IO.puts("[compaction failed: #{inspect(reason)}]")
    end

    state = refresh(state)
    prompt(state)
    state
  end

  defp event(state, {:approval, approval}) do
    state = refresh(state)
    if Enum.any?(state.snapshot.approvals, &(&1.id == approval.id)), do: prompt(state)
    state
  end

  defp event(state, {:approval_closed, _, _}), do: refresh(state)
  defp event(state, {:started, _}), do: refresh(state)
  defp event(state, {:status, _}), do: refresh(state)
  defp event(state, {:queued, _}), do: refresh(state)

  defp event(state, {:dequeued, _id, result}) do
    if match?({:error, _}, result), do: report(result)
    refresh(state)
  end

  defp event(state, event) do
    Renderer.render_event(event)
    state
  end

  defp disconnect(state) do
    safe_detach(state.server)
    Process.demonitor(state.monitor, [:flush])
    :ok
  end

  defp refresh(state), do: %{state | snapshot: Conversation.snapshot(state.server)}

  defp prompt(%{snapshot: %{approvals: [approval | _]}}),
    do: IO.puts("\n" <> Renderer.format_approval_prompt(approval.request))

  defp prompt(%{snapshot: %{phase: :idle}}), do: IO.write("\n> ")
  defp prompt(_), do: :ok
  defp report(:ok), do: IO.puts("[ok]")
  defp report({:ok, {:queued, id}}), do: IO.puts("[queued #{id}]")
  defp report({:ok, _}), do: :ok
  defp report(error), do: IO.puts("[#{inspect(error)}]")

  defp replay(%{type: :"inbox/message", data: data}),
    do: IO.puts("[#{data["sender"]}] #{data["content"]}")

  defp replay(%{type: type, data: data}) when type in [:"user/message", :"assistant/message"],
    do: IO.puts("[#{type}] #{data["content"]}")

  defp replay(_), do: :ok
  defp last_seq([]), do: -1
  defp last_seq(events), do: List.last(events).seq

  defp safe_detach(server) do
    Conversation.detach(server)
  catch
    :exit, _ -> :ok
  end

  defp reader(client) do
    spawn_link(fn -> read(client) end)
  end

  defp read(client) do
    case IO.gets("") do
      line when is_binary(line) ->
        send(client, {:stdin_line, line})
        read(client)

      _ ->
        send(client, :stdin_eof)
    end
  end
end
