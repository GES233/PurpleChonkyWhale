defmodule Mammatus.Tools do
  @moduledoc """
  Shared plumbing for the `history_*` tools.

  Tools reach the index exactly the way `Tools.MemorySave` reaches `:memory`:
  the composition's scope rides in the tool env (injected by
  `PurpleChonkyWhale.Tools.derive_env/2`), and the provision is looked up
  through it. Absent a `:history` component the tool degrades to a readable
  error, never a crash into the pipeline.
  """

  alias Dexterous.Context

  @doc "The four history tool modules, for a composition's `:tools` list."
  def history_tools do
    [Mammatus.Tools.Search, Mammatus.Tools.Sessions, Mammatus.Tools.Read, Mammatus.Tools.Query]
  end

  @doc "Fetches `{:ok, store, sources}` for a tool call's env."
  @spec fetch_history(map() | keyword()) ::
          {:ok, GenServer.server(), [map()]} | {:error, map()}
  def fetch_history(env) do
    with %{scope: scope} when not is_nil(scope) <- env,
         {:ok, %{store: store, sources: sources}} <-
           Context.get(Context.new(scope), :history) do
      {:ok, store, sources}
    else
      _ ->
        {:error,
         %{
           type: :unknown_tool,
           message: "no history index configured for this composition"
         }}
    end
  end

  @doc "Formats unix milliseconds as ISO8601 UTC; `nil` passes through."
  def format_at(nil), do: nil

  def format_at(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  end
end
