defmodule Nacreous.Artifacts.Patch do
  @moduledoc """
  Human edits as full-node replacements anchored to an upstream base node.

  Only Section and Cell content is editable in this first version. Structural
  fields stay identical to the base; changes to those fields must arrive as an
  explicit regeneration proposal. Active patches contain only canonical data so
  revisions can be hashed and replayed without serializing BEAM structs.
  """

  alias Nacreous.Artifacts.Model

  @common_fields ["id", "type", "parent"]
  @content_fields ["title", "paragraphs", "sources", "review_notes"]
  @cell_structure ["row", "column", "row_span", "column_span"]

  @doc "Builds an active human patch for one Section or Cell."
  @spec new(map(), String.t(), map(), non_neg_integer(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def new(base, node_id, replacement, space_version, actor)
      when is_map(base) and is_binary(node_id) and is_map(replacement) and
             is_integer(space_version) and is_binary(actor) do
    with {:ok, base_node} <- fetch_node(base, node_id),
         :ok <- editable(base_node),
         :ok <- same_structure(base_node, replacement),
         {:ok, payload} <- validate_replacement(base, base_node, replacement),
         {:ok, patch} <- Tamale.Patch.new(base_node, payload) do
      {:ok,
       %{
         "node_id" => node_id,
         "base_digest" => patch.base_digest,
         "payload" => payload,
         "anchor_version" => space_version,
         "status" => "applied",
         "reason" => nil,
         "actor" => actor
       }}
    end
  end

  def new(_base, _node_id, _replacement, _space_version, _actor),
    do: {:error, "node id, replacement, space version and actor are required"}

  @doc "Applies every active, applicable patch to a base model."
  @spec materialize(map(), [map()]) :: {:ok, map()} | {:error, String.t()}
  def materialize(base, patches) when is_map(base) and is_list(patches) do
    replacements =
      patches
      |> Enum.filter(&(&1["status"] == "applied"))
      |> Map.new(fn patch -> {patch["node_id"], patch["payload"]} end)

    nodes =
      Enum.map(base["nodes"], fn node ->
        Map.get(replacements, node["id"], node)
      end)

    base |> Map.put("nodes", nodes) |> Model.from_map()
  end

  @doc "Returns the current upstream node, or a readable error."
  def fetch_node(base, node_id) do
    case Enum.find(base["nodes"] || [], &(&1["id"] == node_id)) do
      nil -> {:error, "unknown or deleted artifact node #{inspect(node_id)}"}
      node -> {:ok, node}
    end
  end

  defp editable(%{"type" => type}) when type in ["section", "cell"], do: :ok
  defp editable(_node), do: {:error, "only section and cell content can be edited"}

  defp same_structure(base_node, replacement) do
    structural = @common_fields ++ if base_node["type"] == "cell", do: @cell_structure, else: []

    case Enum.find(structural, &(Map.get(replacement, &1) != Map.get(base_node, &1))) do
      nil -> :ok
      field -> {:error, "human edits cannot change structural field #{inspect(field)}"}
    end
  end

  defp validate_replacement(base, base_node, replacement) do
    allowed =
      case base_node["type"] do
        "section" -> @common_fields ++ @content_fields
        "cell" -> @common_fields ++ @cell_structure ++ (@content_fields -- ["title"])
      end

    case Enum.sort(Map.keys(replacement) -- allowed) do
      [] ->
        nodes =
          Enum.map(base["nodes"], fn node ->
            if node["id"] == base_node["id"], do: replacement, else: node
          end)

        with {:ok, model} <- base |> Map.put("nodes", nodes) |> Model.from_map() do
          {:ok, Enum.find(model["nodes"], &(&1["id"] == base_node["id"]))}
        end

      unknown ->
        {:error, "replacement contains unknown fields: #{inspect(unknown)}"}
    end
  end
end
