defmodule Nacreous.Artifacts.Store do
  @moduledoc """
  The single writer for content-addressed sources and linear artifact histories.

  Every update is a compare-and-commit against an expected revision hash. A
  revision is appended and synced before its in-memory head advances. Reopen
  verifies the complete chain and replays Tamale op batches; an unterminated
  final JSONL record is treated as a crash tail and truncated before new writes.

  A root is locked by a `:global` process registration for the Store lifetime.
  This excludes other Stores in the BEAM/`:global` cluster; it is not an OS file
  lock and does not exclude external processes.
  """

  use GenServer

  alias Nacreous.Artifacts.{Model, Patch, Regeneration, Revision, Source}
  alias PurpleChonkyWhale.Tools.AtomicFile

  # Artifact ids become portable directory names, so unlike node ids they exclude `:`.
  @id_pattern ~r/\A[a-z0-9][a-z0-9_.-]{0,127}\z/
  @reserved_ids ["sources", "blobs"]
  @windows_device_names ~w(con prn aux nul com1 com2 com3 com4 com5 com6 com7 com8 com9 lpt1 lpt2 lpt3 lpt4 lpt5 lpt6 lpt7 lpt8 lpt9)
  @create_temp_prefix ".nacreous-create-"

  def start_link(opts) do
    root = opts |> Keyword.fetch!(:root) |> Path.expand()
    lock_name = root_lock_name(root)

    case :global.whereis_name(lock_name) do
      :undefined -> GenServer.start_link(__MODULE__, opts, name: {:global, lock_name})
      _pid -> {:error, "artifact store root is already in use: #{root}"}
    end
  end

  def import_sources(store, paths), do: GenServer.call(store, {:import_sources, paths}, 30_000)

  def create(store, artifact_id, kind, base, provenance),
    do: GenServer.call(store, {:create, artifact_id, kind, base, provenance}, 30_000)

  def regenerate(store, artifact_id, expected_hash, base, ops, provenance),
    do:
      GenServer.call(
        store,
        {:regenerate, artifact_id, expected_hash, base, ops, provenance},
        30_000
      )

  def human_edit(store, artifact_id, expected_hash, node_id, replacement, provenance),
    do:
      GenServer.call(
        store,
        {:human_edit, artifact_id, expected_hash, node_id, replacement, provenance},
        30_000
      )

  def drop_patch(store, artifact_id, expected_hash, node_id, provenance),
    do:
      GenServer.call(
        store,
        {:drop_patch, artifact_id, expected_hash, node_id, provenance},
        30_000
      )

  def review(store, artifact_id, expected_hash, provenance),
    do: GenServer.call(store, {:review, artifact_id, expected_hash, provenance}, 30_000)

  def get(store, artifact_id), do: GenServer.call(store, {:get, artifact_id})
  def history(store, artifact_id), do: GenServer.call(store, {:history, artifact_id})

  @impl true
  def init(opts) do
    root = opts |> Keyword.fetch!(:root) |> Path.expand()
    revision_open = Keyword.get(opts, :revision_open, &File.open/3)

    with :ok <- lock_root(root),
         :ok <- make_dir(root),
         {:ok, artifacts} <- load_artifacts(root) do
      {:ok, %{root: root, artifacts: artifacts, failure: nil, revision_open: revision_open}}
    else
      {:error, message} -> {:stop, message}
    end
  end

  @impl true
  def handle_call(_request, _from, %{failure: message} = state) when is_binary(message) do
    {:reply, {:error, message}, state}
  end

  def handle_call({:import_sources, paths}, _from, state) do
    {:reply, Source.import(state.root, paths), state}
  end

  def handle_call({:create, requested_id, kind, base, provenance}, _from, state) do
    with {:ok, base} <- Model.from_map(base),
         :ok <- valid_kind(kind),
         :ok <- verify_sources(state.root, base["sources"]),
         {:ok, artifact_id} <- artifact_id(requested_id, base),
         :ok <- absent(state, artifact_id),
         {:ok, revision, typst} <- Revision.initial(artifact_id, kind, base, provenance),
         {:ok, state} <- commit_new(state, revision, typst) do
      {:reply, {:ok, revision}, state}
    else
      {:error, reason} -> reply_error(reason, state)
    end
  end

  def handle_call({:get, artifact_id}, _from, state) do
    {:reply, fetch_current(state, artifact_id), state}
  end

  def handle_call({:history, artifact_id}, _from, state) do
    case Map.fetch(state.artifacts, artifact_id) do
      {:ok, revisions} -> {:reply, {:ok, revisions}, state}
      :error -> {:reply, {:error, "unknown artifact #{inspect(artifact_id)}"}, state}
    end
  end

  def handle_call({:regenerate, id, expected, base, ops, provenance}, _from, state) do
    with {:ok, current} <- fetch_current(state, id),
         {:ok, changes} <- Regeneration.apply(current, base, ops),
         :ok <- verify_sources(state.root, changes["base"]["sources"]),
         {:ok, revision, typst} <-
           Revision.successor(
             current,
             expected,
             Map.put(changes, "reviewed_by", nil),
             provenance
           ),
         {:ok, state} <- commit_successor(state, revision, typst) do
      {:reply, {:ok, revision}, state}
    else
      {:error, reason} -> reply_error(reason, state)
    end
  end

  def handle_call({:human_edit, id, expected, node_id, replacement, provenance}, _from, state) do
    with {:ok, current} <- fetch_current(state, id),
         {:ok, actor} <- human_actor(provenance),
         {:ok, patch} <-
           Patch.new(current["base"], node_id, replacement, current["space_version"], actor),
         patches <- upsert_patch(current["patches"], patch),
         {:ok, revision, typst} <-
           Revision.successor(
             current,
             expected,
             %{"patches" => patches, "reviewed_by" => nil},
             provenance
           ),
         {:ok, state} <- commit_successor(state, revision, typst) do
      {:reply, {:ok, revision}, state}
    else
      {:error, reason} -> reply_error(reason, state)
    end
  end

  def handle_call({:drop_patch, id, expected, node_id, provenance}, _from, state) do
    with {:ok, current} <- fetch_current(state, id),
         {:ok, _actor} <- human_actor(provenance),
         :ok <- patch_present(current["patches"], node_id),
         patches <- Enum.reject(current["patches"], &(&1["node_id"] == node_id)),
         {:ok, revision, typst} <-
           Revision.successor(
             current,
             expected,
             %{"patches" => patches, "reviewed_by" => nil},
             provenance
           ),
         {:ok, state} <- commit_successor(state, revision, typst) do
      {:reply, {:ok, revision}, state}
    else
      {:error, reason} -> reply_error(reason, state)
    end
  end

  def handle_call({:review, id, expected, provenance}, _from, state) do
    with {:ok, current} <- fetch_current(state, id),
         {:ok, actor} <- human_actor(provenance),
         :ok <- verify_sources(state.root, current["base"]["sources"]),
         :ok <- no_conflicts(current),
         {:ok, revision, typst} <-
           Revision.successor(current, expected, %{"reviewed_by" => actor}, provenance),
         {:ok, state} <- commit_successor(state, revision, typst) do
      {:reply, {:ok, revision}, state}
    else
      {:error, reason} -> reply_error(reason, state)
    end
  end

  defp commit_new(state, revision, typst) do
    with :ok <- persist_new_revision(state, revision, typst) do
      {:ok, put_in(state.artifacts[revision["artifact_id"]], [revision])}
    end
  end

  defp commit_successor(state, revision, typst) do
    with :ok <- persist_successor_revision(state, revision, typst) do
      id = revision["artifact_id"]

      {:ok,
       put_in(
         state.artifacts[id],
         state.artifacts[id] ++ [revision]
       )}
    end
  end

  defp persist_new_revision(state, revision, typst) do
    with :ok <- persist_typst(state.root, revision, typst),
         {:ok, encoded} <- Jason.encode(revision),
         {:ok, temp_dir} <- make_temp_artifact_dir(state.root, revision["artifact_id"]) do
      case publish_new_revision(state, temp_dir, revision, encoded) do
        :ok ->
          :ok

        {:error, _reason} = error ->
          File.rm_rf(temp_dir)
          error
      end
    end
  end

  defp publish_new_revision(state, temp_dir, revision, encoded) do
    final_dir = artifact_dir(state.root, revision["artifact_id"])

    with :ok <-
           append_revision(Path.join(temp_dir, "revisions.jsonl"), encoded, state.revision_open),
         :ok <- rename_new_artifact(temp_dir, final_dir) do
      :ok
    end
  end

  defp persist_successor_revision(state, revision, typst) do
    with :ok <- persist_typst(state.root, revision, typst),
         {:ok, encoded} <- Jason.encode(revision),
         :ok <-
           append_revision(
             artifact_log(state.root, revision["artifact_id"]),
             encoded,
             state.revision_open
           ) do
      :ok
    end
  end

  defp persist_typst(_root, _revision, nil), do: :ok

  defp persist_typst(root, revision, typst) do
    dir = Path.join(root, "blobs")

    with :ok <- make_dir(dir),
         path <- Path.join(dir, revision["typst_hash"] <> ".typ"),
         :ok <- write_blob_if_absent(path, typst) do
      :ok
    else
      {:error, _} = error -> error
    end
  end

  defp write_blob_if_absent(path, typst) do
    case File.read(path) do
      {:ok, existing} when existing == typst -> :ok
      {:ok, _different} -> {:error, "integrity error: Typst blob hash collision or tampering"}
      {:error, :enoent} -> AtomicFile.write(path, typst)
      {:error, reason} -> {:error, "cannot read Typst blob: #{:file.format_error(reason)}"}
    end
  end

  defp append_revision(path, encoded, open_fun) do
    with {:ok, original_size} <- revision_size(path) do
      result =
        safely_open(open_fun, path, [:append, :sync], fn io ->
          IO.binwrite(io, encoded <> "\n")
        end)

      case result do
        {:ok, :ok} -> :ok
        _ -> rollback_append(path, original_size, append_error(result), open_fun)
      end
    end
  end

  defp revision_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> {:ok, size}
      {:error, :enoent} -> {:ok, 0}
      {:error, reason} -> {:error, "cannot stat revision log: #{:file.format_error(reason)}"}
    end
  end

  defp rollback_append(path, original_size, append_error, open_fun) do
    result =
      safely_open(open_fun, path, [:read, :write], fn io ->
        with {:ok, _position} <- :file.position(io, original_size) do
          :file.truncate(io)
        end
      end)

    case result do
      {:ok, :ok} ->
        {:error, append_error}

      _ ->
        {:error,
         {:rollback_failed, append_error,
          "cannot roll back revision append: #{operation_error(result)}"}}
    end
  end

  defp safely_open(open_fun, path, modes, fun) do
    open_fun.(path, modes, fun)
  rescue
    error -> {:error, {:exception, error}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp append_error(result), do: "cannot append revision: #{operation_error(result)}"
  defp operation_error({:error, reason}), do: file_error(reason)
  defp operation_error({:ok, other}), do: inspect(other)
  defp operation_error(other), do: inspect(other)
  defp file_error(reason) when is_atom(reason), do: :file.format_error(reason)
  defp file_error(reason), do: inspect(reason)

  defp load_artifacts(root) do
    with {:ok, entries} <- File.ls(root) do
      entries
      |> Enum.sort()
      |> Enum.filter(&File.dir?(Path.join(root, &1)))
      |> Enum.reject(&(&1 in @reserved_ids or String.starts_with?(&1, @create_temp_prefix)))
      |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, acc} ->
        case load_artifact(root, id) do
          {:ok, revisions} -> {:cont, {:ok, Map.put(acc, id, revisions)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    else
      {:error, reason} -> {:error, "cannot list artifact store: #{:file.format_error(reason)}"}
    end
  end

  defp load_artifact(root, id) do
    path = artifact_log(root, id)

    case File.read(path) do
      {:ok, bytes} ->
        with {:ok, complete} <- truncate_crash_tail(path, bytes),
             {:ok, revisions} <- decode_revisions(complete),
             :ok <- verify_chain(id, revisions) do
          {:ok, revisions}
        end

      {:error, :enoent} ->
        {:error, "artifact directory has no revisions log: #{id}"}

      {:error, reason} ->
        {:error, "cannot read artifact #{id}: #{:file.format_error(reason)}"}
    end
  end

  defp truncate_crash_tail(_path, ""), do: {:ok, ""}

  defp truncate_crash_tail(path, bytes) when is_binary(bytes) do
    if String.ends_with?(bytes, "\n") do
      {:ok, bytes}
    else
      complete_size =
        case :binary.matches(bytes, "\n") do
          [] -> 0
          matches -> matches |> List.last() |> elem(0) |> Kernel.+(1)
        end

      complete = binary_part(bytes, 0, complete_size)

      case File.open(path, [:read, :write], fn io ->
             with {:ok, _position} <- :file.position(io, complete_size) do
               :file.truncate(io)
             end
           end) do
        {:ok, :ok} -> {:ok, complete}
        {:ok, other} -> {:error, "cannot truncate crash tail: #{inspect(other)}"}
        {:error, reason} -> {:error, "cannot truncate crash tail: #{:file.format_error(reason)}"}
      end
    end
  end

  defp decode_revisions(""), do: {:ok, []}

  defp decode_revisions(bytes) do
    bytes
    |> String.trim_trailing("\n")
    |> String.split("\n")
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, revision} when is_map(revision) -> {:cont, {:ok, [revision | acc]}}
        _ -> {:halt, {:error, "artifact log contains an invalid complete revision record"}}
      end
    end)
    |> case do
      {:ok, revisions} -> {:ok, Enum.reverse(revisions)}
      error -> error
    end
  end

  defp verify_chain(id, []), do: {:error, "artifact #{id} has an empty revisions log"}

  defp verify_chain(id, revisions) do
    revisions
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {revision, number}, :ok ->
      previous = if number == 1, do: nil, else: Enum.at(revisions, number - 2)

      with :ok <- Revision.verify(revision),
           :ok <- expect(revision["artifact_id"] == id, "artifact id mismatch"),
           :ok <- expect(revision["number"] == number, "revision number mismatch"),
           :ok <-
             expect(
               revision["parent_hash"] == (previous && previous["hash"]),
               "parent hash mismatch"
             ),
           {:ok, normalized} <- Model.from_map(revision["base"]),
           :ok <- expect(normalized == revision["base"], "base is not normalized"),
           {:ok, _space} <- Regeneration.space(revision) do
        {:cont, :ok}
      else
        {:error, reason} ->
          {:halt, {:error, "invalid artifact #{id} revision #{number}: #{reason}"}}

        other ->
          {:halt, {:error, "invalid artifact #{id} revision #{number}: #{inspect(other)}"}}
      end
    end)
  end

  defp verify_sources(root, sources) do
    Enum.reduce_while(sources, :ok, fn source, :ok ->
      path = Path.join([root, "sources", source["hash"]])

      case File.read(path) do
        {:ok, bytes} ->
          if Model.sha256(bytes) == source["hash"] do
            {:cont, :ok}
          else
            {:halt, {:error, "source integrity check failed: #{source["hash"]}"}}
          end

        {:error, :enoent} ->
          {:halt, {:error, "unregistered source: #{source["hash"]}"}}

        {:error, reason} ->
          {:halt, {:error, "cannot verify source: #{:file.format_error(reason)}"}}
      end
    end)
  end

  defp fetch_current(state, artifact_id) do
    case Map.get(state.artifacts, artifact_id) do
      nil -> {:error, "unknown artifact #{inspect(artifact_id)}"}
      revisions -> {:ok, List.last(revisions)}
    end
  end

  defp artifact_id(nil, base) do
    {:ok, digest} = Model.digest(base)
    {:ok, "form-" <> String.slice(digest, 0, 16)}
  end

  defp artifact_id(id, _base) when is_binary(id) do
    device_name = id |> String.split(".", parts: 2) |> hd()

    cond do
      not Regex.match?(@id_pattern, id) ->
        {:error, "artifact id has invalid characters or length"}

      id in @reserved_ids or device_name in @windows_device_names ->
        {:error, "artifact id is a reserved directory or Windows device name"}

      String.ends_with?(id, ".") ->
        {:error, "artifact id must not end with a dot"}

      true ->
        {:ok, id}
    end
  end

  defp artifact_id(_, _), do: {:error, "artifact id must be a string or nil"}

  defp lock_root(root) do
    lock_name = root_lock_name(root)

    case :global.whereis_name(lock_name) do
      pid when pid == self() ->
        :ok

      :undefined ->
        case :global.register_name(lock_name, self()) do
          :yes -> :ok
          :no -> {:error, "artifact store root is already in use: #{root}"}
        end

      _pid ->
        {:error, "artifact store root is already in use: #{root}"}
    end
  end

  defp root_lock_name(root), do: {__MODULE__, root_lock_key(root)}

  defp root_lock_key(root) do
    if match?({:win32, _}, :os.type()), do: String.downcase(root), else: root
  end

  defp valid_kind(kind) when kind in ["template", "instance"], do: :ok
  defp valid_kind(_), do: {:error, "artifact kind must be template or instance"}

  defp absent(state, id) do
    if Map.has_key?(state.artifacts, id),
      do: {:error, "artifact already exists: #{id}"},
      else: :ok
  end

  defp upsert_patch(patches, patch) do
    patches
    |> Enum.reject(&(&1["node_id"] == patch["node_id"]))
    |> Kernel.++([patch])
    |> Enum.sort_by(& &1["node_id"])
  end

  defp patch_present(patches, node_id) do
    if Enum.any?(patches, &(&1["node_id"] == node_id)),
      do: :ok,
      else: {:error, "no active human patch for #{inspect(node_id)}"}
  end

  defp no_conflicts(revision) do
    if Enum.any?(revision["patches"], &(&1["status"] != "applied")),
      do: {:error, "cannot review an artifact with unresolved patches"},
      else: :ok
  end

  defp human_actor(provenance) do
    case provenance do
      %{"origin" => "human", "actor" => actor} when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, "human edits and review require trusted human actor provenance"}
    end
  end

  defp artifact_dir(root, id), do: Path.join(root, id)
  defp artifact_log(root, id), do: Path.join(artifact_dir(root, id), "revisions.jsonl")

  defp make_temp_artifact_dir(root, id), do: make_temp_artifact_dir(root, id, 100)

  defp make_temp_artifact_dir(_root, _id, 0),
    do: {:error, "cannot allocate a temporary artifact directory"}

  defp make_temp_artifact_dir(root, id, attempts) do
    unique = System.unique_integer([:positive, :monotonic])
    path = Path.join(root, "#{@create_temp_prefix}#{id}-#{unique}")

    case File.mkdir(path) do
      :ok -> {:ok, path}
      {:error, :eexist} -> make_temp_artifact_dir(root, id, attempts - 1)
      {:error, reason} -> {:error, "cannot create #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp rename_new_artifact(temp_dir, final_dir) do
    case File.stat(final_dir) do
      {:error, :enoent} ->
        case File.rename(temp_dir, final_dir) do
          :ok -> :ok
          {:error, reason} -> {:error, "cannot publish artifact: #{:file.format_error(reason)}"}
        end

      {:ok, _stat} ->
        {:error, "artifact directory already exists: #{final_dir}"}

      {:error, reason} ->
        {:error, "cannot inspect artifact directory: #{:file.format_error(reason)}"}
    end
  end

  defp make_dir(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp expect(true, _message), do: :ok
  defp expect(false, message), do: {:error, message}

  defp reply_error({:rollback_failed, append_error, rollback_error}, state) do
    message =
      "artifact store is fail-stop after revision rollback failure: " <>
        append_error <> "; " <> rollback_error

    {:reply, {:error, message}, %{state | failure: message}}
  end

  defp reply_error(reason, state),
    do: {:reply, {:error, normalize_error(reason)}, state}

  defp normalize_error(:stale_revision), do: "stale revision: expected hash is not current head"
  defp normalize_error(reason) when is_binary(reason), do: reason
  defp normalize_error(reason), do: inspect(reason)
end
