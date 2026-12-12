defmodule Nacreous.Artifacts.Revision do
  @moduledoc """
  Canonical, self-contained artifact revisions and their linear hash chain.

  The revision hash covers both content and provenance. It is tamper-evident,
  not a signature: an attacker who can rewrite the whole store can also recompute
  hashes. Approval identities are trusted input from the host, never model args.
  """

  alias Nacreous.Artifacts.{Model, Patch, Typst}

  @doc "Builds the initial revision for a normalized base model."
  def initial(artifact_id, kind, base, provenance) do
    %{
      "artifact_id" => artifact_id,
      "kind" => kind,
      "number" => 1,
      "parent_hash" => nil,
      "base" => base,
      "base_digest" => nil,
      "genesis_ids" => Enum.map(base["nodes"], & &1["id"]),
      "op_batches" => [],
      "space_version" => 0,
      "patches" => [],
      "reviewed_by" => nil,
      "provenance" => provenance,
      "created_at" => now(),
      "status" => "needs_review",
      "typst_hash" => nil
    }
    |> finalize()
  end

  @doc "Builds a successor while checking the caller's optimistic parent hash."
  def successor(current, expected_hash, changes, provenance) do
    if current["hash"] != expected_hash do
      {:error, :stale_revision}
    else
      current
      |> Map.merge(changes)
      |> Map.put("number", current["number"] + 1)
      |> Map.put("parent_hash", current["hash"])
      |> Map.put("provenance", provenance)
      |> Map.put("created_at", now())
      |> finalize()
    end
  end

  @doc "Recomputes derived status, base digest and publishable Typst output."
  def finalize(revision) do
    with {:ok, base_digest} <- Model.digest(revision["base"]),
         {:ok, status} <- status(revision),
         {:ok, typst, typst_hash} <- render_if_ready(revision, status) do
      revision =
        revision
        |> Map.put("base_digest", base_digest)
        |> Map.put("status", status)
        |> Map.put("typst_hash", typst_hash)

      with {:ok, hash} <- revision |> Map.delete("hash") |> Model.digest() do
        {:ok, Map.put(revision, "hash", hash), typst}
      end
    end
  end

  @doc "Verifies the revision's own content hash and declared base digest."
  def verify(revision) when is_map(revision) do
    with {:ok, expected} <- revision |> Map.delete("hash") |> Model.digest(),
         {:ok, base_digest} <- Model.digest(revision["base"]) do
      cond do
        revision["hash"] != expected -> {:error, "revision hash mismatch"}
        revision["base_digest"] != base_digest -> {:error, "base digest mismatch"}
        true -> :ok
      end
    end
  end

  def verify(_), do: {:error, "revision must be a map"}

  @doc "Returns canonical provenance with only strings, integers and nil."
  def provenance(origin, metadata \\ %{}) when is_binary(origin) and is_map(metadata) do
    %{
      "origin" => origin,
      "actor" => optional_string(metadata[:actor]),
      "model" => optional_inspect(metadata[:model]),
      "session_id" => optional_inspect(metadata[:session_id]),
      "run_id" => optional_string(metadata[:run_id]),
      "tool_call_id" => optional_string(metadata[:tool_call_id]),
      "schema_version" => 1,
      "skill" => optional_string(metadata[:skill]),
      "skill_version" => optional_string(metadata[:skill_version])
    }
  end

  defp status(revision) do
    if Enum.any?(revision["patches"] || [], &(&1["status"] != "applied")) do
      {:ok, "conflict"}
    else
      case revision["reviewed_by"] do
        nil -> {:ok, "needs_review"}
        actor when is_binary(actor) and actor != "" -> {:ok, "ready"}
        _ -> {:error, "reviewed_by must be nil or a non-empty actor id"}
      end
    end
  end

  defp render_if_ready(revision, "ready") do
    with {:ok, model} <- Patch.materialize(revision["base"], revision["patches"] || []),
         {:ok, typst} <- Typst.render(model) do
      {:ok, typst, Model.sha256(typst)}
    end
  end

  defp render_if_ready(_revision, _status), do: {:ok, nil, nil}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp optional_string(nil), do: nil
  defp optional_string(value) when is_binary(value), do: value
  defp optional_string(value), do: to_string(value)

  defp optional_inspect(nil), do: nil
  defp optional_inspect(value) when is_binary(value), do: value
  defp optional_inspect(value), do: inspect(value)
end
