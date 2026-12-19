defmodule PurpleChonkyWhale.Session do
  @moduledoc """
  One session log: an append-only sequence of durable events — the source of
  the context the model sees.

  Current files start with a physical header (`type: "session", version: 1`),
  followed by events. The header has no sequence number. An event is
  `%{seq, id, parent_id, type, at, data}`; the log assigns all envelope fields,
  persists them before advancing memory, and replays them on open. Headerless
  files from the original format are legacy v0: they keep their legacy disk
  shape, including on later appends, and receive the current envelope in memory.

  The event vocabulary follows DSH's turn flow. Model-visible types, the ones
  the `messages/1` projection folds into `ReqLLM.Message`s:

    * `:"system/message"` — `%{content}`
    * `:"user/message"` — `%{content}`; an optional `"userId"` marks the
      speaker in multi-actor logs (the projection prefixes it so the model
      can tell speakers apart); an optional `"parts"` list carries
      attachments (text/image content parts) alongside the text
    * `:"assistant/message"` — `%{content, thinking, reasoning_details, tool_calls: [%{id, name, input, metadata}]}`
      (`thinking`, `reasoning_details`, and `tool_calls` optional)
    * `:"tool/result"` — canonical `%{"message" => toolResult}` or the legacy
      flat `%{tool_call_id, name, output}` payload
    * `:"context/compaction"` — versioned summary checkpoint with `throughSeq`,
      `preserveSeqs`, `baseId`, and `summary`. Projection retains designated
      system/user events, the summary as historical user content, and the
      uncovered tail. Append validates batch boundaries, checkpoint freshness,
      preserved instructions and an actual reduction in projected input size.
      Raw events and media remain intact. `context/compaction-start` records
      the summarizer request but does not itself change the projection.

  Binary image payloads (content parts built with
  `PurpleChonkyWhale.ToolResult.image_part/2`) never enter the log: on append
  they are written to a content-addressed blob file under `<dir>/blobs/` and
  the event stores a `%{"type" => "image", "blob" => filename, "mediaType",
  "bytes"}` reference; projection rehydrates the binary (or degrades to a
  text placeholder if the blob is missing). Blobs are shared across the
  sessions in `dir`, deduplicated by content hash.

  An assistant tool-call batch is indivisible in the provider projection:
  results are emitted in assistant call order, and messages that arrived while
  the batch was open are emitted after its results. Projecting an unsettled
  batch raises rather than sending an invalid conversation to a provider;
  `seal_unsettled/2` closes an interrupted batch by appending synthetic error
  `:"tool/result"` events for any dangling calls.

  Turn/step markers (`:"turn/start"`, `:"step/start"`, …), run lifecycle events
  (`:"run/start"`, `:"run/completed"`, `:"run/failed"`, `:"run/cancelled"`),
  provider usage records (`:"llm/usage"`, summed by `PurpleChonkyWhale.Usage`),
  and any other type are durable facts but not model-visible. Every append is
  broadcast on the scope's event bus as `:"session/event"` with
  `%{session: id, event: event}`.

  ## Opening a log

  Replay is defensive, because the one thing an append-only log must not do is
  become unopenable:

    * a clean log replays verbatim;
    * a torn *trailing* line — the half-written remainder of an append that a
      crash interrupted — is dropped and the file truncated back to its last
      complete line, so only the write that was in flight is lost;
    * corruption anywhere else is moved aside to `<path>.corrupt-<ms>` and a
      fresh log starts, with an error naming both paths. Nothing is deleted,
      and the session — and the supervisor above it — stays alive instead of
      dying on a file it can never read.

  `:sync` (default `false`) makes every append fsync. Without it a machine
  crash (power loss) can lose the most recent appends and tear the last line;
  a process crash cannot do worse than that, because an append is a single
  `File.write/3` call.

  Implementation is split into `Session.Log` (JSONL persistence and recovery),
  `Session.Media` (image blobs), and `Session.Projection` (provider messages).
  This process retains append validation, tool-call indexing and commit order;
  public projections still run in the caller.

  Known gaps versus DSH's session log: no generation chain.
  """

  use GenServer

  alias PurpleChonkyWhale.{Compaction, ToolResult}
  alias PurpleChonkyWhale.Session.{Log, Media, Projection}
  alias Dexterous.Context

  @type id :: term()
  @type event :: %{
          seq: non_neg_integer(),
          id: String.t(),
          parent_id: String.t() | nil,
          type: atom() | String.t(),
          at: integer(),
          data: map()
        }

  ## API

  def start_link(opts) do
    case Keyword.pop(opts, :name) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Return the session's identifier."
  @spec id(pid()) :: id()
  def id(pid), do: GenServer.call(pid, :id)

  @doc "The per-session directory for durable executor output, separate from scratch files."
  def output_dir(pid), do: GenServer.call(pid, :output_dir)

  @doc "Append an event of `type` with `data`. Returns `{:ok, event}` or `{:error, reason}`."
  @spec append(pid(), atom(), map()) :: {:ok, event()} | {:error, map()}
  def append(pid, type, data) when is_atom(type) and is_map(data) do
    GenServer.call(pid, {:append, type, data})
  end

  @doc "All events, in order."
  @spec events(pid()) :: [event()]
  def events(pid), do: GenServer.call(pid, :events)

  @doc "The model-visible projection: events folded into `ReqLLM.Message`s."
  @spec messages(pid()) :: [ReqLLM.Message.t()]
  def messages(pid) do
    {events, dir} = GenServer.call(pid, :projection_source)
    Projection.project_events(Compaction.window(events), Media.blob_dir(dir))
  end

  @doc "An atomic log snapshot and its compacted model projection for context planning."
  def context_snapshot(pid) do
    {events, dir} = GenServer.call(pid, :projection_source)
    {events, Projection.project_events(Compaction.window(events), Media.blob_dir(dir))}
  end

  @doc """
  Seal any unsettled tool calls in the current open batch by appending synthetic
  error `:"tool/result"` events in assistant call order. Returns `{:ok, sealed_events}`.

  Accepts either a binary reason or keyword/map options:

    * `:reason` — human-readable interruption/cancellation reason
    * `:type` — `:outcome_unknown` (default when `:started_call_ids` is omitted)
      or `:cancelled`
    * `:started_call_ids` — collection of call IDs whose execution started;
      those calls are sealed with `type: "outcome_unknown", state: "started"`,
      while unstarted calls in the batch are sealed with
      `type: "cancelled", state: "not_started"`
    * `:run_id` — optional run identifier bound to the sealed results
  """
  @spec seal_unsettled(pid(), String.t() | keyword() | map()) :: {:ok, [event()]}
  def seal_unsettled(pid, opts \\ [])

  def seal_unsettled(pid, reason) when is_binary(reason) do
    GenServer.call(pid, {:seal_unsettled, %{reason: reason}})
  end

  def seal_unsettled(pid, opts) when is_list(opts) do
    GenServer.call(pid, {:seal_unsettled, Map.new(opts)})
  end

  def seal_unsettled(pid, opts) when is_map(opts) do
    GenServer.call(pid, {:seal_unsettled, opts})
  end

  ## Server

  @impl true
  def init(opts) do
    id = Keyword.fetch!(opts, :id)
    dir = Keyword.fetch!(opts, :dir)
    scope = Keyword.fetch!(opts, :scope)
    File.mkdir_p!(dir)
    path = Path.join(dir, "session-#{id}.jsonl")

    case Log.read_back(path, id, opts) do
      {:ok, header, events, format, persisted?} ->
        {calls, settled, open_batch} = index_tool_calls(events)

        {:ok,
         %{
           id: id,
           dir: dir,
           path: path,
           scope: scope,
           sync?: Keyword.get(opts, :sync, false),
           header: header,
           events_rev: Enum.reverse(events),
           next_seq: length(events),
           last_event_id: events |> List.last() |> then(&(&1 && &1.id)),
           calls: calls,
           settled: settled,
           open_batch: open_batch,
           format: format,
           persisted?: persisted?
         }}

      {:error, reason} ->
        # Never append to a log this process could not read: `{:stop, ...}`
        # still exits the caller that linked to it, but a supervisor sees a
        # typed `{:error, reason}` instead of a decode stacktrace.
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:id, _from, state) do
    {:reply, state.id, state}
  end

  def handle_call(:output_dir, _from, state) do
    key = :crypto.hash(:sha256, Path.basename(state.path)) |> Base.encode16(case: :lower)
    {:reply, Path.join([Path.expand(state.dir), "outputs", key]), state}
  end

  def handle_call({:append, type, data}, _from, state) do
    validation =
      if type == :"context/compaction",
        do: validate_compaction(state, data),
        else: validate_tool_result(type, data, state)

    case validation do
      :ok ->
        {event, state} = do_append_event(type, data, state)
        {:reply, {:ok, event}, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:seal_unsettled, opts}, _from, state) do
    reason =
      Map.get(opts, :reason) || Map.get(opts, "reason") ||
        "tool call interrupted before completion"

    default_type = Map.get(opts, :type) || Map.get(opts, "type")

    started_ids =
      normalize_id_set(Map.get(opts, :started_call_ids) || Map.get(opts, "started_call_ids"))

    explicit_run_id = Map.get(opts, :run_id) || Map.get(opts, "run_id")

    {sealed_rev, state} =
      Enum.reduce(state.open_batch, {[], state}, fn {id, name, call_run_id}, {acc, st} ->
        result = build_sealed_result(id, name, reason, default_type, started_ids)
        run_id = explicit_run_id || call_run_id

        payload =
          if run_id != nil do
            %{"runId" => to_string(run_id), "message" => result}
          else
            %{"message" => result}
          end

        {event, st} = do_append_event(:"tool/result", payload, st)
        {[event | acc], st}
      end)

    {:reply, {:ok, Enum.reverse(sealed_rev)}, state}
  end

  def handle_call(:events, _from, state) do
    {:reply, Enum.reverse(state.events_rev), state}
  end

  # Projection runs caller-side so an invalid log raises in the caller instead
  # of killing the session process; blob rehydration needs the dir, so the
  # server hands over both.
  def handle_call(:projection_source, _from, state) do
    {:reply, {Enum.reverse(state.events_rev), state.dir}, state}
  end

  defp normalize_id_set(nil), do: nil
  defp normalize_id_set(%MapSet{} = set), do: set
  defp normalize_id_set(list) when is_list(list), do: MapSet.new(list, &to_string/1)

  defp build_sealed_result(id, name, reason, default_type, started_ids) do
    resolved_type =
      cond do
        default_type in [:cancelled, "cancelled"] ->
          :cancelled

        default_type in [:outcome_unknown, "outcome_unknown"] ->
          :outcome_unknown

        is_struct(started_ids, MapSet) ->
          if MapSet.member?(started_ids, to_string(id)), do: :outcome_unknown, else: :cancelled

        true ->
          :outcome_unknown
      end

    case resolved_type do
      :cancelled -> ToolResult.cancelled(id, name, reason)
      :outcome_unknown -> ToolResult.outcome_unknown(id, name, reason)
    end
  end

  ## Append

  defp validate_compaction(state, data) do
    events = Enum.reverse(state.events_rev)

    with :ok <- Compaction.validate(events, data) do
      before =
        events
        |> Compaction.window()
        |> Projection.project_events(Media.blob_dir(state.dir))
        |> PurpleChonkyWhale.TokenMeter.measure()

      candidate = %{seq: state.next_seq, type: :"context/compaction", data: data}

      after_size =
        (events ++ [candidate])
        |> Compaction.window()
        |> Projection.project_events(Media.blob_dir(state.dir))
        |> PurpleChonkyWhale.TokenMeter.measure()

      if after_size.total < before.total,
        do: :ok,
        else:
          {:error,
           %{type: :invalid_compaction, message: "compaction must reduce the projected context"}}
    end
  end

  defp do_append_event(type, data, state) do
    event = %{
      seq: state.next_seq,
      id: Log.event_id(state.format, state.next_seq),
      parent_id: state.last_event_id,
      type: type,
      at: System.system_time(:millisecond),
      data: data |> Media.externalize_media(state.dir) |> sanitize()
    }

    Log.append!(state.path, event,
      format: state.format,
      header: state.header,
      persisted?: state.persisted?,
      sync: state.sync?
    )

    broadcast(state.scope, state.id, event)

    {calls, settled, open_batch} =
      index_tool_call(type, event.data, state.calls, state.settled, state.open_batch)

    state = %{
      state
      | events_rev: [event | state.events_rev],
        next_seq: state.next_seq + 1,
        last_event_id: event.id,
        calls: calls,
        settled: settled,
        open_batch: open_batch,
        persisted?: true
    }

    {event, state}
  end

  defp validate_tool_result(:"tool/result", data, state) do
    case ToolResult.call_id(data) do
      nil ->
        {:error, %{type: :unknown_tool_call, message: "tool result has no tool call id"}}

      id ->
        result_run_id = data["runId"] || data["run_id"]

        cond do
          MapSet.member?(state.settled, id) ->
            {:error, %{type: :duplicate_tool_result, message: "tool call already settled: #{id}"}}

          not Map.has_key?(state.calls, id) ->
            {:error, %{type: :unknown_tool_call, message: "unknown tool call: #{id}"}}

          stale_run_id?(state.calls[id], result_run_id) ->
            expected = state.calls[id].run_id

            {:error,
             %{
               type: :stale_run_result,
               message: "tool result runId #{result_run_id} does not match call runId #{expected}"
             }}

          true ->
            :ok
        end
    end
  end

  defp validate_tool_result(_type, _data, _state), do: :ok

  defp stale_run_id?(%{run_id: expected}, actual)
       when is_binary(expected) and is_binary(actual) and expected != actual,
       do: true

  defp stale_run_id?(_call_info, _actual), do: false

  ## Tool-call index

  defp index_tool_calls(events) do
    Enum.reduce(events, {%{}, MapSet.new(), []}, fn event, {calls, settled, open_batch} ->
      index_tool_call(event.type, event.data, calls, settled, open_batch)
    end)
  end

  defp index_tool_call(:"assistant/message", data, calls, settled, open_batch) do
    run_id = data["runId"] || data["run_id"]

    Enum.reduce(data["tool_calls"] || [], {calls, settled, open_batch}, fn call,
                                                                           {calls, settled,
                                                                            open_batch} ->
      id = call["id"]
      name = call["name"]
      call_run_id = call["runId"] || call["run_id"] || run_id

      open_batch =
        Enum.reject(open_batch, fn {open_id, _, _} -> open_id == id end) ++
          [{id, name, call_run_id}]

      {Map.put(calls, id, %{name: name, run_id: call_run_id}), MapSet.delete(settled, id),
       open_batch}
    end)
  end

  defp index_tool_call(:"tool/result", data, calls, settled, open_batch) do
    case ToolResult.call_id(data) do
      nil ->
        {calls, settled, open_batch}

      id ->
        open_batch = Enum.reject(open_batch, fn {open_id, _, _} -> open_id == id end)
        {calls, MapSet.put(settled, id), open_batch}
    end
  end

  defp index_tool_call(_type, _data, calls, settled, open_batch),
    do: {calls, settled, open_batch}

  # JSON is UTF-8, but payloads can carry raw bytes (e.g. GBK console output
  # captured by a tool). Scrub invalid UTF-8 to the replacement char rather
  # than let Jason raise and take the whole session process down.
  defp sanitize(term) when is_binary(term), do: String.replace_invalid(term)

  defp sanitize(term) when is_map(term),
    do: Map.new(term, fn {key, value} -> {sanitize(key), sanitize(value)} end)

  defp sanitize(term) when is_list(term), do: Enum.map(term, &sanitize/1)
  defp sanitize(term), do: term

  defp broadcast(scope, id, event) do
    ctx = Context.new(scope)
    Context.emit(ctx, :"session/event", %{session: id, event: event})
  end
end
