# AGENTS.md — working in `purple_chonky_whale`

"Elixir's DSH implementation" (`README.md`), named after the 「紫色大肥鱼」 meme:
a coding agent whose whole world is a durable session log, five pluggable
seams, and a small set of plain-module tools. Everything below was read out of
this tree; nothing is aspirational.

## Commands

```sh
mix compile            # deps are vendored under deps/; Dexterous apps come from a sparse checkout
mix test               # 207 tests / 0 doctests, ~5s; runtimes are skipped when absent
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

The executor is a fourth, internal seam: `Tools.Executor` (model-facing
surface) → `Executor.Runtime` behaviour (`run/2`) → a *plan* → `Executor.Runner`
(the only place a subprocess is actually spawned and only place that touches a
temp file).

## Module map

> **Execution core lives in `apps/pcw_core`:** `Tool`, `ToolResult`,
> `Security.*`, `Sandbox*`, `Executor.{Runner,Collector,Archive,Runtime}`,
> `Executor.Runtimes.*` and `Tools.{Read,Write,Edit,Glob,Grep,Walk,AtomicFile,Executor}`
> are compiled by the dependency-free-of-LLMs `:pcw_core` app under their
> `PurpleChonkyWhale.*` names (see [`../pcw_core/AGENTS.md`](../pcw_core/AGENTS.md)).
> The remote worker (`Krill`, `Krill.RemoteRunner`, `Krill.Remote.*`) lives in
> `apps/krill` (see [`../krill/AGENTS.md`](../krill/AGENTS.md)). This app
> depends on `:pcw_core` and keeps `Session`, `AgentLoop`, `AgentRun`, `LLM`,
> `MCP`, `Memory`, the `Tools` registry and `Executor.OutputArchive`.

- `PurpleChonkyWhale` — an empty namespace module; `Application` starts the
  default `AgentRunRegistry`, `AgentRunSupervisor` and `AgentRun.Outcomes`.
- `AgentRun` / `AgentRunSupervisor` — supervised per-execution process and its
  supervisor/registry (`:runs` when mounted as a component). `start/1`,
  `await/2`, `cancel/2`, `steer/2`, `status/1`, `run_id/1`; every run settles at
  most once, and terminal state is durable even though the process is
  `:temporary` (`AgentRun.Outcomes` is the durable result cache). `start/1`
  accepts `:parts` to attach content parts (e.g. images) to the prompt's
  `user/message` event.
- `LLM` / `LLM.Client` — component and the client consumers get. `:backend`
  defaults to `ReqLLM` and is swapped for a fake in tests.
- `TokenMeter` — conservative preflight estimates for messages and tool
  definitions. `LLM.Client` checks them after the `llm/request` waterfall and
  before the backend call; `:context_window` (filled by `Cirrus.LLM` from
  `Cirrus.context_window/1`), `:max_input_tokens`, and `:context_reserve`
  bound the input. `:max_run_tokens` / `:max_session_tokens` are enforced by
  `AgentLoop` before each model step.
- `Usage` — provider-usage accounting over the durable log. A settled model
  step appends a non-model-visible `:"llm/usage"` event; `Usage.for_session/1`
  and `Usage.for_run/2` sum tokens and reported `total_cost`, keeping
  unpriced calls visible.
- `Compaction` — automatic synchronous context reduction before model steps
  at 80% of the input ceiling (`LLM` config `:compaction`, `false` disables).
  Plans retain a recent tail, all system messages and the latest user input;
  cuts never split tool batches. Summary requests are logged as
  `context/compaction-start`, run without tools through the normal client and
  cancellation path, and their usage counts toward run/session budgets.
  Valid summaries append `context/compaction` checkpoints; `Session.messages/1`
  projects preserved messages + summary + uncovered tail, including messages
  arriving during summarization. Raw logs remain intact for Mammatus. Invalid,
  stale, truncated or non-shrinking summaries never replace context. No input
  ceiling means no automatic compaction; oversized indivisible inputs still
  fail the hard guard. Request hooks see `purpose: :compaction`; summary
  chunks are not emitted to user-facing stream listeners.
- `Sessions` / `Session` — store handle and the append-only JSONL log
  (`GenServer`). V1 files have a physical header followed by events with
  `seq`/`id`/`parent_id`/`at`; headerless v0 files retain their disk shape.
  The log persists before advancing memory, replays on open, and broadcasts
  every append. A `user/message` may carry `"userId"` to mark the speaker in
  multi-actor logs (the projection prefixes it); single-user logs omit it.
  Binary image parts never enter the JSONL: append externalizes them to
  content-addressed files under `<dir>/blobs/`, the event keeps a
  `%{"type" => "image", "blob", "mediaType", "bytes"}` reference, and
  projection rehydrates the bytes (a missing blob degrades to a text
  placeholder, never a projection failure). This applies to any event;
  `user/message` attachments ride the optional `"parts"` key and project to
  a multi-part user message.
  Internal helpers are `Session.Log` (format, replay/recovery and append),
  `Session.Media` (blob externalization/rehydration), and `Session.Projection`
  (provider messages and batch ordering). `Session` owns validation, tool-call
  indexing and persist-before-broadcast/state-update ordering; helpers add no
  processes, and public projection still runs in the caller.
- `Presets` — **moved to the `noctilucent` app** (`Noctilucent.Presets`):
  persona compositions are application policy, not kernel. The kernel keeps
  only the conventions the presets rely on: the `:tools` env keys `:cwd`,
  `:skill_dirs` and `:vision?` (whether the model accepts image input).
- `Memory` — the `:memory` seam: layered file-backed memory, one `MEMORY.md`
  per layer directory, ordered most-specific-first. `recall/1` concatenates
  layers (per-layer byte cap, truncation noted) for the caller to log as a
  `system/message`; `remember/2` appends one dated line to the innermost
  writable layer (layers default to read-only); `update_many/2` rewrites
  matching lines atomically (all matches validated before writing),
  `delete/2` removes matching lines. `Tools.MemorySave` (`memory_save`),
  `Tools.MemoryUpdate` (`memory_update` — a batch list, so one call covers
  update-many) and `Tools.MemoryDelete` (`memory_delete`) reach the handle
  through the scope carried in the tools env.
- `ToolResult` — converts callback results to the canonical `toolResult`
  message (`content`, `details`, `isError`) and projects them to ReqLLM.
  `{:ok, {:parts, parts}}` outputs (built with `text_part/1` / `image_part/2`)
  become multi-part `content`; image parts project to `ContentPart.image/2`.
- `Tools` — registry + fail-closed monotonic pipeline (`lookup/2`, `schemas/1`,
  `execute/3`); typed results `{:ok, _}` | `{:error, %{type:, message:}}` with
  `:type ∈ {:unknown_tool, :denied, :crashed}`. `execute/4` runs
  `tools/pre-execute` monotonically (once `{:deny, _}` is set it cannot be
  undone, grants combine via `Security.Grant.narrow/2`, and any hook crash or
  invalid payload fails closed to `:denied`). With `require_grant?: true`,
  every call requires an explicit `{:allow, %Security.Grant{}}` covering the
  target tool's capabilities and optional runtime/root constraints. With
  `:mcp_servers` configured it also owns the MCP clients (supervisor +
  registry, lifetime bound to the composition via `Context.track/2`, like
  `Sessions`) and merges their generated tool modules into the registry; a
  static tool wins a name collision (with a warning). The `%Tools{}` handle
  keeps the `%MCP{}` in its `:mcp` field. Calls whose module declares
  `:fs_write` are serialized per write target (`Tool.write_target/3`: the
  tool's own `write_target/2`, else `file_path`/`path`) so concurrent edits of
  one file cannot erase each other; `Tools.Edit`/`Tools.Write` replace files
  atomically (`Tools.AtomicFile`, temp + rename).
- `MCP` — MCP servers as a tool source (internal, not a seam): connects to
  each declared server via Anubis, lists its tools and `Module.create/3`s a
  self-contained `Tool` module per tool, named `mcp_<server>_<tool>`
  (non-`[a-zA-Z0-9_]` characters become `_`, runs collapse, collisions get a
  hash suffix). Fail-open per server: a server that won't start or handshake
  is dropped with a warning, and clients are `:temporary` children so a
  crash-looper can't exhaust the supervisor and kill healthy siblings.
  `call/4` maps MCP results onto the tool contract (text joined, images
  base64-decoded into `{:parts, parts}`, errors → `{:error, %{type: :mcp}}`,
  never raising). A composition with a streamable-HTTP server gets one Finch
  pool supervised next to the clients (Anubis requires the caller to own the
  pool); a transport naming its own `:finch_name` is used as given, stdio-only
  compositions get none. `:backend` defaults to `Anubis.Client` and is faked
  in tests, mirroring `LLM`'s `:backend`.
- `Tool` — the tool contract (`schema/0`, `execute/2`, optional `capabilities/0`)
  plus `capabilities/1` (defaulting undeclared tools to `[:unknown]`),
  `resolve_path/2` and `authorize_path/3`.
- `Security.Grant` — structured capability grant (`capabilities`, `tools`,
  `writable_roots`, `readable_roots`, `allowed_runtimes`, `network?`,
  `expires_at`) with `allows?/4`, monotonic `narrow/2`, and `apply_to_env/2`.
- `Sandbox` / `Sandbox.Profile` / `Sandbox.Backend` / `Sandbox.{Host, Docker}` —
  the `:sandbox` seam (`provide: [:sandbox]`) bounding subprocess execution
  for both `Executor.Runner` plans and `{:stdio, opts}` `MCP` servers.
  `Profile` enforces monotonic narrowing of `mode`, `writable_roots`,
  `readable_roots`, and `network?` (`false | true | :on_grant`), failing
  closed (`fail_open?: false`) when the selected backend is unavailable.
  `Host` is the runnable pass-through backend; `Docker` wraps plans and stdio
  transports into `--network=none --cap-drop=ALL --read-only` containers.
- `Security.PathGuard` — kernel-level path boundary enforcement (`realpath`
  with symlink-loop cap, segment-aware workspace root checks) and an
  unconditional write self-destruct floor (filesystem roots, OS system dirs,
  `System.user_home/0` & sensitive user/harness subdirs, `env[:protected_dirs]`).
  Used by `Read`/`Write`/`Edit`/`Glob`/`Grep` and `Executor`'s `cwd`.
- `Tools.{Read, Write, Edit, Glob, Grep, Executor, TodoWrite, Skill, Recompile}` — the built-ins.
  `Read` returns image files (png/jpeg/gif/webp, ≤ 5 MB) as viewable image
  parts, or a text description when the env's `vision?` is false or the bytes
  fail the structural check of `valid_image_data?/2` (PNG signature+IEND,
  JPEG SOI/EOI, GIF header+trailer, WebP RIFF header — corrupt/truncated
  files must never enter the session log: one bad image makes the provider
  reject every later request); its `image_media_type/1` / `max_image_bytes/0`
  / `valid_image_data?/2` helpers are public so front ends (e.g. the
  Noctilucent CLI's `@path` attachments) share the same policy.
  `Tools.Walk` is the shared deterministic, symlink-safe, prune-aware walk and
  glob compiler used by `glob`/`grep`; `TodoWrite` also emits `:"tools/todo"`.
- `Executor.Runner` (in `pcw_core`) — port executor (`Runner.run/2` dispatches to
  `env[:runner]` when set, e.g. `Krill.RemoteRunner`; `Executor.Collector` owns
  head+tail capping, EOL normalization, OEM-codepage decoding and
  `Executor.Archive` callbacks): merges stdout/stderr, treats a settled
  process as a result (`exit status N` appended), kills the whole tree on
  timeout, caps output head+tail, normalizes EOL, transcodes OEM-codepage
  bytes, filters host env to an allowlist (explicitly unsetting secrets via
  `false`), and pins `TEMP`/`TMP`/`TMPDIR` to a per-run scratch dir.
- `Executor.OutputArchive` (here) — session-owned `Executor.Archive`
  implementation injected by `AgentLoop` as `env[:output_archive]` (without it,
  `Runner` uses `NullArchive` and keeps preview-only behavior). Adds only
  that session's output directory to readable roots and protected write dirs;
  explicit grant narrowing still applies. `output/start` / `output/end` log
  paths, call/run identity, byte counts and exit/timeout/interrupted outcome.
  Head/tail previews point to UTF-8 files for `read`/`grep` when truncated.
  A monitored writer survives runner cancellation, preserving received bytes;
  whole-VM crashes can leave `.raw` files and only a start record. Default
  archive limit is 64 MiB/call (`env[:max_saved_output_bytes]`), with limits
  and storage errors explicit. Files persist with the session, without TTL.
  With `Krill.RemoteRunner`, raw chunks stream back to A so archiving stays here.
- `Executor.Runtimes.{Shell, PowerShell, Python, Elixir, ElixirSubprocess}` —
  each a `Executor.Runtime`; all but `Elixir` build plans (script content plus
  the `:script` placeholder) for `Runner`, while `Elixir` evaluates in-process
  with a stand-in group leader capturing IO (disabled by default; opt in via
  `env[:allowed_runtimes]`). `PowerShell` prepends `$ErrorActionPreference = 'Stop'`
  and `Set-StrictMode -Version Latest`; POSIX `Shell` prepends `set -euo pipefail`
  (or `set -eu` for plain `sh`/`dash`).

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
