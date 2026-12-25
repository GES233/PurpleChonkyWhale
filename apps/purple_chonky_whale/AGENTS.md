# AGENTS.md — working in `purple_chonky_whale`

"Elixir's DSH implementation" (`README.md`), named after the 「紫色大肥鱼」 meme:
a coding agent whose whole world is a durable session log, five pluggable
seams, and a small set of plain-module tools.

This file is the working guide for the kernel app. Module moduledocs are the
design record for behaviour; the sections below cover commands, architecture,
invariants and pitfalls. The execution core and the remote worker have their
own docs: [`../pcw_core/AGENTS.md`](../pcw_core/AGENTS.md) and
[`../krill/AGENTS.md`](../krill/AGENTS.md).

## Commands

```sh
mix compile            # deps are vendored under deps/; Dexterous apps come from a sparse checkout
mix test               # runtimes are skipped when absent
mix format             # .formatter.exs covers mix.exs, config/, lib/, test/ — NOT examples/
```

Run things from the umbrella root without config:
`mix run apps/purple_chonky_whale/examples/session_demo.exs` needs no network.
`examples/smoke_llm.exs`, `examples/agent.exs`, `examples/multi_turn_agent.exs`
hit a live provider (API keys come from the gitignored root `.env`, auto-loaded
by ReqLLM when launched from the root; `examples/agent.exs` defaults to
`deepseek:deepseek-flash`).

## Architecture: five seams + one driver

A *composition* is a Dexterous `Context` scope + `DexterousLoader.Entry`
records. Coeffects are the seam handles; provisions are declared with
`use Dexterous.Component, provide: [...]`. Nothing global: a component's config
is given per entry, e.g. in `examples/agent.exs`.

| Seam | Provider (component) | Provision | Events |
| --- | --- | --- | --- |
| `:llm` | `PurpleChonkyWhale.LLM` (config `:model` required; other keys pass through to ReqLLM except the budget keys below) | `%LLM.Client{}` | `llm/request` (waterfall), `llm/chunk`, `llm/usage` (emits) |
| `:sessions` | `PurpleChonkyWhale.Sessions` (config `:dir` required) | `%Sessions{}` | `session/event` (emit, per append) |
| `:tools` | `PurpleChonkyWhale.Tools` (config `:tools`, `:env`, `:mcp_servers`, `:require_grant?`, `:require_sandbox?`, `:sandbox`) | `%Tools{}` registry | `tools/pre-execute` (monotonic waterfall over `%{name:, arguments:, capabilities:, decision:}`), `tools/post-execute` (emit) |
| `:memory` | `PurpleChonkyWhale.Memory` (config `:layers`) | `%Memory{}` | `memory/recall`, `memory/remember` (emits) |
| `:sandbox` | `PurpleChonkyWhale.Sandbox` (config `:backend`, `:mode`, `:cwd`, `:network?`, `:fail_open?`, `:backend_opts`) | `%Sandbox{}` | — |

`PurpleChonkyWhale.AgentLoop.run/4` is the driver: it seals any tool calls left
unsettled by an interrupted turn, logs `turn/start`, then loops over
`step/start`, stream via `Client.stream/3`, `assistant/message`, execute each
tool call through `Tools.execute/3` (a batch runs concurrently, capped by
`:tool_concurrency`, default `System.schedulers_online()`), `tool/result` —
until a final answer, `:max_steps_exceeded` (default 100), or a hit on its
`:should_cancel?` predicate. Its `after` block stops in-flight stream/tool
tasks, seals dangling calls and appends `turn/end`, so a dying session cannot
mask the real error. The loop keeps **no history of its own** — the model's
view is exactly `Session.messages/1`.

`PurpleChonkyWhale.AgentRun.start/1` wraps one driver call in a supervised
`GenServer` (`restart: :temporary`): it binds `session_id`/`run_id` across LLM
and tool events, writes `run/start` before model work, settles **once** with a
single `run/{completed,failed,cancelled}` event, and exposes `await/2`,
`cancel/2` (cooperative stream + subprocess cancellation) and `steer/2`.
Applications start a default registry and supervisor; a composition may mount
`AgentRunSupervisor` as its `:runs` component instead.

The executor is an internal layer behind the tools seam: `Tools.Executor`
(model-facing surface) → `Executor.Runtime` behaviour (`run/2`) → a *plan* →
`Executor.Runner` (the only place a subprocess is actually spawned and only
place that touches a temp file). That plan/runtime machinery lives in
`apps/pcw_core`.

## Module map

The execution core lives in `apps/pcw_core`, compiled under the same
`PurpleChonkyWhale.*` names: `Tool`, `ToolResult`, `Security.*`, `Sandbox*`,
`Executor.{Runner,Collector,Archive,Runtime,Runtimes.*}` and
`Tools.{Read,Write,Edit,Glob,Grep,Walk,AtomicFile,Executor}`. Read
[`../pcw_core/AGENTS.md`](../pcw_core/AGENTS.md) for those modules. The list
below is the kernel app; for any module, the moduledoc is the full design
record.

- `PurpleChonkyWhale` / `Application` — namespace module; `Application` starts
  the default `AgentRunRegistry`, `AgentRunSupervisor` and `AgentRun.Outcomes`.
- `AgentLoop` — the driver described above; it keeps no history of its own.
- `AgentRun` / `AgentRunSupervisor` / `AgentRun.Outcomes` — supervised
  per-execution process and its supervisor/registry (`:runs` when mounted as a
  component), plus the durable result cache. `start/1` accepts `:parts` to
  attach content parts (e.g. images) to the prompt's `user/message` event.
- `LLM` / `LLM.Client` — the `:llm` component and the client consumers get;
  `:backend` defaults to `ReqLLM` and is swapped for a fake in tests.
- `TokenMeter` / `Usage` — preflight context estimates checked by `LLM.Client`,
  and provider-usage/cost accounting over the durable log.
- `Compaction` — context reduction before model steps (and on demand via
  `AgentLoop.compact_now/4`): plans, summary checkpoints, staleness and
  projection rules. Read its moduledoc before
  changing `Session.messages/1` or the summary path.
- `Sessions` / `Session` with internal helpers `Session.Log`, `Session.Media`
  and `Session.Projection` — the `:sessions` store, append-only JSONL format
  and recovery, image-blob externalization/rehydration, and provider-message
  projection. `Session` owns validation, tool-call indexing and
  persist-before-broadcast/state-update ordering; helpers start no processes.
- `Memory` with `Tools.MemorySave` / `Tools.MemoryUpdate` / `Tools.MemoryDelete`
  — the `:memory` seam (layered `MEMORY.md` files) and its model tools.
- `Tools` — the `:tools` registry and fail-closed `tools/pre-execute` pipeline,
  MCP tool merging, and per-write-target serialization.
- `MCP` — MCP servers as a tool source (internal, not a seam): clients,
  generated tool modules and failure handling.
- `Executor.OutputArchive` — session-owned `Executor.Archive` implementation
  injected by `AgentLoop` as `env[:output_archive]`; see its moduledoc for the
  archive format and limits.
- `Tools.TodoWrite`, `Tools.Skill`, `Tools.Recompile` — kernel-only built-ins.
- `Presets` moved to `noctilucent` (`Noctilucent.Presets`). The kernel keeps
  only the conventions the presets rely on: the `:tools` env keys `:cwd`,
  `:skill_dirs` and `:vision?`.

  The seam table above names each component's config keys and events; the
  provider module's moduledoc owns the behaviour behind them. Do not restate
  those details here.

  The `:tools` registry normalizes its configured env and every per-call env
  merge into a `PurpleChonkyWhale.Tool.Env`; presets and the agent loop build
  that typed environment instead of passing bare maps between apps.

## Invariants to respect

- **Tools never raise into the pipeline.** Return `{:ok, output}` /
  `{:error, reason}`; `Tools.execute/3` rescues/catches anything else as
  `:crashed`. Model-supplied args are string-keyed maps; env values are read
  with Access (`env[:cwd]`) because direct callers may pass a keyword list.
- **A failing process is not a tool error.** Only a timeout is `{:error, _}`
  in the executor; a failing test run comes back `{:ok, output}` with
  `exit status N`. Its canonical tool result therefore has `isError: false`.
- **Nothing invalid-UTF-8 may reach JSON.** `Session` scrubs payloads on
  append; `Runner.decode_as/2` transcodes/scrubs console bytes. Tool output is
  persisted as JSON, which would refuse invalid bytes outright.
- **Model-visible means logged.** The only projection is `Session.messages/1`;
  markers (`turn/start`, `step/start`, …) and unknown event types are durable
  but skipped. Event payloads use **string** keys in `data`.
- **Budgets refuse before the next call.** A request over the estimated
  context budget fails in `LLM.Client`; run/session token budgets fail before
  the next step in `AgentLoop`. Provider usage is recorded after a settled
  step, so an in-flight call may overshoot by its output.
- **Tool batches are provider-safe.** Each declared call has at most one result
  per batch; results project in assistant call order, deferred user/assistant
  input follows the complete batch, and projecting an unsettled batch raises
  instead of emitting an invalid provider request (`Session.seal_unsettled/2`
  seals interrupted batches with synthetic error results).
- **Plans are plain data; runtimes never touch the filesystem.** A plan is
  `%{exe, args, cwd, script}` where `script` is *content* and the `:script`
  atom marks where its path belongs; `Runner.run/2` writes it to a fresh temp
  dir and cleans up. Keep it that way — it is the documented opening for a
  remote/sandbox runner.
- **Moduledocs are the design record.** Modules carry long "why" comments
  (platform gotchas, WSL, codepages, HMR). Update them together with behaviour.
  Constants that moduledocs interpolate are declared *before* the moduledoc
  (`Executor`, `Runner`, `Walk`, `PowerShell`) — keep that order.
- **Config is per composition.** There is no global tool registry; a new tool
  must be added to the `tools:` list of each composition (see the `examples/`).

## Pitfalls

- `runtime: "elixir"` runs in *this* BEAM: no isolation, side effects are not
  undoable, a timeout only stops the damage. `elixir_subprocess` is the
  isolated one.
- Agent runs are `restart: :temporary` on purpose: an interrupted run's
  in-flight tool calls may have unknown side effects, so OTP must never
  restart it. Resume by starting a new run on the same session log.
- `recompile` needs `Mix.env() == :dev` under `mix run`; it starts
  `DexterousHMR` lazily and refuses cleanly elsewhere. Tests override it with
  `:dexterous_hmr`'s `:compile_fun` config and must restore "absent" with
  `Application.delete_env/2` (`put_env(key, nil)` breaks `Keyword.get`).
- `DexterousHMR` is a named singleton; `test/.../recompile_test.exs` stops it
  in `on_exit`. Keep that hygiene for any test touching it.
- `Context.use/3` is asynchronous: tests and examples poll `Context.get/2` (see
  the `eventually/await` helpers) instead of assuming the provision is bound.
  Tests that use a shared scope / named process are `async: false`.
- Platform guards are load-bearing: POSIX-shell tests are wrapped in
  `if sh = posix_shell()`, symlink tests in `with :ok <- File.ln_s(...)`, and
  codepage assertions branch on the machine's `chcp`. Do not "simplify" them.
- Windows specifics, all deliberate: a `bash.exe` under `%SystemRoot%` is the
  WSL launcher and is refused; `cmd.exe` loses grandchildren's output (and
  quoted commands go through a temp `.cmd` instead); PowerShell scripts get a
  UTF-8 BOM and `-File`; Python is pinned to `PYTHONIOENCODING=utf-8` unless the
  composition's `:shell_env` overrides it.
- Codepagex only compiles the pages whitelisted in `config/config.exs`; adding
  one means changing that list and recompiling `codepagex`.
- `.formatter.exs` inputs exclude `examples/`; formatting them is not covered
  by `mix format`.
- `Tools.Walk` prunes by directory *name* (`.git`, `_build`, `deps`, `.bloop`,
  `build`, `target`, …) plus `.gitignore`/`.ignore` rules and never follows
  symlinked dirs; override per call with `env[:search_ignore_dirs]` (`[]`
  disables all pruning and walks everything reachable).
- MCP servers are external processes and fail open on purpose: a dead server
  (e.g. the ableton server when Ableton Live is not running) logs a warning
  and its tools are simply absent — never a composition failure. Don't add a
  "strict" path without a config flag. `MCP.tool_modules/2` creates atoms
  (`Module.create/3`), bounded by composition × server × tool — fine for
  declared config, never call it on unbounded input.
