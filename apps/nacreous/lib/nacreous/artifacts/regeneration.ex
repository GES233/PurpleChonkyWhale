defmodule Nacreous.Artifacts.Regeneration do
  @moduledoc """
  Applies an LLM-proposed structural op batch and transports human patches.

  The model must supply the complete new base. Its node order and active id set
  must exactly match the Tamale space after applying the batch; a raw diff is
  never guessed. Structural survival and semantic survival remain separate:
  Transport moves the identity anchor, then Patch.resolve checks the new base.
  """

  alias Nacreous.Artifacts.Model
  alias Tamale.Anchor.Ordinal
  alias Tamale.Op.{Delete, Insert, Merge, Move, Split}

  @doc "Rebuilds the persisted Tamale space from genesis ids and JSON op batches."
  @spec space(map()) :: {:ok, Tamale.Space.t()} | {:error, String.t()}
  def space(revision) do
    with {:ok, initial} <- Tamale.Space.new(revision["genesis_ids"]),
         {:ok, rebuilt} <- replay(initial, revision["op_batches"] || []) do
      if rebuilt.version == revision["space_version"] do
        {:ok, rebuilt}
      else
        {:error, "stored space version does not match its op log"}
      end
    else
      {:error, reason} -> {:error, "cannot rebuild artifact space: #{inspect(reason)}"}
    end
  end

  @doc "Validates and applies a regeneration proposal to a current revision."
  @spec apply(map(), map(), [map()]) :: {:ok, map()} | {:error, String.t()}
  def apply(current, new_base, ops) do
    with {:ok, base} <- Model.from_map(new_base),
         {:ok, old_space} <- space(current),
         {:ok, decoded} <- decode_ops(ops),
         {:ok, new_space} <- apply_batch(old_space, decoded),
         :ok <- match_nodes(base, new_space),
         {:ok, patches} <- transport_patches(current["patches"] || [], base, new_space) do
      {:ok,
       %{
         "base" => base,
         "space_version" => new_space.version,
         "op_batches" => append_batch(current["op_batches"] || [], decoded),
         "patches" => patches
       }}
    end
  end

  @doc "Decodes the JSON representation used in revision logs and tool calls."
  def decode_ops(ops) when is_list(ops) do
    ops
    |> Enum.reduce_while({:ok, []}, fn op, {:ok, acc} ->
      case decode_op(op) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ops} -> {:ok, Enum.reverse(ops)}
      error -> error
    end
  end

  def decode_ops(_), do: {:error, "ops must be a list"}

  defp replay(space, batches) do
    Enum.reduce_while(batches, {:ok, space}, fn batch, {:ok, acc} ->
      with {:ok, ops} <- decode_ops(batch),
           {:ok, next} <- apply_batch(acc, ops) do
        {:cont, {:ok, next}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp apply_batch(space, []), do: {:ok, space}

  defp apply_batch(space, ops) do
    case Tamale.Space.apply_batch(space, ops) do
      {:ok, next} -> {:ok, next}
      {:error, reason} -> {:error, "invalid Tamale op batch: #{inspect(reason)}"}
    end
  end

  defp append_batch(batches, []), do: batches
  defp append_batch(batches, ops), do: batches ++ [Enum.map(ops, &encode_op/1)]

  defp match_nodes(base, space) do
    ids = Enum.map(base["nodes"], & &1["id"])

    if ids == space.ids do
      :ok
    else
      {:error, "new base node order/ids must exactly match the Tamale space after ops"}
    end
  end

  defp transport_patches(patches, base, space) do
    patches
    |> Enum.reduce_while({:ok, []}, fn patch, {:ok, acc} ->
      case transport_patch(patch, base, space) do
        {:ok, transported} -> {:cont, {:ok, [transported | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, transported} ->
        with :ok <- unique_patch_targets(transported) do
          {:ok, Enum.sort_by(transported, & &1["node_id"])}
        end

      error ->
        error
    end
  end

  defp transport_patch(patch, base, space) do
    anchor = %Ordinal{
      refs: [patch["node_id"]],
      at_version: patch["anchor_version"]
    }

    case Tamale.Transport.transport(anchor, space) do
      {:ok, %Ordinal{refs: [node_id], at_version: version}} ->
        with {:ok, node} <- fetch_base_node(base, node_id) do
          resolve_patch(%{patch | "node_id" => node_id}, node, version)
        end

      {:undefined, reason} ->
        {:ok, %{patch | "status" => "dead", "reason" => inspect(reason)}}

      other ->
        {:error, "cannot transport human patch #{inspect(patch["node_id"])}: #{inspect(other)}"}
    end
  end

  defp unique_patch_targets(patches) do
    patches
    |> Enum.reject(&(&1["status"] == "dead"))
    |> Enum.map(& &1["node_id"])
    |> Enum.frequencies()
    |> Enum.find(fn {_id, count} -> count > 1 end)
    |> case do
      nil -> :ok
      {id, _count} -> {:error, "multiple human patches converge on node #{inspect(id)}"}
    end
  end

  defp resolve_patch(patch, node, version) do
    tamale_patch = %Tamale.Patch{
      base_digest: patch["base_digest"],
      payload: patch["payload"]
    }

    case Tamale.Patch.resolve(tamale_patch, node) do
      {:ok, _payload} ->
        {:ok,
         %{
           patch
           | "anchor_version" => version,
             "status" => "applied",
             "reason" => nil
         }}

      {:conflict, :base_changed} ->
        {:ok,
         %{
           patch
           | "anchor_version" => version,
             "status" => "conflict",
             "reason" => "base_changed"
         }}

      {:error, reason} ->
        {:error, "cannot resolve human patch: #{inspect(reason)}"}
    end
  end

  defp fetch_base_node(base, id) do
    case Enum.find(base["nodes"], &(&1["id"] == id)) do
      nil -> {:error, "transported patch refers to missing base node #{inspect(id)}"}
      node -> {:ok, node}
    end
  end

  defp decode_op(%{"type" => "insert", "id" => id, "after_id" => after_id}) do
    {:ok, %Insert{id: id, after_id: after_ref(after_id)}}
  end

  defp decode_op(%{"type" => "delete", "id" => id}), do: {:ok, %Delete{id: id}}

  defp decode_op(%{"type" => "split", "id" => id, "children" => children})
       when is_list(children),
       do: {:ok, %Split{id: id, children: children}}

  defp decode_op(%{"type" => "merge", "ids" => ids, "into" => into})
       when is_list(ids),
       do: {:ok, %Merge{ids: ids, into: into}}

  defp decode_op(%{"type" => "move", "id" => id, "after_id" => after_id}) do
    {:ok, %Move{id: id, after_id: after_ref(after_id)}}
  end

  defp decode_op(op), do: {:error, "unsupported or invalid Tamale op: #{inspect(op)}"}

  defp after_ref("head"), do: :head
  defp after_ref(id), do: id

  defp encode_op(%Insert{id: id, after_id: after_id}),
    do: %{"type" => "insert", "id" => id, "after_id" => encode_after(after_id)}

  defp encode_op(%Delete{id: id}), do: %{"type" => "delete", "id" => id}

  defp encode_op(%Split{id: id, children: children}),
    do: %{"type" => "split", "id" => id, "children" => children}

  defp encode_op(%Merge{ids: ids, into: into}),
    do: %{"type" => "merge", "ids" => ids, "into" => into}

  defp encode_op(%Move{id: id, after_id: after_id}),
    do: %{"type" => "move", "id" => id, "after_id" => encode_after(after_id)}

  defp encode_after(:head), do: "head"
  defp encode_after(id), do: id
end
