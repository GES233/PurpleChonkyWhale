defmodule Nacreous.Artifacts.Tools.Regenerate do
  @moduledoc """
  Commits a complete LLM-proposed base plus explicit Tamale structural ops.

  Human conflicts are returned as a successful settled revision with status
  `conflict`, not hidden or resolved heuristically. Such revisions have no Typst
  output until a trusted human resolves them and reviews the result.
  """

  @behaviour PurpleChonkyWhale.Tool

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.Tools, as: ArtifactTools

  @impl true
  def capabilities, do: [:fs_write]

  @impl true
  def schema do
    %{
      name: "artifact_regenerate",
      description:
        "Regenerate from expected_hash with a complete canonical model and explicit insert/delete/split/merge/move ops. Human edits survive only when Tamale resolves them.",
      parameters: %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "artifact_id" => %{"type" => "string"},
          "expected_hash" => %{"type" => "string"},
          "model" => %{"type" => "object"},
          "ops" => %{"type" => "array", "items" => %{"type" => "object"}}
        },
        "required" => ["artifact_id", "expected_hash", "model", "ops"]
      }
    }
  end

  @impl true
  def execute(
        %{"artifact_id" => id, "expected_hash" => expected, "model" => model, "ops" => ops},
        env
      ) do
    with {:ok, artifacts} <- ArtifactTools.fetch_artifacts(env) do
      Artifacts.regenerate(
        artifacts,
        id,
        expected,
        model,
        ops,
        ArtifactTools.provenance(env)
      )
    end
  end

  def execute(_, _),
    do: {:error, "artifact_id, expected_hash, model and ops are required"}
end
