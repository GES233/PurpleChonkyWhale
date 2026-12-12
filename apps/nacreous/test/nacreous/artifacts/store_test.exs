defmodule Nacreous.Artifacts.StoreTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.{Model, Revision, Store}

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "artifacts")
    artifacts = start_store(root)
    image = Path.join(dir, "page.png")
    File.write!(image, @png)

    assert {:ok, [imported]} = Store.import_sources(artifacts.store, [image])
    source = Map.take(imported, ["hash", "page", "media_type"])
    assert Map.keys(source) |> Enum.sort() == ["hash", "media_type", "page"]

    {:ok, base} =
      Model.from_map(%{
        "schema_version" => 1,
        "kind" => "form",
        "title" => "Artifact",
        "sources" => [source],
        "nodes" => [section("intro"), section("other")]
      })

    %{artifacts: artifacts, base: base, source: source}
  end

  test "create starts needs_review and human review publishes readable Typst", %{
    artifacts: artifacts,
    base: base,
    source: source
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    assert initial["status"] == "needs_review"
    assert initial["typst_hash"] == nil
    assert initial["reviewed_by"] == nil
    assert initial["base"]["sources"] == [source]
    refute Map.has_key?(hd(initial["base"]["sources"]), "bytes")
    assert initial["provenance"]["origin"] == "llm"
    assert initial["provenance"]["model"] == "test-model"

    assert {:error, message} = Artifacts.render(artifacts, "report")
    assert message =~ "needs_review"

    assert {:ok, ready} =
             Store.review(artifacts.store, "report", initial["hash"], human_provenance())

    assert ready["status"] == "ready"
    assert ready["reviewed_by"] == "human:alice"
    assert ready["parent_hash"] == initial["hash"]
    assert ready["hash"] != initial["hash"]
    assert ready["typst_hash"] =~ ~r/\A[0-9a-f]{64}\z/

    assert {:ok, output} = Artifacts.render(artifacts, "report")
    assert output =~ ~s|#text("Artifact")|
    assert output =~ ~s|#text("Introduction")|
    assert Model.sha256(output) == ready["typst_hash"]
    assert {:ok, [^initial, ^ready]} = Store.history(artifacts.store, "report")
  end

  test "reopening preserves the head hash, history, and rendered bytes", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    assert {:ok, edited} = edit(artifacts, initial, "intro", "Human title")

    assert {:ok, ready} =
             Store.review(artifacts.store, "report", edited["hash"], human_provenance())

    assert {:ok, output} = Artifacts.render(artifacts, "report")
    assert output =~ "Human title"

    stop_store(artifacts.store)
    reopened = start_store(artifacts.root)

    assert {:ok, ^ready} = Store.get(reopened.store, "report")
    assert {:ok, history} = Store.history(reopened.store, "report")
    assert List.last(history)["hash"] == ready["hash"]
    assert Artifacts.render(reopened, "report") == {:ok, output}
  end

  test "a stale expected hash is rejected without appending a revision", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    assert {:ok, edited} = edit(artifacts, initial, "intro", "First edit")

    assert {:error, message} =
             Store.human_edit(
               artifacts.store,
               "report",
               initial["hash"],
               "intro",
               replacement(edited, "intro", "Stale edit"),
               human_provenance("human:bob")
             )

    assert message =~ "stale revision"
    assert {:ok, ^edited} = Store.get(artifacts.store, "report")
    assert {:ok, [_, _]} = Store.history(artifacts.store, "report")
  end

  test "concurrent human edits at one expected hash have exactly one winner", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)

    results =
      ["First writer", "Second writer", "Third writer"]
      |> Enum.map(fn title ->
        Task.async(fn -> edit(artifacts, initial, "intro", title) end)
      end)
      |> Enum.map(&Task.await(&1, 5_000))

    winners = Enum.filter(results, &match?({:ok, _}, &1))
    losers = Enum.filter(results, &match?({:error, _}, &1))
    assert length(winners) == 1
    assert length(losers) == 2
    assert Enum.all?(losers, fn {:error, message} -> message =~ "stale revision" end)

    assert {:ok, winner} = hd(winners)
    assert {:ok, ^winner} = Store.get(artifacts.store, "report")
    assert {:ok, [^initial, ^winner]} = Store.history(artifacts.store, "report")
  end

  test "tampering with a complete JSONL revision makes startup fail closed", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, _initial} = create(artifacts, "report", "template", base)
    stop_store(artifacts.store)
    path = Path.join([artifacts.root, "report", "revisions.jsonl"])

    tampered =
      path
      |> File.read!()
      |> String.trim_trailing("\n")
      |> Jason.decode!()
      |> put_in(["base", "title"], "Tampered")
      |> Jason.encode!()

    File.write!(path, tampered <> "\n")

    assert {:error, message} = GenServer.start(Store, root: artifacts.root)
    assert message =~ "invalid artifact report revision 1"
    assert message =~ "revision hash mismatch"
  end

  test "an unterminated crash tail is truncated and later appends remain valid", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    stop_store(artifacts.store)
    path = Path.join([artifacts.root, "report", "revisions.jsonl"])
    complete = File.read!(path)
    File.write!(path, complete <> ~s({"number":2,"partial":))

    reopened = start_store(artifacts.root)
    assert File.read!(path) == complete
    assert {:ok, ^initial} = Store.get(reopened.store, "report")

    assert {:ok, appended} = edit(reopened, initial, "intro", "After crash")
    assert appended["number"] == 2
    assert String.ends_with?(File.read!(path), "\n")
    assert path |> File.read!() |> String.split("\n", trim: true) |> length() == 2

    stop_store(reopened.store)
    reopened_again = start_store(reopened.root)
    assert {:ok, ^appended} = Store.get(reopened_again.store, "report")
  end

  test "templates and instances with the same base have independent histories", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, template} = create(artifacts, "shared-template", "template", base)
    assert {:ok, instance} = create(artifacts, "shared-instance", "instance", base)
    assert template["kind"] == "template"
    assert instance["kind"] == "instance"
    assert template["base"] == instance["base"]

    assert {:ok, edited} = edit(artifacts, instance, "intro", "Instance only")
    assert edited["artifact_id"] == "shared-instance"
    assert {:ok, ^template} = Store.get(artifacts.store, "shared-template")
    assert {:ok, [_]} = Store.history(artifacts.store, "shared-template")
    assert {:ok, [_, _]} = Store.history(artifacts.store, "shared-instance")
  end

  test "artifact ids are safe directory names on Windows", %{artifacts: artifacts, base: base} do
    for id <- ["not:valid", "sources", "blobs", "Report", "CON", "con.txt", "trailing."] do
      assert {:error, message} = create(artifacts, id, "template", base)
      assert message =~ "artifact id"
      refute File.exists?(Path.join([artifacts.root, id, "revisions.jsonl"]))
    end

    assert {:ok, generated} = create(artifacts, nil, "template", base)
    assert generated["artifact_id"] =~ ~r/\Aform-[0-9a-f]{16}\z/
  end

  test "a canonical root permits only one Store and can be reopened after stopping", %{
    artifacts: artifacts
  } do
    assert {:error, message} = Store.start_link(root: artifacts.root)
    assert message =~ "already in use"

    if match?({:win32, _}, :os.type()) do
      assert {:error, case_message} = Store.start_link(root: String.upcase(artifacts.root))
      assert case_message =~ "already in use"
    end

    stop_store(artifacts.store)
    reopened = start_store(artifacts.root)
    assert {:error, _} = Store.get(reopened.store, "report")
  end

  test "loader ignores only its own temporary directories, not artifacts without logs", %{
    artifacts: artifacts
  } do
    stop_store(artifacts.store)
    temp = Path.join(artifacts.root, ".nacreous-create-report-stale")
    broken = Path.join(artifacts.root, "broken")
    File.mkdir!(temp)
    File.mkdir!(broken)

    assert {:error, message} = GenServer.start(Store, root: artifacts.root)
    assert message =~ "artifact directory has no revisions log: broken"

    File.rmdir!(broken)
    reopened = start_store(artifacts.root)
    assert File.dir?(temp)
    assert {:error, "unknown artifact \"report\""} = Store.get(reopened.store, "report")
  end

  test "a partial revision append is truncated before another append", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    path = Path.join([artifacts.root, "report", "revisions.jsonl"])
    original = File.read!(path)
    stop_store(artifacts.store)
    counter = :counters.new(1, [])
    injected = start_store(artifacts.root, revision_open: partial_failure_open(counter))

    assert {:error, message} = edit(injected, initial, "intro", "Partial")
    assert message =~ "injected"
    assert File.read!(path) == original
    assert {:ok, ^initial} = Store.get(injected.store, "report")

    assert {:ok, edited} = edit(injected, initial, "intro", "After rollback")
    assert edited["number"] == 2
    assert String.ends_with?(File.read!(path), "\n")
  end

  test "rollback failure makes every later Store call fail without writing", %{
    artifacts: artifacts,
    base: base
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    path = Path.join([artifacts.root, "report", "revisions.jsonl"])
    stop_store(artifacts.store)
    counter = :counters.new(1, [])

    injected =
      start_store(artifacts.root, revision_open: partial_failure_open(counter, true))

    assert {:error, message} = edit(injected, initial, "intro", "Partial")
    assert message =~ "fail-stop"
    assert message =~ "rollback failure"
    after_failure = File.read!(path)
    assert String.ends_with?(after_failure, "partial")

    assert {:error, ^message} = edit(injected, initial, "intro", "Must not write")
    assert {:error, ^message} = Store.get(injected.store, "report")
    assert {:error, ^message} = Store.history(injected.store, "report")
    assert {:error, ^message} = Store.import_sources(injected.store, [])
    assert {:error, ^message} = create(injected, "other", "template", base)
    assert File.read!(path) == after_failure
    refute File.exists?(Path.join(artifacts.root, "other"))
  end

  test "a failed first append removes its temporary directory without publishing", %{
    artifacts: artifacts,
    base: base
  } do
    stop_store(artifacts.store)
    counter = :counters.new(1, [])
    injected = start_store(artifacts.root, revision_open: partial_failure_open(counter))

    assert {:error, message} = create(injected, "report", "template", base)
    assert message =~ "injected"
    refute File.exists?(Path.join(artifacts.root, "report"))

    refute artifacts.root
           |> File.ls!()
           |> Enum.any?(&String.starts_with?(&1, ".nacreous-create-"))

    assert {:ok, created} = create(injected, "report", "template", base)
    assert created["number"] == 1
    assert File.regular?(Path.join([artifacts.root, "report", "revisions.jsonl"]))
  end

  test "review verifies current base sources before marking ready", %{
    artifacts: artifacts,
    base: base,
    source: source
  } do
    assert {:ok, initial} = create(artifacts, "report", "template", base)
    source_path = Path.join([artifacts.root, "sources", source["hash"]])
    File.write!(source_path, "tampered")

    assert {:error, integrity} =
             Store.review(artifacts.store, "report", initial["hash"], human_provenance())

    assert integrity =~ "source integrity check failed"

    File.write!(source_path, @png)
    File.rm!(source_path)

    assert {:error, missing} =
             Store.review(artifacts.store, "report", initial["hash"], human_provenance())

    assert missing =~ "unregistered source"
    assert {:ok, ^initial} = Store.get(artifacts.store, "report")
    assert {:ok, [_]} = Store.history(artifacts.store, "report")
  end

  defp start_store(root, opts \\ []) do
    {:ok, store} = Store.start_link(Keyword.put(opts, :root, root))
    on_exit(fn -> if Process.alive?(store), do: GenServer.stop(store) end)
    %{store: store, root: root, model: "test-model"}
  end

  defp partial_failure_open(counter, fail_rollback? \\ false) do
    fn path, modes, fun ->
      cond do
        modes == [:append, :sync] and :counters.get(counter, 1) == 0 ->
          :counters.add(counter, 1, 1)

          File.open(path, modes, fn io ->
            :ok = IO.binwrite(io, "partial")
            {:error, :injected}
          end)

        fail_rollback? and modes == [:read, :write] ->
          {:error, :injected_rollback}

        true ->
          File.open(path, modes, fun)
      end
    end
  end

  defp stop_store(store), do: GenServer.stop(store)

  defp create(artifacts, id, kind, base) do
    Store.create(artifacts.store, id, kind, base, llm_provenance())
  end

  defp edit(artifacts, revision, node_id, title) do
    Store.human_edit(
      artifacts.store,
      revision["artifact_id"],
      revision["hash"],
      node_id,
      replacement(revision, node_id, title),
      human_provenance()
    )
  end

  defp replacement(revision, node_id, title) do
    revision["base"]["nodes"]
    |> Enum.find(&(&1["id"] == node_id))
    |> Map.put("title", title)
  end

  defp section(id) do
    %{
      "id" => id,
      "type" => "section",
      "parent" => nil,
      "title" => if(id == "intro", do: "Introduction", else: "Other"),
      "paragraphs" => ["Body"]
    }
  end

  defp llm_provenance, do: Revision.provenance("llm", %{model: "test-model", run_id: "run-1"})

  defp human_provenance(actor \\ "human:alice"),
    do: Revision.provenance("human", %{actor: actor})
end
