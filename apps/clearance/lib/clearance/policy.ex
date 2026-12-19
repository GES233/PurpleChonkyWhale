defmodule Clearance.Policy do
  # Declared before the moduledoc, which interpolates them.
  @default_auto_allow [:fs_read, :ui, :memory]
  @default_lease_ttl_ms 15 * 60_000
  @default_approval_caps [:unknown, :mcp]
  @timeout_reason "policy check timed out"
  @revoked_reason "approval invalidated by revoke_all"

  @moduledoc """
  One authorization process: owns the active leases, serializes approval
  prompts, and answers `Clearance.check/3`.

  State is deliberately small — the leases (newest first), the single
  in-flight approval, and a FIFO of callers that actually need approval.
  Auto-allows, lease matches, and final denials still answer immediately while
  a prompt is open. When a prompt resolves, queued calls are re-evaluated
  first, so a lease granted by the earlier prompt is reused instead of asking
  again.

  A finite `check/3` timeout is also a server-side cancellation. The request
  carries a unique identity and an absolute monotonic deadline; expiring an
  active request kills its asker, expiring a queued request removes it, and a
  late answer is ignored. A finite request's lease stays provisional and out
  of the matchable lease list until the caller acknowledges receipt; cancel
  drops it, while ack commits it. Thus queued or concurrent calls cannot reuse
  an approval whose caller may already have timed out. The default `:infinity`
  path commits directly and has no deadline or cancellation bookkeeping.

  `revoke_all/1` advances an epoch in addition to clearing leases. An answer
  from the old epoch is denied rather than resolved, and queued calls are
  re-evaluated (and, if needed, prompted) under the new epoch instead of being
  discarded.

  ## Options

    * `:asker` — `(request -> choice)`; `nil` means non-interactive, so
      anything that needs approval is denied. See `Clearance.Asker`.
    * `:auto_allow` — capabilities allowed without approval (default
      `#{inspect(@default_auto_allow)}`)
    * `:lease_ttl_ms` — positive integer default TTL for an asker-granted lease
      (default `#{@default_lease_ttl_ms}`). An invalid value makes `start_link/1`
      return `{:error, {:invalid_lease_ttl_ms, value}}`.
    * `:initial_leases` — a list of capability atoms, `{capabilities, ttl_ms}`
      tuples, or `%PurpleChonkyWhale.Security.Grant{}` values. Tuple TTLs must
      be positive integers or startup returns
      `{:error, {:invalid_initial_lease_ttl_ms, value}}`. An explicit grant is
      kept with all its restrictions; `expires_at: nil` remains a deliberate
      permanent lease.
    * `:lint` — `(args, opts -> %{verdict: :ok | :ask | :deny, reasons: [...]})`
      applied to the tools named in `:lint_tools`. A custom lint may also return
      `flags: %{network?: boolean}`; `Clearance.Lint` always does, and the
      approval request reads only that structured flag, never the reason text.
    * `:lint_tools` — tool names the lint applies to (default `[]`)
    * `:force_ask?` — `(name, args, caps -> boolean)` that forces approval
    * `:approval_caps` — capabilities that always require approval (default
      `#{inspect(@default_approval_caps)}`); their calls can never hold a
      standing lease
    * `:protected_dirs` — passed to the lint as `:protected_dirs`
  """

  use GenServer

  alias Clearance.{Evaluate, Request}
  alias PurpleChonkyWhale.Security.Grant

  ## API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.pop(opts, :name) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Authorize one tool call. Fails closed if this server is gone.

  A finite timeout returns `{:deny, "#{@timeout_reason}"}` and cancels the
  pending server request, including killing its asker when one is active.
  """
  @spec check(pid(), map(), timeout()) :: {:allow, Grant.t()} | {:deny, String.t()}
  def check(policy, call, timeout \\ :infinity)

  def check(policy, call, :infinity) when is_pid(policy) and is_map(call) do
    GenServer.call(policy, {:check, call}, :infinity)
  catch
    :exit, _reason -> {:deny, "policy server unavailable"}
  end

  def check(policy, call, timeout)
      when is_pid(policy) and is_map(call) and is_integer(timeout) and timeout >= 0 do
    request_id = make_ref()
    deadline_ms = System.monotonic_time(:millisecond) + timeout

    try do
      result = GenServer.call(policy, {:check, call, request_id, deadline_ms}, timeout)
      GenServer.cast(policy, {:ack_request, request_id})
      result
    catch
      :exit, {:timeout, _reason} ->
        GenServer.cast(policy, {:cancel_request, request_id})
        {:deny, @timeout_reason}

      :exit, _reason ->
        {:deny, "policy server unavailable"}
    end
  end

  @spec leases(pid()) :: [Grant.t()]
  def leases(policy) when is_pid(policy), do: GenServer.call(policy, :leases)

  @doc """
  Add a programmatic TTL lease.

  `:ttl_ms` must be a positive integer. Invalid values return
  `{:error, {:invalid_ttl_ms, value}}` and never create a permanent lease.
  """
  @spec grant_lease(pid(), [atom()], keyword()) ::
          {:ok, Grant.t()} | {:error, {:invalid_ttl_ms, term()}}
  def grant_lease(policy, capabilities, opts \\ [])
      when is_pid(policy) and is_list(capabilities) and is_list(opts) do
    GenServer.call(policy, {:grant_lease, capabilities, opts})
  end

  @doc "Revoke all leases and invalidate approvals from the current epoch."
  @spec revoke_all(pid()) :: :ok
  def revoke_all(policy) when is_pid(policy), do: GenServer.call(policy, :revoke_all)

  @spec set_asker(pid(), Clearance.Asker.asker() | nil) :: :ok
  def set_asker(policy, asker) when is_pid(policy) do
    GenServer.call(policy, {:set_asker, asker})
  end

  ## Server

  @impl true
  def init(opts) do
    now_ms = System.monotonic_time(:millisecond)
    lease_ttl_ms = Keyword.get(opts, :lease_ttl_ms, @default_lease_ttl_ms)

    with :ok <- validate_default_ttl(lease_ttl_ms),
         {:ok, initial_leases} <-
           normalize_initial_leases(
             Keyword.get(opts, :initial_leases, []),
             lease_ttl_ms,
             now_ms
           ) do
      state = %{
        auto_allow: opts |> Keyword.get(:auto_allow, @default_auto_allow) |> MapSet.new(),
        asker: normalize_asker(Keyword.get(opts, :asker)),
        lease_ttl_ms: lease_ttl_ms,
        leases: initial_leases,
        lease_requests: %{},
        epoch: 0,
        lint: Keyword.get(opts, :lint),
        lint_tools: Keyword.get(opts, :lint_tools, []),
        force_ask?: Keyword.get(opts, :force_ask?, fn _, _, _ -> false end),
        approval_caps: Keyword.get(opts, :approval_caps, @default_approval_caps),
        protected_dirs: Keyword.get(opts, :protected_dirs, []),
        active: nil,
        queue: :queue.new()
      }

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:check, call}, from, state) do
    handle_check(from, call, nil, nil, state)
  end

  def handle_call({:check, call, request_id, deadline_ms}, from, state) do
    if expired?(deadline_ms, System.monotonic_time(:millisecond)) do
      {:reply, {:deny, @timeout_reason}, state}
    else
      handle_check(from, call, request_id, deadline_ms, state)
    end
  end

  def handle_call(:leases, _from, state) do
    now_ms = System.monotonic_time(:millisecond)
    state = prune_leases(state, now_ms)
    {:reply, state.leases, state}
  end

  def handle_call({:grant_lease, capabilities, opts}, _from, state) do
    ttl_ms = Keyword.get(opts, :ttl_ms, state.lease_ttl_ms)

    if valid_ttl?(ttl_ms) do
      now_ms = System.monotonic_time(:millisecond)
      tools = Keyword.get(opts, :tools, :any)
      reason = Keyword.get(opts, :reason, "granted lease (#{div(ttl_ms, 1000)}s)")

      lease =
        Grant.new(
          [
            capabilities: capabilities,
            tools: tools,
            ttl_ms: ttl_ms,
            source: :lease,
            reason: reason
          ],
          now_ms
        )

      state =
        state
        |> prune_leases(now_ms)
        |> Map.update!(:leases, &[lease | &1])

      {:reply, {:ok, lease}, state}
    else
      {:reply, {:error, {:invalid_ttl_ms, ttl_ms}}, state}
    end
  end

  def handle_call(:revoke_all, _from, state) do
    {:reply, :ok, %{state | leases: [], lease_requests: %{}, epoch: state.epoch + 1}}
  end

  def handle_call({:set_asker, asker}, _from, state) do
    {:reply, :ok, %{state | asker: normalize_asker(asker)}}
  end

  @impl true
  def handle_cast({:ack_request, request_id}, state) do
    state = prune_leases(state, System.monotonic_time(:millisecond))

    case Map.pop(state.lease_requests, request_id) do
      {nil, _requests} ->
        {:noreply, state}

      {lease, requests} ->
        {:noreply, %{state | leases: [lease | state.leases], lease_requests: requests}}
    end
  end

  def handle_cast({:cancel_request, request_id}, state) do
    {cancelled?, state} = cancel_pending(state, request_id, @timeout_reason)
    state = if cancelled?, do: state, else: remove_lease_request(state, request_id)
    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:clearance_ask_result, ask_ref, choice},
        %{active: %{ask_ref: ask_ref}} = state
      ) do
    active = state.active
    now_ms = System.monotonic_time(:millisecond)

    cond do
      expired?(active.deadline, now_ms) ->
        {:noreply, cancel_active(state, @timeout_reason)}

      active.epoch != state.epoch ->
        {:noreply, complete_active_denial(state, @revoked_reason)}

      true ->
        Process.demonitor(active.ask_mon, [:flush])
        settle_pending(active)
        {decision, lease} = Evaluate.resolve(choice, active, now_ms)
        state = store_lease(state, lease, active.request_id)

        GenServer.reply(active.from, decision)
        {:noreply, dispatch_next(%{state | active: nil})}
    end
  end

  def handle_info(
        {:DOWN, ask_mon, :process, _pid, _reason},
        %{active: %{ask_mon: ask_mon}} = state
      ) do
    {:noreply, complete_active_denial(state, "approval prompt aborted")}
  end

  def handle_info(
        {:DOWN, caller_ref, :process, _pid, _reason},
        %{active: %{caller_ref: caller_ref}} = state
      ) do
    {:noreply, cancel_active(state, "approval caller went away")}
  end

  def handle_info({:DOWN, caller_ref, :process, _pid, _reason}, state) do
    filtered =
      state.queue
      |> :queue.to_list()
      |> Enum.reject(fn item ->
        if item.caller_ref == caller_ref do
          settle_pending(item)
          true
        else
          false
        end
      end)
      |> :queue.from_list()

    {:noreply, %{state | queue: filtered}}
  end

  def handle_info({:clearance_request_timeout, request_id}, state) do
    {_cancelled?, state} = cancel_pending(state, request_id, @timeout_reason)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  ## Internals

  defp handle_check(from, call, request_id, deadline_ms, state) do
    now_ms = System.monotonic_time(:millisecond)
    state = prune_leases(state, now_ms)
    decision = Evaluate.run(call, snapshot(state), now_ms)

    if expired?(deadline_ms, System.monotonic_time(:millisecond)) do
      {:reply, {:deny, @timeout_reason}, state}
    else
      case decision do
        {:allow, grant} ->
          {:reply, {:allow, grant}, state}

        {:deny, reason} ->
          {:reply, {:deny, reason}, state}

        {:needs_ask, request_ctx} ->
          pend_request(state, from, call, request_ctx, request_id, deadline_ms)
      end
    end
  end

  defp pend_request(state, from, call, request_ctx, request_id, deadline_ms) do
    now_ms = System.monotonic_time(:millisecond)

    if expired?(deadline_ms, now_ms) do
      {:reply, {:deny, @timeout_reason}, state}
    else
      {caller_pid, _tag} = from

      pending = %{
        from: from,
        caller_ref: Process.monitor(caller_pid),
        call: call,
        request_id: request_id,
        deadline: deadline_ms,
        timeout_ref: request_timer(request_id, deadline_ms, now_ms),
        epoch: state.epoch
      }

      if state.active == nil do
        {:noreply, start_ask(state, pending, request_ctx)}
      else
        {:noreply, %{state | queue: :queue.in(pending, state.queue)}}
      end
    end
  end

  defp snapshot(state) do
    Map.take(state, [
      :leases,
      :auto_allow,
      :asker,
      :lint,
      :lint_tools,
      :force_ask?,
      :approval_caps,
      :protected_dirs
    ])
  end

  defp start_ask(state, pending, request_ctx) do
    ask_ref = make_ref()
    server = self()
    asker = state.asker
    request = Request.build(pending.call, request_ctx, state)

    {ask_pid, ask_mon} =
      spawn_monitor(fn ->
        choice =
          try do
            asker.(request)
          rescue
            _ -> :deny
          catch
            _, _ -> :deny
          end

        send(server, {:clearance_ask_result, ask_ref, choice})
      end)

    active =
      Map.merge(pending, %{
        ask_pid: ask_pid,
        ask_mon: ask_mon,
        ask_ref: ask_ref,
        epoch: state.epoch,
        name: request_ctx.name,
        caps: request_ctx.caps,
        high_risk?: request_ctx.high_risk?,
        network_requested?: request.network_requested?,
        leaseable: request.leaseable_capabilities
      })

    %{state | active: active}
  end

  defp dispatch_next(state) do
    case :queue.out(state.queue) do
      {:empty, _queue} ->
        state

      {{:value, item}, rest} ->
        state = %{state | queue: rest}
        now_ms = System.monotonic_time(:millisecond)
        state = prune_leases(state, now_ms)
        decision = Evaluate.run(item.call, snapshot(state), now_ms)

        if expired?(item.deadline, System.monotonic_time(:millisecond)) do
          settle_pending(item)
          GenServer.reply(item.from, {:deny, @timeout_reason})
          dispatch_next(state)
        else
          case decision do
            {:allow, grant} ->
              settle_pending(item)
              GenServer.reply(item.from, {:allow, grant})
              dispatch_next(state)

            {:deny, reason} ->
              settle_pending(item)
              GenServer.reply(item.from, {:deny, reason})
              dispatch_next(state)

            {:needs_ask, request_ctx} ->
              start_ask(state, %{item | epoch: state.epoch}, request_ctx)
          end
        end
    end
  end

  defp cancel_pending(state, request_id, reason) do
    if state.active != nil and state.active.request_id == request_id do
      {true, cancel_active(state, reason)}
    else
      case take_queued(state.queue, request_id) do
        {nil, _queue} ->
          {false, state}

        {item, queue} ->
          settle_pending(item)
          GenServer.reply(item.from, {:deny, reason})
          {true, %{state | queue: queue}}
      end
    end
  end

  defp take_queued(queue, request_id) do
    {preceding, following} =
      queue
      |> :queue.to_list()
      |> Enum.split_while(&(&1.request_id != request_id))

    case following do
      [] -> {nil, queue}
      [item | rest] -> {item, :queue.from_list(preceding ++ rest)}
    end
  end

  defp cancel_active(state, reason) do
    active = state.active
    Process.demonitor(active.ask_mon, [:flush])
    settle_pending(active)
    Process.exit(active.ask_pid, :kill)
    GenServer.reply(active.from, {:deny, reason})
    dispatch_next(%{state | active: nil})
  end

  defp complete_active_denial(state, reason) do
    active = state.active
    Process.demonitor(active.ask_mon, [:flush])
    settle_pending(active)
    GenServer.reply(active.from, {:deny, reason})
    dispatch_next(%{state | active: nil})
  end

  defp settle_pending(pending) do
    Process.demonitor(pending.caller_ref, [:flush])
    cancel_request_timer(pending.timeout_ref)
    :ok
  end

  defp store_lease(state, nil, _request_id), do: state

  defp store_lease(state, lease, nil) do
    %{state | leases: [lease | state.leases]}
  end

  defp store_lease(state, lease, request_id) do
    %{state | lease_requests: Map.put(state.lease_requests, request_id, lease)}
  end

  defp remove_lease_request(state, request_id) do
    %{state | lease_requests: Map.delete(state.lease_requests, request_id)}
  end

  defp request_timer(nil, _deadline_ms, _now_ms), do: nil

  defp request_timer(request_id, deadline_ms, now_ms) do
    Process.send_after(
      self(),
      {:clearance_request_timeout, request_id},
      max(0, deadline_ms - now_ms)
    )
  end

  defp cancel_request_timer(nil), do: :ok

  defp cancel_request_timer(timer_ref) do
    Process.cancel_timer(timer_ref)
    :ok
  end

  defp expired?(nil, _now_ms), do: false
  defp expired?(deadline_ms, now_ms), do: now_ms >= deadline_ms

  defp prune_leases(state, now_ms) do
    %{
      state
      | leases: Enum.reject(state.leases, &Grant.expired?(&1, now_ms)),
        lease_requests:
          state.lease_requests
          |> Enum.reject(fn {_request_id, lease} -> Grant.expired?(lease, now_ms) end)
          |> Map.new()
    }
  end

  defp normalize_asker(fun) when is_function(fun, 1), do: fun
  defp normalize_asker(_), do: nil

  defp validate_default_ttl(ttl_ms) do
    if valid_ttl?(ttl_ms) do
      :ok
    else
      {:error, {:invalid_lease_ttl_ms, ttl_ms}}
    end
  end

  defp normalize_initial_leases(leases, default_ttl, now_ms) when is_list(leases) do
    result =
      Enum.reduce_while(leases, {:ok, []}, fn entry, {:ok, acc} ->
        case normalize_initial_lease(entry, default_ttl, now_ms) do
          {:ok, lease} ->
            if Grant.expired?(lease, now_ms) do
              {:cont, {:ok, acc}}
            else
              {:cont, {:ok, [lease | acc]}}
            end

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    with {:ok, leases} <- result, do: {:ok, Enum.reverse(leases)}
  end

  defp normalize_initial_leases(other, _default_ttl, _now_ms) do
    {:error, {:invalid_initial_leases, other}}
  end

  defp normalize_initial_lease(%Grant{} = grant, _default_ttl, _now_ms), do: {:ok, grant}

  defp normalize_initial_lease({caps, ttl_ms}, _default_ttl, now_ms) when is_list(caps) do
    if valid_ttl?(ttl_ms) do
      {:ok, Grant.new([capabilities: caps, ttl_ms: ttl_ms, source: :lease], now_ms)}
    else
      {:error, {:invalid_initial_lease_ttl_ms, ttl_ms}}
    end
  end

  defp normalize_initial_lease(cap, default_ttl, now_ms) when is_atom(cap) do
    {:ok, Grant.new([capabilities: [cap], ttl_ms: default_ttl, source: :lease], now_ms)}
  end

  defp normalize_initial_lease(other, _default_ttl, _now_ms) do
    {:error, {:invalid_initial_lease, other}}
  end

  defp valid_ttl?(ttl_ms), do: is_integer(ttl_ms) and ttl_ms > 0
end
