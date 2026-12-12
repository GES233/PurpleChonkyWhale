defmodule Nacreous.Artifacts.SourceTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Nacreous.Artifacts.{Model, Source}
  alias PurpleChonkyWhale.Tools.Read

  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @png_iend <<0, 0, 0, 0, "IEND", 0xAE, 0x42, 0x60, 0x82>>
  @png @png_signature <> @png_iend
  @other_png @png_signature <> "another page" <> @png_iend
  @jpeg <<0xFF, 0xD8, 0xFF, 0xD9>>

  test "imports pages in order and gives identical bytes the same hash", %{tmp_dir: dir} do
    paths = [
      write_image(dir, "one.png", @png),
      write_image(dir, "two.png", @png),
      write_image(dir, "three.jpeg", @jpeg)
    ]

    root = Path.join(dir, "artifact")

    assert {:ok, entries} = Source.import(root, paths)
    assert Enum.map(entries, & &1["page"]) == [1, 2, 3]
    assert Enum.map(entries, & &1["media_type"]) == ["image/png", "image/png", "image/jpeg"]
    assert Enum.map(entries, & &1["bytes"]) == [@png, @png, @jpeg]
    assert Enum.map(entries, & &1["source_path"]) == Enum.map(paths, &Path.expand/1)
    assert Enum.at(entries, 0)["hash"] == Enum.at(entries, 1)["hash"]
    assert Enum.at(entries, 0)["hash"] != Enum.at(entries, 2)["hash"]

    for entry <- entries do
      assert Map.keys(entry) |> Enum.sort() ==
               ["bytes", "hash", "media_type", "page", "source_path"]

      assert entry["hash"] =~ ~r/\A[0-9a-f]{64}\z/
      assert File.read!(Path.join([root, "sources", entry["hash"]])) == entry["bytes"]
    end

    assert root |> Path.join("sources") |> File.ls!() |> length() == 2
  end

  test "reimports existing content without changing its bytes", %{tmp_dir: dir} do
    path = write_image(dir, "page.jpg", @jpeg)
    root = Path.join(dir, "artifact")

    assert {:ok, first} = Source.import(root, [path])
    stored = Path.join([root, "sources", Model.sha256(@jpeg)])
    assert {:ok, reopened} = Source.import(root, [path])
    assert reopened == first
    assert File.read!(stored) == @jpeg
  end

  test "rejects mismatched existing content without overwriting it", %{tmp_dir: dir} do
    path = write_image(dir, "page.png", @png)
    root = Path.join(dir, "artifact")
    stored = Path.join([root, "sources", Model.sha256(@png)])
    File.mkdir_p!(Path.dirname(stored))
    File.write!(stored, "tampered")

    assert {:error, message} = Source.import(root, [path])
    assert message =~ "integrity error"
    assert File.read!(stored) == "tampered"
  end

  test "validates every image before writing any part of the batch", %{tmp_dir: dir} do
    valid = write_image(dir, "valid.png", @png)
    invalid = write_image(dir, "bad.png", @png_signature)
    root = Path.join(dir, "artifact")

    assert {:error, message} = Source.import(root, [valid, invalid])
    assert message =~ "corrupt or truncated"
    refute File.exists?(Path.join([root, "sources", Model.sha256(@png)]))
  end

  test "rejects an oversized sparse image without allocating its contents", %{tmp_dir: dir} do
    path = Path.join(dir, "large.png")
    file = File.open!(path, [:write, :binary])
    assert {:ok, _position} = :file.position(file, Read.max_image_bytes())
    :ok = :file.write(file, "x")
    :ok = File.close(file)
    assert File.stat!(path).size == Read.max_image_bytes() + 1

    assert {:error, message} = Source.import(Path.join(dir, "artifact"), [path])
    assert message =~ "5 MB limit"
  end

  test "rejects unsupported extensions and read failures", %{tmp_dir: dir} do
    unsupported = write_image(dir, "page.gif", "GIF89a;")
    missing = Path.join(dir, "missing.png")

    assert {:error, message} = Source.import(dir, [unsupported])
    assert message =~ "only png, jpg, and jpeg"

    assert {:error, message} = Source.import(dir, [missing])
    assert message =~ "cannot read"
  end

  test "returns errors for invalid structures and batch sizes", %{tmp_dir: dir} do
    assert {:error, "root must be a string"} = Source.import(nil, ["page.png"])
    assert {:error, "paths must be a list of strings"} = Source.import(dir, nil)
    assert {:error, "paths must contain only strings"} = Source.import(dir, [:page])
    assert {:error, message} = Source.import(dir, [])
    assert message =~ "between 1 and 20"

    assert {:error, message} = Source.import(dir, List.duplicate("page.png", 21))
    assert message =~ "between 1 and 20"
  end

  test "cleans newly written files after a later persistence failure", %{tmp_dir: dir} do
    paths = [write_image(dir, "one.png", @png), write_image(dir, "two.png", @other_png)]
    root = Path.join(dir, "artifact")
    first_stored = Path.join([root, "sources", Model.sha256(@png)])
    occupied = Path.join([root, "sources", Model.sha256(@other_png)])
    File.mkdir_p!(occupied)

    assert {:error, message} = Source.import(root, paths)
    assert message =~ "cannot read stored source"
    refute File.exists?(first_stored)
    assert File.dir?(occupied)
  end

  defp write_image(dir, name, bytes) do
    path = Path.join(dir, name)
    File.write!(path, bytes)
    path
  end
end
