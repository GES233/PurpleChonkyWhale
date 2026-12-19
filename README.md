# 紫色大肥鱼 (umbrella)

An Elixir agent harness and the applications built on it.

The umbrella contains the harness library `purple_chonky_whale`, the two agent
applications `noctilucent` and `nacreous`, and their shared apps `pcw_core`,
`clearance`, `cirrus`, `mammatus` and `krill`. The app map with links is in
[AGENTS.md](AGENTS.md); each app's own README or AGENTS covers usage.

Run everything from the umbrella root: `mix test`, `mix format`.

## Packaging `noctilucent`

Build a self-contained directory release from the umbrella root:

```sh
MIX_ENV=prod mix release
```

The output is `_build/prod/rel/noctilucent`. Copy or archive that whole
directory; the target machine does not need Elixir or Erlang, but must use a
compatible OS/architecture (Windows also needs the Microsoft Visual C++ Runtime).
Launch it from any directory:

```bat
rem Windows
D:\path\to\noctilucent\noctilucent.bat -p coding -c D:\work\my-project
```

```sh
# Unix-like systems
/path/to/noctilucent/noctilucent -p coding -c /path/to/project
```

`--cwd` defaults to the directory where the launcher was invoked, and state
defaults to `~/.pcw`. The root `.env` is not bundled, so set API keys in the
process environment. The `coding` persona's `recompile` tool remains dev-only
and is not usable from the production release.

## Remote environment (`krill`)

To keep the agent's brain (model calls, session logs, approvals) on a machine
with internet access while running file edits and shell commands on an
isolated work machine (e.g. a Hyper-V VM), build and start the small `krill`
release on the work machine, then pass `--remote`:

```sh
# On the work machine (B): MIX_ENV=prod mix release krill -> _build/prod/rel/krill
# On the host (A), with both BEAM nodes sharing a cookie:
mix noctilucent -p coding --remote krill@192.168.137.2
```

See [`apps/krill/AGENTS.md`](apps/krill/AGENTS.md) for the full Hyper-V
networking, firewall and cookie setup.
