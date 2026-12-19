# AGENTS.md — umbrella root

This is an umbrella project. The harness library and its design record live
in [`apps/purple_chonky_whale`](apps/purple_chonky_whale/AGENTS.md) — read
that file before working in `apps/purple_chonky_whale`.

Apps:

- `apps/pcw_core` — the dependency-light execution core of the kernel
  (`PurpleChonkyWhale.Tool`, `ToolResult`, `Security.{Grant,PathGuard}`,
  `Sandbox*`, `Executor.{Runner,Collector,Archive,Runtime}`,
  `Executor.Runtimes.*` and the file/`execute` tools). Starts no processes
  and has no LLM/MCP deps (only `dexterous`, `codepagex`, `jason`), so both
  the brain kernel and `krill` can share it. See
  [`apps/pcw_core/AGENTS.md`](apps/pcw_core/AGENTS.md).
- `apps/purple_chonky_whale` — the agent harness library (brain kernel +
  seams; depends on `apps/pcw_core` for the execution core and built-in
  file/`execute` tools). All architecture invariants are documented in its
  AGENTS.md.
- `apps/krill` — the standalone krill worker (`Krill`, `Krill.Transport.Erpc`,
  `Krill.RemoteRunner`, `Krill.Remote.*`, `mix krill`,
  `MIX_ENV=prod mix release krill`) that runs the `pcw_core` tools on an
  isolated machine over BEAM distribution (SSH is a future `Krill.Transport`).
  Depends only on `apps/pcw_core`. See
  [`apps/krill/AGENTS.md`](apps/krill/AGENTS.md).
- `apps/clearance` — shared authorization: decides whether a tool call may run
  (auto-allow, TTL leases, one serialized approval prompt) and owns the static
  shell/AST analyzers. Depends on `purple_chonky_whale` for
  `Security.Grant` and the `:tools` seam; both agent apps depend on it. See
  [`apps/clearance/README.md`](apps/clearance/README.md).
- `apps/mammatus` — the agent's episodic memory: an incremental SQLite + FTS5
  index over session logs (the harness's own plus kimi-code / codex / claude /
  dsh / hermes), exposed as four read-only `history_*` tools. A component
  (`provide: [:history]`), not a seam; both agent presets mount it. See
  [`apps/mammatus/AGENTS.md`](apps/mammatus/AGENTS.md).
- `apps/cirrus` — shared LLM entry point in front of the kernel's `:llm`
  seam: resolves named model aliases / endpoint profiles (`config :cirrus,
  :aliases`) in `Cirrus` (the `Cirrus.LLM` entry delegates) and centralizes
  `LLMDB` capability lookups (`vision?/1`, `capabilities/1`,
  `context_window/1`). Depends on `purple_chonky_whale`; persona presets stay
  in the agent apps. See [`apps/cirrus/README.md`](apps/cirrus/README.md).
- `apps/noctilucent` — the personal agent application, depends on
  `purple_chonky_whale`, `clearance`, `mammatus` and `cirrus` via
  `in_umbrella: true`. Owns the
  persona presets (`Noctilucent.Presets`: coding / personal / tutor
  compositions of model, session dir, tool set and skill chain), the
  interactive `Noctilucent.Policy` adapter, the supervised
  `Noctilucent.Gateway` / `Noctilucent.Conversation` session service, and
  the CLI.
- `apps/nacreous` — the work agent application, same umbrella dependencies plus
  Tamale. Owns the headless `:work` preset (`Nacreous.Presets`), which mounts
  `Clearance.Component` with `Clearance.Asker.DenyAll`, and the `:artifacts`
  component: image-in Form/Section/Table/Cell templates, content-addressed
  sources and revision hash chains, structured human patches transported by
  Tamale, and review-gated Typst rendering. Its private `template-import` skill
  lives in `apps/nacreous/priv/skills/`; human edit/resolve/review APIs are not
  model tools, and unresolved conflicts never publish Typst output. See
  [`apps/nacreous/AGENTS.md`](apps/nacreous/AGENTS.md).

Umbrella-level rules:

- Run `mix test` / `mix format` from this root; formatting is governed by the
  root `.formatter.exs` (`subdirectories: ["apps/*"]`) plus each app's own
  `.formatter.exs`. `apps/*/examples/` is intentionally excluded from
  formatting.
- Shared compile-time config (e.g. the codepagex whitelist) lives in the root
  `config/config.exs`; app-specific config goes under each app.
- Dependencies are vendored at the root `deps/`; Dexterous apps come from a
  sparse git checkout. `anubis_mcp` (+ its hard dep `peri`) backs the MCP
  client used by `PurpleChonkyWhale.MCP`.
