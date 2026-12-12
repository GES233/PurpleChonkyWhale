defmodule Nacreous.Artifacts.RegenerationTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.{Model, Patch, Revision, Store}

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "artifacts")
    artifacts = start_store(root)
    image = Path.join(dir, "page.png")
    File.write!(image, @png)

    assert {:ok, [imported]} = Store.import_sources(artifacts.store, [image])
    source = Map.take(imported, ["hash", "page", "media_type"])

    {:ok, base} =
      Model.from_map(%{
        "schema_version" => 1,
        "kind" => "form",
        "title" => "Artifact",
        "sources" => [source],
        "nodes" => [section("intro"), section("other")]
      })

    assert {:ok, initial} =
             Store.create(artifacts.store, "report", "template", base, llm_provenance())

    %{artifacts: artifacts, base: base, initial: initial}
  end

  test "Move keeps an unchanged base node's human Section replacement applied", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, edited} = edit(artifacts, initial, "intro", "Human title")
    new_base = reorder(base, ["other", "intro"])

    assert {:ok, regenerated} =
             regenerate(artifacts, edited, new_base, [
               %{"type" => "move", "id" => "intro", "after_id" => "other"}
             ])

    assert regenerated["space_version"] == 1

    assert [%{"node_id" => "intro", "status" => "applied", "anchor_version" => 1}] =
             regenerated["patches"]

    assert {:ok, materialized} = Patch.materialize(regenerated["base"], regenerated["patches"])
    assert node(materialized, "intro")["title"] == "Human title"
    assert Enum.map(materialized["nodes"], & &1["id"]) == ["other", "intro"]

    stop_store(artifacts.store)
    reopened = start_store(artifacts.root)
    assert {:ok, ^regenerated} = Store.get(reopened.store, "report")
  end

  test "a changed base conflicts, cannot render, and a new human replacement resolves it", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, edited} = edit(artifacts, initial, "intro", "Human title")

    new_base =
      update_node(base, "intro", fn intro ->
        intro |> Map.put("title", "Upstream title") |> Map.put("paragraphs", ["Upstream body"])
      end)

    assert {:ok, conflicted} = regenerate(artifacts, edited, new_base, [])
    assert conflicted["status"] == "conflict"
    assert conflicted["typst_hash"] == nil

    assert [%{"status" => "conflict", "reason" => "base_changed"}] = conflicted["patches"]
    assert {:error, message} = Artifacts.render(artifacts, "report")
    assert message =~ "conflict"

    assert {:ok, resolved} =
             Store.human_edit(
               artifacts.store,
               "report",
               conflicted["hash"],
               "intro",
               node(conflicted["base"], "intro") |> Map.put("title", "Resolved by human"),
               human_provenance()
             )

    assert resolved["status"] == "needs_review"
    assert [%{"status" => "applied", "reason" => nil}] = resolved["patches"]
    assert node(resolved["base"], "intro")["title"] == "Upstream title"
    assert {:ok, materialized} = Patch.materialize(resolved["base"], resolved["patches"])
    assert node(materialized, "intro")["title"] == "Resolved by human"

    assert {:ok, ready} =
             Store.review(artifacts.store, "report", resolved["hash"], human_provenance())

    assert {:ok, output} = Artifacts.render(artifacts, "report")
    assert output =~ "Resolved by human"
    assert ready["status"] == "ready"
  end

  test "Delete marks its patch dead; dropping it permits review", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, edited} = edit(artifacts, initial, "intro", "Human title")
    new_base = %{base | "nodes" => [node(base, "other")]}

    assert {:ok, deleted} =
             regenerate(artifacts, edited, new_base, [
               %{"type" => "delete", "id" => "intro"}
             ])

    assert deleted["status"] == "conflict"
    assert [%{"node_id" => "intro", "status" => "dead", "reason" => reason}] = deleted["patches"]
    assert reason =~ "deleted"

    assert {:ok, dropped} =
             Store.drop_patch(
               artifacts.store,
               "report",
               deleted["hash"],
               "intro",
               human_provenance()
             )

    assert dropped["patches"] == []
    assert dropped["status"] == "needs_review"

    assert {:ok, ready} =
             Store.review(artifacts.store, "report", dropped["hash"], human_provenance())

    assert ready["status"] == "ready"
    assert {:ok, output} = Artifacts.render(artifacts, "report")
    refute output =~ "Human title"
  end

  test "Split transports a patch to the identity-inheriting first child", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, edited} = edit(artifacts, initial, "intro", "Human title")

    new_base = %{
      base
      | "nodes" => [node(base, "intro"), section("intro:rest"), node(base, "other")]
    }

    assert {:ok, split} =
             regenerate(artifacts, edited, new_base, [
               %{"type" => "split", "id" => "intro", "children" => ["intro", "intro:rest"]}
             ])

    assert [%{"node_id" => "intro", "status" => "applied", "anchor_version" => 1}] =
             split["patches"]

    assert split["op_batches"] == [
             [%{"type" => "split", "id" => "intro", "children" => ["intro", "intro:rest"]}]
           ]

    assert {:ok, materialized} = Patch.materialize(split["base"], split["patches"])
    assert node(materialized, "intro")["title"] == "Human title"
    assert node(materialized, "intro:rest")["title"] == "Section intro:rest"
  end

  test "Merge updates the patch target and permits later regeneration", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, edited} = edit(artifacts, initial, "other", "Human other")
    merged_base = %{base | "nodes" => [node(base, "intro")]}
    merge = %{"type" => "merge", "ids" => ["intro", "other"], "into" => "intro"}

    assert {:ok, merged} = regenerate(artifacts, edited, merged_base, [merge])
    assert [%{"node_id" => "intro", "anchor_version" => 1}] = merged["patches"]

    assert {:ok, regenerated} = regenerate(artifacts, merged, merged_base, [])
    assert [%{"node_id" => "intro", "anchor_version" => 1}] = regenerated["patches"]
    assert regenerated["number"] == merged["number"] + 1
  end

  test "Merge rejects patches converging on one active target", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:ok, first} = edit(artifacts, initial, "intro", "Human intro")
    assert {:ok, second} = edit(artifacts, first, "other", "Human other")
    merged_base = %{base | "nodes" => [node(base, "intro")]}
    merge = %{"type" => "merge", "ids" => ["intro", "other"], "into" => "intro"}

    assert {:error, message} = regenerate(artifacts, second, merged_base, [merge])
    assert message =~ "multiple human patches converge"
    assert {:ok, ^second} = Store.get(artifacts.store, "report")
    assert {:ok, [_, _, _]} = Store.history(artifacts.store, "report")
  end

  test "node order and active ids must exactly match the regenerated Space", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    assert {:error, order_error} =
             regenerate(artifacts, initial, base, [
               %{"type" => "move", "id" => "intro", "after_id" => "other"}
             ])

    assert order_error =~ "order/ids"

    assert {:error, id_error} =
             regenerate(artifacts, initial, base, [
               %{"type" => "insert", "id" => "new", "after_id" => "intro"}
             ])

    assert id_error =~ "order/ids"

    extra_base = %{base | "nodes" => base["nodes"] ++ [section("new")]}
    assert {:error, missing_op_error} = regenerate(artifacts, initial, extra_base, [])
    assert missing_op_error =~ "order/ids"
    assert {:ok, ^initial} = Store.get(artifacts.store, "report")
    assert {:ok, [_]} = Store.history(artifacts.store, "report")
  end

  test "a deleted id cannot be reused by a later Insert", %{
    artifacts: artifacts,
    base: base,
    initial: initial
  } do
    without_intro = %{base | "nodes" => [node(base, "other")]}

    assert {:ok, deleted} =
             regenerate(artifacts, initial, without_intro, [
               %{"type" => "delete", "id" => "intro"}
             ])

    reused_base = %{base | "nodes" => [node(base, "other"), node(base, "intro")]}

    assert {:error, message} =
             regenerate(artifacts, deleted, reused_base, [
               %{"type" => "insert", "id" => "intro", "after_id" => "other"}
             ])

    assert message =~ "id_reused"
    assert {:ok, ^deleted} = Store.get(artifacts.store, "report")
  end

  defp start_store(root) do
    {:ok, store} = Store.start_link(root: root)
    on_exit(fn -> if Process.alive?(store), do: GenServer.stop(store) end)
    %{store: store, root: root, model: "test-model"}
  end

  defp stop_store(store), do: GenServer.stop(store)

  defp regenerate(artifacts, current, base, ops) do
    Store.regenerate(
      artifacts.store,
      current["artifact_id"],
      current["hash"],
      base,
      ops,
      llm_provenance()
    )
  end

  defp edit(artifacts, revision, node_id, title) do
    Store.human_edit(
      artifacts.store,
      revision["artifact_id"],
      revision["hash"],
      node_id,
      node(revision["base"], node_id) |> Map.put("title", title),
      human_provenance()
    )
  end

  defp section(id) do
    %{
      "id" => id,
      "type" => "section",
      "parent" => nil,
      "title" => "Section #{id}",
      "paragraphs" => ["Body"]
    }
  end

  defp node(base, id), do: Enum.find(base["nodes"], &(&1["id"] == id))

  defp update_node(base, id, fun) do
    %{
      base
      | "nodes" =>
          Enum.map(base["nodes"], fn node -> if node["id"] == id, do: fun.(node), else: node end)
    }
  end

  defp reorder(base, ids), do: %{base | "nodes" => Enum.map(ids, &node(base, &1))}

  defp llm_provenance, do: Revision.provenance("llm", %{model: "test-model", run_id: "run-1"})
  defp human_provenance, do: Revision.provenance("human", %{actor: "human:alice"})
end
