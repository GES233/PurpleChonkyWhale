defmodule Nacreous.Artifacts.ToolsTest do
  use ExUnit.Case, async: false

  alias Dexterous.Context
  alias Nacreous.Artifacts
  alias Nacreous.Artifacts.Tools.{CreateTemplate, Get, ImportSource, Regenerate}
  alias PurpleChonkyWhale.LLM

  @moduletag :tmp_dir

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>

  setup %{tmp_dir: dir} do
    scope = :"nacreous_artifact_tools_#{System.unique_integer([:positive])}"
    ctx = Context.new(scope)
    root = Path.join(dir, "artifacts")
    {:ok, _} = Context.use(ctx, LLM, model: "deepseek:deepseek-flash")
    {:ok, _} = Context.use(ctx, Artifacts, root: root)
    artifacts = await(ctx, :artifacts)
    env = %{scope: scope, cwd: dir, vision?: true}
    {:ok, artifacts: artifacts, env: env, root: root, dir: dir}
  end

  test "image import, create, get and regeneration preserve provenance", %{
    artifacts: artifacts,
    env: env,
    dir: dir
  } do
    path = Path.join(dir, "form.png")
    File.write!(path, @png)
    env = Map.merge(env, %{session_id: "session-1", run_id: "run-1", tool_call_id: "call-1"})

    assert {:ok, {:parts, [%{"type" => "text", "text" => text}, image]}} =
             ImportSource.execute(%{"paths" => [path]}, env)

    assert %{"type" => "image", "data" => @png, "mediaType" => "image/png"} = image
    source = text |> Jason.decode!() |> Map.fetch!("sources") |> hd()
    assert source["page"] == 1
    assert source["source_path"] == path

    model = %{
      "schema_version" => 1,
      "kind" => "form",
      "title" => "Application",
      "sources" => [Map.take(source, ["hash", "page", "media_type"])],
      "nodes" => [
        %{
          "id" => "sec:applicant",
          "type" => "section",
          "parent" => nil,
          "title" => "Applicant",
          "paragraphs" => ["Name"],
          "sources" => [
            %{"hash" => source["hash"], "page" => 1, "bbox" => [0, 0, 1000, 500]}
          ],
          "review_notes" => []
        }
      ]
    }

    assert {:ok, created} =
             CreateTemplate.execute(%{"artifact_id" => "application", "model" => model}, env)

    assert created["status"] == "needs_review"
    assert created["provenance"]["origin"] == "llm"
    assert created["provenance"]["session_id"] == "session-1"
    assert created["provenance"]["run_id"] == "run-1"
    assert created["provenance"]["tool_call_id"] == "call-1"
    assert created["provenance"]["model"] =~ "deepseek"

    assert {:ok, %{"artifact" => fetched, "typst" => nil}} =
             Get.execute(%{"artifact_id" => "application"}, env)

    assert fetched["hash"] == created["hash"]

    assert {:ok, reviewed} =
             Artifacts.review(artifacts, "application", created["hash"], %{actor: "alice"})

    assert reviewed["status"] == "ready"

    assert {:ok, %{"typst" => typst}} = Get.execute(%{"artifact_id" => "application"}, env)
    assert typst =~ "Applicant"

    assert {:ok, regenerated} =
             Regenerate.execute(
               %{
                 "artifact_id" => "application",
                 "expected_hash" => reviewed["hash"],
                 "model" => model,
                 "ops" => []
               },
               env
             )

    assert regenerated["parent_hash"] == reviewed["hash"]
    assert regenerated["status"] == "needs_review"
  end

  test "artifact_get propagates ready Typst integrity and read errors", %{
    artifacts: artifacts,
    env: env,
    root: root,
    dir: dir
  } do
    image = Path.join(dir, "page.png")
    File.write!(image, @png)
    assert {:ok, [imported]} = Artifacts.import_sources(artifacts, [image])

    base = %{
      "schema_version" => 1,
      "kind" => "form",
      "title" => "Artifact",
      "sources" => [Map.take(imported, ["hash", "page", "media_type"])],
      "nodes" => []
    }

    assert {:ok, created} = Artifacts.create_template(artifacts, "report", base)

    assert {:ok, ready} =
             Artifacts.review(artifacts, "report", created["hash"], %{actor: "alice"})

    blob = Path.join([root, "blobs", ready["typst_hash"] <> ".typ"])
    File.write!(blob, "tampered")

    assert {:error, integrity} = Get.execute(%{"artifact_id" => "report"}, env)
    assert integrity =~ "integrity check failed"

    File.rm!(blob)
    assert {:error, missing} = Get.execute(%{"artifact_id" => "report"}, env)
    assert missing =~ "cannot read Typst blob"
  end

  test "import rejects unauthorized paths and models without vision", %{env: env, dir: dir} do
    outside = dir |> Path.dirname() |> Path.join("outside.png")

    assert {:error, message} = ImportSource.execute(%{"paths" => [outside]}, env)
    assert is_binary(message)

    assert {:error, "artifact image import requires a model with image input"} =
             ImportSource.execute(%{"paths" => ["form.png"]}, %{env | vision?: false})
  end

  test "import rejects non-string paths instead of crashing", %{env: env} do
    assert {:error, "paths must contain only strings"} =
             ImportSource.execute(%{"paths" => [123]}, env)
  end

  test "tools degrade cleanly without an artifacts component" do
    assert {:error, %{type: :unknown_tool, message: message}} =
             Get.execute(%{"artifact_id" => "x"}, %{})

    assert message =~ "no artifacts component"
  end

  defp await(ctx, key, attempts \\ 50)
  defp await(_ctx, _key, 0), do: raise("artifacts not bound")

  defp await(ctx, key, attempts) do
    case Context.get(ctx, key) do
      {:ok, value} ->
        value

      :error ->
        Process.sleep(10)
        await(ctx, key, attempts - 1)
    end
  end
end
