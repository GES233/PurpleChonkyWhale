defmodule PurpleChonkyWhale.AgentLoop do
  @moduledoc """
  The default driver: runs a turn as a sequence of steps — stream a model
  response, append it to the session log, execute its tool calls through the
  tools pipeline, append their results, repeat — until the model answers
  without calling tools, or the step budget runs out.

  The loop reads the model's view from the session projection
  (`Session.messages/1`) and keeps no history of its own: model-visible
  means logged.
  """

  alias PurpleChonkyWhale.{Compaction, Session, ToolResult, Tools, Usage, TokenMeter}
  alias PurpleChonkyWhale.LLM.Client
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.{StreamChunk, StreamResponse, ToolCall}

  @default_max_steps 100

  @doc """
  Run one turn: seals any unsettled tool calls from an earlier interrupted
  turn, logs `:"turn/start"`, runs the step loop, then seals any mid-turn
  interrupted calls and logs `:"turn/end"` (even when the loop errors).
  Returns `{:ok, final_text}` or `{:error, _}`.

  Options:

    * `:max_steps` — step budget for the turn (default #{@default_max_steps})
    * `:run_id` — optional execution identifier threaded through events and
      persisted records
    * `:session_id` — optional session identifier override (defaults to
      `Session.id(session)`)
    * `:tool_concurrency` — maximum concurrent tool calls in a batch
      (default `System.schedulers_online()`)
    * `:on_stream` — optional `(StreamResponse.t() -> any())` callback invoked
      when a provider stream opens and `(nil -> any())` when it closes
    * `:on_tool_start` — optional `(String.t(), pid() -> any())` callback
      invoked when a tool call begins executing
    * `:owner_pid` — optional lifecycle owner (used by `AgentRun`). Stream/tool
      runners link themselves to it before doing any work and wait for its
      registration acknowledgement, closing the spawn-vs-owner-kill race.
      Direct `AgentLoop` callers leave this unset and keep the original behavior.
    * `:should_cancel?` — optional `(-> false | {:cancel, term()})` predicate
      polled at step, chunk, and tool boundaries
  """
  @spec run(Client.t(), pid(), Tools.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(%Client{} = client, session, %Tools{} = tools, opts \\ []) do
    max_steps = Keyword.get(opts, :max_steps, @default_max_steps)
    run_id = Keyword.get(opts, :run_id)
    session_id = Keyword.get(opts, :session_id) || safe_session_id(session)

    client = Client.with_context(client, %{session_id: session_id, run_id: run_id})
    output_dir = Session.output_dir(session)

    tools =
      Tools.with_env(tools, %{
        session_id: session_id,
        run_id: run_id,
        session: session,
        output_archive: PurpleChonkyWhale.Executor.OutputArchive,
        readable_roots: Enum.uniq([output_dir | List.wrap(tools.env[:readable_roots])]),
        protected_dirs: Enum.uniq([output_dir | List.wrap(tools.env[:protected_dirs])])
      })

    tracker = :ets.new(:pcw_turn_tracker, [:set, :public])

    loop_ctx = %{
      run_id: run_id,
      session_id: session_id,
      tracker: tracker,
      tool_specs: [],
      tool_concurrency: Keyword.get(opts, :tool_concurrency, System.schedulers_online()),
      on_stream: Keyword.get(opts, :on_stream, fn _ -> :ok end),
      on_tool_start: Keyword.get(opts, :on_tool_start, fn _, _ -> :ok end),
      owner_pid: Keyword.get(opts, :owner_pid),
      should_cancel?: Keyword.get(opts, :should_cancel?, fn -> false end)
    }

    {:ok, _} = Session.seal_unsettled(session, type: :outcome_unknown, run_id: run_id)
    {:ok, _} = Session.append(session, :"turn/start", maybe_put_run_id(%{}, run_id))

    try do
      # Built once per run, not once per step: the tool list never changes
      # mid-turn, and rebuilding ReqLLM specs on every step is pure waste
      # (a hundred steps × a dozen tools, plus whatever MCP merged in).
      steps(client, session, tools, max_steps, 0, %{loop_ctx | tool_specs: tool_specs!(tools)})
    after
      # Best-effort bookkeeping: if the session died mid-turn, the original
      # error must not be masked by a failure to close the turn.
      try do
        stop_active_tool_tasks(tracker)
        started_ids = started_call_ids(tracker)
        :ets.delete(tracker)

        seal_reason =
          case loop_ctx.should_cancel?.() do
            {:cancel, reason} -> format_cancel_reason(reason)
            _ -> "tool call interrupted before completion"
          end

        Session.seal_unsettled(session,
          run_id: run_id,
          started_call_ids: started_ids,
          reason: seal_reason
        )

        Session.append(session, :"turn/end", maybe_put_run_id(%{}, run_id))
      catch
        :exit, _ -> :ok
        :error, _ -> :ok
      end
    end
  end

  defp safe_session_id(session) do
    Session.id(session)
  catch
    :exit, _ -> nil
  end

  defp maybe_put_run_id(map, nil), do: map
  defp maybe_put_run_id(map, run_id), do: Map.put(map, "runId", to_string(run_id))

  defp started_call_ids(tracker) do
    tracker
    |> :ets.match({{:started, :"$1"}, :_})
    |> List.flatten()
    |> MapSet.new(&to_string/1)
  end

  defp stop_active_tool_tasks(tracker) do
    active_pids =
      tracker
      |> :ets.match({{:active_task, :_}, :"$1"})
      |> List.flatten()

    Enum.each(active_pids, fn pid ->
      if pid != self() and Process.alive?(pid) do
        ref = Process.monitor(pid)
        Process.exit(pid, :shutdown)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          500 ->
            Process.exit(pid, :kill)
            Process.demonitor(ref, [:flush])
        end
      end
    end)
  end

  defp spawn_owned_monitor(nil, fun), do: spawn_monitor(fun)

  defp spawn_owned_monitor(owner_pid, fun) do
    parent = self()

    :erlang.spawn_opt(
      fn ->
        # Self-linking is essential: Process.link/1 always links the caller, so
        # the parent cannot atomically install this ownership edge on our behalf.
        # No user stream/tool code runs until AgentRun has indexed this pid.
        Process.link(owner_pid)
        parent_ref = Process.monitor(parent)

        receive do
          {:agent_run_runner_start, ^owner_pid} ->
            Process.demonitor(parent_ref, [:flush])

          {:DOWN, ^parent_ref, :process, ^parent, reason} ->
            # The worker/Task died before it could register us. Avoid sending a
            # second, unrecognised EXIT to the still-live AgentRun.
            Process.unlink(owner_pid)
            exit(reason)
        end

        fun.()
      end,
      [:monitor]
    )
  end

  defp format_cancel_reason(reason) when is_binary(reason), do: reason
  defp format_cancel_reason(reason), do: "cancelled: #{inspect(reason)}"

  defp steps(_client, _session, _tools, max, max, _loop_ctx), do: {:error, :max_steps_exceeded}

  defp steps(client, session, tools, max_steps, n, loop_ctx) do
    case loop_ctx.should_cancel?.() do
      {:cancel, reason} ->
        {:error, {:cancelled, reason}}

      false ->
        {:ok, _} =
          Session.append(
            session,
            :"step/start",
            maybe_put_run_id(%{"n" => n}, loop_ctx.run_id)
          )

        with :ok <- check_token_budgets(client, session, loop_ctx.run_id),
             :ok <- compact_context(client, session, loop_ctx, n, 8),
             :ok <- check_token_budgets(client, session, loop_ctx.run_id),
             :ok <- check_cancelled(loop_ctx),
             {:ok, response} <-
               Client.stream(client, Session.messages(session), tools: loop_ctx.tool_specs),
             {:ok, classified} <- consume_stream(response, loop_ctx) do
          record_usage(session, classified.usage, loop_ctx, n)
          settle(classified, client, session, tools, max_steps, n, loop_ctx)
        end
    end
  end

  @doc """
  Compact session context once on demand, outside a turn.

  Unlike automatic compaction before model steps, this ignores the
  `:threshold` and minimum-source-size checks and runs even when
  `client.compaction` is `false` (a configured input ceiling is still
  required). `:prompt` appends extra focus instructions to the summary
  prompt; `:run_id`, `:session_id`, `:should_cancel?` and `:on_stream` behave
  as in `run/4`. Returns `{:ok, :compacted}`, `{:ok, :noop}` when there is
  no eligible prefix, or `{:error, reason}`. Callers must serialize this
  with turns on the same session.
  """
  @spec compact_now(Client.t(), pid(), Tools.t(), keyword()) ::
          {:ok, :compacted | :noop} | {:error, term()}
  def compact_now(%Client{} = client, session, %Tools{} = tools, opts \\ []) do
    run_id = Keyword.get(opts, :run_id)
    session_id = Keyword.get(opts, :session_id) || safe_session_id(session)
    client = Client.with_context(client, %{session_id: session_id, run_id: run_id})
    tracker = :ets.new(:pcw_compact_tracker, [:set, :public])

    loop_ctx = %{
      run_id: run_id,
      session_id: session_id,
      tracker: tracker,
      tool_specs: tool_specs!(tools),
      on_stream: Keyword.get(opts, :on_stream, fn _ -> :ok end),
      on_tool_start: fn _, _ -> :ok end,
      owner_pid: Keyword.get(opts, :owner_pid),
      should_cancel?: Keyword.get(opts, :should_cancel?, fn -> false end)
    }

    try do
      {:ok, _} = Session.seal_unsettled(session, type: :outcome_unknown, run_id: run_id)
      plan_opts = [force: true, prompt: Keyword.get(opts, :prompt)]

      case compact_once(client, session, loop_ctx, 0, plan_opts) do
        :skip -> {:ok, :noop}
        other -> other
      end
    after
      stop_active_tool_tasks(tracker)
      :ets.delete(tracker)
    end
  end

  # Bound summary work per step. Every pass must shorten the projection; normal
  # preflight still refuses irreducible inputs rather than dropping history.
  defp compact_context(_client, _session, _loop_ctx, _step, 0), do: :ok

  defp compact_context(client, session, loop_ctx, step, attempts) do
    case compact_once(client, session, loop_ctx, step, []) do
      :skip -> :ok
      {:ok, :compacted} -> compact_context(client, session, loop_ctx, step, attempts - 1)
      {:error, _} = error -> error
    end
  end

  defp compact_once(client, session, loop_ctx, step, plan_opts) do
    {events, messages} = Session.context_snapshot(session)

    case Compaction.plan(client, events, messages, loop_ctx.tool_specs, plan_opts) do
      :skip ->
        :skip

      {:error, _} = error ->
        error

      {:ok, plan} ->
        summary_client = %{
          client
          | purpose: :compaction,
            opts:
              client.opts
              |> Keyword.drop([:tools, :tool_choice])
              |> Keyword.put(:max_tokens, plan.max_tokens)
        }

        with :ok <- check_cancelled(loop_ctx),
             :ok <- check_token_budgets(client, session, loop_ctx.run_id),
             {:ok, _} <-
               Session.append(
                 session,
                 :"context/compaction-start",
                 maybe_put_run_id(
                   %{
                     "throughSeq" => plan.through,
                     "baseId" => plan.base_id,
                     "request" =>
                       Enum.map(plan.request, fn message ->
                         %{
                           "role" => Atom.to_string(message.role),
                           "content" => Enum.map(message.content, & &1.text)
                         }
                       end),
                     "maxTokens" => plan.max_tokens
                   },
                   loop_ctx.run_id
                 )
               ),
             {:ok, response} <- Client.stream(summary_client, plan.request, tools: []),
             {:ok, result} <- consume_stream(response, loop_ctx) do
          if result.usage do
            Session.append(
              session,
              :"llm/usage",
              maybe_put_run_id(
                %{
                  "step" => step,
                  "purpose" => "compaction",
                  "usage" => Usage.record(result.usage)
                },
                loop_ctx.run_id
              )
            )
          end

          with :ok <- check_cancelled(loop_ctx),
               :ok <- commit_compaction(session, plan, result, loop_ctx) do
            {:ok, :compacted}
          end
        end
    end
  end

  defp commit_compaction(session, plan, result, loop_ctx) do
    summary = String.trim(result.text || "")

    data =
      maybe_put_run_id(
        %{
          "version" => 1,
          "throughSeq" => plan.through,
          "preserveSeqs" => plan.preserve,
          "baseId" => plan.base_id,
          "summary" => summary
        },
        loop_ctx.run_id
      )

    # Reject empty, truncated, tool-calling, or over-budget summaries. Session
    # atomically validates the checkpoint and checks the actual projection shrinks.
    valid =
      result.type == :final_answer and
        result.finish_reason not in [:length, "length", :max_tokens, "max_tokens"] and
        summary != "" and TokenMeter.estimate_text(summary) <= plan.max_tokens

    if valid do
      with {:ok, _} <- Session.append(session, :"context/compaction", data),
           do: :ok
    else
      {:error,
       %{
         type: :compaction_failed,
         message: "summary was empty, incomplete, or exceeded its budget"
       }}
    end
  end

  defp check_cancelled(loop_ctx) do
    case loop_ctx.should_cancel?.() do
      false -> :ok
      {:cancel, reason} -> {:error, {:cancelled, reason}}
    end
  end

  defp check_token_budgets(
         %Client{max_run_tokens: nil, max_session_tokens: nil},
         _session,
         _run_id
       ),
       do: :ok

  defp check_token_budgets(%Client{} = client, session, run_id) do
    with :ok <- check_run_budget(client.max_run_tokens, session, run_id),
         :ok <- check_session_budget(client.max_session_tokens, session) do
      :ok
    end
  end

  defp check_run_budget(nil, _session, _run_id), do: :ok

  defp check_run_budget(limit, session, run_id),
    do: check_token_budget(:run, limit, run_usage(session, run_id))

  defp check_session_budget(nil, _session), do: :ok

  defp check_session_budget(limit, session),
    do: check_token_budget(:session, limit, Usage.for_session(session))

  defp run_usage(session, nil), do: Usage.for_current_turn(session)
  defp run_usage(session, run_id), do: Usage.for_run(session, run_id)

  defp check_token_budget(scope, limit, %{total_tokens: used})
       when is_integer(limit) and limit >= 0 do
    if used >= limit do
      {:error,
       %{
         type: :token_budget_exceeded,
         message: "#{scope} token budget exceeded: #{used} used, limit #{limit}",
         scope: scope,
         used_tokens: used,
         limit_tokens: limit
       }}
    else
      :ok
    end
  end

  defp check_token_budget(_scope, _limit, _usage), do: :ok

  defp record_usage(_session, nil, _loop_ctx, _step), do: :ok

  defp record_usage(session, usage, loop_ctx, step) do
    _ = Usage.append(session, loop_ctx.run_id, step, usage)
    :ok
  end

  defp settle(%{type: :final_answer} = result, _client, session, _tools, _max, _n, loop_ctx) do
    append_assistant(session, result, loop_ctx.run_id)
    {:ok, result.text}
  end

  defp settle(%{type: :tool_calls} = result, client, session, tools, max_steps, n, loop_ctx) do
    append_assistant(session, result, loop_ctx.run_id)

    case execute_calls(session, tools, result.tool_calls, loop_ctx) do
      :ok ->
        steps(client, session, tools, max_steps, n + 1, loop_ctx)

      {:error, _} = error ->
        error
    end
  end

  defp consume_stream(%StreamResponse{stream: stream, model: model} = response, loop_ctx) do
    try do
      case collect_chunks(stream, response, loop_ctx) do
        {:ok, chunks} ->
          acc = ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks)
          usage = response_usage(response) || ChunkAccumulator.finalize_usage(acc)

          text = ChunkAccumulator.finalize_text(acc)
          thinking = ChunkAccumulator.finalize_thinking(acc)
          tool_calls = ChunkAccumulator.finalize_tool_calls_for_response(acc)
          finish_reason = ChunkAccumulator.finalize_finish_reason(acc)
          reasoning_details = extract_reasoning_details(acc, chunks, model)

          actionable_tool_calls = Enum.reject(tool_calls, &ToolCall.flagged_builtin?/1)

          type =
            if actionable_tool_calls != [] or
                 finish_reason in [:tool_calls, "tool_calls", :tool_use, "tool_use"] do
              :tool_calls
            else
              :final_answer
            end

          {:ok,
           %{
             type: type,
             finish_reason: finish_reason,
             text: text,
             thinking: thinking,
             reasoning_details: reasoning_details,
             tool_calls: tool_calls,
             usage: usage
           }}

        {:error, _} = error ->
          error
      end
    after
      loop_ctx.on_stream.(nil)
      if response.metadata_handle, do: StreamResponse.close(response)
    end
  end

  defp collect_chunks(stream, response, loop_ctx) do
    parent = self()

    {pid, ref} =
      spawn_owned_monitor(loop_ctx.owner_pid, fn ->
        result =
          try do
            stream
            |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
              case loop_ctx.should_cancel?.() do
                {:cancel, reason} ->
                  cancel_stream_response(response)
                  {:halt, {:error, {:cancelled, reason}}}

                false ->
                  {:cont, {:ok, [chunk | acc]}}
              end
            end)
            |> case do
              {:ok, rev} -> {:ok, Enum.reverse(rev)}
              {:error, _} = error -> error
            end
          rescue
            error in [
              ReqLLM.Error.API.Stream,
              ReqLLM.Error.API.Request,
              ReqLLM.Error.API.Timeout
            ] ->
              {:error, error}
          end

        send(parent, {:stream_collected, self(), result})
      end)

    :ets.insert(loop_ctx.tracker, {{:active_task, :stream}, pid})
    loop_ctx.on_stream.({response, pid})

    try do
      receive do
        {:stream_collected, ^pid, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, ^pid, reason} ->
          cancel_stream_response(response)

          case loop_ctx.should_cancel?.() do
            {:cancel, cancel_reason} -> {:error, {:cancelled, cancel_reason}}
            false -> {:error, {:stream_crashed, reason}}
          end
      end
    after
      try do
        :ets.delete(loop_ctx.tracker, {:active_task, :stream})
      catch
        :error, :badarg -> :ok
      end
    end
  end

  defp cancel_stream_response(%StreamResponse{cancel: cancel} = response) do
    if is_function(cancel, 0), do: cancel.()
    if response.metadata_handle, do: StreamResponse.close(response)
    :ok
  catch
    _, _ -> :ok
  end

  defp response_usage(%StreamResponse{metadata_handle: nil}), do: nil

  defp response_usage(response) do
    ReqLLM.StreamResponse.usage(response)
  catch
    _, _ -> nil
  end

  defp extract_reasoning_details(acc, chunks, model) do
    case ChunkAccumulator.finalize_reasoning_details(acc) do
      details when is_list(details) and details != [] ->
        details

      _ ->
        extract_reasoning_from_thinking_chunks(chunks, provider_of(model))
    end
  end

  defp extract_reasoning_from_thinking_chunks(chunks, provider) do
    thinking_chunks =
      Enum.filter(chunks, fn
        %StreamChunk{type: :thinking} -> true
        _ -> false
      end)

    case thinking_chunks do
      [] ->
        []

      list ->
        text = Enum.map_join(list, "", &(&1.text || ""))

        merged_meta =
          Enum.reduce(list, %{}, fn %StreamChunk{metadata: meta}, acc ->
            Map.merge(acc, meta || %{})
          end)

        signature = merged_meta[:signature] || merged_meta["signature"]

        if signature != nil or Map.has_key?(merged_meta, :provider) do
          [
            %ReasoningDetails{
              text: text,
              signature: signature,
              encrypted?: (merged_meta[:encrypted?] || signature != nil) == true,
              provider: merged_meta[:provider] || provider,
              format: merged_meta[:format],
              index: 0,
              provider_data: merged_meta[:provider_data] || %{}
            }
          ]
        else
          []
        end
    end
  end

  defp provider_of(%{provider: provider}) when is_atom(provider), do: provider
  defp provider_of(_model), do: nil

  defp append_assistant(session, result, run_id) do
    data =
      %{
        "content" => result.text,
        "tool_calls" =>
          Enum.map(result.tool_calls, fn call ->
            %{"id" => call.id, "name" => call.name, "input" => call.arguments}
            |> maybe_put_call_metadata(Map.get(call, :metadata))
          end)
      }
      |> maybe_put_thinking(Map.get(result, :thinking))
      |> maybe_put_reasoning_details(Map.get(result, :reasoning_details))
      |> maybe_put_run_id(run_id)

    {:ok, _} = Session.append(session, :"assistant/message", data)
  end

  defp maybe_put_call_metadata(map, meta) when is_map(meta) and map_size(meta) > 0 do
    Map.put(map, "metadata", stringify_keys(meta))
  end

  defp maybe_put_call_metadata(map, _meta), do: map

  defp maybe_put_thinking(map, thinking) when is_binary(thinking) and thinking != "" do
    Map.put(map, "thinking", thinking)
  end

  defp maybe_put_thinking(map, _thinking), do: map

  defp maybe_put_reasoning_details(map, details) when is_list(details) and details != [] do
    Map.put(map, "reasoning_details", Enum.map(details, &encode_reasoning_detail/1))
  end

  defp maybe_put_reasoning_details(map, _details), do: map

  defp encode_reasoning_detail(%ReasoningDetails{} = detail) do
    %{
      "text" => detail.text,
      "signature" => detail.signature,
      "encrypted" => detail.encrypted? == true,
      "provider" => detail.provider && to_string(detail.provider),
      "format" => detail.format,
      "index" => detail.index || 0,
      "provider_data" => stringify_keys(detail.provider_data || %{})
    }
  end

  defp encode_reasoning_detail(detail) when is_map(detail), do: stringify_keys(detail)

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), stringify_keys(v)}
      {k, v} -> {to_string(k), stringify_keys(v)}
    end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(other), do: other

  defp execute_calls(_session, _tools, [], _loop_ctx), do: :ok

  defp execute_calls(session, tools, [call], loop_ctx) do
    case execute_one_call(tools, call, loop_ctx) do
      {:ok, result} ->
        append_tool_result(session, call, result, loop_ctx.run_id)
        :ok

      {:cancelled, reason} ->
        {:error, {:cancelled, reason}}
    end
  end

  defp execute_calls(session, tools, calls, loop_ctx) do
    outcomes =
      calls
      |> Task.async_stream(
        fn call -> {call, execute_one_call(tools, call, loop_ctx)} end,
        timeout: :infinity,
        ordered: true,
        max_concurrency: loop_ctx.tool_concurrency
      )
      |> Enum.map(fn
        {:ok, {call, outcome}} -> {call, outcome}
        {:exit, reason} -> {:exit, reason}
      end)

    cancelled =
      Enum.find_value(outcomes, fn
        {_call, {:cancelled, reason}} -> {:cancelled, reason}
        {:exit, :shutdown} -> loop_ctx.should_cancel?.() || {:cancelled, :shutdown}
        _ -> nil
      end)

    Enum.each(outcomes, fn
      {call, {:ok, result}} ->
        # Only persist completed tool results if the run has not been cancelled
        # mid-batch; otherwise let the after-block seal unsettled calls cleanly.
        if loop_ctx.should_cancel?.() == false do
          append_tool_result(session, call, result, loop_ctx.run_id)
        end

      _ ->
        :ok
    end)

    case cancelled || loop_ctx.should_cancel?.() do
      {:cancel, reason} -> {:error, {:cancelled, reason}}
      {:cancelled, reason} -> {:error, {:cancelled, reason}}
      false -> :ok
    end
  end

  defp execute_one_call(tools, call, loop_ctx) do
    case loop_ctx.should_cancel?.() do
      {:cancel, reason} ->
        {:cancelled, reason}

      false ->
        id_str = to_string(call.id)
        parent = self()
        :ets.insert(loop_ctx.tracker, {{:started, id_str}, true})

        {pid, ref} =
          spawn_owned_monitor(loop_ctx.owner_pid, fn ->
            res = Tools.execute(tools, call.name, call.arguments, %{tool_call_id: id_str})
            send(parent, {:tool_done, self(), res})
          end)

        :ets.insert(loop_ctx.tracker, {{:active_task, id_str}, pid})
        loop_ctx.on_tool_start.(id_str, pid)

        try do
          receive do
            {:tool_done, ^pid, result} ->
              Process.demonitor(ref, [:flush])
              {:ok, result}

            {:DOWN, ^ref, :process, ^pid, reason} ->
              case loop_ctx.should_cancel?.() do
                {:cancel, cancel_reason} ->
                  {:cancelled, cancel_reason}

                false ->
                  {:ok,
                   {:error, %{type: :crashed, message: "tool runner exited: #{inspect(reason)}"}}}
              end
          end
        after
          try do
            :ets.delete(loop_ctx.tracker, {:active_task, id_str})
          catch
            :error, :badarg -> :ok
          end
        end
    end
  end

  defp append_tool_result(session, call, result, run_id) do
    payload =
      %{"message" => ToolResult.from_result(call.id, call.name, result)}
      |> maybe_put_run_id(run_id)

    {:ok, _} = Session.append(session, :"tool/result", payload)
    :ok
  end

  # Our Tool schemas are already JSON Schema maps, which ReqLLM.tool/1
  # accepts directly as :parameter_schema. ReqLLM requires a :callback for
  # its own local-execution path; ours never runs (execution goes through
  # the Tools pipeline), so a placeholder satisfies the validation.
  # ReqLLM.tool/1 raises on an invalid schema — a programming error, which
  # the run's `after` still closes the turn around.
  defp tool_specs!(tools) do
    Enum.map(Tools.schemas(tools), fn schema ->
      ReqLLM.tool(
        name: schema.name,
        description: schema.description,
        parameter_schema: schema.parameters,
        callback: fn _args -> nil end
      )
    end)
  end
end
