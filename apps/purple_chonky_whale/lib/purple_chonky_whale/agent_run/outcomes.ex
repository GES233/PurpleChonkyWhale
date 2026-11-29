defmodule PurpleChonkyWhale.AgentRun.Outcomes do
  # Defined ahead of the moduledoc, which reads them.
  @max_runs 512
  @evict_batch 64

  @moduledoc """
  The active-handle index and terminal-outcome cache for runs.

  A `PurpleChonkyWhale.AgentRun` is `restart: :temporary` and *stops* once it
  has settled: a finished run holds no state worth a process, and the durable
  truth already lives in the session log (`:"run/completed"` and friends).
  What a caller holds, though, is a pid — and a pid does not carry a run id,
  so an `await/2`, `status/1` or `cancel/2` that arrives after the run is
  gone has no way back to the run's own log entry. The outcome is therefore
  cached here just before the process exits.

  While a run is active, this module also indexes its pid by `run_id`. This is
  a lookup index, not another supervision or per-session registry: runs mounted
  in a custom `AgentRunSupervisor` stay out of the default registry and retain
  their composition's isolation. The index monitors each run, so even a brutal
  kill cannot leave a live-looking handle behind. If callers explicitly reuse
  an id in concurrent compositions, resolving the bare id is ambiguous rather
  than silently operating on another composition's run; pid handles still work.

  The terminal cache is in memory only and bounded: at most #{@max_runs} runs,
  oldest evicted first (#{@evict_batch} at a time, so eviction is rare). Active
  handle rows live in a separate table and never count against or evict terminal
  outcomes. Losing the cache (a BEAM restart) invalidates every outstanding pid
  anyway. A miss is reported as `:error`, never guessed — callers get a clear
  error instead of a stale answer.

  Terminal rows are stored two ways so both handles resolve in O(1):
  `{:run, run_id}` carries the record and `{:pid, pid}` points at the run id.
  """

  use GenServer

  @table :pcw_run_outcomes
  @active_table :pcw_run_active_handles

  @typedoc "One finished run: enough to answer `status/1` without the process."
  @type t :: %{
          run_id: String.t(),
          session_id: term(),
          pid: pid(),
          status: :completed | :failed | :cancelled,
          outcome: term(),
          at: integer()
        }

  ## Public API

  @doc false
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @doc false
  # Registering through the server lets it own a monitor as well as the ETS row.
  # As with the terminal cache, an unavailable server degrades to a no-op.
  @spec track_active(String.t(), pid()) :: :ok
  def track_active(run_id, pid \\ self()) when is_binary(run_id) and is_pid(pid) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:track_active, run_id, pid})
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec lookup_active(String.t()) ::
          {:ok, pid()} | :error | {:error, {:ambiguous, [pid()]}}
  def lookup_active(run_id) when is_binary(run_id) do
    case active_table() do
      nil ->
        :error

      _tab ->
        run_id
        |> active_entries()
        |> Enum.reduce([], fn {^run_id, pid} = entry, pids ->
          if Process.alive?(pid) do
            [pid | pids]
          else
            # DOWN normally removes this row. Lazy deletion closes the small
            # window before that message is processed without touching a newer
            # registration for the same id.
            :ets.delete_object(@active_table, entry)
            pids
          end
        end)
        |> case do
          [] -> :error
          [pid] -> {:ok, pid}
          pids -> {:error, {:ambiguous, Enum.reverse(pids)}}
        end
    end
  end

  @doc """
  Remember the terminal state of `run_id`. Safe to call when the cache is not
  running (it degrades to a no-op).
  """
  @spec put(String.t(), map()) :: :ok
  def put(run_id, attrs) when is_binary(run_id) and is_map(attrs) do
    delete_active(run_id, Map.get(attrs, :pid))

    case table() do
      nil ->
        :ok

      _tab ->
        record =
          Map.merge(%{run_id: run_id, at: System.monotonic_time()}, attrs)

        :ets.insert(@table, {{:run, run_id}, record})
        :ets.insert(@table, {{:pid, record.pid}, run_id})
        evict()
        :ok
    end
  end

  @doc "The cached record for a finished run, by pid or by run id."
  @spec fetch(pid() | String.t()) :: {:ok, record()} | :error
  def fetch(pid) when is_pid(pid) do
    with tab when tab != nil <- table(),
         [{_key, run_id}] <- :ets.lookup(tab, {:pid, pid}),
         [{_key, record}] <- :ets.lookup(tab, {:run, run_id}) do
      {:ok, record}
    else
      _other -> :error
    end
  end

  def fetch(run_id) when is_binary(run_id) do
    with tab when tab != nil <- table(),
         [{_key, record}] <- :ets.lookup(tab, {:run, run_id}) do
      {:ok, record}
    else
      _other -> :error
    end
  end

  @doc false
  # Number of cached runs; used by tests.
  def size do
    case table() do
      nil -> 0
      _tab -> div(:ets.info(@table, :size), 2)
    end
  end

  ## GenServer

  @impl true
  def init(nil) do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ])

      _existing ->
        @table
    end

    case :ets.whereis(@active_table) do
      :undefined ->
        :ets.new(@active_table, [
          :named_table,
          :bag,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ])

      _existing ->
        @active_table
    end

    {:ok, %{active_refs: %{}}}
  end

  @impl true
  def handle_call({:track_active, run_id, pid}, _from, state) do
    ref = Process.monitor(pid)
    :ets.insert(@active_table, {run_id, pid})
    {:reply, :ok, %{state | active_refs: Map.put(state.active_refs, ref, {run_id, pid})}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.active_refs, ref) do
      {nil, _refs} ->
        {:noreply, state}

      {{run_id, pid}, refs} ->
        delete_active(run_id, pid)
        {:noreply, %{state | active_refs: refs}}
    end
  end

  ## Internal

  defp table do
    case :ets.whereis(@table) do
      :undefined -> nil
      _tid -> @table
    end
  end

  defp active_table do
    case :ets.whereis(@active_table) do
      :undefined -> nil
      _tid -> @active_table
    end
  end

  defp active_entries(run_id), do: :ets.lookup(@active_table, run_id)

  defp delete_active(run_id, pid) when is_pid(pid) do
    if active_table(), do: :ets.delete_object(@active_table, {run_id, pid})
    :ok
  end

  defp delete_active(_run_id, _pid), do: :ok

  # Drop the oldest batch once the cache is a full batch over its limit, so
  # the O(n log n) sort runs once every @evict_batch settlements, not once
  # per settlement.
  defp evict do
    if :ets.info(@table, :size) > (@max_runs + @evict_batch) * 2 do
      @table
      |> :ets.tab2list()
      |> Enum.filter(fn
        {{:run, _run_id}, _record} -> true
        _other -> false
      end)
      |> Enum.sort_by(fn {{:run, _run_id}, record} -> record.at end)
      |> Enum.take(@evict_batch)
      |> Enum.each(fn {{:run, run_id}, record} ->
        :ets.delete(@table, {:run, run_id})
        :ets.delete(@table, {:pid, record.pid})
      end)
    end

    :ok
  end
end
