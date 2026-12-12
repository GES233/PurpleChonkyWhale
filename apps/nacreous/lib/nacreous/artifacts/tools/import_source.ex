defmodule Nacreous.Artifacts.Tools.ImportSource do
  @moduledoc """
  Imports ordered PNG/JPEG pages and returns them as model-visible image parts.

  Authorization is completed for every path before any source is persisted. The
  original bytes are content-addressed; the same bytes also ride in the normal
  tool result so Session externalizes them into the conversation's image log.
  """

  @behaviour PurpleChonkyWhale.Tool

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.Tools, as: ArtifactTools
  alias PurpleChonkyWhale.{Tool, ToolResult}

  @impl true
  def capabilities, do: [:fs_read, :fs_write]

  @impl true
  def schema do
    %{
      name: "artifact_source_import",
      description:
        "Import 1-20 ordered PNG/JPEG template pages, return their source hashes and show the images to the model.",
      parameters: %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "paths" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 20,
            "items" => %{"type" => "string"}
          }
        },
        "required" => ["paths"]
      }
    }
  end

  @impl true
  def execute(%{"paths" => paths}, env) when is_list(paths) do
    if env[:vision?] == false do
      {:error, "artifact image import requires a model with image input"}
    else
      with {:ok, artifacts} <- ArtifactTools.fetch_artifacts(env),
           {:ok, authorized} <- authorize_all(paths, env),
           {:ok, entries} <- Artifacts.import_sources(artifacts, authorized) do
        metadata = Enum.map(entries, &Map.drop(&1, ["bytes"]))

        parts =
          [ToolResult.text_part(Jason.encode!(%{"sources" => metadata}))] ++
            Enum.map(entries, &ToolResult.image_part(&1["bytes"], &1["media_type"]))

        {:ok, {:parts, parts}}
      end
    end
  end

  def execute(_, _), do: {:error, "paths must be an ordered list of image paths"}

  defp authorize_all(paths, env) do
    paths
    |> Enum.reduce_while({:ok, []}, fn
      path, {:ok, acc} when is_binary(path) ->
        case Tool.authorize_path(env, path, :read) do
          {:ok, authorized} -> {:cont, {:ok, [authorized | acc]}}
          {:error, _} = error -> {:halt, error}
        end

      _path, {:ok, _acc} ->
        {:halt, {:error, "paths must contain only strings"}}
    end)
    |> case do
      {:ok, paths} -> {:ok, Enum.reverse(paths)}
      {:error, _} = error -> error
      _ -> {:error, "paths must contain only strings"}
    end
  end
end
