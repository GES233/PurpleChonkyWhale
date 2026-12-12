defmodule Nacreous.Artifacts do
  @moduledoc """
  Versioned, image-derived work artifacts with tracked human edits.

  This is a Nacreous component rather than a harness seam. LLM-facing tools can
  import sources, create bases and propose regeneration; only these explicit
  human APIs accept an actor identity and create human provenance. Typst output
  becomes available only after review and with no unresolved Tamale patches.
  """

  use Dexterous.Component, inject: [:llm], provide: [:artifacts]

  alias Dexterous.Context
  alias Nacreous.Artifacts.{Revision, Store}

  @impl true
  def apply(ctx, config) do
    root = config |> Keyword.fetch!(:root) |> Path.expand()

    with {:ok, store} <- Store.start_link(root: root) do
      Process.unlink(store)
      Context.track(ctx, store)
      llm = Context.fetch!(ctx, :llm)
      Context.set(ctx, :artifacts, %{store: store, root: root, model: llm.model})
    end
  end

  def import_sources(%{store: store}, paths), do: Store.import_sources(store, paths)

  def create_template(artifacts, artifact_id, base, metadata \\ %{}) do
    create(artifacts, artifact_id, "template", base, llm_provenance(artifacts, metadata))
  end

  def create_instance(artifacts, artifact_id, base, metadata \\ %{}) do
    create(artifacts, artifact_id, "instance", base, llm_provenance(artifacts, metadata))
  end

  def get(%{store: store}, artifact_id), do: Store.get(store, artifact_id)
  def history(%{store: store}, artifact_id), do: Store.history(store, artifact_id)

  def regenerate(artifacts, artifact_id, expected_hash, base, ops, metadata \\ %{}) do
    Store.regenerate(
      artifacts.store,
      artifact_id,
      expected_hash,
      base,
      ops,
      llm_provenance(artifacts, metadata)
    )
  end

  @doc "Applies a human full-node replacement using a host-supplied actor id."
  def apply_human_edit(
        artifacts,
        artifact_id,
        expected_hash,
        node_id,
        replacement,
        %{actor: actor} = metadata
      )
      when is_binary(actor) and actor != "" do
    Store.human_edit(
      artifacts.store,
      artifact_id,
      expected_hash,
      node_id,
      replacement,
      human_provenance(actor, metadata)
    )
  end

  def apply_human_edit(_, _, _, _, _, _), do: {:error, "a non-empty human actor is required"}

  @doc "Drops a conflict/dead patch after a human accepts the current base."
  def drop_human_patch(artifacts, artifact_id, expected_hash, node_id, %{actor: actor})
      when is_binary(actor) and actor != "" do
    Store.drop_patch(
      artifacts.store,
      artifact_id,
      expected_hash,
      node_id,
      human_provenance(actor, %{})
    )
  end

  def drop_human_patch(_, _, _, _, _), do: {:error, "a non-empty human actor is required"}

  @doc "Marks the current conflict-free revision as reviewed by a trusted human."
  def review(artifacts, artifact_id, expected_hash, %{actor: actor})
      when is_binary(actor) and actor != "" do
    Store.review(
      artifacts.store,
      artifact_id,
      expected_hash,
      human_provenance(actor, %{})
    )
  end

  def review(_, _, _, _), do: {:error, "a non-empty human actor is required"}

  @doc "Reads the immutable Typst blob for a ready revision."
  def render(artifacts, artifact_id) do
    with {:ok, revision} <- get(artifacts, artifact_id),
         :ok <- ready(revision) do
      path = Path.join([artifacts.root, "blobs", revision["typst_hash"] <> ".typ"])

      case File.read(path) do
        {:ok, bytes} ->
          if Nacreous.Artifacts.Model.sha256(bytes) == revision["typst_hash"] do
            {:ok, bytes}
          else
            {:error, "Typst blob integrity check failed"}
          end

        {:error, reason} ->
          {:error, "cannot read Typst blob: #{:file.format_error(reason)}"}
      end
    end
  end

  defp create(artifacts, artifact_id, kind, base, provenance) do
    Store.create(artifacts.store, artifact_id, kind, base, provenance)
  end

  defp llm_provenance(artifacts, metadata) do
    metadata
    |> Map.put(:model, artifacts.model)
    |> then(&Revision.provenance("llm", &1))
  end

  defp human_provenance(actor, metadata) do
    metadata
    |> Map.put(:actor, actor)
    |> then(&Revision.provenance("human", &1))
  end

  defp ready(%{"status" => "ready"}), do: :ok
  defp ready(%{"status" => status}), do: {:error, "artifact is not ready: #{status}"}
end
