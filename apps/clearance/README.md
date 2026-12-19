# clearance

Authorization for agent tool calls in this umbrella: it decides **whether** a
call may run.

| concern | owner |
| --- | --- |
| the value of a decision | `PurpleChonkyWhale.Security.Grant` (kernel) — the `{:allow, %Grant{}}` a `:"tools/pre-execute"` listener returns |
| the barrier after a decision | `PurpleChonkyWhale.Sandbox` (kernel) — how an OS process is confined |
| the decision itself | **clearance** |

Dependency direction is a straight line, no cycle:

```
purple_chonky_whale  ←  clearance  ←  { noctilucent, nacreous }
```

Two applications share this app and differ only in their asker: Noctilucent
prompts a human, Nacreous denies everything it cannot auto-allow or cover with
a lease.

## How a decision is made

`Clearance.Evaluate.run/3` is the pure decision ladder over a policy snapshot;
`Clearance.Policy` owns the lease list, the single in-flight prompt, queued
callers and approval cancellation. Read the `Clearance.Evaluate` and
`Clearance.Policy` moduledocs for the exact order, the high-risk rules, the
provisional-lease acknowledgement protocol and `revoke_all/1` semantics. In
short: a `:deny` lint verdict is final; otherwise an auto-allowed capability
or an unexpired matching lease passes; anything else needs an asker, and
without one it is denied.

## Wiring

As a composition entry (it provides `:policy`):

```elixir
%Entry{
  id: :policy,
  component: Clearance.Component,
  config: [
    asker: Clearance.Asker.DenyAll,   # or a function
    lint: &Clearance.Lint.inspect/2,
    lint_tools: ["execute"]
  ]
}
```

Or into an existing composition:

```elixir
{:ok, policy} = Clearance.Policy.start_link(asker: &MyApp.ask/1)
{:ok, _disposer} = Context.on(ctx, :"tools/pre-execute", Clearance.listener(policy))
```

`Clearance.listener/1` fills `call.decision` and, on allow, calls the next
listener; on deny it short-circuits. The kernel's pipeline stays monotonic:
once a `:deny` is set, nothing later can turn it back into an allow.

## Askers

An asker is a `(request -> choice)` function run in its own monitored
process. `Clearance.Asker` documents the choices (`:once`, `{:lease, ttl_ms}`,
`:deny`, `{:allow, %Grant{}}`), the TTL rule and the fail-closed behaviour for
anything else. `Clearance.Request.build/3` is the request map.
`Clearance.Asker.DenyAll` is the headless default: auto-allow and
`grant_lease/3` still work, nothing interactive is ever approved.

## Lint

`Clearance.Lint.inspect/2` dispatches on the `execute` call's `runtime`; its
moduledoc owns the AST/regex routing, verdicts and fallback rules.
`Clearance.Lint.TargetRules` is the shared path classification for the static
analyzers. AST workers are lazy and supervised by `Clearance.Application`: no
parser executable is located until the first parse, and a parser that cannot
be started falls back to regex with an `:ask` escalation.

## Options

`Clearance.Policy.start_link/1` and the `Clearance.Component` config accept
the options documented in the `Clearance.Policy` moduledoc, including their
defaults and the tagged invalid-TTL errors. Mount `Noctilucent.Policy` when
you want Noctilucent's application-specific opinions on top of the shared
engine.

## Tests

```sh
mix test apps/clearance/test
```

The AST tests need a real `pwsh`/`python`; without one they degrade to regex.
That path is covered by the fallback assertions, so the suite stays green
either way.
