defmodule Nacreous.Artifacts.Source do
  @moduledoc """
  Imports validated PNG and JPEG images into content-addressed artifact storage.

  Every source is fully read and validated before any file is written. Stored
  files are immutable: an existing digest must contain exactly the same bytes.
  Returned entries carry raw image bytes for image responses; those bytes must
  be removed or externalized before an entry is JSON-encoded.

  Paths are trusted configuration/input at this layer. Callers remain
  responsible for authorizing access to them.
  """

  alias Nacreous.Artifacts.Model
  alias PurpleChonkyWhale.Tools.{AtomicFile, Read}

  @doc "Imports an ordered batch of images below `root`'s `sources` directory."
  @spec import(Path.t(), [String.t()]) :: {:ok, [map()]} | {:error, String.t()}
  def import(root, paths) when is_binary(root) and is_list(paths) do
    with :ok <- validate_paths(paths),
         {:ok, entries} <- read_entries(paths),
         :ok <- make_sources_dir(root) do
      case persist_entries(entries, Path.join(root, "sources")) do
        :ok -> {:ok, entries}
        {:error, _message} = error -> error
      end
    end
  rescue
    error -> {:error, "cannot import sources: #{Exception.message(error)}"}
  end

  def import(root, _paths) when not is_binary(root), do: {:error, "root must be a string"}
  def import(_root, _paths), do: {:error, "paths must be a list of strings"}

  defp validate_paths(paths) do
    cond do
      paths == [] ->
        {:error, "paths must contain between 1 and 20 images"}

      length(paths) > 20 ->
        {:error, "paths must contain between 1 and 20 images"}

      not Enum.all?(paths, &is_binary/1) ->
        {:error, "paths must contain only strings"}

      true ->
        :ok
    end
  end

  defp read_entries(paths) do
    paths
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {path, page}, {:ok, entries} ->
      case read_entry(path, page) do
        {:ok, entry} -> {:cont, {:ok, [entry | entries]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _message} = error -> error
    end
  end

  defp read_entry(path, page) do
    source_path = Path.expand(path)

    with {:ok, media_type} <- media_type(source_path),
         {:ok, size} <- image_size(source_path),
         :ok <- check_size(source_path, size),
         {:ok, bytes} <- read_image(source_path),
         :ok <- check_size(source_path, byte_size(bytes)),
         :ok <- check_image(source_path, bytes, media_type) do
      {:ok,
       %{
         "hash" => Model.sha256(bytes),
         "page" => page,
         "media_type" => media_type,
         "bytes" => bytes,
         "source_path" => source_path
       }}
    end
  end

  defp media_type(path) do
    case Read.image_media_type(path) do
      {:ok, "image/png"} = ok ->
        ok

      {:ok, "image/jpeg"} = ok ->
        ok

      _ ->
        {:error,
         "unsupported source image extension: #{path}; only png, jpg, and jpeg are allowed"}
    end
  end

  defp image_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> {:ok, size}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp check_size(path, size) do
    if size > Read.max_image_bytes() do
      {:error,
       "source image is over the #{div(Read.max_image_bytes(), 1_048_576)} MB limit: #{path}"}
    else
      :ok
    end
  end

  defp read_image(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp check_image(path, bytes, media_type) do
    if Read.valid_image_data?(bytes, media_type) do
      :ok
    else
      {:error, "corrupt or truncated #{media_type} source image: #{path}"}
    end
  end

  defp make_sources_dir(root) do
    dir = Path.join(root, "sources")

    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp persist_entries(entries, dir) do
    entries
    |> Enum.uniq_by(& &1["hash"])
    |> do_persist(dir, [])
  end

  defp do_persist([], _dir, _written), do: :ok

  defp do_persist([entry | rest], dir, written) do
    case persist_entry(entry, dir) do
      {:ok, :existing} ->
        do_persist(rest, dir, written)

      {:ok, {:new, path}} ->
        do_persist(rest, dir, [path | written])

      {:error, message} ->
        Enum.each(written, &File.rm/1)
        {:error, message}
    end
  end

  defp persist_entry(%{"hash" => hash, "bytes" => bytes}, dir) do
    target = Path.join(dir, hash)

    case File.read(target) do
      {:ok, existing} ->
        if existing == bytes and Model.sha256(existing) == hash do
          {:ok, :existing}
        else
          {:error, "integrity error: stored source does not match expected bytes/hash: #{target}"}
        end

      {:error, :enoent} ->
        case AtomicFile.write(target, bytes) do
          :ok -> {:ok, {:new, target}}
          {:error, _message} = error -> error
        end

      {:error, reason} ->
        {:error, "cannot read stored source #{target}: #{:file.format_error(reason)}"}
    end
  end
end
