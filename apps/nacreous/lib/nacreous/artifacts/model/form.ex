defmodule Nacreous.Artifacts.Model.Form do
  @moduledoc """
  Validation and normalization for the version 1 form artifact schema.

  Validation is deliberately closed: every map must use string keys and every
  field must be declared by the schema. Normalization fills defaults without
  reordering sources, nodes, paragraphs, or review notes. Parent references may
  point forward in the node list; type checks and section-cycle detection run
  after all node ids have been collected.
  """

  @root_keys ["schema_version", "kind", "title", "sources", "nodes"]
  @source_keys ["hash", "page", "media_type"]
  @source_ref_keys ["hash", "page", "bbox"]
  @common_node_keys ["id", "type", "parent", "sources", "review_notes"]
  @section_keys @common_node_keys ++ ["title", "paragraphs"]
  @table_keys @common_node_keys ++ ["columns", "widths"]
  @cell_keys @common_node_keys ++
               ["row", "column", "row_span", "column_span", "paragraphs"]
  @media_types ["image/png", "image/jpeg"]
  @id_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9:_\-.]*\z/
  @numeric_id_pattern ~r/\A\d+\z/
  @coordinate_id_pattern ~r/\A(?:r\d+c\d+|row[-_]?\d+[-_]?col[-_]?\d+)\z/i
  @hash_pattern ~r/\A[0-9a-f]{64}\z/

  @doc "Validates a form map and returns its fully defaulted representation."
  @spec from_map(term()) :: {:ok, map()} | {:error, String.t()}
  def from_map(map) when is_map(map) do
    with :ok <- exact_keys(map, @root_keys, "root"),
         {:ok, schema_version} <- required(map, "schema_version", "root"),
         :ok <- expect(schema_version == 1, "root.schema_version must be 1"),
         {:ok, kind} <- required(map, "kind", "root"),
         :ok <- expect(kind == "form", ~s(root.kind must be "form")),
         {:ok, title} <- required(map, "title", "root"),
         :ok <- utf8_string(title, "root.title"),
         {:ok, source_values} <- required(map, "sources", "root"),
         {:ok, sources} <- normalize_sources(source_values),
         {:ok, node_values} <- required(map, "nodes", "root"),
         {:ok, nodes} <- normalize_nodes(node_values, sources) do
      {:ok,
       %{
         "schema_version" => 1,
         "kind" => "form",
         "title" => title,
         "sources" => sources,
         "nodes" => nodes
       }}
    end
  end

  def from_map(_other), do: {:error, "root must be a map"}

  defp normalize_sources(sources) when is_list(sources) do
    with {:ok, normalized} <-
           map_ok(Enum.with_index(sources), fn {source, index} ->
             normalize_source(source, "root.sources[#{index}]")
           end),
         :ok <- unique_sources(normalized) do
      {:ok, normalized}
    end
  end

  defp normalize_sources(_other), do: {:error, "root.sources must be a list"}

  defp normalize_source(source, path) when is_map(source) do
    with :ok <- exact_keys(source, @source_keys, path),
         {:ok, hash} <- required(source, "hash", path),
         :ok <- valid_hash(hash, "#{path}.hash"),
         {:ok, page} <- required(source, "page", path),
         :ok <- positive_integer(page, "#{path}.page"),
         {:ok, media_type} <- required(source, "media_type", path),
         :ok <-
           expect(
             media_type in @media_types,
             "#{path}.media_type must be image/png or image/jpeg"
           ) do
      {:ok, %{"hash" => hash, "page" => page, "media_type" => media_type}}
    end
  end

  defp normalize_source(_source, path), do: {:error, "#{path} must be a map"}

  defp unique_sources(sources) do
    sources
    |> Enum.reduce_while({:ok, MapSet.new()}, fn source, {:ok, seen} ->
      key = {source["hash"], source["page"]}

      if MapSet.member?(seen, key) do
        {:halt, {:error, "root.sources contains duplicate hash+page #{inspect(key)}"}}
      else
        {:cont, {:ok, MapSet.put(seen, key)}}
      end
    end)
    |> case do
      {:ok, _seen} -> :ok
      {:error, _message} = error -> error
    end
  end

  defp normalize_nodes(nodes, sources) when is_list(nodes) do
    source_keys = MapSet.new(sources, fn source -> {source["hash"], source["page"]} end)

    with {:ok, normalized} <-
           map_ok(Enum.with_index(nodes), fn {node, index} ->
             normalize_node(node, "root.nodes[#{index}]", source_keys)
           end),
         :ok <- unique_node_ids(normalized),
         :ok <- validate_relationships(normalized) do
      {:ok, normalized}
    end
  end

  defp normalize_nodes(_nodes, _sources), do: {:error, "root.nodes must be a list"}

  defp normalize_node(node, path, source_keys) when is_map(node) do
    with :ok <- string_keys(node, path),
         {:ok, type} <- required(node, "type", path) do
      case type do
        "section" -> normalize_section(node, path, source_keys)
        "table" -> normalize_table(node, path, source_keys)
        "cell" -> normalize_cell(node, path, source_keys)
        _other -> {:error, "#{path}.type must be section, table, or cell"}
      end
    end
  end

  defp normalize_node(_node, path, _source_keys), do: {:error, "#{path} must be a map"}

  defp normalize_section(node, path, source_keys) do
    with {:ok, common} <- normalize_common(node, path, source_keys, @section_keys),
         {:ok, title} <- required(node, "title", path),
         :ok <- utf8_string(title, "#{path}.title"),
         :ok <- expect(title != "", "#{path}.title must not be empty"),
         {:ok, paragraphs} <- required(node, "paragraphs", path),
         :ok <- string_list(paragraphs, "#{path}.paragraphs", false) do
      {:ok, common |> Map.put("title", title) |> Map.put("paragraphs", paragraphs)}
    end
  end

  defp normalize_table(node, path, source_keys) do
    with {:ok, common} <- normalize_common(node, path, source_keys, @table_keys),
         {:ok, columns} <- required(node, "columns", path),
         :ok <- positive_integer(columns, "#{path}.columns"),
         :ok <- expect(columns <= 64, "#{path}.columns must be at most 64"),
         {:ok, widths} <- normalize_widths(Map.get(node, "widths", :missing), columns, path) do
      {:ok, common |> Map.put("columns", columns) |> Map.put("widths", widths)}
    end
  end

  defp normalize_cell(node, path, source_keys) do
    with {:ok, common} <- normalize_common(node, path, source_keys, @cell_keys),
         {:ok, row} <- required(node, "row", path),
         :ok <- positive_integer(row, "#{path}.row"),
         {:ok, column} <- required(node, "column", path),
         :ok <- positive_integer(column, "#{path}.column"),
         {:ok, row_span} <-
           positive_default(node, "row_span", 1, path),
         {:ok, column_span} <-
           positive_default(node, "column_span", 1, path),
         {:ok, paragraphs} <- optional_string_list(node, "paragraphs", path) do
      {:ok,
       common
       |> Map.put("row", row)
       |> Map.put("column", column)
       |> Map.put("row_span", row_span)
       |> Map.put("column_span", column_span)
       |> Map.put("paragraphs", paragraphs)}
    end
  end

  defp normalize_common(node, path, source_keys, allowed_keys) do
    with :ok <- exact_keys(node, allowed_keys, path),
         {:ok, id} <- required(node, "id", path),
         :ok <- valid_id(id, "#{path}.id"),
         {:ok, parent} <- required(node, "parent", path),
         {:ok, sources} <- normalize_source_refs(Map.get(node, "sources", []), path, source_keys),
         {:ok, review_notes} <- optional_string_list(node, "review_notes", path),
         {:ok, type} <- required(node, "type", path) do
      {:ok,
       %{
         "id" => id,
         "type" => type,
         "parent" => parent,
         "sources" => sources,
         "review_notes" => review_notes
       }}
    end
  end

  defp normalize_widths(:missing, columns, _path), do: {:ok, List.duplicate(1, columns)}

  defp normalize_widths(widths, columns, path) when is_list(widths) do
    with :ok <-
           expect(
             length(widths) == columns,
             "#{path}.widths must contain exactly #{columns} entries"
           ),
         :ok <-
           all_ok(Enum.with_index(widths), fn {width, index} ->
             positive_integer(width, "#{path}.widths[#{index}]")
           end) do
      {:ok, widths}
    end
  end

  defp normalize_widths(_widths, _columns, path),
    do: {:error, "#{path}.widths must be a list of positive integers"}

  defp positive_default(node, key, default, path) do
    value = Map.get(node, key, default)

    with :ok <- positive_integer(value, "#{path}.#{key}") do
      {:ok, value}
    end
  end

  defp optional_string_list(node, key, path) do
    value = Map.get(node, key, [])

    with :ok <- string_list(value, "#{path}.#{key}", true) do
      {:ok, value}
    end
  end

  defp normalize_source_refs(refs, path, source_keys) when is_list(refs) do
    map_ok(Enum.with_index(refs), fn {ref, index} ->
      normalize_source_ref(ref, "#{path}.sources[#{index}]", source_keys)
    end)
  end

  defp normalize_source_refs(_refs, path, _source_keys),
    do: {:error, "#{path}.sources must be a list"}

  defp normalize_source_ref(ref, path, source_keys) when is_map(ref) do
    with :ok <- exact_keys(ref, @source_ref_keys, path),
         {:ok, hash} <- required(ref, "hash", path),
         :ok <- valid_hash(hash, "#{path}.hash"),
         {:ok, page} <- required(ref, "page", path),
         :ok <- positive_integer(page, "#{path}.page"),
         :ok <-
           expect(
             MapSet.member?(source_keys, {hash, page}),
             "#{path} must reference a root source with the same hash+page"
           ),
         {:ok, bbox} <- required(ref, "bbox", path),
         :ok <- valid_bbox(bbox, "#{path}.bbox") do
      {:ok, %{"hash" => hash, "page" => page, "bbox" => bbox}}
    end
  end

  defp normalize_source_ref(_ref, path, _source_keys), do: {:error, "#{path} must be a map"}

  defp valid_bbox(nil, _path), do: :ok

  defp valid_bbox([x0, y0, x1, y1] = bbox, path) do
    with :ok <-
           all_ok(Enum.with_index(bbox), fn {coordinate, index} ->
             expect(
               is_integer(coordinate) and coordinate >= 0 and coordinate <= 1000,
               "#{path}[#{index}] must be an integer between 0 and 1000"
             )
           end),
         :ok <- expect(x0 < x1, "#{path} must have x0 < x1"),
         :ok <- expect(y0 < y1, "#{path} must have y0 < y1") do
      :ok
    end
  end

  defp valid_bbox(_bbox, path),
    do: {:error, "#{path} must be nil or [x0, y0, x1, y1]"}

  defp unique_node_ids(nodes) do
    nodes
    |> Enum.reduce_while({:ok, MapSet.new()}, fn node, {:ok, seen} ->
      id = node["id"]

      if MapSet.member?(seen, id) do
        {:halt, {:error, "root.nodes contains duplicate id #{inspect(id)}"}}
      else
        {:cont, {:ok, MapSet.put(seen, id)}}
      end
    end)
    |> case do
      {:ok, _seen} -> :ok
      {:error, _message} = error -> error
    end
  end

  defp validate_relationships(nodes) do
    by_id = Map.new(nodes, fn node -> {node["id"], node} end)

    with :ok <- all_ok(nodes, &validate_parent(&1, by_id)),
         :ok <- all_ok(nodes, &validate_cell_bounds(&1, by_id)),
         :ok <- validate_cell_overlaps(nodes),
         :ok <- validate_section_acyclicity(nodes) do
      :ok
    end
  end

  defp validate_parent(%{"type" => "section", "parent" => nil}, _by_id), do: :ok

  defp validate_parent(node, by_id) do
    id = node["id"]
    parent = node["parent"]

    expected_type =
      case node["type"] do
        "section" -> "section"
        "table" -> "section"
        "cell" -> "table"
      end

    if not is_binary(parent) do
      {:error, "node #{inspect(id)}.parent must reference an existing #{expected_type} id"}
    else
      case Map.get(by_id, parent) do
        %{"type" => ^expected_type} ->
          :ok

        _other ->
          {:error, "node #{inspect(id)}.parent must reference an existing #{expected_type} id"}
      end
    end
  end

  defp validate_cell_bounds(%{"type" => "cell"} = cell, by_id) do
    table = Map.fetch!(by_id, cell["parent"])
    last_column = cell["column"] + cell["column_span"] - 1

    expect(
      last_column <= table["columns"],
      "cell #{inspect(cell["id"])} extends beyond table #{inspect(table["id"])}.columns"
    )
  end

  defp validate_cell_bounds(_node, _by_id), do: :ok

  defp validate_cell_overlaps(nodes) do
    nodes
    |> Enum.filter(&(&1["type"] == "cell"))
    |> Enum.group_by(& &1["parent"])
    |> Enum.sort_by(&elem(&1, 0))
    |> all_ok(fn {_table_id, cells} -> validate_no_overlaps(cells) end)
  end

  defp validate_no_overlaps([]), do: :ok

  defp validate_no_overlaps([cell | rest]) do
    case Enum.find(rest, &rectangles_overlap?(cell, &1)) do
      nil ->
        validate_no_overlaps(rest)

      other ->
        {:error,
         "cells #{inspect(cell["id"])} and #{inspect(other["id"])} overlap in table " <>
           inspect(cell["parent"])}
    end
  end

  defp rectangles_overlap?(left, right) do
    left_last_row = left["row"] + left["row_span"] - 1
    left_last_column = left["column"] + left["column_span"] - 1
    right_last_row = right["row"] + right["row_span"] - 1
    right_last_column = right["column"] + right["column_span"] - 1

    left["row"] <= right_last_row and right["row"] <= left_last_row and
      left["column"] <= right_last_column and right["column"] <= left_last_column
  end

  defp validate_section_acyclicity(nodes) do
    parents =
      nodes
      |> Enum.filter(&(&1["type"] == "section"))
      |> Map.new(fn section -> {section["id"], section["parent"]} end)

    parents
    |> Map.keys()
    |> Enum.sort()
    |> all_ok(fn id ->
      if section_cycle?(id, parents, MapSet.new()) do
        {:error, "section parent relationships contain a cycle at #{inspect(id)}"}
      else
        :ok
      end
    end)
  end

  defp section_cycle?(id, parents, seen) do
    if MapSet.member?(seen, id) do
      true
    else
      case Map.fetch!(parents, id) do
        nil -> false
        parent -> section_cycle?(parent, parents, MapSet.put(seen, id))
      end
    end
  end

  defp valid_id(id, path) when is_binary(id) do
    cond do
      not String.valid?(id) ->
        {:error, "#{path} must be a valid UTF-8 string"}

      byte_size(id) < 1 or byte_size(id) > 128 ->
        {:error, "#{path} must be between 1 and 128 UTF-8 bytes"}

      not Regex.match?(@id_pattern, id) ->
        {:error, "#{path} has invalid characters or does not start with an alphanumeric"}

      id == "head" ->
        {:error, "#{path} uses the reserved Tamale head sentinel"}

      Regex.match?(@numeric_id_pattern, id) or Regex.match?(@coordinate_id_pattern, id) ->
        {:error, "#{path} must not be an array index or row/column coordinate"}

      true ->
        :ok
    end
  end

  defp valid_id(_id, path), do: {:error, "#{path} must be a string"}

  defp valid_hash(hash, path) when is_binary(hash) do
    expect(
      String.valid?(hash) and Regex.match?(@hash_pattern, hash),
      "#{path} must be 64 lowercase hexadecimal SHA-256 characters"
    )
  end

  defp valid_hash(_hash, path), do: {:error, "#{path} must be a string"}

  defp utf8_string(value, path) do
    expect(is_binary(value) and String.valid?(value), "#{path} must be a valid UTF-8 string")
  end

  defp string_list(values, path, allow_empty?) when is_list(values) do
    all_ok(Enum.with_index(values), fn {value, index} ->
      with :ok <- utf8_string(value, "#{path}[#{index}]") do
        expect(allow_empty? or value != "", "#{path}[#{index}] must not be empty")
      end
    end)
  end

  defp string_list(_values, path, _allow_empty?),
    do: {:error, "#{path} must be a list of strings"}

  defp positive_integer(value, path) do
    expect(is_integer(value) and value > 0, "#{path} must be a positive integer")
  end

  defp required(map, key, path) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, "#{path}.#{key} is required"}
    end
  end

  defp exact_keys(map, allowed, path) do
    with :ok <- string_keys(map, path) do
      case Enum.sort(Map.keys(map) -- allowed) do
        [] -> :ok
        unknown -> {:error, "#{path} contains unknown fields: #{inspect(unknown)}"}
      end
    end
  end

  defp string_keys(map, path) do
    case map |> Map.keys() |> Enum.reject(&is_binary/1) do
      [] -> :ok
      keys -> {:error, "#{path} only accepts string keys; invalid keys: #{inspect(keys)}"}
    end
  end

  defp expect(true, _message), do: :ok
  defp expect(false, message), do: {:error, message}

  defp all_ok(enumerable, fun) do
    Enum.reduce_while(enumerable, :ok, fn value, :ok ->
      case fun.(value) do
        :ok -> {:cont, :ok}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp map_ok(enumerable, fun) do
    enumerable
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case fun.(value) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _message} = error -> error
    end
  end
end
