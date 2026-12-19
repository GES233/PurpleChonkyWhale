defmodule PurpleChonkyWhale.Session.Media do
  @moduledoc """
  Session image blobs: externalize binary parts before JSON encoding and
  rehydrate references for projection. Blobs are shared across sessions in a
  directory; missing images become text placeholders.
  """

  def blob_dir(dir), do: Path.join(dir, "blobs")

  # Image parts cross the boundary with raw binaries; the log keeps only a
  # content-addressed reference so JSONL stays lean and replays stay cheap.
  def externalize_media(%{"type" => "image", "data" => data} = part, dir)
      when is_binary(data) and byte_size(data) > 0 do
    part
    |> Map.delete("data")
    |> Map.put("blob", write_blob(dir, data, part["mediaType"]))
    |> Map.put("bytes", byte_size(data))
  end

  def externalize_media(map, dir) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, externalize_media(value, dir)} end)
  end

  def externalize_media(list, dir) when is_list(list),
    do: Enum.map(list, &externalize_media(&1, dir))

  def externalize_media(term, _dir), do: term

  defp write_blob(dir, data, media_type) do
    hash = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    filename = hash <> blob_extension(media_type)
    File.mkdir_p!(blob_dir(dir))
    path = Path.join(blob_dir(dir), filename)
    unless File.exists?(path), do: File.write!(path, data)
    filename
  end

  defp blob_extension("image/jpeg"), do: ".jpg"
  defp blob_extension("image/png"), do: ".png"
  defp blob_extension("image/gif"), do: ".gif"
  defp blob_extension("image/webp"), do: ".webp"
  defp blob_extension(_media_type), do: ".bin"

  def rehydrate_media(message, blob_dir) do
    Map.update(message, "content", [], fn parts ->
      Enum.map(parts, &rehydrate_part(&1, blob_dir))
    end)
  end

  def rehydrate_part(%{"type" => "image", "blob" => blob} = part, blob_dir)
      when is_binary(blob) do
    case File.read(Path.join(blob_dir, Path.basename(blob))) do
      {:ok, data} -> part |> Map.delete("blob") |> Map.put("data", data)
      {:error, _} -> %{"type" => "text", "text" => "[image unavailable: blob #{blob} is missing]"}
    end
  end

  def rehydrate_part(part, _blob_dir), do: part
end
