defmodule Mammatus do
  @moduledoc """
  The history component: episodic memory for the agent, as a component, not a
  seam.

  Retrieval has exactly one consumer — the `history_*` tools — so unlike
  `:memory` (which is read by the composition *and* written by tools) this
  stays a plain component, the same call as `PurpleChonkyWhale.MCP` being an
  internal tool source rather than a seam.

  Config:

    * `:index` — path of the SQLite index file (required; created if absent).
      One index per persona/project keeps composition isolation.
    * `:sources` — list of `%{type: :harness | :kimi | :codex | :claude | :dsh | :hermes, dir: path}`.

  On apply the store starts (tracked to the composition, like `Sessions`), a
  first scan runs, and `%{store:, sources:}` is provided as `:history`. Tools
  re-scan cheaply before answering (`Mammatus.Indexer.ensure_fresh/2`), so no
  background timer exists to fail invisibly.
  """

  use Dexterous.Component, provide: [:history]

  alias Mammatus.{Indexer, Store}

  @impl true
  def apply(ctx, config) do
    index = Keyword.fetch!(config, :index)
    sources = Keyword.get(config, :sources, [])

    {:ok, store} = Store.start_link(path: index)
    Process.unlink(store)
    Dexterous.Context.track(ctx, store)

    Indexer.scan(store, sources)

    Dexterous.Context.set(ctx, :history, %{store: store, sources: sources})
  end
end
