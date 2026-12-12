defmodule Nacreous.Artifacts.Tools do
  @moduledoc """
  Shared provision lookup for the LLM-facing artifact tools.

  Human edit/review functions deliberately are not tools: actor identity comes
  from the trusted host API, not from model-controlled JSON arguments.
  """

  alias Dexterous.Context

  def all do
    [
      Nacreous.Artifacts.Tools.ImportSource,
      Nacreous.Artifacts.Tools.CreateTemplate,
      Nacreous.Artifacts.Tools.Get,
      Nacreous.Artifacts.Tools.Regenerate
    ]
  end

  def fetch_artifacts(env) do
    with %{scope: scope} when not is_nil(scope) <- env,
         {:ok, artifacts} <- Context.get(Context.new(scope), :artifacts) do
      {:ok, artifacts}
    else
      _ ->
        {:error,
         %{type: :unknown_tool, message: "no artifacts component configured for this composition"}}
    end
  end

  def provenance(env) do
    %{
      session_id: env[:session_id],
      run_id: env[:run_id],
      tool_call_id: env[:tool_call_id],
      skill: "template-import",
      skill_version: "1"
    }
  end
end
