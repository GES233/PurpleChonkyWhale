defmodule Nacreous.Artifacts.Tools.Get do
  @moduledoc "Reads the current artifact revision, patch states and ready Typst source."

  @behaviour PurpleChonkyWhale.Tool

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.Tools, as: ArtifactTools

  @impl true
  def capabilities, do: [:fs_read]

  @impl true
  def schema do
    %{
      name: "artifact_get",
      description:
        "Get an artifact's current base, human patches, conflicts, expected revision hash and reviewed Typst output.",
      parameters: %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"artifact_id" => %{"type" => "string"}},
        "required" => ["artifact_id"]
      }
    }
  end

  @impl true
  def execute(%{"artifact_id" => artifact_id}, env) when is_binary(artifact_id) do
    with {:ok, artifacts} <- ArtifactTools.fetch_artifacts(env),
         {:ok, revision} <- Artifacts.get(artifacts, artifact_id),
         {:ok, typst} <- typst(artifacts, revision) do
      {:ok, %{"artifact" => revision, "typst" => typst}}
    end
  end

  def execute(_, _), do: {:error, "artifact_id is a required string"}

  defp typst(artifacts, %{"status" => "ready", "artifact_id" => artifact_id}),
    do: Artifacts.render(artifacts, artifact_id)

  defp typst(_artifacts, _revision), do: {:ok, nil}
end
