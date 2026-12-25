defmodule Noctilucent.Conversation do
  @moduledoc """
  Supervised owner of one Host and one session's interaction state.

  Clients attach/detach; they do not own execution or approval lifetimes.
  Operations are serialized here. The existing AgentRun owns execution and
  Clearance owns authorization. Queued submissions survive client disconnect,
  but are not automatically replayed after a VM restart.

  attach/2 registers the calling process and returns a snapshot plus durable
  events after a session seq cursor (-1 means all). Subsequent messages are
  `{:conversation, pid, event}`. `{:session_event, event}` can overlap the
  snapshot: consumers deduplicate by seq. Rendering events are live-only;
  durable assistant messages, not individual stream chunks, support replay.

  Approval ids are single-use. A requester dying (including policy timeout),
  cancellation, or run completion invalidates its request. Losing every UI
  does not. This is a trusted local API; transports must enforce identity and
  access control before exposing it. No IO or terminal syntax lives here.
  """
  use GenServer, restart: :temporary
  alias Noctilucent.Host
  alias PurpleChonkyWhale.{AgentRun, Session, Usage}
  alias Noctilucent.Conversation.Resources

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts,
      name: {:via, Registry, {Noctilucent.ConversationRegistry, Keyword.fetch!(opts, :key)}}
    )
  end

  def attach(server, after_seq \\ -1), do: GenServer.call(server, {:attach, after_seq})
  def detach(server), do: GenServer.call(server, :detach)
  @doc "Explicitly close a backend conversation, cancelling work and discarding queued inputs."
  def close(server), do: GenServer.stop(server, :normal, :infinity)
  def snapshot(server), do: GenServer.call(server, :snapshot)
  def submit(server, text, parts \\ []), do: GenServer.call(server, {:submit, text, parts})

  @doc "Compact session context on demand while idle. Optional prompt adds summary focus instructions."
  def compact(server, prompt \\ nil), do: GenServer.call(server, {:compact, prompt})
  def cancel(server), do: GenServer.call(server, :cancel)
  def steer(server, text), do: GenServer.call(server, {:steer, text})
  def answer(server, id, choice), do: GenServer.call(server, {:answer, id, choice})
  def sessions(server), do: GenServer.call(server, :sessions)
  def usage(server), do: GenServer.call(server, :usage)
  def leases(server), do: GenServer.call(server, :leases)
  def revoke(server), do: GenServer.call(server, :revoke)
  def history(server, after_seq \\ -1), do: GenServer.call(server, {:history, after_seq})

  @doc "Record an inbox notification without starting a model turn. Retries use sender + id."
  def notify(server, sender, id, text), do: GenServer.call(server, {:notify, sender, id, text})

  @doc false
  def ask(server, request) do
    GenServer.call(server, {:ask, request}, :infinity)
  catch
    :exit, _ -> :deny
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    owner = self()
    opts = Keyword.put(opts, :ask, &ask(owner, &1))

    case Resources.start_link(opts, owner) do
      {:ok, resources} ->
        host = Resources.host(resources)

        {:ok,
         %{
           host: host,
           resources: resources,
           key: Keyword.fetch!(opts, :key),
           clients: %{},
           run: nil,
           compact: nil,
           approvals: %{},
           queue: :queue.new(),
           phase: :idle,
           last_outcome: nil
         }}

      {:error, reason} ->
        {:stop, {:resources_unavailable, reason}}
    end
  end

  @impl true
  def handle_call({:attach, after_seq}, {client, _}, state) do
    clients = Map.put_new_lazy(state.clients, client, fn -> Process.monitor(client) end)
    state = %{state | clients: clients}
    {:reply, {:ok, Map.put(view(state), :events, events(state, after_seq))}, state}
  end

  def handle_call(:detach, {client, _}, state) do
    {ref, clients} = Map.pop(state.clients, client)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | clients: clients}}
  end

  def handle_call(:snapshot, _from, state), do: {:reply, view(state), state}
  def handle_call({:history, seq}, _from, state), do: {:reply, events(state, seq), state}
  def handle_call(:sessions, _from, state), do: {:reply, Host.list_sessions(state.host), state}

  def handle_call(:usage, _from, state),
    do: {:reply, Usage.for_session(state.host.session), state}

  def handle_call(:leases, _from, state), do: {:reply, Host.leases(state.host), state}
  def handle_call(:revoke, _from, state), do: {:reply, Host.revoke_all(state.host), state}

  def handle_call({:submit, text, parts}, _from, state) when is_binary(text) and is_list(parts) do
    if state.run || state.compact || not :queue.is_empty(state.queue) do
      id = new_id()
      state = %{state | queue: :queue.in(%{id: id, text: text, parts: parts}, state.queue)}
      publish(state, {:queued, id})
      if state.run == nil and state.compact == nil, do: send(self(), :next_queued)
      {:reply, {:ok, {:queued, id}}, state}
    else
      {reply, state} = start_turn(state, text, parts)
      {:reply, reply, state}
    end
  end

  def handle_call({:compact, prompt}, _from, state) when is_nil(prompt) or is_binary(prompt) do
    if state.run || state.compact || not :queue.is_empty(state.queue) do
      {:reply, {:error, :busy}, state}
    else
      id = new_id()
      cancel_ref = :atomics.new(1, [])
      owner = self()
      host = state.host

      {pid, monitor} =
        :erlang.spawn_opt(
          fn ->
            should_cancel? = fn ->
              if :atomics.get(cancel_ref, 1) == 1, do: {:cancel, :user}, else: false
            end

            result = Host.compact(host, prompt, run_id: id, should_cancel?: should_cancel?)
            send(owner, {:compact_result, id, result})
          end,
          [:link, :monitor]
        )

      compact = %{id: id, pid: pid, monitor: monitor, cancel_ref: cancel_ref}
      state = %{state | compact: compact, phase: :compacting}
      publish(state, {:status, :compacting})
      {:reply, :ok, state}
    end
  end

  def handle_call(:cancel, _from, %{run: nil, compact: nil} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call(:cancel, _from, %{run: nil, compact: compact} = state) do
    :atomics.put(compact.cancel_ref, 1, 1)
    state = if state.phase == :cancelling, do: state, else: %{state | phase: :cancelling}
    publish(state, {:status, :cancelling})
    {:reply, :ok, state}
  end

  def handle_call(:cancel, _from, state) do
    if state.phase != :cancelling, do: cancel_async(state.run.pid)
    state = clear_approvals(state, :cancelled)
    state = %{state | phase: :cancelling}
    publish(state, {:status, :cancelling})
    {:reply, :ok, state}
  end

  def handle_call({:steer, _}, _from, %{run: nil} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call({:steer, text}, _from, state) do
    {:reply, AgentRun.steer(state.run.pid, text), state}
  end

  def handle_call({:ask, request}, from, state) when is_map(request) do
    if state.run && state.phase != :cancelling && request[:run_id] == state.run.id do
      id = new_id()
      monitor = Process.monitor(elem(from, 0))
      entry = %{id: id, request: request, from: from, monitor: monitor}
      state = %{state | approvals: Map.put(state.approvals, id, entry)}
      publish(state, {:approval, %{id: id, request: request}})
      {:noreply, state}
    else
      {:reply, :deny, state}
    end
  end

  def handle_call({:answer, id, choice}, _from, state) do
    case state.approvals[id] do
      nil ->
        {:reply, {:error, :approval_expired}, state}

      entry ->
        cond do
          not Process.alive?(elem(entry.from, 0)) ->
            {:reply, {:error, :approval_expired}, close_approval(state, id, :deny, :expired)}

          not valid_choice?(choice, entry.request) ->
            {:reply, {:error, :invalid_choice}, state}

          true ->
            {:reply, :ok, close_approval(state, id, choice, :answered)}
        end
    end
  end

  def handle_call({:notify, sender, id, text}, _from, state)
      when is_binary(sender) and sender != "" and is_binary(id) and id != "" and is_binary(text) do
    existing =
      Enum.find(Session.events(state.host.session), fn e ->
        e.type == :"inbox/message" && e.data["sender"] == sender && e.data["messageId"] == id
      end)

    reply =
      cond do
        existing && existing.data["content"] != text ->
          {:error, :message_id_conflict}

        existing ->
          {:ok, existing}

        true ->
          Session.append(state.host.session, :"inbox/message", %{
            "sender" => sender,
            "messageId" => id,
            "content" => text
          })
      end

    {:reply, reply, state}
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :invalid_request}, state}

  @impl true
  def handle_info({:bus, event}, state) do
    publish(state, event)
    {:noreply, state}
  end

  def handle_info({:compact_result, id, result}, %{compact: %{id: id} = compact} = state) do
    Process.demonitor(compact.monitor, [:flush])
    state = %{state | compact: nil, phase: :idle}
    publish(state, {:compacted, result})
    send(self(), :next_queued)
    {:noreply, state}
  end

  def handle_info({:compact_result, _, _}, state), do: {:noreply, state}

  def handle_info(:next_queued, %{run: nil, compact: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, item}, rest} ->
        {reply, state} = start_turn(%{state | queue: rest}, item.text, item.parts)
        publish(state, {:dequeued, item.id, reply})
        if state.run == nil, do: send(self(), :next_queued)
        {:noreply, state}

      {:empty, _} ->
        {:noreply, state}
    end
  end

  def handle_info(:next_queued, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      state.run && state.run.monitor == ref ->
        # AgentRun stores its terminal outcome before exiting. Monitoring the
        # run itself avoids a second waiter process with a separate lifecycle.
        outcome = run_outcome(pid, reason)
        id = state.run.id
        state = clear_approvals(state, :run_finished)
        state = %{state | run: nil, phase: :idle, last_outcome: %{run_id: id, outcome: outcome}}
        publish(state, {:finished, id, outcome})
        send(self(), :next_queued)
        {:noreply, state}

      state.compact && state.compact.monitor == ref ->
        state = %{state | compact: nil, phase: :idle}
        publish(state, {:compacted, {:error, {:compact_stopped, reason}}})
        send(self(), :next_queued)
        {:noreply, state}

      state.clients[pid] == ref ->
        {:noreply, %{state | clients: Map.delete(state.clients, pid)}}

      true ->
        entry =
          Enum.find_value(state.approvals, fn {id, entry} -> if entry.monitor == ref, do: id end)

        state = if entry, do: close_approval(state, entry, :deny, :expired), else: state
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, pid, reason}, %{resources: pid} = state),
    do: {:stop, {:host_down, reason}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # Synchronous unregister: once GenServer.stop/2 returns, Gateway.open/1 must
    # not find this pid via Registry (monitor :DOWN cleanup can lag behind).
    Registry.unregister(Noctilucent.ConversationRegistry, state.key)
    if state.compact, do: Process.exit(state.compact.pid, :kill)
    clear_approvals(state, :closed)
    # Resources runs Host.close/1, which stops the run supervisor first and
    # reaps stuck workers with a bounded timeout. Calling AgentRun.cancel/2
    # synchronously here would wait forever on an uncooperative worker and
    # cause our own supervisor to kill us mid-shutdown.
    safely(fn -> GenServer.stop(state.resources) end)
  end

  defp start_turn(state, text, parts) do
    case Host.start_turn(state.host, text, parts) do
      {:ok, pid, id} ->
        monitor = Process.monitor(pid)

        state = %{
          state
          | run: %{pid: pid, id: id, monitor: monitor},
            phase: :running
        }

        publish(state, {:started, id})
        {{:ok, {:started, id}}, state}

      {:error, _} = error ->
        {error, state}
    end
  end

  defp cancel_async(pid),
    do: Task.start(fn -> safely(fn -> AgentRun.cancel(pid, "cancelled by user") end) end)

  # :DOWN guarantees the run process has already exited, so await/1 reads its
  # cached outcome without blocking (a 0ms timeout would race the :noproc
  # signal and always fail). A brutal kill skips terminate/2, so nothing is
  # cached and we report the exit reason instead.
  defp run_outcome(pid, reason) do
    case safely(fn -> AgentRun.await(pid) end) do
      {:error, %ArgumentError{}} -> {:error, {:run_stopped, reason}}
      outcome -> outcome
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp close_approval(state, id, choice, reason) do
    {entry, approvals} = Map.pop(state.approvals, id)
    Process.demonitor(entry.monitor, [:flush])
    GenServer.reply(entry.from, choice)
    publish(state, {:approval_closed, id, reason})
    %{state | approvals: approvals}
  end

  defp clear_approvals(state, reason) do
    Enum.reduce(Map.keys(state.approvals), state, &close_approval(&2, &1, :deny, reason))
  end

  defp valid_choice?(choice, _) when choice in [:once, :deny], do: true

  defp valid_choice?({:lease, ms}, request),
    do: is_integer(ms) && ms > 0 && request[:leaseable_capabilities] not in [nil, []]

  defp valid_choice?(_, _), do: false
  defp new_id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  defp events(state, seq), do: Enum.filter(Session.events(state.host.session), &(&1.seq > seq))

  defp view(state) do
    %{
      session_id: state.host.session_id,
      persona: state.host.persona,
      cwd: state.host.cwd,
      vision?: state.host.vision?,
      context_window: state.host.llm.context_window,
      phase: state.phase,
      run_id: state.run && state.run.id,
      last_outcome: state.last_outcome,
      approvals: Enum.map(state.approvals, fn {id, e} -> %{id: id, request: e.request} end),
      queued: Enum.map(:queue.to_list(state.queue), &Map.take(&1, [:id, :text]))
    }
  end

  defp publish(state, event) do
    Enum.each(Map.keys(state.clients), &send(&1, {:conversation, self(), event}))
  end
end
