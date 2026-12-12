defmodule Nacreous.Artifacts.Tools.CreateTemplate do
  @moduledoc "Commits a validated LLM-proposed Form template as a new base revision."

  @behaviour PurpleChonkyWhale.Tool

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.Tools, as: ArtifactTools

  @impl true
  def capabilities, do: [:fs_write]

  @impl true
  def schema do
    %{
      name: "artifact_template_create",
      description:
        "Create a versioned Form template from canonical Section/Table/Cell nodes and imported source maps. Requires fs_write.",
      parameters: %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "artifact_id" => %{
            "type" => ["string", "null"],
            "description" =>
              "Optional stable artifact id; a content-derived id is used when null."
          },
          "model" => %{
            "type" => "object",
            "description" => "Canonical form model conforming to the template-import skill."
          }
        },
        "required" => ["artifact_id", "model"]
      }
    }
  end

  @impl true
  def execute(%{"artifact_id" => artifact_id, "model" => model}, env) do
    with {:ok, artifacts} <- ArtifactTools.fetch_artifacts(env) do
      Artifacts.create_template(
        artifacts,
        artifact_id,
        model,
        ArtifactTools.provenance(env)
      )
    end
  end

  def execute(_, _), do: {:error, "artifact_id (string or null) and model are required"}
end
