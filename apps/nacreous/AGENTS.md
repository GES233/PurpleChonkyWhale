# AGENTS.md — working in `nacreous`

The work agent application on top of `purple_chonky_whale` (read
[`../purple_chonky_whale/AGENTS.md`](../purple_chonky_whale/AGENTS.md) first —
the kernel's invariants apply here). It is **headless**: the `:work` preset
mounts `Clearance.Component` with `Clearance.Asker.DenyAll`, so a call either
hits `:auto_allow`, is covered by a programmatic lease, or is denied — never
prompted. The app owns two things: `Nacreous.Presets` and the `:artifacts`
component. The harness stays generic; opinions live here.

## Commands

```sh
mix test apps/nacreous/test   # from the umbrella root
```

The only test needing an external executable is the Typst smoke test: it is
*defined inside* `if System.find_executable("typst")`, so without `typst` on
PATH it disappears at compile time (not a skip). Everything else runs offline
with `@moduletag :tmp_dir` and inline byte fixtures. `presets_test.exs` and
`tools_test.exs` are `async: false` (global Context names); the rest are
async. `apps/nacreous/tmp/` is gitignored (throwaway indexes, smoke output).

## The `:work` preset (`Nacreous.Presets`)

The only preset; `entries/1` returns eight fixed entries in this order (locked
by `presets_test.exs`):

`:llm` (`Cirrus.LLM`, default `deepseek:deepseek-flash`) → `:artifacts`
(`Nacreous.Artifacts`, `root: <home>/artifacts`) → `:sessions`
(`<home>/sessions`) → `:sandbox` (`Sandbox.Host`, `mode: :workspace_write`,
`network?: :on_grant`, `fail_open?: false`) → `:tools` → `:memory`
(one writable `:project` layer at `<home>/memory`) → `:history` (`Mammatus`,
`<home>/history.sqlite3`) → `:policy`.

Tools are the 11 kernel built-ins plus `Nacreous.Artifacts.Tools.all()` (4)
plus the four `history_*` tools; `require_grant?: true`,
`require_sandbox?: true`. The `:tools` env carries `cwd`, `skill_dirs`,
`vision?: Cirrus.vision?(model)`, `protected_dirs` and `allowed_runtimes`.
The artifacts root and the preset home are in `protected_dirs`.

Options: `:model :home :cwd :llm_opts :policy_opts :sandbox_opts
:mcp_servers :artifacts_opts :history_opts` (note: `:history_opts` exists in
code but is missing from the moduledoc). Default home is `~/.nacreous`,
falling back to `<cwd>/.nacreous`.

## The `:artifacts` component

`Nacreous.Artifacts` — `use Dexterous.Component, inject: [:llm], provide:
[:artifacts]`. A component, **not** a harness seam. `apply/2` requires
`config[:root]`, starts the `Store` GenServer (unlinked, tracked via
`Context.track/2`), reads `llm.model` for provenance, and sets the
`:artifacts` provision `%{store:, root:, model:}`.

Two deliberate API surfaces:

- **Model-facing** — the four tools below. Actor provenance is fixed
  (`skill: "template-import", skill_version: "1"` plus session/run/call ids)
  by `Tools.provenance/1`, never by model arguments.
- **Human-facing** — `apply_human_edit/3`, `drop_human_patch/3`, `review/3`,
  `render/2` on `Nacreous.Artifacts` only. All require a non-empty
  `%{actor:}` from the trusted host; `Store.human_actor/1` additionally
  enforces `provenance.origin == "human"`. These are deliberately **not**
  tools.

## Data model and lifecycle

- **Sources** (`Artifacts.Source`) — content-addressed by sha256, stored at
  `<root>/sources/<hash>` (no extension). Batches of 1–20 images
  (png/jpeg only, ≤ `Read.max_image_bytes()`, magic-byte checked with
  `Read.valid_image_data?/2`). All entries are validated *before* any file is
  written; an existing hash whose bytes differ is an integrity error (never
  overwritten); a failed persist rolls back the batch's new files. Entries
  carry raw `bytes` + `source_path` — callers must strip them before JSON.
- **Form model** (`Artifacts.Model.Form`) — `schema_version` 1, `kind` must be
  `"form"`; the form is the root map, and the only node types are `section` /
  `table` / `cell`. Closed schema (extra keys are errors), string keys only.
  Parent rules: section → nil|section, table → section, cell → table; cells
  get row/column bounds and overlap checks; section parent chains must be
  acyclic. Ids are 1–128 bytes, must not be numeric or `r1c2`-style
  coordinates, and `"head"` is reserved (Tamale anchor sentinel). Forward
  parent references are allowed (all ids are collected before checks).
- **Revisions** (`Artifacts.Revision`) — one append-only
  `<root>/<artifact_id>/revisions.jsonl` per artifact. `finalize/1` clears any
  old `hash` and digests the whole revision map (content *and* provenance)
  with `Tamale.Digest` — **tamper-evident, not a signature**: an attacker who
  can rewrite the store can recompute hashes. `successor/4` is optimistic
  concurrency: a stale `expected_hash` returns `{:error, :stale_revision}`.
  `verify/1` checks both the revision hash and `base_digest`.
- **Human patches** (`Artifacts.Patch`) — whole-node replacement anchored to
  an upstream base node; only section/cell are editable, and structural fields
  (`id/type/parent`, plus cell geometry) must match the base — structural
  change goes through regeneration instead. `Tamale.Patch.resolve` reports
  `:ok | {:conflict, :base_changed} | {:error}`; `Tamale.Transport` migrates a
  patch's identity across regeneration via its ordinal anchor, and patches
  that no longer resolve are marked `dead`.
- **Regeneration** (`Artifacts.Regeneration`) — the model submits a *complete
  new base* plus an explicit list of Tamale ops (`insert` / `delete` /
  `split` / `merge` / `move`, with `after_id` possibly `"head"`). The space is
  replayed from `genesis_ids` + `op_batches`, ops are applied in order, and
  the resulting node's ids/order must **exactly** match the submitted base
  (`match_nodes` — there is no fuzzy diff). Conflicting convergent patches are
  rejected. A conflict outcome is a *successful* revision with status
  `"conflict"`: it is surfaced to the model as data, never hidden or
  heuristically resolved.
- **Status machine** (`Revision.status/1`) — any patch not `"applied"` →
  `conflict`; else `reviewed_by == nil` → `needs_review`; else `ready`.
  `review/3` additionally verifies sources and rejects conflicts. **Every**
  mutation (regenerate, human edit, patch drop) resets `reviewed_by` to nil.
- **Typst** (`Artifacts.Typst`) — pure string rendering to deterministic
  `.typ` source; rendered only when status is `"ready"`, stored at
  `<root>/blobs/<typst_sha256>.typ` and content-checked on read. Artifact text
  is **never** treated as Typst markup: everything is escaped and emitted via
  `#text("...")`, including control characters. The component itself never
  shells out to `typst`; only the test suite smoke-compiles a PDF when the
  binary exists.

## Model-facing tools (`Nacreous.Artifacts.Tools`)

All four are plain `PurpleChonkyWhale.Tool` callbacks (no Executor); they
fetch the provision via `env.scope` + `Context.get` and error as
`:unknown_tool` when no `:artifacts` component is configured.

| tool | capabilities | key params |
| --- | --- | --- |
| `artifact_source_import` | `:fs_read, :fs_write` | `paths` (1–20 images; each path authorized with `Tool.authorize_path/3`) |
| `artifact_template_create` | `:fs_write` | `artifact_id` (optional), `model` (form map) |
| `artifact_get` | `:fs_read` | `artifact_id` — returns revision + `typst` only when ready |
| `artifact_regenerate` | `:fs_write` | `artifact_id`, `expected_hash`, `model`, `ops` (all required) |

## Storage layout and ids

`<home>/artifacts/` (default `~/.nacreous/artifacts`) holds `sources/<sha256>`,
`blobs/<sha256>.typ`, and `<artifact_id>/revisions.jsonl`. Artifact ids match
`[a-z0-9][a-z0-9_.-]{0,127}`; `sources`/`blobs` are reserved, Windows device
names (con/prn/aux/nul/comN/lptN) are banned, and a trailing `.` is refused.
The root lock is a `:global` registration (`{Store, root}`, downcased on
Windows): one Store per root per BEAM/cluster — deliberately **not** an OS
file lock. Artifact creation writes to a temp dir and renames into place.

## Invariants

- **Actor identity is host-trusted input, never a model parameter.** Human
  APIs take actor/provenance from the calling host code; model tools get a
  fixed provenance string.
- **Single-writer, CAS commits.** The Store serializes everything; every
  update is a compare-and-commit on `expected_hash` ("concurrent edits at one
  expected hash have exactly one winner"). Persist appends + syncs *before*
  advancing the in-memory head; the JSONL's unterminated tail record is a
  crash artifact and is truncated on open. Any tamper with a complete record
  fails closed at startup (`verify_chain`).
- **Rollback failure is fail-stop.** If an append rollback cannot restore the
  file, the Store records `state.failure` and afterwards answers every call
  with an error and never writes again.
- **Conflict is data, not an exception.** Statuses `conflict` / `dead` are
  legal outcomes the model must report verbatim; the system prompt forbids
  resolving human conflicts or claiming review.
- **Review-gated publish.** No ready status, no Typst blob — an unresolved
  conflict never publishes output.

## Pitfalls

- `Nacreous` (top-level moduledoc) describes member identity/ACLs, a
  messaging gateway and project-progress projections — **aspirational, with
  no implementation yet**. The only implemented subsystem is Artifacts. Don't
  cite the moduledoc as fact.
- Deleted node ids are permanently dead: a regeneration cannot re-`insert` a
  deleted id, and there is no fuzzy relocation. Ids should be semantic
  (`sec:applicant`), never array indices or pixel coordinates.
- Skill content is not markup: never put Typst code in paragraph text; the
  renderer escapes everything anyway.
- `presets.ex`'s moduledoc option list is missing `:history_opts` — the code
  is authoritative.
- `Model.Form` accepts forward parent references, so validation order matters
  when editing the schema: collect ids first, then check types/cycles.
