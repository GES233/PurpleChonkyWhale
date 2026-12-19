# AGENTS.md — working in `pcw_core`

The dependency-light **execution core** of the PurpleChonkyWhale harness.
It holds the kernel's tool contract, path/sandbox security and subprocess
engine without any LLM, MCP or session-store dependencies, so both the full
brain kernel (`apps/purple_chonky_whale`) and the remote worker
(`apps/krill`) can build on it.

Depends only on `dexterous` (`deps: []`), `codepagex` and `jason`. It starts
**no processes of its own** (`application/0` has no `mod:`); ports, watchers
and archive writers are owned by the caller's processes.

**Never add `req_llm`, `llm_db`, `anubis_mcp` or any provider dependency here.**

## What's here

Modules keep their `PurpleChonkyWhale.*` names because they are kernel
contracts, not worker-specific APIs:

- `PurpleChonkyWhale.Tool` — the tool contract (`schema/0`, `execute/2`,
  optional `capabilities/0` and `write_target/2`), plus `capabilities/1`
  (undeclared tools default to `[:unknown]` so policies fail closed),
  `resolve_path/2` and `authorize_path/3`.
- `PurpleChonkyWhale.Tool.Env` — the typed execution environment passed to
  tools: one place declaring the cross-app keys (`cwd`, roots, sandbox,
  session, remote runner, timeouts, …), constructors `new/2` / `merge/2`, and
  top-level extension keys for application-specific tools. The registry
  normalizes every producer's map into this struct; direct tool callers may
  still pass plain maps or keyword lists, so tools keep reading through
  `Access`.
- `PurpleChonkyWhale.ToolResult` — provider-neutral canonical `toolResult`
  map (`content`, `details`, `isError`), `text_part/1` / `image_part/2`,
  `cancelled/4`, `outcome_unknown/4` and legacy normalization. ReqLLM
  projection lives in `PurpleChonkyWhale.Session.Projection` (in
  `purple_chonky_whale`) so this app never references `ReqLLM`.
- `PurpleChonkyWhale.Security.Grant` — structured capability grant with
  `allows?/4`, monotonic `narrow/2` and `apply_to_env/2`.
- `PurpleChonkyWhale.Security.PathGuard` — `realpath` with symlink-loop cap,
  segment-aware workspace root checks, and an unconditional write
  self-destruct floor (filesystem roots, OS dirs, home & credential dirs,
  `env[:protected_dirs]`).
- `PurpleChonkyWhale.Sandbox` + `Sandbox.{Profile,Backend,Host,Docker}` —
  the `:sandbox` seam and monotonic `Profile` (`mode`, roots, `network?`,
  `fail_open?: false` by default). `Host` passes plans/stdio through;
  `Docker` wraps them into `--network=none --cap-drop=ALL --read-only`.
- `PurpleChonkyWhale.Executor.{Runner,Collector,Archive,NullArchive,Runtime}`:
  - `Runner` — local port executor. Materializes plain-data plans
    (`%{exe, args, cwd, script}` — `script` is *content*), wraps them via
    `env[:sandbox]`, filters host env to an allowlist (explicitly unsetting
    secrets with `false`), pins `TEMP`/`TMP`/`TMPDIR` to a per-run scratch
    dir, kills the whole process tree on timeout/caller death (`taskkill /T`
    on Windows, `pgrep` walk on POSIX). `Runner.run/2` dispatches to
    `env[:runner]` when set (e.g. `Krill.RemoteRunner`); `Runner.local?/1`
    tells callers whether paths are local.
  - `Collector` — head+tail accumulator, EOL normalization, OEM-codepage
    transcoding (`chcp` on Windows) and archive callbacks. Shared by local
    `Runner` and `Krill.RemoteRunner`.
  - `Archive` / `NullArchive` — output-spooling behaviour; the brain injects
    `Executor.OutputArchive` via `env[:output_archive]` (see
    `purple_chonky_whale`).
- `PurpleChonkyWhale.Executor.Runtimes.{Shell,PowerShell,Python,Elixir,ElixirSubprocess}`
  — `Shell`/`PowerShell`/`Python`/`ElixirSubprocess` build plans for `Runner`;
  `Elixir` evaluates in-process and is disabled unless `env[:allowed_runtimes]`
  opts in.
- `PurpleChonkyWhale.Tools.{Read,Write,Edit,Glob,Grep,Walk,AtomicFile,Executor}`
  — built-in file and `execute` tools. `Read` returns validated images
  (png/jpeg/gif/webp ≤ 5 MB) as parts or a text description when `vision?` is
  false; `Write`/`Edit` use `AtomicFile` (temp + rename); `Walk` is the
  deterministic, symlink-safe, prune-aware walker behind `glob`/`grep`.

## Invariants

- **Tools never raise into the pipeline.** Return `{:ok, output}` /
  `{:error, reason}`; read `env` via Access (`env[:cwd]`) since direct callers
  may pass keyword lists.
- **A failing process is a result, not a tool error.** Non-zero exit returns
  `{:ok, output <> "\nexit status N"}`; only timeout/cancellation is `{:error, _}`.
- **Nothing invalid-UTF-8 may leave `Collector`.** Console bytes are
  transcoded from the target host's OEM codepage or scrubbed to U+FFFD.
- **Plans are plain data.** Runtimes never touch the filesystem; `Runner`
  materializes `:script` content on the executing node.
- **Constants interpolated by moduledocs go before the moduledoc** (see
  `Runner`, `Walk`, `PowerShell`).

## Conventions

- Run `mix test` / `mix format` from the umbrella root.
- Keep OS-specific tests guarded (`posix_shell()`, Windows `chcp`, symlink
  capability). Moduledocs are the design record — update them with behaviour.
