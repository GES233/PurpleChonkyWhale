# AGENTS.md — working in `noctilucent`

The personal agent application on top of `purple_chonky_whale` (read
[`../purple_chonky_whale/AGENTS.md`](../purple_chonky_whale/AGENTS.md) first —
the kernel's invariants apply here). Opinions live in this app; the kernel
stays generic.

## What's here

- `Noctilucent.Presets` — the persona presets: `coding` / `personal` / `tutor`
  compositions of model, session dir, tool set, skill directory chain and
  system prompt (`entries/2` + `system_prompt/2`). A persona is a
  *descriptor* (plain map: `model`, `tools`, `sandbox_mode`, `hmr?`,
  `prompt`), not code — the built-ins are data literals, and
  `config :noctilucent, :personas` shallow-merges overrides onto a built-in
  or defines config-only personas (`descriptor/1` resolves; unknown names
  raise `ArgumentError` from `entries/2`/`system_prompt/2`). Mounts `:sandbox`
  (`PurpleChonkyWhale.Sandbox`, the descriptor's `sandbox_mode`,
  `network?: :on_grant`, `fail_open?: false`), mounts
  `:memory` with persona-writable (`<home>/<persona>/memory`) → global
  read-only (`~/.agents/memory`) layers, sets `require_grant?: true`,
  `require_sandbox?: true`, `sandbox`, and `protected_dirs`/`allowed_runtimes`
  on `:tools`, mounts `:policy` (`Noctilucent.Policy`), and derives the
  `:tools` env's `vision?` via `Cirrus.vision?/1` (the `:llm` entry mounts
  `Cirrus.LLM`, so `model:` also accepts `Cirrus` aliases like `:fast`).
  Mounts the `:history` component (`Mammatus`): the
  persona's own session dir indexed into `<home>/<persona>/history.sqlite3`,
  with the four `history_*` tools appended to every tool list;
  `:history_opts` passes through (external sources — kimi/codex/claude logs —
  opt in there). `:mcp_servers`, `:policy_opts`, and `:sandbox_opts` pass
  through to their entries. Persona isolation falls out of the composition:
  separate session dirs, tool sets, policy leases, sandbox configs and scopes.
- `Noctilucent.Policy` — the `:policy` component (`provide: [:policy]`) and a
  thin adapter over `apps/clearance`. It starts `Clearance.Policy` with this
  app's opinions only: the shared `Clearance.Lint` analyzers for `execute`,
  `runtime: "elixir"` forced to ask (it evaluates in this BEAM), protected
  dirs derived from the persona `home`, and the CLI's `:ask` option mapped to
  Clearance's `:asker`. The ladder, leases, prompt serialization and the
  shell/AST rules live in `apps/clearance`; mount `Clearance.Component`
  directly when you want a different asker.
- `Noctilucent.Host` — the session host: a plain struct + functions (not a
  GenServer) holding one composition (`ctx`, loader, seam handles) and its
  session lifecycle. `start/1` validates cwd (returns `{:error, _}` — never
  `System.halt`), starts the loader (mounting a per-composition `:runs`
  `AgentRunSupervisor`), registers `DexterousHMR` when the descriptor's
  `hmr?` is set, awaits the seams, builds the system prompt and opens the
  session (fresh logs are seeded with the persona's system prompt plus the
  recalled memory as a second `system/message` — recalled memory is
  model-visible, therefore logged; resumed sessions keep their log
  untouched). `open_session/2` switches/resumes, `start_turn/3` hands a
  prompt to `AgentRun`, `close/1` stops runs before retiring the
  composition, and `leases/1` / `revoke_all/1` wrap the policy (also on
  plain `%{policy: ...}` maps). Front-end concerns are injected: the
  approval asker via `:ask` (default deny-all), render subscriptions via the
  front end's own `Context.on/3` against `host.ctx`.
- `Noctilucent.Application` / `Noctilucent.Gateway` /
  `Noctilucent.Conversation` — the supervised conversation service.
  `Noctilucent.Application` starts `ConversationRegistry` and
  `ConversationSupervisor` (`:rest_for_one`). `Gateway.open/1` starts or
  attaches to a `:temporary` `Conversation` keyed by `{home, persona,
  session}` (trusted in-process API only; a future transport must
  authenticate). Each `Conversation` owns one `Host` (kept alive by its
  linked `Conversation.Resources`, which also forwards seam events and
  retires the composition on exit), serializes client attach/detach, a FIFO
  submission queue, run monitoring (`AgentRun.Outcomes` supplies the
  terminal result on `:DOWN`), and single-use approvals. Detaching or EOF
  never cancels a run or answers an approval; `close/1` cancels and stops.
- Remote krill mode (`--remote NODE` / `Host.start(remote: ...)`) — runs the
  workspace on a krill worker node (B, see `apps/krill/AGENTS.md`). `Host.start/1`
  handshakes via `Krill.Transport` (`Erpc` over BEAM distribution), skips the
  local `File.dir?(cwd)` check, resolves relative `--cwd` against B's root and
  records B's OS/shell in the system prompt. `Presets.entries/2` swaps the
  five file tools for `Krill.Remote.*` proxies, drops `Recompile` (and skips
  local HMR registration) and sets `env[:runner] = Krill.RemoteRunner` so
  `execute` plans run on B while `OutputArchive` stays on A. Clearance
  approvals, memory, history and session logs stay on A.
- `Noctilucent.CLI` — the terminal client (`mix noctilucent`, see
  `lib/mix/tasks/noctilucent.ex`), a thin adapter over `Gateway` /
  `Conversation` split into `CLI.Options` (argv/help, including `--remote
  NODE`), `CLI.Attachments` (`@path` images), `CLI.Renderer` (seam events,
  approval prompts, usage) and `CLI.Terminal` (stdin loop, subscription
  switching). Slash
  commands `/quit` `/exit` `/cancel` `/steer` `/compact` (optional prompt adds
  summary focus instructions) `/reset` `/sessions` `/resume`
  `/log` `/usage` `/grants` `/revoke` `/help`, inline interactive tool approval
  prompts (`[y]` once,
  `[l]` 15m capability lease, `[n]` deny), and
  inline image attachments via `@path/to/img.png` (truncated trailing
  punctuation is stripped from tokens; corrupt/truncated images are skipped
  with a notice via the read tool's `valid_image_data?/2`). Rendering is
  driven by forwarded seam events (`llm/chunk`, `tools/post-execute`,
  `tools/todo`, `memory/remember`, `memory/update`, `memory/delete`), not by
  the input loop.
- `examples/image_demo.exs` — one-shot image-reading demo against a live
  provider.

## Conventions

- Entry point: `mix noctilucent [options]` from the umbrella root (the root
  `.env` is picked up for API keys). `--base-url` covers relays, e.g. the
  Kimi coding endpoint:
  `mix noctilucent -m anthropic:kimi-for-coding --base-url https://api.kimi.com/coding`
- Packaging: `MIX_ENV=prod mix release` from the umbrella root builds the
  self-contained directory release in `_build/prod/rel/noctilucent`. Its root
  `noctilucent.bat` / `noctilucent` launchers come from `rel/overlays/`, start
  the release applications through `eval`, and forward CLI arguments. The root
  `.env` is not bundled, and `recompile` remains dev-only.
- The coding persona wires `DexterousHMR` for its `recompile` tool; other
  personas don't need it.
- State lives under `~/.pcw` by default: `sessions/<persona>/` (plus `blobs/`
  per session dir), `<persona>/skills/` and `<persona>/memory/MEMORY.md`;
  the global read-only memory layer is `~/.agents/memory/MEMORY.md`.
- `examples/` is excluded from `mix format` (each app's `.formatter.exs`
  covers only `{lib,test}/**`).
