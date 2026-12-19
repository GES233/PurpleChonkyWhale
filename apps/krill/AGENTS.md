# AGENTS.md — working in `krill`

The standalone **krill worker node** (B) for split brain/hands deployments:
the agent loop, session log, LLM client, approvals and output archive run on
node A (which can reach the internet), while file edits and subprocesses run
on node B (e.g. an isolated Hyper-V work VM with no internet access). Named
after krill — small, self-sufficient workers that can run in a swarm across
many machines.

Depends only on `apps/pcw_core` (the dependency-light execution core, see
[`../pcw_core/AGENTS.md`](../pcw_core/AGENTS.md)) — **never add `req_llm`,
`llm_db`, `anubis_mcp` or any LLM/provider dependency to this app.**

## What's here

All modules live under the top-level `Krill.*` namespace; the built-in tools,
`Runner`, `Collector`, `Sandbox` and `PathGuard` they execute come from
`pcw_core`.
- `Krill.Remote.{Read,Write,Edit,Glob,Grep}` — A-side proxy tools. They
  delegate `schema/0`, `capabilities/0` and `write_target/2` to the local
  modules (so Clearance policy and write-target locking on A are unchanged)
  and forward `{args, cwd, grant, vision?}` to B.
- `Krill.RemoteRunner` — A-side runner injected as `env[:runner]`. Sends the
  plain-data `Runner.plan()` to B, collects streamed `{:pcw_exec, req_id, event}`
  chunks locally through `Executor.Collector` (so `Executor.OutputArchive`
  still spools full output on A), decodes using B's reported OEM codepage, and
  cancels B's worker on exit or node down.
- `Krill` — B-side GenServer (`mix krill --root <dir>` or `KRILL_ROOT` in a
  release). Holds B's workspace root and `%Sandbox{}`, tracks running
  `ExecWorker`s by `req_id`, and serves `info/0`, `call_tool/3`,
  `start_exec/4` and `cancel_exec/1`.
- `Krill.ExecWorker` + `Krill.StreamArchive` — B-side per-exec process.
  Monitors the A-side collector pid (distributed `:DOWN` kills the OS process
  tree if A dies or disconnects), runs the normal local `Runner.run/2` with
  B's sandbox, and forwards raw output chunks + terminal outcome via
  `StreamArchive`.
- `Krill.Transport` — behaviour (`connect`, `info`, `call_tool`, `start_exec`,
  `cancel_exec`) with `Krill.Transport.Erpc` (`:erpc` + BEAM messages) as the
  first implementation. A future SSH stdio transport implements the same
  callbacks; keep `Krill`'s handlers transport-agnostic.

## Security invariants

- **Allowlist on B.** Only `Read`, `Write`, `Edit`, `Glob` and `Grep` can be
  invoked via `Krill.call_tool/3`.
- **Paths are authorized on B, never on A.** Every file path and every
  `cwd` (for both file tools and `start_exec`) goes through B's
  `Security.PathGuard` against B's own roots. Relative `cwd`s resolve against
  B's configured workspace root.
- **B owns the sandbox ceiling.** `Krill` builds `%Sandbox{}` with
  `fail_open?: false` from B's config; callers may only narrow it via
  `Grant.apply_to_env/2` (roots, runtimes) and `Profile.merge_env_and_grant/3`
  (roots, `network?`). In-process `runtime: "elixir"` is disabled unless B
  explicitly opts in via `:allowed_runtimes`.
- **Distribution cookie = full node trust.** Protect `RELEASE_COOKIE`, pin the
  distribution port and scope firewall rules to the Hyper-V host NIC.

## Running across a Hyper-V boundary

1. **Build B's small release** on the umbrella root (no Elixir needed on B,
   matching OS/arch):

   ```sh
   MIX_ENV=prod mix release krill   # -> _build/prod/rel/krill (~121 MB on Windows, mostly ERTS)
   ```

2. **Start B (inside the Hyper-V VM)** with distribution enabled and a fixed
   distribution port (default dynamic ports are blocked by Windows Firewall):

   ```bat
   rem Windows VM (or use bin/krill start on Linux with the same env vars)
   set KRILL_ROOT=D:\work\my-project
   set RELEASE_DISTRIBUTION=name
   set RELEASE_NODE=krill@192.168.137.2
   set RELEASE_COOKIE=replace-with-a-long-random-secret
   set ERL_FLAGS=-kernel inet_dist_listen_min 9000 -kernel inet_dist_listen_max 9000
   bin\krill.bat start
   ```

   - `KRILL_SANDBOX_MODE` = `workspace_write` (default) | `read_only` | `full_access`;
     `KRILL_BACKEND` = `host` (default) | `docker`.
   - Open inbound TCP **4369** (EPMD) and **9000** on B's Windows Firewall,
     scoped to the Hyper-V host's vNIC IP.
   - **Hyper-V switch choice:** `Default Switch` gives NAT connectivity between
     host and VM (the VM IP can change across reboots; check `ipconfig`);
     `External Switch` bridges the VM onto the LAN with a stable IP. Avoid
     `--sname` across NAT — use `--name` (`RELEASE_DISTRIBUTION=name`) with
     explicit IPs (or hosts-file entries). On multi-NIC VMs, add
     `-kernel inet_dist_use_interface {192,168,137,2}` to `ERL_FLAGS` so B
     advertises the reachable address.

3. **Start A (on the internet-connected host)** against B:

   ```sh
   # Dev: ELIXIR_ERL_OPTIONS passes single-dash flags straight to erl
   # (note: erl's flag is -setcookie, not -cookie)
   ELIXIR_ERL_OPTIONS="-name brain@192.168.137.1 -setcookie replace-with-a-long-random-secret" \
     mix noctilucent -p coding --remote krill@192.168.137.2
   ```

   `--cwd` is optional in remote mode (defaults to B's `KRILL_ROOT`); relative
   `--cwd` values resolve against B's root. Resumed sessions remember their
   own log on A; `/quit` only detaches the terminal.

## Conventions

- Run `mix test` / `mix format` from the umbrella root.
- Shell/OS-specific tests must stay guarded (`posix_shell()`, Windows `chcp`,
  symlink capability), matching the kernel's existing test idioms.
