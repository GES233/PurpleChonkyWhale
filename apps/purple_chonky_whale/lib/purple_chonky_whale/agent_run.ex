defmodule PurpleChonkyWhale.AgentRun do
  @moduledoc """
  One supervised process per active execution within a `PurpleChonkyWhale.Session`.

  `AgentRun` owns transient execution state only — never a second conversation
  history. It binds `session_id` and `run_id` across LLM and tool events,
  persists `:"run/start"` before model work begins, and guarantees that every
  run settles **at most once** with a single terminal event
  (`:"run/completed"`, `:"run/failed"`, or `:"run/cancelled"`).

  ## Lifecycle

  A run is a process only while it is working. Settling stops it: one live
  GenServer, ETS table and registry entry per *finished* turn is a leak that
  grows with the conversation, and the durable record of the outcome is the
  session log's terminal event anyway.

  To keep the handle usable, the terminal state is copied into
  `PurpleChonkyWhale.AgentRun.Outcomes` before the process exits, so a pid (or
  run id) held by a caller still answers `await/2`, `status/1`, `cancel/2`
  and `run_id/1`; `steer/2` answers `{:error, %{type: :not_running}}` rather
  than raising into the caller. A caller that waits **after** the outcome has
  been evicted from the cache gets an `ArgumentError` naming the run — never a
  stale answer. While active, `Outcomes` also indexes ids to pids, including
  runs owned by a custom `AgentRunSupervisor`; that index does not merge custom
  runs into the default registry or weaken per-composition session exclusion.

  ## Process ownership

  The run owns its driver worker and every stream/tool runner that the worker
  reports. All are linked to the run for ownership, while the worker is also
  monitored for outcome classification. The run traps exits so a tool or stream
  crash remains an `AgentLoop` result instead of killing the run; EXIT messages
  from owned processes are deliberately ignored in favour of those monitors.
  Synchronous runner registration closes the spawn/kill window: if the run has
  already died, registration itself terminates the otherwise-unowned child.

  Normal completion still comes only from `worker_done`, never from a linked
  worker's benign EXIT or normal DOWN. External normal/shutdown stops synchronously
  reap the worker and active children in `terminate/2`. A brutal kill cannot run
  Elixir cleanup, so ownership links are what stop the whole tree in that case.

  ## Session loss

  The session is monitored but not owned by the run. Its DOWN always settles an
  unfinished run as `failed` with `{:error, :session_closed}`, replies to await
  and cancel waiters, and writes `Outcomes`, regardless of concurrent worker
  EXIT/DOWN/result messages. Since the log is then unavailable, no terminal run
  event is emitted as though it had been persisted. A terminal event is emitted
  on the composition bus only after its session append actually succeeds.

  ## Cancellation

  `cancel/2` performs cooperative, resource-aware cancellation:

    1. Sets the run's cancellation flag so the step loop halts at the next
       step, chunk, or tool boundary.
    2. Invokes the active `ReqLLM.StreamResponse`'s `cancel` function and
       terminates the stream consumer task if streaming is in flight.
    3. Sends `:shutdown` to any in-flight tool runner processes, triggering
       `PurpleChonkyWhale.Executor.Runner` to kill live OS process trees while
       leaving already-settled processes untouched.
    4. Seals unsettled tool calls in assistant call order: calls whose
       execution had started are recorded as `type: "outcome_unknown",
       state: "started"`, while calls that had not yet started are recorded as
       `type: "cancelled", state: "not_started"`.
  """

  use GenServer

  alias PurpleChonkyWhale.{AgentLoop, AgentRunSupervisor, Session}
  alias PurpleChonkyWhale.AgentRun.Outcomes
  alias Dexterous.Context
  alias ReqLLM.StreamResponse

  @type status :: :running | :cancelling | :completed | :failed | :cancelled
  @type run_ref :: pid() | String.t()

  ## Public API

  @doc "Generate a fresh `run_id`."
  @spec generate_id() :: String.t()
  def generate_id do
    "run_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end

  @doc """
  Start a supervised `AgentRun`.

  Required options:

    * `:session` — session `pid()`
    * `:client` (or `:llm`) — `%PurpleChonkyWhale.LLM.Client{}`
    * `:tools` — `%PurpleChonkyWhale.Tools{}`

  Optional options:

    * `:run_id` — explicit run identifier (default `generate_id/0`)
    * `:session_id` — session identifier override (default `Session.id(session)`)
    * `:prompt` — user message string to append before `:"run/start"`
    * `:parts` — optional content parts (attachments) stored on the prompt's
      `:"user/message"` event, e.g. images built with
      `PurpleChonkyWhale.ToolResult.image_part/2`
    * `:max_steps` — step budget (default `100`)
    * `:tool_concurrency` — max concurrent tool calls per batch
    * `:supervisor` — `%AgentRunSupervisor{}` handle (defaults to the
      application-wide run supervisor)
  """
  @spec start(keyword()) :: {:ok, pid(), String.t()} | {:error, term()}
  def start(opts) when is_list(opts) do
    case Keyword.pop(opts, :supervisor) do
      {nil, opts} -> AgentRunSupervisor.start_run(opts)
      {sup, opts} -> AgentRunSupervisor.start_run(sup, opts)
    end
  end

  @doc false
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Return the `run_id` of `run`."
  @spec run_id(run_ref()) :: String.t()
  def run_id(run) do
    case call_run(run, :run_id) do
      {:ok, run_id} -> run_id
      {:gone, ref} -> cached!(ref).run_id
    end
  end

  @doc "Query the current status and outcome of `run`."
  @spec status(run_ref()) :: %{
          run_id: String.t(),
          session_id: term(),
          status: status(),
          outcome: term()
        }
  def status(run) do
    case call_run(run, :status) do
      {:ok, status} ->
        status

      {:gone, ref} ->
        record = cached!(ref)

        %{
          run_id: record.run_id,
          session_id: record.session_id,
          status: record.status,
          outcome: record.outcome
        }
    end
  end

  @doc """
  Await the terminal outcome of `run`. Returns `{:ok, final_text}`,
  `{:error, {:cancelled, reason}}`, or `{:error, reason}`.

  Works after the run's process has stopped: the outcome is served from
  `PurpleChonkyWhale.AgentRun.Outcomes` (see the moduledoc).
  """
  @spec await(run_ref(), timeout()) :: {:ok, String.t()} | {:error, term()}
  def await(run, timeout \\ :infinity) do
    case call_run(run, :await, timeout) do
      {:ok, outcome} -> outcome
      {:gone, ref} -> cached!(ref).outcome
    end
  end

  @doc """
  Cooperatively cancel `run`. Idempotent: if the run has already settled,
  returns `{:ok, settled_status}` without writing a second terminal event.
  """
  @spec cancel(run_ref(), term()) :: {:ok, status()}
  def cancel(run, reason \\ "cancelled by caller") do
    case call_run(run, {:cancel, reason}) do
      {:ok, reply} -> reply
      {:gone, ref} -> {:ok, cached!(ref).status}
    end
  end

  @doc """
  Append a steering user message to the run's session. If a tool batch is
  currently open, `Session.messages/1` holds the message until all tool
  results in the batch settle. A finished run has nothing left to steer:
  the answer is `{:error, %{type: :not_running}}`.
  """
  @spec steer(run_ref(), String.t()) :: {:ok, Session.event()} | {:error, term()}
  def steer(run, content) when is_binary(content) do
    case call_run(run, {:steer, content}) do
      {:ok, reply} -> reply
      {:gone, _ref} -> {:error, %{type: :not_running, message: "run is no longer running"}}
    end
  end

  ## GenServer Callbacks

  @impl true
  def init(opts) do
    # Links provide ownership even when terminate/2 cannot run (:kill). Trapping
    # exits keeps a monitored worker/tool crash a result instead of killing us.
    Process.flag(:trap_exit, true)

    session = Keyword.fetch!(opts, :session)
    client = Keyword.get(opts, :client) || Keyword.fetch!(opts, :llm)
    tools = Keyword.fetch!(opts, :tools)
    registry = Keyword.get(opts, :registry, PurpleChonkyWhale.AgentRunRegistry)

    session_id = Keyword.get_lazy(opts, :session_id, fn -> Session.id(session) end)
    run_id = Keyword.get_lazy(opts, :run_id, &generate_id/0)

    with {:ok, _} <- Registry.register(registry, {:run, run_id}, session_id),
         {:ok, _} <- Registry.register(registry, {:session, session_id}, run_id) do
      Outcomes.track_active(run_id)
      session_ref = Process.monitor(session)
      cancel_table = :ets.new(:pcw_run_cancel, [:set, :public])

      {:ok, _} = Session.seal_unsettled(session, type: :outcome_unknown)

      if prompt = Keyword.get(opts, :prompt) do
        data =
          case Keyword.get(opts, :parts) do
            parts when is_list(parts) and parts != [] ->
              %{"content" => prompt, "runId" => run_id, "parts" => parts}

            _ ->
              %{"content" => prompt, "runId" => run_id}
          end

        {:ok, _} = Session.append(session, :"user/message", data)
      end

      {:ok, _} =
        Session.append(session, :"run/start", %{
          "runId" => run_id,
          "sessionId" => to_string(session_id)
        })

      emit_run_event(client.scope, :"run/start", %{
        run_id: run_id,
        session_id: session_id,
        status: :running
      })

      {worker_pid, worker_ref} =
        spawn_worker(self(), client, session, tools, session_id, run_id, cancel_table, opts)

      {:ok,
       %{
         run_id: run_id,
         session_id: session_id,
         session: session,
         session_ref: session_ref,
         scope: client.scope,
         registry: registry,
         cancel_table: cancel_table,
         worker_pid: worker_pid,
         worker_ref: worker_ref,
         resource_pids: MapSet.new(),
         active_stream: nil,
         status: :running,
         settled?: false,
         outcome: nil,
         await_waiters: [],
         cancel_waiters: []
       }}
    else
      {:error, {:already_registered, existing_pid}} ->
        {:stop, {:already_running, existing_pid}}
    end
  end

  @impl true
  def handle_call(:run_id, _from, state) do
    {:reply, state.run_id, state}
  end

  def handle_call(:status, _from, state) do
    reply = %{
      run_id: state.run_id,
      session_id: state.session_id,
      status: state.status,
      outcome: state.outcome
    }

    {:reply, reply, state}
  end

  def handle_call(:await, from, state) do
    if state.settled? do
      {:reply, state.outcome, state}
    else
      {:noreply, %{state | await_waiters: [from | state.await_waiters]}}
    end
  end

  def handle_call({:cancel, reason}, from, state) do
    cond do
      state.settled? ->
        {:reply, {:ok, state.status}, state}

      state.status == :cancelling ->
        {:noreply, %{state | cancel_waiters: [from | state.cancel_waiters]}}

      true ->
        :ets.insert(state.cancel_table, {:cancel, reason})
        cancel_active_resources(state)

        {:noreply,
         %{
           state
           | status: :cancelling,
             cancel_waiters: [from | state.cancel_waiters]
         }}
    end
  end

  def handle_call({:steer, content}, _from, state) do
    reply =
      Session.append(state.session, :"user/message", %{
        "content" => content,
        "runId" => state.run_id
      })

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:active_stream, stream_info}, _from, state) do
    state = own_stream(state, stream_info)

    # If cancellation was requested just before the stream registered,
    # cancel it immediately. The synchronous registration also means a brutal
    # run kill cannot slip through the old spawn/cast ownership gap.
    if state.status == :cancelling, do: cancel_stream_info(stream_info)

    {:reply, :ok, %{state | active_stream: stream_info}}
  end

  def handle_call({:tool_started, call_id, pid}, _from, state) do
    :ets.insert(state.cancel_table, {{:started_call, call_id}, true})
    :ets.insert(state.cancel_table, {{:active_tool, call_id}, pid})
    state = own_resource(state, pid)

    if state.status == :cancelling and is_pid(pid) and Process.alive?(pid) do
      Process.exit(pid, :shutdown)
    end

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:active_stream, nil}, state) do
    {:noreply, %{state | active_stream: nil}}
  end

  @impl true
  def handle_info({:worker_done, pid, result}, %{worker_pid: pid} = state) do
    state = complete_worker_result(state, result)
    # The run is a process only while it works; the outcome is cached (see
    # settle_once/4) and the log keeps the durable record.
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, %{worker_ref: ref} = state) do
    # The link's EXIT and this DOWN are not outcomes. A normal worker always
    # sends its result first; selective receive also covers DOWN/result reordering
    # without turning successful completion into {:worker_crashed, :normal}.
    Process.unlink(pid)
    state = %{state | worker_ref: nil}

    case take_worker_result(pid) do
      {:ok, result} ->
        {:stop, :normal, complete_worker_result(state, result)}

      :error when reason == :normal ->
        {:noreply, state}

      :error ->
        state = %{state | worker_pid: nil}

        state =
          cond do
            session_down?(state) ->
              settle_session_closed(state)

            match?({:cancel, _}, cancel_reason(state.cancel_table)) ->
              {:cancel, cancel_reason} = cancel_reason(state.cancel_table)
              settle_once(state, :cancelled, {:error, {:cancelled, cancel_reason}}, cancel_reason)

            true ->
              settle_once(state, :failed, {:error, {:worker_crashed, reason}}, reason)
          end

        {:stop, :normal, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{session_ref: ref} = state) do
    state =
      if state.settled? do
        state
      else
        :ets.insert(state.cancel_table, {:cancel, :session_closed})
        cancel_active_resources(state)
        state = stop_worker(state)
        settle_session_closed(state)
      end

    {:stop, :normal, state}
  end

  # Worker and runner exits are expected companions of their monitors. Other
  # EXITs include Process.exit/2 sent directly to this (trapping) run and the
  # supervisor parent, so preserve ordinary stop/shutdown semantics for them.
  def handle_info({:EXIT, pid, _reason}, %{worker_pid: pid} = state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, state) do
    if MapSet.member?(state.resource_pids, pid) do
      {:noreply, state}
    else
      {:stop, reason, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    cancel_active_resources(state)
    state = stop_worker(state)

    if not state.settled? do
      detail = {:run_stopped, reason}
      settle_once(state, :failed, {:error, detail}, detail)
    end

    try do
      :ets.delete(state.cancel_table)
    catch
      :error, :badarg -> :ok
    end

    :ok
  end

  ## Internal

  defp spawn_worker(run_pid, client, session, tools, session_id, run_id, cancel_table, opts) do
    max_steps = Keyword.get(opts, :max_steps, 100)
    tool_concurrency = Keyword.get(opts, :tool_concurrency, System.schedulers_online())

    :erlang.spawn_opt(
      fn ->
        loop_opts = [
          run_id: run_id,
          session_id: session_id,
          max_steps: max_steps,
          tool_concurrency: tool_concurrency,
          owner_pid: run_pid,
          on_stream: fn
            nil ->
              GenServer.cast(run_pid, {:active_stream, nil})

            stream_info ->
              register_stream(run_pid, stream_info)
          end,
          on_tool_start: fn call_id, task_pid ->
            register_tool(run_pid, call_id, task_pid)
          end,
          should_cancel?: fn ->
            cancel_reason(cancel_table)
          end
        ]

        result = AgentLoop.run(client, session, tools, loop_opts)
        send(run_pid, {:worker_done, self(), result})
      end,
      [:link, :monitor]
    )
  end

  defp register_stream(run_pid, stream_info) do
    GenServer.call(run_pid, {:active_stream, stream_info}, :infinity)
  catch
    :exit, _ ->
      # The run died before it could own this child. Do not leave the stream
      # consumer alive merely because its registration call could not arrive.
      cancel_stream_info(stream_info)
      :ok
  end

  defp register_tool(run_pid, call_id, task_pid) do
    GenServer.call(run_pid, {:tool_started, call_id, task_pid}, :infinity)
  catch
    :exit, _ ->
      if is_pid(task_pid), do: Process.exit(task_pid, :kill)
      :ok
  end

  defp own_stream(state, {_response, pid}), do: own_resource(state, pid)

  defp own_resource(state, pid) when is_pid(pid) and pid != self() do
    if MapSet.member?(state.resource_pids, pid) do
      state
    else
      Process.link(pid)
      state = %{state | resource_pids: MapSet.put(state.resource_pids, pid)}
      send(pid, {:agent_run_runner_start, self()})
      state
    end
  end

  defp own_resource(state, _pid), do: state

  defp complete_worker_result(state, result) do
    state = stop_worker(state)

    if session_down?(state),
      do: settle_session_closed(state),
      else: settle_from_worker_result(state, result)
  end

  defp take_worker_result(pid) do
    receive do
      {:worker_done, ^pid, result} -> {:ok, result}
    after
      0 -> :error
    end
  end

  defp stop_worker(%{worker_pid: nil} = state), do: state

  defp stop_worker(%{worker_ref: nil} = state) do
    Process.unlink(state.worker_pid)
    %{state | worker_pid: nil}
  end

  defp stop_worker(state) do
    pid = state.worker_pid
    ref = state.worker_ref
    Process.unlink(pid)
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      500 ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        end
    end

    %{state | worker_pid: nil, worker_ref: nil}
  end

  defp session_down?(state), do: not Process.alive?(state.session)

  defp settle_session_closed(state) do
    settle_once(state, :failed, {:error, :session_closed}, :session_closed)
  end

  defp cancel_reason(cancel_table) do
    case :ets.lookup(cancel_table, :cancel) do
      [{:cancel, reason}] -> {:cancel, reason}
      [] -> false
    end
  catch
    :error, :badarg -> false
  end

  defp cancel_active_resources(state) do
    if state.active_stream do
      cancel_stream_info(state.active_stream)
    end

    active_tools =
      state.cancel_table
      |> :ets.match({{:active_tool, :_}, :"$1"})
      |> List.flatten()

    Enum.each(active_tools, fn pid ->
      if is_pid(pid) and Process.alive?(pid) do
        Process.exit(pid, :shutdown)
      end
    end)

    # Includes every stream ever registered, not only the latest active one.
    # Dead links disappear on the BEAM side; the set merely lets terminate/2
    # reap any child that is still alive without waiting on message ordering.
    Enum.each(state.resource_pids, fn pid ->
      if Process.alive?(pid), do: Process.exit(pid, :shutdown)
    end)
  end

  defp cancel_stream_info({%StreamResponse{} = response, pid}) do
    cancel_stream_info(response)

    if is_pid(pid) and Process.alive?(pid) do
      Process.exit(pid, :shutdown)
    end
  end

  defp cancel_stream_info(%StreamResponse{cancel: cancel} = response) do
    try do
      if is_function(cancel, 0), do: cancel.()
      if response.metadata_handle, do: StreamResponse.close(response)
    catch
      _, _ -> :ok
    end
  end

  defp cancel_stream_info(_other), do: :ok

  defp settle_from_worker_result(state, {:ok, text}) do
    case cancel_reason(state.cancel_table) do
      {:cancel, reason} ->
        settle_once(state, :cancelled, {:error, {:cancelled, reason}}, reason)

      false ->
        settle_once(state, :completed, {:ok, text}, text)
    end
  end

  defp settle_from_worker_result(state, {:error, {:cancelled, reason}}) do
    settle_once(state, :cancelled, {:error, {:cancelled, reason}}, reason)
  end

  defp settle_from_worker_result(state, {:error, reason} = error) do
    case cancel_reason(state.cancel_table) do
      {:cancel, cancel_reason} ->
        settle_once(state, :cancelled, {:error, {:cancelled, cancel_reason}}, cancel_reason)

      false ->
        settle_once(state, :failed, error, reason)
    end
  end

  defp settle_once(%{settled?: true} = state, _status, _outcome, _detail), do: state

  defp settle_once(state, status, outcome, detail) do
    started_ids =
      state.cancel_table
      |> :ets.match({{:started_call, :"$1"}, :_})
      |> List.flatten()
      |> MapSet.new(&to_string/1)

    seal_reason =
      case status do
        :cancelled -> format_detail(detail)
        _ -> "tool call interrupted before completion"
      end

    persist_terminal_event(state, status, outcome, detail, started_ids, seal_reason)

    Registry.unregister(state.registry, {:session, state.session_id})
    Registry.unregister(state.registry, {:run, state.run_id})

    # Before the process stops: a caller holding this pid (or the run id) must
    # still be able to collect the outcome. See PurpleChonkyWhale.AgentRun.Outcomes.
    Outcomes.put(state.run_id, %{
      session_id: state.session_id,
      pid: self(),
      status: status,
      outcome: outcome
    })

    Enum.each(state.await_waiters, &GenServer.reply(&1, outcome))
    Enum.each(state.cancel_waiters, &GenServer.reply(&1, {:ok, status}))

    %{
      state
      | status: status,
        settled?: true,
        outcome: outcome,
        active_stream: nil,
        worker_pid: nil,
        worker_ref: nil,
        await_waiters: [],
        cancel_waiters: []
    }
  end

  defp persist_terminal_event(state, status, outcome, detail, started_ids, seal_reason) do
    {event_type, event_data} = terminal_event(state.run_id, state.session_id, status, detail)

    try do
      Session.seal_unsettled(state.session,
        run_id: state.run_id,
        started_call_ids: started_ids,
        reason: seal_reason
      )

      case Session.append(state.session, event_type, event_data) do
        {:ok, _event} ->
          # A bus event is a notification of a durable fact, not a substitute
          # for one. In particular, session DOWN must not look like a persisted
          # run/failed merely because settlement itself succeeded in memory.
          emit_run_event(state.scope, event_type, %{
            run_id: state.run_id,
            session_id: state.session_id,
            status: status,
            outcome: outcome
          })

        {:error, _reason} ->
          :error
      end
    catch
      :exit, _ -> :error
    end
  end

  defp terminal_event(run_id, session_id, :completed, text) do
    {:"run/completed",
     %{
       "runId" => run_id,
       "sessionId" => to_string(session_id),
       "status" => "completed",
       "text" => to_string(text)
     }}
  end

  defp terminal_event(run_id, session_id, :cancelled, reason) do
    {:"run/cancelled",
     %{
       "runId" => run_id,
       "sessionId" => to_string(session_id),
       "status" => "cancelled",
       "reason" => format_detail(reason)
     }}
  end

  defp terminal_event(run_id, session_id, :failed, reason) do
    {:"run/failed",
     %{
       "runId" => run_id,
       "sessionId" => to_string(session_id),
       "status" => "failed",
       "error" => format_detail(reason)
     }}
  end

  defp format_detail(detail) when is_binary(detail), do: detail
  defp format_detail(detail), do: inspect(detail)

  defp emit_run_event(nil, _event, _payload), do: :ok

  defp emit_run_event(scope, event, payload) do
    ctx = Context.new(scope)
    Context.emit(ctx, event, payload)
  end

  # A run may stop between the caller's `start` and this call: the pid is
  # dead, or the id is no longer registered. Both mean "ask the cache". A
  # timeout (or any other exit) is still the caller's to see — only the
  # exits that say "that process is gone" are translated.
  defp call_run(run, request, timeout \\ :infinity) do
    case resolve(run) do
      {:pid, pid} ->
        case call_alive(pid, request, timeout) do
          {:ok, reply} -> {:ok, reply}
          :gone -> {:gone, pid}
        end

      :gone ->
        {:gone, run}
    end
  end

  defp resolve(pid) when is_pid(pid), do: {:pid, pid}

  defp resolve(run_id) when is_binary(run_id) do
    case Outcomes.lookup_active(run_id) do
      {:ok, pid} ->
        {:pid, pid}

      {:error, {:ambiguous, pids}} ->
        raise ArgumentError,
              "run id #{inspect(run_id)} is active in multiple compositions " <>
                "(#{inspect(pids)}); use its pid handle instead"

      :error ->
        # Keep the registry fallback for the unusual case where Outcomes itself
        # is unavailable. Custom-composition handles use the index above; they
        # are never copied into this default registry.
        case AgentRunSupervisor.lookup(run_id) do
          {:ok, pid} -> {:pid, pid}
          :error -> :gone
        end
    end
  end

  defp call_alive(pid, request, timeout) do
    {:ok, GenServer.call(pid, request, timeout)}
  catch
    :exit, {:noproc, _} -> :gone
    :exit, {:normal, _} -> :gone
    :exit, {:shutdown, _} -> :gone
    :exit, {{:shutdown, _}, _} -> :gone
    :exit, {:killed, _} -> :gone
  end

  defp cached!(ref) do
    case Outcomes.fetch(ref) do
      {:ok, record} ->
        record

      :error ->
        raise ArgumentError,
              "run #{inspect(ref)} is no longer running and its terminal outcome is not cached"
    end
  end
end
