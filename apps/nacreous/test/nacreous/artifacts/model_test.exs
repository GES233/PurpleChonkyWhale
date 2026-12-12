defmodule Nacreous.Artifacts.ModelTest do
  use ExUnit.Case, async: true

  alias Nacreous.Artifacts.Model

  @hash String.duplicate("a", 64)
  @other_hash String.duplicate("b", 64)

  test "normalizes defaults while preserving node order and is idempotent" do
    input =
      form(
        [
          table("data", "intro", 2),
          section("intro", nil, []),
          cell("data.note", "data", 1, 2)
        ],
        [source()]
      )

    assert {:ok, normalized} = Model.from_map(input)

    assert Enum.map(normalized["nodes"], & &1["id"]) == ["data", "intro", "data.note"]

    assert Enum.at(normalized["nodes"], 0) == %{
             "id" => "data",
             "type" => "table",
             "parent" => "intro",
             "sources" => [],
             "review_notes" => [],
             "columns" => 2,
             "widths" => [1, 1]
           }

    assert Enum.at(normalized["nodes"], 1) == %{
             "id" => "intro",
             "type" => "section",
             "parent" => nil,
             "sources" => [],
             "review_notes" => [],
             "title" => "Section title",
             "paragraphs" => []
           }

    assert Enum.at(normalized["nodes"], 2) == %{
             "id" => "data.note",
             "type" => "cell",
             "parent" => "data",
             "sources" => [],
             "review_notes" => [],
             "row" => 1,
             "column" => 2,
             "row_span" => 1,
             "column_span" => 1,
             "paragraphs" => []
           }

    assert Model.from_map(normalized) == {:ok, normalized}
  end

  test "accepts source references, bboxes, explicit spans, and review notes" do
    section =
      section("intro")
      |> Map.put("sources", [%{"hash" => @hash, "page" => 1, "bbox" => [0, 10, 500, 900]}])
      |> Map.put("review_notes", ["checked", "复核"])

    cell =
      cell("c1", "data", 2, 1)
      |> Map.merge(%{
        "row_span" => 2,
        "column_span" => 2,
        "paragraphs" => ["", "second"],
        "sources" => [%{"hash" => @hash, "page" => 1, "bbox" => nil}]
      })

    table = table("data", "intro", 2) |> Map.put("widths", [2, 3])

    assert {:ok, normalized} =
             Model.from_map(form([section, table, cell], [source(), source(@other_hash, 2)]))

    assert Enum.at(normalized["nodes"], 0)["sources"] == section["sources"]
    assert Enum.at(normalized["nodes"], 0)["review_notes"] == ["checked", "复核"]
    assert Enum.at(normalized["nodes"], 1)["widths"] == [2, 3]
    assert Enum.at(normalized["nodes"], 2)["row_span"] == 2
    assert Enum.at(normalized["nodes"], 2)["paragraphs"] == ["", "second"]
  end

  test "rejects non-canonical root shapes and unknown fields" do
    assert_error(nil, "root must be a map")
    assert_error(Map.delete(form(), "title"), "root.title is required")
    assert_error(Map.put(form(), "schema_version", 2), "schema_version must be 1")
    assert_error(Map.put(form(), "kind", "other"), "root.kind")
    assert_error(Map.put(form(), "title", <<0xFF>>), "valid UTF-8")
    assert_error(Map.put(form(), "extra", true), "unknown fields")
    assert_error(Map.put(form(), <<0xFF>>, true), "unknown fields")
    assert_error(Map.put(form(), :title, "atom key"), "only accepts string keys")
    assert_error(Map.put(form(), "sources", %{}), "sources must be a list")
    assert_error(Map.put(form(), "nodes", %{}), "nodes must be a list")
  end

  test "validates root sources and hash+page uniqueness" do
    valid = source()

    for {invalid, message} <- [
          {Map.put(valid, "hash", String.duplicate("A", 64)), "lowercase hexadecimal"},
          {Map.put(valid, "hash", "abc"), "64 lowercase"},
          {Map.put(valid, "hash", <<0xFF>>), "64 lowercase"},
          {Map.put(valid, "page", 0), "positive integer"},
          {Map.put(valid, "media_type", "image/gif"), "image/png or image/jpeg"},
          {Map.put(valid, "unknown", 1), "unknown fields"}
        ] do
      assert_error(form([], [invalid]), message)
    end

    assert_error(form([], [source(), source()]), "duplicate hash+page")
    assert {:ok, _} = Model.from_map(form([], [source(), source(@hash, 2)]))
  end

  test "validates node ids, including byte length and coordinate-like ids" do
    long_id = String.duplicate("a", 128)
    accepted = ["Section:overview.v1_test-2", "1section", long_id]

    for id <- accepted do
      assert {:ok, _} = Model.from_map(form([section(id)]))
    end

    rejected = [
      "",
      String.duplicate("a", 129),
      ":leading",
      "has space",
      "a[0]",
      "head",
      "0",
      "42",
      "r1c2",
      "R12C03",
      "row-1-col-2",
      "row_1_col_2",
      "row1col2"
    ]

    for id <- rejected do
      assert_error(form([section(id)]), "root.nodes[0].id")
    end

    assert_error(form([section("same"), table("same", "same", 1)]), "duplicate id")
  end

  test "validates section paragraphs and common string lists" do
    assert {:ok, _} = Model.from_map(form([section("intro", nil, [])]))

    assert_error(form([section("intro", nil, [""])]), "must not be empty")
    assert_error(form([section("intro", nil, ["ok", 1])]), "valid UTF-8 string")
    assert_error(form([Map.put(section("intro"), "review_notes", "no")]), "list of strings")
  end

  test "requires a non-empty valid UTF-8 section display title" do
    section = section("sec:intro") |> Map.put("title", "Introduction")

    assert {:ok, normalized} = Model.from_map(form([section]))
    assert Enum.at(normalized["nodes"], 0)["title"] == "Introduction"

    assert_error(form([Map.delete(section, "title")]), "root.nodes[0].title is required")
    assert_error(form([Map.put(section, "title", "")]), "root.nodes[0].title must not be empty")
    assert_error(form([Map.put(section, "title", <<0xFF>>)]), "root.nodes[0].title")
    assert_error(form([Map.put(section, "title", nil)]), "root.nodes[0].title")
  end

  test "resolves parents globally but enforces their types" do
    assert {:ok, _} =
             Model.from_map(form([table("data", "later", 1), section("later", nil, [])]))

    assert_error(form([section("child", "missing", [])]), "existing section id")
    assert_error(form([table("data", nil, 1)]), "existing section id")
    assert_error(form([cell("c", "intro", 1, 1), section("intro")]), "existing table id")

    wrong_parent = [table("data", "data", 1), section("data", nil, [])]
    assert_error(form(wrong_parent), "duplicate id")
  end

  test "rejects self-referential and multi-section cycles" do
    assert_error(form([section("self", "self", [])]), "contain a cycle")

    nodes = [
      section("a", "b", []),
      section("b", "c", []),
      section("c", "a", [])
    ]

    assert_error(form(nodes), "contain a cycle")
  end

  test "validates table columns and widths" do
    for columns <- [0, -1, 65, 1.5] do
      assert_error(form([section("intro"), table("data", "intro", columns)]), "columns")
    end

    invalid_widths = [
      {[1], "exactly 2"},
      {[1, 0], "positive integer"},
      {[1, -2], "positive integer"},
      {"1,1", "must be a list"}
    ]

    for {widths, message} <- invalid_widths do
      table = table("data", "intro", 2) |> Map.put("widths", widths)
      assert_error(form([section("intro"), table]), message)
    end

    assert {:ok, normalized} =
             Model.from_map(form([section("intro"), table("data", "intro", 64)]))

    assert Enum.at(normalized["nodes"], 1)["widths"] == List.duplicate(1, 64)
  end

  test "validates cell positions, spans, and table bounds" do
    base = [section("intro"), table("data", "intro", 3)]

    for changes <- [
          %{"row" => 0},
          %{"column" => -1},
          %{"row_span" => 0},
          %{"column_span" => 0}
        ] do
      cell = cell("c", "data", 1, 1) |> Map.merge(changes)
      assert_error(form(base ++ [cell]), "positive integer")
    end

    assert_error(
      form(base ++ [cell("c", "data", 1, 3) |> Map.put("column_span", 2)]),
      "extends beyond"
    )

    assert {:ok, _} =
             Model.from_map(
               form(base ++ [cell("c", "data", 99, 3) |> Map.merge(%{"row_span" => 20})])
             )
  end

  test "rejects overlapping coverage rectangles but permits touching rectangles" do
    base = [section("intro"), table("data", "intro", 3)]

    overlapping = [
      cell("first", "data", 1, 1) |> Map.merge(%{"row_span" => 2, "column_span" => 2}),
      cell("second", "data", 2, 2)
    ]

    assert_error(form(base ++ overlapping), "overlap")

    touching = [
      cell("first", "data", 1, 1) |> Map.put("column_span", 2),
      cell("second", "data", 1, 3),
      cell("third", "data", 2, 1)
    ]

    assert {:ok, _} = Model.from_map(form(base ++ touching))
  end

  test "validates source references and every bbox coordinate" do
    base = [section("intro"), table("data", "intro", 2)]
    ref = %{"hash" => @hash, "page" => 1, "bbox" => [0, 0, 10, 10]}

    missing = cell("c", "data", 1, 1) |> Map.put("sources", [ref])
    assert_error(form(base ++ [missing], []), "reference a root source")

    for bbox <- [
          [0, 0, 10],
          [0, 0, 10, 1001],
          [-1, 0, 10, 10],
          [10, 0, 10, 10],
          [0, 20, 10, 20],
          [0, 0, 10.0, 10],
          "0,0,10,10"
        ] do
      cell = cell("c", "data", 1, 1) |> Map.put("sources", [%{ref | "bbox" => bbox}])
      assert_error(form(base ++ [cell], [source()]), "bbox")
    end

    cell = cell("c", "data", 1, 1) |> Map.put("sources", [%{ref | "bbox" => nil}])
    assert {:ok, _} = Model.from_map(form(base ++ [cell], [source()]))
  end

  test "sha256 and canonical digest use their specified algorithms" do
    assert Model.sha256("abc") ==
             "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    canonical = %{"nodes" => [1, nil, true, "中文"], "title" => "artifact"}
    assert Model.digest(canonical) == Tamale.Digest.digest(canonical)
    assert {:ok, <<hex::binary-size(64)>>} = Model.digest(canonical)
    assert hex =~ ~r/\A[0-9a-f]{64}\z/
    assert {:error, _} = Model.digest(%{tuple: {1, 2}})
  end

  defp form(nodes \\ [], sources \\ []) do
    %{
      "schema_version" => 1,
      "kind" => "form",
      "title" => "Artifact",
      "sources" => sources,
      "nodes" => nodes
    }
  end

  defp source(hash \\ @hash, page \\ 1) do
    %{"hash" => hash, "page" => page, "media_type" => "image/png"}
  end

  defp section(id, parent \\ nil, paragraphs \\ ["Body"]) do
    %{
      "id" => id,
      "type" => "section",
      "parent" => parent,
      "title" => "Section title",
      "paragraphs" => paragraphs
    }
  end

  defp table(id, parent, columns) do
    %{"id" => id, "type" => "table", "parent" => parent, "columns" => columns}
  end

  defp cell(id, parent, row, column) do
    %{
      "id" => id,
      "type" => "cell",
      "parent" => parent,
      "row" => row,
      "column" => column
    }
  end

  defp assert_error(input, fragment) do
    assert {:error, message} = Model.from_map(input)
    assert is_binary(message)
    assert message =~ fragment
  end
end
